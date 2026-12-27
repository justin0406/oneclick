#!/usr/bin/env bash
# lib/store.sh —— 状态库 /etc/oneclick/db.json（jq + flock，原子写）

db_init() {
    # 派生目录随 OC_ROOT 重算，便于测试时改根目录
    OC_CERT_DIR="$OC_ROOT/certs"
    OC_SUB_DIR="$OC_ROOT/sub"
    mkdir -p "$OC_ROOT" "$OC_CERT_DIR" "$OC_SUB_DIR" 2>/dev/null || true
    mkdir -p "$OC_BIN_DIR" 2>/dev/null || true
    chmod 700 "$OC_ROOT" 2>/dev/null || true
    if [[ ! -f "$OC_DB" ]]; then
        # 首次建库同样要原子：先写临时文件再 mv。
        # 直接 `> "$OC_DB"` 在并发/被中断时会留下半截 JSON，之后所有读路径都会
        # 把它当"库坏了"拒绝服务，比"没建库"更糟。
        local tmp
        tmp="$(mktemp "$OC_ROOT/.db.XXXXXX")" || {
            oc_err "状态库初始化失败：无法在 $OC_ROOT 创建临时文件"
            return 1
        }
        if ! printf '{"installed":[],"settings":{}}\n' > "$tmp" || ! mv -f "$tmp" "$OC_DB"; then
            rm -f "$tmp"
            oc_err "状态库初始化失败：无法写入 $OC_DB"
            return 1
        fi
    fi
    chmod 600 "$OC_DB" 2>/dev/null || true
}

# 内部：原子应用一个 jq 过滤器。$1=过滤器，其余为 jq 参数（--arg 等）
_db_apply() {
    local filter="$1"; shift
    local lockfd="" tmp
    # 锁文件要落在 OC_ROOT 里，先保证目录存在（db_init 在锁内再跑一遍）
    mkdir -p "$OC_ROOT" 2>/dev/null || true
    if command -v flock >/dev/null 2>&1; then
        if ! exec {lockfd}>"$OC_ROOT/.db.lock"; then
            oc_err "状态库加锁失败：无法打开 $OC_ROOT/.db.lock"
            return 1
        fi
        # 取锁失败必须中止：没拿到锁就写，等于放弃"串行 + 原子替换"的全部保证，
        # 两个进程会互相覆盖对方的临时文件。
        if ! flock "$lockfd"; then
            oc_err "状态库加锁失败：$OC_ROOT/.db.lock"
            _db_unlock "$lockfd"
            return 1
        fi
    fi
    # 建库放到锁内：并发首次建库时不会各自写出半截文件
    if ! db_init; then
        _db_unlock "$lockfd"
        return 1
    fi
    tmp="$(mktemp "$OC_ROOT/.db.XXXXXX")" || { _db_unlock "$lockfd"; return 1; }
    if jq "$@" "$filter" "$OC_DB" > "$tmp" 2>/dev/null; then
        chmod 600 "$tmp"
        if mv -f "$tmp" "$OC_DB"; then
            _db_unlock "$lockfd"
            return 0
        fi
        # mv 失败必须可见：原来这里无条件 return 0，调用方会以为写成功了
        rm -f "$tmp"
        _db_unlock "$lockfd"
        oc_err "状态库写入失败：无法替换 $OC_DB"
        return 1
    fi
    rm -f "$tmp"
    _db_unlock "$lockfd"
    oc_err "状态库写入失败（db.json 格式异常？）"
    return 1
}

_db_unlock() {
    local fd="$1"
    [[ -n "$fd" ]] || return 0
    flock -u "$fd" 2>/dev/null || true
    # 关闭锁 fd。这里不能写成 `exec {fd}>&- 2>/dev/null`：exec 的重定向作用于
    # **当前 shell 且永久生效**，那个 2>/dev/null 会把整条进程的 stderr 换成
    # /dev/null。历史症状：删完节点后回到主菜单，只见 banner 不见菜单项——
    # 菜单项全走 stderr，被这里吞掉了，看起来像"卡死"。见 unit.bats 的
    # db_unlock_keeps_stderr 用例。
    exec {fd}>&- || true
}

