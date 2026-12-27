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

# 状态库读取：每个函数只起 1 个 jq，并把"是不是 JSON 对象"的校验合进同一个过滤器。
# 旧实现先 _db_check（jq #1）再取值（jq #2），单次 db_get 实测 5.1ms；现在减半。
# 语义（不变，勿改）：
#   文件不存在 = 空库（db_get 给默认值，db_has/db_is_installed 返回 1，不报错）；
#   文件为空 / 不是合法 JSON 对象 = 库损坏，必须 oc_err 并返回 1，绝不能伪装成"没装"。

_db_corrupt() {
    oc_err "状态库损坏：$OC_DB 不是合法的 JSON 对象"
}

# db_get <sec> <key> [default]
# 语义（保持不变，勿改）：键不存在 **或** 值为空串时都返回 default。
# 目前没有调用方需要区分这两者（调用方一律靠 default 兜底，如 db_get "$k" port '-'）；
# 将来真要区分，请新增 db_has_field 之类的新函数，不要改这里的行为。
db_get() {
    local sec="$1" key="$2" def="${3:-}" out rc
    [[ -f "$OC_DB" ]] || { printf '%s' "$def"; return 0; }
    if [[ ! -s "$OC_DB" ]]; then
        oc_err "状态库损坏：$OC_DB 是空文件"
        return 1
    fi
    out="$(jq -r --arg s "$sec" --arg k "$key" '
        if type != "object" then error("not object")
        else (.[$s][$k] as $v | if $v == null then "" else ($v | tostring) end)
        end
    ' "$OC_DB" 2>/dev/null)"; rc=$?
    if (( rc != 0 )); then
        _db_corrupt
        return 1
    fi
    printf '%s\n' "${out:-$def}"
}

db_set() {
    # 值走环境变量而不是 --arg：--arg 会把值放进 jq 的 argv，同机任何用户
    # ps -ef / /proc/<pid>/cmdline 都能读到明文私钥/密码/UUID（与 OC_JQ_* 同做法）。
    OC_DB_V="$3" _db_apply '.[$s][$k] = env.OC_DB_V' --arg s "$1" --arg k "$2"
}

# db_set_many <sec> k1 v1 [k2 v2 ...] —— 一轮加锁 + 一次 jq + 一次原子替换写多个字段。
# 安装/升级收尾原来连续写 8–12 次 db_set = 8–12 轮 flock+mktemp+jq+mv；
# 值同样走环境变量（OC_DB_MV_<n>），不进 argv；键不是秘密，走 --arg。
db_set_many() {
    local sec="$1"; shift
    if (( $# < 2 || $# % 2 != 0 )); then
        oc_err "db_set_many 参数错误：需要 key value 成对"
        return 1
    fi
    local i=0 k v j rc filter='.[$s] = ((.[$s] // {})'
    local -a args=(--arg s "$sec")
    while (( $# >= 2 )); do
        k="$1"; v="$2"; shift 2
        export "OC_DB_MV_$i=$v"
        filter+=" | .[\$k$i] = (env.OC_DB_MV_$i // \"\")"
        args+=(--arg "k$i" "$k")
        i=$((i + 1))
    done
    filter+=')'
    _db_apply "$filter" "${args[@]}"
    rc=$?
    for ((j = 0; j < i; j++)); do unset "OC_DB_MV_$j"; done
    return $rc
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
    local sec="$1" key="${2:-}" rc
    [[ -f "$OC_DB" ]] || return 1
    if [[ ! -s "$OC_DB" ]]; then
        oc_err "状态库损坏：$OC_DB 是空文件"
        return 1
    fi
    if [[ -n "$key" ]]; then
        jq -e --arg s "$sec" --arg k "$key" '
            if type != "object" then error("not object") else (.[$s][$k] != null) end
        ' "$OC_DB" >/dev/null 2>&1; rc=$?
    else
        jq -e --arg s "$sec" '
            if type != "object" then error("not object") else has($s) end
        ' "$OC_DB" >/dev/null 2>&1; rc=$?
    fi
    # jq -e：0 = true，1 = false/null（正常"没有"），其它 = 解析/类型错误（库损坏）
    (( rc == 0 )) && return 0
    (( rc == 1 )) && return 1
    _db_corrupt
    return 1
}

db_is_installed() {
    local rc
    [[ -f "$OC_DB" ]] || return 1
    if [[ ! -s "$OC_DB" ]]; then
        oc_err "状态库损坏：$OC_DB 是空文件"
        return 1
    fi
    jq -e --arg k "$1" '
        if type != "object" then error("not object")
        else ((.installed // []) | index($k) != null) end
    ' "$OC_DB" >/dev/null 2>&1; rc=$?
    (( rc == 0 )) && return 0
    (( rc == 1 )) && return 1
    _db_corrupt
    return 1
}

# db_banner_snapshot —— oc_banner 的一次性快照（1 个 jq 拿完 ip + 已装列表 + 各端口）。
# 输出 TSV 行：
#   IP<TAB><settings.ip>
#   P<TAB><key><TAB><port>      （每个已安装协议一行）
db_banner_snapshot() {
    [[ -f "$OC_DB" ]] || return 0
    if [[ ! -s "$OC_DB" ]]; then
        oc_err "状态库损坏：$OC_DB 是空文件"
        return 1
    fi
    jq -r '
        if type != "object" then error("not object")
        else
            . as $root
            | ("IP\t" + (($root.settings.ip // "") | tostring)),
              (($root.installed // [])[] as $k
               | "P\t" + $k + "\t"
                 + (($root[$k] | if type == "object" then (.port // "") else "" end) | tostring))
        end
    ' "$OC_DB" 2>/dev/null
    return 0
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
