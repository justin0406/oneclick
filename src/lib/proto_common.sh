#!/usr/bin/env bash
# lib/proto_common.sh —— 协议层公共骨架（OC-11 第一阶段 + OC-05 统一凭据校验）
#
# 6 个 proto 文件原来各自复制同一套「状态 / 卸载 / 端口协商 / 服务启动→判活」骨架，
# 改一处公共行为要改 6 处（OC-05 只给 hysteria2 做了字符集校验、OC-14 只规范了 3 个
# 协议的端口，都是这种漂移的产物）。这里收敛为单点实现，各 proto 只保留声明与特有逻辑：
#   oc_cred_ok          统一凭据字符集校验（UUID / 各协议密码 / PSK）
#   proto_status_std    status 四态 + MainPID（mieru 可传 running 钩子）
#   proto_uninstall_std uninstall：判重 → 确认 → svc_remove → 清目录 → 二进制 → 落库
#   oc_port_negotiate   端口协商：--port / 旧值 / 交互 / 规范化 / 占用检查
#   oc_service_cycle    enable → (stop→start | restart) → oc_wait_active

# ===========================================================================
# OC-05：统一凭据校验
# ===========================================================================
# 返回 0 合法；1 非法（已 oc_err 说明原因：调用方据此拒绝写库 / 拒绝渲染坏节点）。
# 各协议取值依据（凡是会裸插进 URI / Surge 行 / Loon 行 / YAML 双引号 / config 的值）：
#   - hysteria2/anytls/mieru 密码：只放行 URI 非保留字符 A-Za-z0-9-._~（最严交集，随机
#     token 天然满足）；引号、逗号、空格、@ ? # % 会破坏 config 或客户端行；
#   - snell PSK：16–255 字节，去掉空白/逗号/引号/#/@/斜杠等会破坏 Surge 逗号参数表、
#     Loon 引号、URI userinfo 与 YAML 的字符（保留 base64 风格 . _ ~ + = ! -）；
#   - ss_rust：SS2022 走 base64 密钥形状（ocp_ssrust_pw_ok）；AEAD/stream 叠 URI/YAML/
#     Surge 安全字符集（允许 base64 的 + / =）；
#   - ss_rust stls_password（ShadowTLS）：8–64 字节安全字符集；
#   - vless_reality uuid：标准 8-4-4-4-12 十六进制。
# 可选第 4 参 method：ss_rust 安装路径在写库前校验新方法对应的密码形状时传入。
oc_cred_ok() {
    local key="$1" field="$2" val="${3:-}" method="${4:-}"
    case "$key:$field" in
        vless_reality:uuid)
            [[ "$val" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] || {
                oc_err "UUID 格式不合法（需 8-4-4-4-12 十六进制）"
                return 1
            }
            ;;
        hysteria2:password|hysteria2:obfs_password|anytls:password|mieru:password)
            [[ -n "$val" && "$val" != *[!A-Za-z0-9._~-]* ]] || {
                oc_err "${key} ${field} 只能包含字母、数字与 - . _ ~（引号/逗号/空格/@ ? # % 等会破坏配置与分享链接）"
                return 1
            }
            ;;
        snell:psk)
            [[ -n "$val" && "$val" != *[!A-Za-z0-9._~+=!-]* && ${#val} -ge 16 && ${#val} -le 255 ]] || {
                oc_err "Snell PSK 需为 16-255 字节，且只能包含字母、数字与 . _ ~ + = ! -（逗号/引号/#/@ 等会破坏 Surge/Loon/URI）"
                return 1
            }
            ;;
        ss_rust:password)
            [[ -n "$method" ]] || method="$(db_get ss_rust method "${OC_SSRUST_METHOD:-2022-blake3-aes-128-gcm}")"
            case "$method" in
                2022-*)
                    ocp_ssrust_pw_ok "$method" "$val" || {
                        oc_err "SS2022（${method}）的密码必须是 base64 密钥（解码后 16/32 字节）；留空可自动生成"
                        return 1
                    }
                    ;;
                *)
                    [[ -n "$val" && "$val" != *[!A-Za-z0-9._~+/=!-]* ]] || {
                        oc_err "SS-Rust 密码只能包含字母、数字与 . _ ~ + / = ! -（空白/逗号/引号等会破坏 Surge/Clash/Loon）"
                        return 1
                    }
                    ;;
            esac
            ;;
        ss_rust:stls_password)
            [[ -n "$val" && "$val" != *[!A-Za-z0-9._~+-]* && ${#val} -ge 8 && ${#val} -le 64 ]] || {
                oc_err "ShadowTLS 密码需为 8-64 字节，且只能包含字母、数字与 . _ ~ + -"
                return 1
            }
            ;;
        *) return 0 ;;
    esac
    return 0
}

