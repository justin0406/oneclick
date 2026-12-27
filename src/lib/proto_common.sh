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