# 内部：读路径统一前置校验。
#   返回 0 = 库可读；
#   返回 1 = 库文件不存在（正常情况，按"没装过"处理）；
#   返回 2 = 库存在但已损坏（空文件 / 不是合法 JSON 对象），已 oc_err，
#            调用方必须返回非零，绝不能静默给默认值——那会把"库坏了"伪装成"没装"。
_db_check() {
    [[ -f "$OC_DB" ]] || return 1
    [[ -s "$OC_DB" ]] || { oc_err "状态库损坏：$OC_DB 是空文件"; return 2; }
    jq -e 'type == "object"' "$OC_DB" >/dev/null 2>&1 || {
        oc_err "状态库损坏：$OC_DB 不是合法的 JSON 对象"
        return 2
    }
    return 0
}

# db_get <sec> <key> [default]
# 语义（保持不变，勿改）：键不存在 **或** 值为空串时都返回 default。
# 目前没有调用方需要区分这两者（调用方一律靠 default 兜底，如 db_get "$k" port '-'）；
# 将来真要区分，请新增 db_has_field 之类的新函数，不要改这里的行为。
db_get() {
    local sec="$1" key="$2" def="${3:-}" out rc
    _db_check; rc=$?
    if (( rc == 1 )); then
        printf '%s' "$def"
        return 0
    elif (( rc != 0 )); then
        return 1
    fi
    out="$(jq -r --arg s "$sec" --arg k "$key" \
        'if .[$s][$k] == null then empty else (.[$s][$k] | tostring) end' "$OC_DB" 2>/dev/null)" || {
        oc_err "状态库读取失败：$OC_DB（db_get $sec.$key）"
        return 1
    }
    printf '%s\n' "${out:-$def}"
}

db_set() {
    # 值走环境变量而不是 --arg：--arg 会把值放进 jq 的 argv，同机任何用户
    # ps -ef / /proc/<pid>/cmdline 都能读到明文私钥/密码/UUID（与 OC_JQ_* 同做法）。
    OC_DB_V="$3" _db_apply '.[$s][$k] = env.OC_DB_V' --arg s "$1" --arg k "$2"
}

db_del() {
    local sec="$1" key="${2:-}"
    if [[ -n "$key" ]]; then
        _db_apply 'del(.[$s][$k])' --arg s "$sec" --arg k "$key"
    else
        _db_apply 'del(.[$s])' --arg s "$sec"
    fi
}

db_has() {
    local sec="$1" key="${2:-}" out rc
    _db_check; rc=$?
    # 库不存在（1）与库损坏（2，已 oc_err）都按"没有"返回 1
    (( rc == 0 )) || return 1
    if [[ -n "$key" ]]; then
        out="$(jq -r --arg s "$sec" --arg k "$key" '.[$s][$k] != null' "$OC_DB" 2>/dev/null)" || {
            oc_err "状态库读取失败：$OC_DB（db_has $sec.$key）"
            return 1
        }
    else
        out="$(jq -r --arg s "$sec" 'has($s)' "$OC_DB" 2>/dev/null)" || {
            oc_err "状态库读取失败：$OC_DB（db_has $sec）"
            return 1
        }
    fi
    [[ "$out" == "true" ]]
}

db_is_installed() {
    local out rc
    _db_check; rc=$?
    (( rc == 0 )) || return 1
    out="$(jq -r --arg k "$1" '(.installed // []) | index($k) != null' "$OC_DB" 2>/dev/null)" || {
        oc_err "状态库读取失败：$OC_DB（db_is_installed $1）"
        return 1
    }
    [[ "$out" == "true" ]]
}

db_mark_installed() {
    _db_apply '.installed = (((.installed // []) + [$k]) | unique)' --arg k "$1"
}

db_unmark_installed() {
    _db_apply '.installed = ((.installed // []) - [$k])' --arg k "$1"
}

# settings：db_setting <key> [value]；无 value 为读取
db_setting() {
    local key="$1" val="${2:-}"
    if [[ $# -ge 2 ]]; then
        OC_DB_V="$val" _db_apply '.settings = ((.settings // {}) | .[$k] = env.OC_DB_V)' --arg k "$key"
    else
        db_get settings "$key" ""
    fi
}