# ===========================================================================
# OC-11：公共状态 / 卸载 / 端口 / 服务周期
# ===========================================================================

# proto_status_std <key> [running-hook]
# 统一 status 输出四种形态（菜单用 grep 提取"运行中/已停止"）：
#   运行中 pid=N port=P / 已停止（failed） / 已停止（unit 缺失） / 已停止 / 未安装
# 状态库没了但 unit 还在（恢复备份/手工删库）时也给出真实状态，否则残留服务在菜单里
# 永远显示"未安装"、永远清不掉。
# running-hook：可选函数名；active 时再调它，返回非零则输出"守护进程在但代理未启动"
# （mieru 的 mita 守护进程活着但代理 IDLE 的情况）。
proto_status_std() {
    local key="$1" hook="${2:-}" unit port pid st
    unit="$(oc_unit_name "$key")"
    if ! db_has "$key" && [[ "$(svc_status "$unit")" == "not-found" ]]; then
        printf '未安装\n'
        return 0
    fi
    port="$(db_get "$key" port '-')"
    st="$(svc_status "$unit")"
    if [[ "$st" == "active" ]]; then
        pid="$(systemctl show -p MainPID --value "$unit" 2>/dev/null || true)"
        if [[ -n "$hook" ]] && ! "$hook"; then
            printf '已停止（守护进程在但代理未启动）pid=%s port=%s\n' "${pid:-0}" "$port"
        else
            printf '运行中 pid=%s port=%s\n' "${pid:-0}" "$port"
        fi
    elif [[ "$st" == "failed" ]]; then
        printf '已停止（failed）\n'
    elif [[ "$st" == "not-found" ]]; then
        printf '已停止（unit 缺失）\n'
    else
        printf '已停止\n'
    fi
}

# proto_uninstall_std <key> <label> [选项]
#   --extra-unit <unit>   额外 unit（如 ShadowTLS）：参与"未安装"判定并在主 unit 之前移除
#   --pre-rm <fn>         删除配置目录前调用的钩子函数名（hysteria2 清 nft 跳转规则）
#   --bins <path>         可重复：待清理的二进制，受 svc_bin_referenced 保护
#   --bin-prompt <text>   询问是否删除二进制（默认 n）；省略且给了 --bins 时直接删（mieru）
#   --bin-warn <text>     其他非 OneClick unit 仍引用二进制时的提示
#   --cert-unregister     落库前注销证书使用者登记（cert_unregister_user <unit>）
#   --done <msg>          成功提示（默认 "<label> 已卸载"）
proto_uninstall_std() {
    local key="$1" label="$2"; shift 2
    local pre_rm="" bin_prompt="" bin_warn="" unreg_cert=0 done_msg="" opt
    local unit dir b line referenced=0 missing=0
    local -a bins=() extra_units=()
    while (( $# > 0 )); do
        opt="$1"
        case "$opt" in
            --extra-unit) extra_units+=("${2:-}"); shift 2 ;;
            --pre-rm) pre_rm="${2:-}"; shift 2 ;;
            --bins) bins+=("${2:-}"); shift 2 ;;
            --bin-prompt) bin_prompt="${2:-}"; shift 2 ;;
            --bin-warn) bin_warn="${2:-}"; shift 2 ;;
            --cert-unregister) unreg_cert=1; shift ;;
            --done) done_msg="${2:-}"; shift 2 ;;
            *) oc_err "proto_uninstall_std: 未知参数 $opt"; return 1 ;;
        esac
    done
    oc_require_root
    unit="$(oc_unit_name "$key")"
    if ! db_has "$key"; then
        # 状态库没了但 unit 还在（恢复备份/手工删库）也允许卸载，否则残留服务永远清不掉
        [[ "$(svc_status "$unit")" == "not-found" ]] || missing=1
        for line in "${extra_units[@]}"; do
            [[ -n "$line" ]] || continue
            [[ "$(svc_status "$line")" == "not-found" ]] || missing=1
        done
        if (( missing == 0 )); then
            oc_warn "${label} 未安装"
            return 0
        fi
    fi
    # 默认 n（回车取消）。OC_YES=1 必须跳过询问：oc_confirm 在 def=n 下会返回"否"，
    # 不跳过的话无人值守卸载会被自己的确认框拒掉。
    if [[ "${OC_YES:-0}" != "1" ]]; then
        oc_confirm "确认卸载 ${label}（停止服务并删除配置）？" n || {
            oc_info "已取消"
            return 0
        }
    fi
    for line in "${extra_units[@]}"; do
        [[ -n "$line" ]] && svc_remove "$line"
    done
    svc_remove "$unit"
    line="已停止并移除服务：${unit}"
    for opt in "${extra_units[@]}"; do
        [[ -n "$opt" ]] && line+=" ${opt}"
    done
    oc_ok "$line"
    if [[ -n "$pre_rm" ]]; then
        "$pre_rm" || true
    fi
    dir="$(oc_proto_dir "$key")"
    if [[ -n "$dir" && "$dir" == "${OC_ROOT}/"* && -d "$dir" ]]; then
        rm -rf -- "$dir"
        oc_ok "已删除配置目录：$dir"
    fi
    if (( ${#bins[@]} > 0 )); then
        for b in "${bins[@]}"; do
            [[ -n "$b" && -e "$b" ]] || continue
            svc_bin_referenced "$b" && referenced=1
        done
        if (( referenced )); then
            oc_warn "${bin_warn:-检测到其他 systemd 服务仍在引用二进制，保留不删}"
        elif [[ -z "$bin_prompt" ]]; then
            for b in "${bins[@]}"; do
                [[ -n "$b" ]] && rm -f -- "$b"
            done
        elif oc_confirm "$bin_prompt" n; then
            for b in "${bins[@]}"; do
                [[ -n "$b" ]] || continue
                rm -f -- "$b" && oc_ok "已删除 $b"
            done
        fi
    fi
    if (( unreg_cert )); then
        cert_unregister_user "$unit" 2>/dev/null || true
    fi
    db_del "$key"
    db_unmark_installed "$key"
    oc_ok "${done_msg:-${label} 已卸载}"
}

# oc_port_negotiate <key> <tcp|udp|tcp,udp> [--prompt 文案] [--prefer N] [--arg 端口]
# 端口协商唯一入口（OC-14 后各协议共用）：
#   1) --arg / OC_ARG_PORT 显式指定；或 --prefer N（交互确认用 N、N 则随机；--yes 直接用 N）；
#      否则读库里的旧端口，没有就随机高位端口，交给 oc_ask 提问（默认值即旧端口/随机值）
#   2) 空白剔除 + _net_port_num 规范化（去前导零，--port 08080 → 8080）
#   3) 与旧端口不同时才查占用（重装沿用旧端口 = 自己的监听，稍后会 stop）；
#      protos 里的每个协议都查（v5 snell / ss_rust 是 tcp+udp）
# 成功 stdout 输出规范化端口；失败 return 1（提示已 oc_err，不 exit 整个进程）。
oc_port_negotiate() {
    local key="$1" protos="$2"; shift 2
    local prompt="" prefer="" arg="${OC_ARG_PORT:-}" old def port norm alt p
    while (( $# > 0 )); do
        case "$1" in
            --prompt) prompt="${2:-}"; shift 2 ;;
            --prefer) prefer="${2:-}"; shift 2 ;;
            --arg) arg="${2:-}"; shift 2 ;;
            *) oc_err "oc_port_negotiate: 未知参数 $1"; return 1 ;;
        esac
    done
    old="$(db_get "$key" port "")"
    def="$old"
    if [[ -n "$arg" ]]; then
        port="$arg"
    elif [[ -n "$prefer" ]]; then
        if [[ -n "$old" ]]; then
            port="$old"
        elif [[ "${OC_YES:-0}" == "1" ]]; then
            port="$prefer"
        elif oc_confirm "$prompt" y; then
            port="$prefer"
        else
            port="$(net_port_random)"
            if [[ -z "$port" ]]; then
                oc_err "没有找到可用端口（可指定 --port N）"
                return 1
            fi
            # 本函数的返回值就是端口（stdout），提示必须走 stderr
            oc_info "已选随机高位端口：$port" >&2
        fi
    else
        [[ -n "$def" ]] || def="$(net_port_random)"
        port="$(oc_ask "$prompt" "$def")"
    fi
    port="${port//[[:space:]]/}"
    if [[ -z "$port" ]]; then
        oc_err "端口为空（可指定 --port N）"
        return 1
    fi
    norm="$(_net_port_num "$port")" || {
        oc_err "端口不合法：${port}（应为 1-65535 的整数）"
        return 1
    }
    port="$norm"
    if [[ "$port" != "$old" ]]; then
        for p in ${protos//,/ }; do
            net_port_in_use "$port" "$p" || continue
            if [[ -n "$prefer" && -z "$arg" ]]; then
                # vless 风格：交互下端口被占，确认改用随机高位端口
                oc_warn "端口 $port 已被占用；需要一个独占端口"
                alt="$(net_port_random)"
                if [[ -z "$alt" ]]; then
                    oc_err "找不到可用端口，已取消安装"
                    return 1
                fi
                if ! oc_confirm "改用随机高位端口 $alt ？" y; then
                    oc_err "已取消安装"
                    return 1
                fi
                port="$alt"
                oc_info "改用端口：$port" >&2
                break
            fi
            alt="$(net_port_pick "${def:-$port}" "$p" || true)"
            if [[ -n "$arg" ]]; then
                oc_err "端口 $port/$p 已被占用（--port 指定）；可换空闲端口，例如 --port ${alt:-$def}"
            else
                oc_err "端口 $port/$p 已被占用；建议改用空闲端口：${alt:-$def}"
            fi
            return 1
        done
    fi
    printf '%s' "$port"
}

# oc_service_cycle <unit> <start|restart> [--reset-failed]
# 安装用 start：enable → stop（重装先停，否则 svc_start 空操作、继续跑旧配置）→ start；
# 重生成用 restart：enable → restart；随后 oc_wait_active 轮询判活（OC-22 替代固定 sleep 1）。
# --reset-failed：start/restart 前清 systemd 启动限流计数（mieru 撞过 StartLimitBurst 时必需）。
oc_service_cycle() {
    local unit="$1" mode="${2:-start}" opt reset=0
    shift 2 || true
    for opt in "$@"; do
        [[ "$opt" == "--reset-failed" ]] && reset=1
    done
    svc_enable "$unit"
    if [[ "$mode" == "restart" ]]; then
        (( reset )) && svc_reset_failed "$unit"
        svc_restart "$unit"
    else
        svc_stop "$unit"
        (( reset )) && svc_reset_failed "$unit"
        svc_start "$unit"
    fi
    oc_wait_active "$unit"
}

# ===========================================================================
# OC-11 第二阶段：公共渲染地址 / 安装与升级骨架
# ===========================================================================

# oc_server_ip —— 渲染用服务器地址：双栈遍历 OC_IP_OVERRIDE > share 层解析缓存 >
#   db.settings.ip > 实时探测 net_primary_ip（取不到返回空串，由调用方报错）
oc_server_ip() {
    local ip
    if [[ -n "${OC_IP_OVERRIDE:-}" ]]; then
        printf '%s' "$OC_IP_OVERRIDE"
        return 0
    fi
    # share 层已解析过地址列表且结果为空：这里不再各自重新探测（OC-07）
    [[ "${OC_IPS_RESOLVED:-0}" == "1" ]] && return 0
    ip="$(db_setting ip)"
    if [[ -z "$ip" ]]; then
        ip="$(net_primary_ip)"
    fi
    printf '%s' "$ip"
}

# oc_server_host —— 主机名片段：取不到 IP 返回 1；IPv6 加方括号（URI/Surge/Loon 用）
oc_server_host() {
    local ip
    ip="$(oc_server_ip)"
    [[ -z "$ip" ]] && return 1
    [[ "$ip" == *:* ]] && ip="[${ip}]"
    printf '%s' "$ip"
}

# oc_tls_insecure <key> —— 自签证书输出 1（客户端 skip-cert-verify），acme/existing 输出 0
oc_tls_insecure() {
    if [[ "$(db_get "$1" tls_mode self)" == "self" ]]; then
        printf '1'
    else
        printf '0'
    fi
}

# oc_install_guard <key> <label> —— 安装判重（OC-11 二期）
# 返回 0 = 继续安装；1 = 已取消（调用方 `|| return 0`）。
# 库里有记录但没登记 installed = 上次未完成，只警告并覆盖；已安装时 --yes 拒绝覆盖，
# 交互模式二次确认（默认 n）。--yes 的拒绝文案由 --yes-msg 指定（各协议历史文案不同）。
oc_install_guard() {
    local key="$1" label="$2"; shift 2
    local yes_msg=""
    while (( $# > 0 )); do
        case "$1" in
            --yes-msg) yes_msg="${2:-}"; shift 2 ;;
            *) oc_err "oc_install_guard: 未知参数 $1"; return 1 ;;
        esac
    done
    db_has "$key" || return 0
    if ! db_is_installed "$key"; then
        oc_warn "检测到上次未完成的 ${label} 安装（配置残留），本次将覆盖"
        return 0
    fi
    if [[ "${OC_YES:-0}" == "1" ]]; then
        oc_die "${yes_msg:-${label} 已安装；非交互模式不覆盖，请先卸载后重装}"
    fi
    if ! oc_confirm "${label} 已安装，是否重新安装（覆盖配置）？" n; then
        oc_info "已取消"
        return 1
    fi
    return 0
}

# oc_save_public_ip —— 安装/升级后把探测到的公网 IPv4 写入 settings.ip（探测失败不写）
oc_save_public_ip() {
    local ip
    ip="$(net_primary_ip)"
    [[ -n "$ip" ]] && db_setting ip "$ip"
    return 0
}

# oc_commit_secret <tmp> <cfg> [--keep-same]
# 600 权限临时文件提交为正式配置：--keep-same 时内容无变化不重写（保留 mtime）。
oc_commit_secret() {
    local tmp="$1" cfg="$2" keep="${3:-}"
    chmod 600 "$tmp" 2>/dev/null || true
    if [[ "$keep" == "--keep-same" && -f "$cfg" ]] && cmp -s "$tmp" "$cfg"; then
        rm -f -- "$tmp"
        chmod 600 "$cfg" 2>/dev/null || true
        return 0
    fi
    if ! mv -f -- "$tmp" "$cfg"; then
        rm -f -- "$tmp"
        return 1
    fi
    chmod 600 "$cfg" 2>/dev/null || true
}

# oc_regen_restart <unit> [log-stream] —— regen 统一收尾：重启 + 轮询判活 + 失败打印日志
# log-stream：svc_logs 的重定向目标（"2" 写到 stderr，缺省 stdout，保持各协议历史行为）
oc_regen_restart() {
    local unit="$1" stream="${2:-}"
    if ! oc_service_cycle "$unit" restart; then
        oc_err "重启后服务未运行，最近日志："
        if [[ "$stream" == "2" ]]; then
            svc_logs "$unit" 30 >&2
        else
            svc_logs "$unit" 30
        fi
        return 1
    fi
    return 0
}

# oc_cert_register_unit <sni> <unit> —— 重装可能换了域名：先摘旧登记，再登记当前域名
oc_cert_register_unit() {
    cert_unregister_user "$2" 2>/dev/null || true
    cert_register_user "$1" "$2" 2>/dev/null || true
}

# oc_dl_fetch_extract <out> <url> <asset> <style> <static-sha> <digest> <kind> <member> [tmp-prefix] [missing-err]
# 下载 + 校验 + 解包 + 落盘可执行文件的统一入口（OC-11 二期，安装与升级共用）：
#   kind: raw（资产本身就是二进制）| zip | tar（.tar/.tar.gz）| tarxz（.tar.xz）
#   校验顺序沿用 dl_verify_fetch：sidecar（直连）→ digest（直连，已取到则复用）→
#   静态哈希表 → 结构校验；镜像且无哈希默认阻断。成功返回 0，<out> 为 755 可执行文件；
#   失败已 oc_err 并返回 1（具体场景的补充文案由调用方给出）。
oc_dl_fetch_extract() {
    local out="$1" url="$2" asset="$3" style="$4" static_sha="${5:-}" digest="${6:-}"
    local kind="$7" member="${8:-}" tpl="${9:-oneclick-dl}" missing_err="${10:-}"
    local tmp archive got
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/${tpl}.XXXXXX")" || { oc_err "创建临时目录失败"; return 1; }
    archive="$tmp/$asset"
    if ! dl_verify_fetch "$url" "$archive" "$style" "$asset" "$static_sha" "$digest"; then
        rm -rf -- "$tmp"
        return 1
    fi
    case "$kind" in
        raw)
            got="$archive"
            ;;
        zip)
            if ! dl_unzip "$archive" "$tmp/x"; then
                rm -rf -- "$tmp"; return 1
            fi
            ;;
        tar|tarxz)
            if [[ "$kind" == "tarxz" ]] && ! dl_ensure_xz; then
                rm -rf -- "$tmp"; return 1
            fi
            if ! dl_untar "$archive" "$tmp/x"; then
                rm -rf -- "$tmp"; return 1
            fi
            ;;
        *)
            rm -rf -- "$tmp"
            oc_err "oc_dl_fetch_extract: 未知解包类型 $kind"
            return 1
            ;;
    esac
    if [[ "$kind" != "raw" ]]; then
        if [[ -f "$tmp/x/$member" ]]; then
            got="$tmp/x/$member"
        else
            got="$(find "$tmp/x" -type f -name "$member" 2>/dev/null | head -1)"
        fi
        if [[ -z "$got" || ! -f "$got" ]]; then
            rm -rf -- "$tmp"
            oc_err "${missing_err:-压缩包内未找到 ${member} 可执行文件}"
            return 1
        fi
    fi
    if [[ ! -f "$got" || ! -s "$got" ]] || ! cp -f -- "$got" "$out" || ! chmod 755 "$out"; then
        rm -rf -- "$tmp"
        oc_err "写入 ${out} 失败"
        return 1
    fi
    rm -rf -- "$tmp"
}

# oc_check_singbox_config / oc_check_xray_config / oc_check_bin_version —— 升级关卡一自检
# 统一签名 <bin> <cfg>；输出交给 oc_upgrade_flow 截取末 10 行。
oc_check_singbox_config() { "$1" check -c "$2" 2>&1; }
oc_check_xray_config() { "$1" run -test -c "$2" 2>&1; }
oc_check_bin_version() { "$1" version 2>&1 | head -n 5; }

# _oc_up_ver_basename <tag> —— hy2 风格 tag（app/v2.13.0）→ 纯版本号 2.13.0
_oc_up_ver_basename() {
    local t="$1"
    t="${t##*/}"
    printf '%s' "${t#v}"
}

# oc_upgrade_flow <label> [选项] —— 单二进制「GitHub Release 最新版」升级模板方法（OC-11 二期）
# 步骤：检查已装 →（架构）→ 查最新 tag → 已最新则退出 → 下载校验解包 → 备份并原子替换
#       → 关卡一自检 → 重启判活 → 关卡二附加检查 → 失败回滚并重启旧版 → commit + 落库
# 选项：
#   --key KEY                 协议 key（默认取已装校验 / unit / db 字段）
#   --title NAME              中文展示名（未安装文案 / 默认成功文案）
#   --bin PATH                目标二进制（默认 $OC_BIN_DIR/<label>）
#   --unit UNIT               默认 oc_unit_name <key>
#   --repo OWNER/REPO         dl_latest_tag 查询的 GitHub 仓库
#   --tag-fn FN               dl_latest_tag 为空时的兜底源（如 hy2 官方 API）
#   --ver-fn FN               tag → 版本号函数（默认 ${tag#v}；hy2 传 _oc_up_ver_basename）
#   --arch-fn FN              架构 → 资产架构段（在查版本前执行，失败报 --arch-err）
#   --arch-err MSG            不支持当前架构时的错误文案
#   --asset-tpl STR           资产名模板，占位符 {ver} {arch} {tag}
#   --asset-fn FN             或由函数直接产出资产名（覆盖 --arch-fn 的架构段用途）
#   --url-tpl STR             下载地址模板，占位符 {repo} {tag} {ver} {arch} {asset}
#   --style STYLE             无 digest 时的 sidecar 校验方式：dgst|hashlist|plain|none
#   --static-fn FN            钉死版本静态哈希：FN <asset> 输出 sha
#   --no-digest               不查 release API digest（非 GitHub 源，如 dl.nssurge.com）
#   --extract KIND            raw|zip|tar|tarxz
#   --member NAME             压缩包内可执行文件名
#   --cfg PATH                关卡一自检用的配置文件路径
#   --check-fn FN             关卡一：FN <bin> <cfg>，失败自动回滚并重启旧版
#   --extra-gate-fn FN        关卡二附加检查：重启并确认存活后再跑，失败同样回滚
#   --extra-gate-active-only  仅升级前 was_active=1 时跑附加检查（mieru RUNNING）
#   --pre-fn FN               取版本前的无参钩子（mieru reset-failed）
#   --report NAME             _oc_upgrade_report 的内核名
#   --ok-msg MSG              成功文案；--quiet-ok 表示不打印成功行（ss_rust 分步升级）
#   --db-field FIELD          成功后 db_set <key> <field> <newver>
# 返回：0 成功/已最新；1 失败（已尝试回滚）
oc_upgrade_flow() {
    local label="$1"; shift
    local key="" title="" bin="" unit="" repo="" tag_fn="" ver_fn="" arch_fn="" arch_err=""
    local asset_tpl="" asset_fn="" url_tpl="https://github.com/{repo}/releases/download/{tag}/{asset}"
    local style="none" static_fn="" no_digest=0 extract="raw" member="" tmp_prefix="oneclick-up"
    local cfg="" check_fn="" extra_gate_fn="" extra_gate_active_only=0 pre_fn=""
    local report="" ok_msg="" quiet_ok=0 db_field="" missing_err=""
    local opt val
    while (( $# > 0 )); do
        opt="$1"; val="${2:-}"
        case "$opt" in
            --key) key="$val"; shift 2 ;;
            --title) title="$val"; shift 2 ;;
            --bin) bin="$val"; shift 2 ;;
            --unit) unit="$val"; shift 2 ;;
            --repo) repo="$val"; shift 2 ;;
            --tag-fn) tag_fn="$val"; shift 2 ;;
            --ver-fn) ver_fn="$val"; shift 2 ;;
            --arch-fn) arch_fn="$val"; shift 2 ;;
            --arch-err) arch_err="$val"; shift 2 ;;
            --asset-tpl) asset_tpl="$val"; shift 2 ;;
            --asset-fn) asset_fn="$val"; shift 2 ;;
            --url-tpl) url_tpl="$val"; shift 2 ;;
            --style) style="$val"; shift 2 ;;
            --static-fn) static_fn="$val"; shift 2 ;;
            --no-digest) no_digest=1; shift ;;
            --extract) extract="$val"; shift 2 ;;
            --member) member="$val"; shift 2 ;;
            --tmp-prefix) tmp_prefix="$val"; shift 2 ;;
            --missing-err) missing_err="$val"; shift 2 ;;
            --cfg) cfg="$val"; shift 2 ;;
            --check-fn) check_fn="$val"; shift 2 ;;
            --extra-gate-fn) extra_gate_fn="$val"; shift 2 ;;
            --extra-gate-active-only) extra_gate_active_only=1; shift ;;
            --pre-fn) pre_fn="$val"; shift 2 ;;
            --report) report="$val"; shift 2 ;;
            --ok-msg) ok_msg="$val"; shift 2 ;;
            --quiet-ok) quiet_ok=1; shift ;;
            --db-field) db_field="$val"; shift 2 ;;
            *) oc_err "oc_upgrade_flow: 未知参数 $opt"; return 1 ;;
        esac
    done
    oc_require_root
    [[ -n "${OC_ARCH:-}" ]] || os_detect
    (( ${#key} > 0 )) || { oc_err "oc_upgrade_flow: 缺少 --key"; return 1; }
    title="${title:-${OC_PROTO_TITLE[$key]:-$label}}"
    if ! db_is_installed "$key"; then
        oc_err "${title} 未安装；请用 --install ${key}"
        return 1
    fi
    bin="${bin:-$OC_BIN_DIR/$label}"
    unit="${unit:-$(oc_unit_name "$key")}"
    local was_active=0
    svc_is_active "$unit" && was_active=1
    if [[ -n "$pre_fn" ]]; then "$pre_fn"; fi
    local cur tag newver arch="" asset url static_sha="" digest="" tmp newbin bak now cout
    if [[ -n "$arch_fn" ]]; then
        arch="$("$arch_fn")" || { oc_err "${arch_err:-${title} 不支持当前架构：${OC_ARCH:-未知}}"; return 1; }
    fi
    if [[ -n "$asset_fn" ]]; then
        asset="$("$asset_fn")" || { oc_err "${arch_err:-${title} 不支持当前架构：${OC_ARCH:-未知}}"; return 1; }
    fi
    cur="$(oc_bin_version "$bin" || true)"
    tag="$(dl_latest_tag "$repo")"
    if [[ -z "$tag" && -n "$tag_fn" ]]; then tag="$("$tag_fn")"; fi
    if [[ -z "$tag" ]]; then
        oc_err "取不到 ${label} 最新版本号（网络或 API 限流）"
        return 1
    fi
    if [[ -n "$ver_fn" ]]; then newver="$("$ver_fn" "$tag")"; else newver="${tag#v}"; fi
    if [[ -n "$cur" && "$cur" == "$newver" ]]; then
        oc_ok "${label} 已是最新：${cur}"
        return 0
    fi
    oc_info "${label}：${cur:-未知} → ${newver}"
    if [[ -z "$asset" ]]; then
        asset="${asset_tpl:-${label}}"
        asset="${asset//\{ver\}/$newver}"
        asset="${asset//\{arch\}/$arch}"
        asset="${asset//\{tag\}/$tag}"
    fi
    url="$url_tpl"
    url="${url//\{repo\}/$repo}"
    url="${url//\{tag\}/$tag}"
    url="${url//\{ver\}/$newver}"
    url="${url//\{arch\}/$arch}"
    url="${url//\{asset\}/$asset}"
    if (( ! no_digest )) && [[ -n "$repo" ]]; then
        digest="$(dl_asset_digest "$repo" "$tag" "$asset")"
    fi
    local use_style="$style"
    [[ -n "$digest" ]] && use_style="none"
    if [[ -n "$static_fn" ]]; then static_sha="$("$static_fn" "$asset")"; fi
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/${tmp_prefix}.XXXXXX")" || return 1
    newbin="$tmp/newbin"
    if ! oc_dl_fetch_extract "$newbin" "$url" "$asset" "$use_style" "$static_sha" "$digest" \
            "$extract" "$member" "$tmp_prefix" "$missing_err"; then
        rm -rf -- "$tmp"
        return 1
    fi
    bak="$(oc_upgrade_begin "$bin")" || { rm -rf -- "$tmp"; return 1; }
    if ! oc_upgrade_install "$newbin" "$bin"; then
        rm -rf -- "$tmp"; oc_upgrade_rollback "$bak" "$bin"; return 1
    fi
    rm -rf -- "$tmp"

    # 关卡一：新二进制能否解析现有配置 / 能否运行
    if [[ -n "$check_fn" ]]; then
        if ! cout="$("$check_fn" "$bin" "$cfg" 2>&1)"; then
            oc_err "新版本 ${label} 无法通过现有配置校验，正在回滚："
            printf '%s\n' "$cout" | tail -n 10 >&2
            oc_upgrade_rollback "$bak" "$bin" && oc_upgrade_service_restart "$unit" "$was_active"
            oc_err "已回滚到 ${cur:-旧版本}"
            return 1
        fi
    fi

    # 关卡二：重启后存活（+ 可选的附加检查，如 mieru 代理回到 RUNNING）
    if ! oc_upgrade_service_restart "$unit" "$was_active"; then
        oc_err "新版本 ${label} 启动失败，正在回滚："
        svc_logs "$unit" 20 >&2
        oc_upgrade_rollback "$bak" "$bin" && oc_upgrade_service_restart "$unit" "$was_active"
        oc_err "已回滚到 ${cur:-旧版本}"
        return 1
    fi
    if [[ -n "$extra_gate_fn" ]] && { (( ! extra_gate_active_only )) || [[ "$was_active" == "1" ]]; }; then
        if ! "$extra_gate_fn"; then
            oc_err "新版本 ${label} 启动后检查未通过，正在回滚："
            svc_logs "$unit" 20 >&2
            oc_upgrade_rollback "$bak" "$bin" && oc_upgrade_service_restart "$unit" "$was_active"
            oc_err "已回滚到 ${cur:-旧版本}"
            return 1
        fi
    fi

    oc_upgrade_commit "$bak"
    [[ -n "$db_field" ]] && db_set "$key" "$db_field" "$newver"
    now="$(oc_bin_version "$bin" || true)"
    _oc_upgrade_report "${report:-$label}" "$cur" "$now"
    (( quiet_ok )) || oc_ok "${ok_msg:-${title} 内核已升级并重启}"
    return 0
}

# oc_arch_require "<允许的 OC_ARCH 空格列表>" "<不支持时的错误文案>"
# 架构白名单校验（OC-11 二期）：不匹配直接 oc_die。返回 0 时调用方继续。
oc_arch_require() {
    local allowed=" $1 " msg="$2"
    [[ "$allowed" == *" ${OC_ARCH:-} "* ]] && return 0
    oc_die "$msg"
}

# oc_install_cert_ensure —— 安装期证书准备（hy2/anytls 共用）：
# 校验 --cert-mode → cert_ensure（按域名共享/签发）→ 确认 cert/key 文件就位。
# 结果直接读 cert_ensure 写入的全局 CERT_PATH / KEY_PATH / SNI / CERT_MODE。
oc_install_cert_ensure() {
    local mode="${OC_ARG_CERT_MODE:-}"
    case "$mode" in
        ''|self|acme|existing) ;;
        *) oc_die "无效的证书方式：${mode}（可选 self/acme/existing）" ;;
    esac
    if ! cert_ensure "${OC_ARG_SNI:-${OC_ARG_DOMAIN:-}}" "$mode"; then
        oc_die "证书准备失败，安装已中止（未写入任何配置）"
    fi
    if [[ -z "${CERT_PATH:-}" || -z "${KEY_PATH:-}" || ! -f "${CERT_PATH:-}" || ! -f "${KEY_PATH:-}" ]]; then
        oc_die "证书文件缺失（cert=${CERT_PATH:-空} key=${KEY_PATH:-空}），安装已中止"
    fi
    return 0
}

# oc_install_start_unit <unit> <label> <die-msg> [2]
# 安装期启动服务：oc_service_cycle start（enable→stop→start→轮询判活）；
# 失败打印最近日志并 oc_die（第 4 参 "2" 把日志送 stderr，保持 hy2 历史行为）。
oc_install_start_unit() {
    local unit="$1" label="$2" msg="$3" stream="${4:-}"
    if ! oc_service_cycle "$unit" start; then
        oc_err "${label} 启动失败，最近日志："
        if [[ "$stream" == "2" ]]; then svc_logs "$unit" 30 >&2; else svc_logs "$unit" 30; fi
        oc_die "$msg"
    fi
    oc_ok "服务已启动：${unit}"
}

# oc_regen_begin <key> <title> —— regen 统一入口：root + 已装校验（可恢复失败：oc_err+return 1）
oc_regen_begin() {
    local key="$1" title="$2"
    oc_require_root
    db_is_installed "$key" || {
        oc_err "${title} 未安装，无法重生成配置"
        return 1
    }
    return 0
}
