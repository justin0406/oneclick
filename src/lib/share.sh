# lib/share.sh —— 分享链接与订阅产物（Clash / Surge / Loon / sing-box / URI / 二维码）
#
# 约定：
#   - 所有内容生成逻辑只往 stdout 打内容，提示一律走 oc_info/oc_warn（stderr），
#     这样 share_render_sub 里 `... >/dev/null` 之后 stdout 还能干净地只留路径。
#   - 片段渲染全部委托给各协议实现的 link/clash/surge/singbox 渲染函数，
#     这里不关心任何协议细节；某协议片段生成失败（如拿不到公网 IP）就跳过并警告，
#     不能让一条坏节点把整份订阅带崩。

# 拼协议函数名。不要用字面量前缀紧接 ${...} 的写法：build.sh 的未定义函数扫描
# 会把前缀后直接跟变量的地方当成一个不存在的函数名，导出误报。
_share_fn() {
    local p="proto"
    printf '%s_%s_%s' "$p" "$1" "$2"
}

# oc_loon_name <key> —— Loon 节点名：Loon 的节点名不宜带空格（策略组列表是逗号分隔的裸名），
# 把标题里的空格换成连字符，片段行与策略组引用都用这个函数，保证两边一致。
oc_loon_name() {
    local n="${OC_PROTO_TITLE[$1]:-$1}"
    printf '%s' "${n// /-}"
}

# ===========================================================================
# 双栈输出
# ===========================================================================
#
# 服务器同时有公网 IPv4 和 IPv6 时，每种格式各输出两份完整配置（地址不同、
# 节点名相同，靠地址区分）；单栈则只输出一份。
#
# 实现方式：不改各协议渲染函数的签名，而是由 share_dual 逐个地址设置
# OC_IP_OVERRIDE，让 *_ip 助手返回指定地址，渲染完再恢复。
# 这样所有格式（uri/clash/surge/loon/singbox）自动获得双栈能力。

# 本次进程内解析一次公网地址并缓存（OC-07）：share_render_* / share_print_info 入口
# 调一次 share_resolve_ips，之后 share_dual / share_ip_list 都读缓存，不再每个协议×
# 每个格式各跑一轮 IPv4/IPv6 多源探测（--sub 最常见是 6 协议 × 4 格式 = 24 次）。
# OC_RESOLVED_IPS 每行一个地址，顺序固定 IPv4 在前，保证订阅里主节点排第一。
OC_IPS_RESOLVED=0
OC_RESOLVED_IPS=""

share_resolve_ips() {
    [[ "${OC_IPS_RESOLVED:-0}" == "1" ]] && return 0
    local v4 v6 out=""
    # 注意：db_setting 单参数才是读取（传第二个参数会走写入分支，把 ip 清空）
    v4="$(db_setting ip)"
    [[ -z "$v4" ]] && v4="$(net_primary_ip)"
    v6="$(net_ipv6)"
    [[ -n "$v4" ]] && out="$v4"
    if [[ -n "$v6" ]]; then
        [[ -n "$out" ]] && out+=$'\n'
        out+="$v6"
    fi
    OC_RESOLVED_IPS="$out"
    OC_IPS_RESOLVED=1
    return 0
}

# 本次输出要覆盖的地址列表（stdout 每行一个）。
share_ip_list() {
    share_resolve_ips
    [[ -n "${OC_RESOLVED_IPS:-}" ]] && printf '%s\n' "$OC_RESOLVED_IPS"
    return 0
}

# 协议自身是否支持 IPv6 节点（默认支持）。Snell v4 只监听 0.0.0.0，
# 给它渲染 IPv6 节点等于发一个连不上的地址。
_share_ipv6_ok() {
    local key="$1"
    case "$key" in
        # v4/v5 只绑 0.0.0.0（只有 v6 的 listen 支持多地址写法），别给它们发 v6 节点
        snell)
            case "$(ocp_snell_db_major)" in
                4|5) return 1 ;;
            esac
            ;;
    esac
    return 0
}

# share_dual <key> <format> —— 输出该协议在全部可用地址上的片段（每地址一份）
# 单栈时就是一份，与改造前行为一致。
share_dual() {
    local key="$1" format="$2" fn ip out rc=0 saved="${OC_IP_OVERRIDE:-}"
    local -a ips=()
    fn="$(_share_fn "$key" "$format")"
    # 在当前 shell 解析一次（不能放在 <(...) 进程替换里：子壳里设的缓存带不回来）
    share_resolve_ips
    while IFS= read -r ip; do
        [[ -n "$ip" ]] || continue
        if [[ "$ip" == *:* ]] && ! _share_ipv6_ok "$key"; then
            continue
        fi
        ips+=("$ip")
    done <<< "${OC_RESOLVED_IPS:-}"
    if [[ ${#ips[@]} -eq 0 ]]; then
        # 一个地址都取不到：交给渲染函数自己报错（保持原有错误语义）
        "$fn"
        return $?
    fi
    local n=0
    for ip in "${ips[@]}"; do
        OC_IP_OVERRIDE="$ip"
        if ! out="$("$fn")"; then
            rc=1
            continue
        fi
        n=$((n + 1))
        if [[ "$format" == "singbox" ]]; then
            # sing-box 片段必须是单行 JSON 对象（有些协议用 jq -n 输出多行缩进格式），
            # 且双栈时 tag 是唯一键，第二份必须改名，否则整份配置非法。
            out="$(printf '%s' "$out" | jq -c . 2>/dev/null)" || { rc=1; continue; }
            if [[ $n -gt 1 ]]; then
                local sfx="v6"
                [[ "$ip" != *:* ]] && sfx="v4"
                out="$(printf '%s' "$out" | jq -c --arg s "-$sfx" '.tag = ((.tag // "node") + $s)')"
            fi
        elif [[ "$format" == "clash" && $n -gt 1 ]]; then
            # mihomo 要求 proxies 里的 name 全局唯一，重名不是"后者覆盖前者"而是整份
            # 配置加载失败（MetaCubeX/mihomo config/config.go:910
            # `proxy %s is the duplicate name`）。双栈第二份给节点名加 -v4/-v6 后缀，
            # 与上面 sing-box 的 tag 处理一致；只改第一处 name（节点自己的名字）。
            local sfx="v6"
            [[ "$ip" != *:* ]] && sfx="v4"
            out="$(printf '%s\n' "$out" | awk -v s="-$sfx" '
                !done && /^[[:space:]]*-[[:space:]]*name:[[:space:]]*"/ {
                    sub(/"[[:space:]]*$/, s "\"", $0); done=1
                }
                { print }')"
        elif [[ ( "$format" == "surge" || "$format" == "loon" ) && $n -gt 1 ]]; then
            # Surge / Loon 的节点名在行首、后面跟 " = "，给第二份加同样的后缀，
            # 双栈时名字唯一、用户也能分清 v4/v6。只改第一行（片段本身是单行）。
            local sfx="v6"
            [[ "$ip" != *:* ]] && sfx="v4"
            out="$(printf '%s\n' "$out" | awk -v s="-$sfx" '
                NR==1 {
                    i = index($0, " = ")
                    if (i > 0) $0 = substr($0, 1, i-1) s substr($0, i)
                }
                { print }')"
        fi
        printf '%s\n' "$out"
    done
    if [[ -n "$saved" ]]; then
        OC_IP_OVERRIDE="$saved"
    else
        unset OC_IP_OVERRIDE
    fi
    return $rc
}

# _share_write <kind> <outfile|stdout|""> <content>
# 落盘时用 umask 077 创建，保证订阅里带 uuid/私钥的文件从出生就是 600。
_share_write() {
    local kind="$1" target="$2" body="$3" dir
    if [[ -z "$target" || "$target" == "stdout" ]]; then
        printf '%s\n' "$body"
        return 0
    fi
    dir="$(dirname -- "$target")"
    if [[ ! -d "$dir" ]]; then
        mkdir -p "$dir" || {
            oc_err "创建目录失败：$dir"
            return 1
        }
    fi
    if ! ( umask 077; printf '%s\n' "$body" > "$target" ); then
        oc_err "写入失败：$target"
        return 1
    fi
    chmod 600 "$target" 2>/dev/null || true
    oc_info "$kind 订阅已写入：$target" >&2
    printf '%s\n' "$target"
}

# share_render_uri <key> —— 只输出该协议的分享 URI
share_render_uri() {
    local key="${1:-}" fn
    if [[ -z "$key" ]]; then
        oc_err "用法：share_render_uri <key>"
        return 1
    fi
    if ! db_is_installed "$key"; then
        oc_err "协议未安装：$key"
        return 1
    fi
    fn="$(_share_fn "$key" link)"
    "$fn"
}

# 客户端本身没有该协议的实现（不是渲染失败）：聚合时静默跳过，
# 否则「Surge/sing-box 不支持 Mieru」「sing-box 不支持 XHTTP」会被误报成
# 「缺公网 IP 或状态库字段不全」，每次生成订阅都刷一遍假故障。
_share_unsupported() {
    local key="$1" fmt="$2"
    case "$key:$fmt" in
        mieru:surge|mieru:singbox) return 0 ;;
        snell:loon)
            # Loon 3.5.4 起支持 Snell v4/v5；v6 与 tls 混淆还没有实现
            case "$(ocp_snell_db_major)" in
                4|5) ;;
                *) return 0 ;;
            esac
            [[ "$(db_get snell obfs off)" == "tls" ]] && return 0
            ;;
        vless_reality:singbox)
            [[ "$(db_get vless_reality transport tcp)" == "xhttp" ]] && return 0
            ;;
        hysteria2:surge)
            # Surge 的 salamander-password 需要 Mac 6.4.3+，iOS 未列出
            [[ "$(db_get hysteria2 obfs off)" == "salamander" ]] && return 0
            ;;
    esac
    return 1
}

# share_render_clash [outfile|stdout] —— 只输出节点片段（可直接粘到已有 proxies: 下）
share_render_clash() {
    local out="${1:-stdout}" key fn frag body
    local -a frags=()
    share_resolve_ips
    for key in "${OC_PROTOS[@]}"; do
        db_is_installed "$key" || continue
        _share_unsupported "$key" clash && continue
        if ! frag="$(share_dual "$key" clash)"; then
            oc_warn "跳过 $key：Clash 片段生成失败（缺公网 IP 或状态库字段不全）"
            continue
        fi
        frags+=("$frag")
    done
    if [[ ${#frags[@]} -eq 0 ]]; then
        oc_err "没有可用的已安装协议，无法生成 Clash 订阅"
        return 1
    fi
    body="$(for frag in "${frags[@]}"; do printf '%s\n' "$frag"; done)"
    _share_write "Clash" "$out" "$body"
}

# share_render_surge [outfile|stdout] —— 只输出节点行（可直接粘到已有 [Proxy] 段）
share_render_surge() {
    local out="${1:-stdout}" key fn frag body
    local -a frags=()
    share_resolve_ips
    for key in "${OC_PROTOS[@]}"; do
        db_is_installed "$key" || continue
        _share_unsupported "$key" surge && continue
        if ! frag="$(share_dual "$key" surge)"; then
            oc_warn "跳过 $key：Surge 节点生成失败（缺公网 IP 或状态库字段不全）"
            continue
        fi
        frags+=("$frag")
    done
    if [[ ${#frags[@]} -eq 0 ]]; then
        oc_err "没有可用的已安装协议，无法生成 Surge 订阅"
        return 1
    fi
    body="$(for frag in "${frags[@]}"; do printf '%s\n' "$frag"; done)"
    _share_write "Surge" "$out" "$body"
}

# share_render_loon [outfile|stdout] —— 只输出节点行（可直接粘到已有 [Proxy] 段）
# Loon 没有 Snell 支持（官方文档协议清单与订阅 URI 列表都不含 snell），这里跳过该节点。
share_render_loon() {
    local out="${1:-stdout}" key fn frag body
    local -a frags=()
    share_resolve_ips
    for key in "${OC_PROTOS[@]}"; do
        db_is_installed "$key" || continue
        _share_unsupported "$key" loon && continue
        if ! frag="$(share_dual "$key" loon)"; then
            oc_warn "跳过 $key：Loon 节点生成失败（缺公网 IP 或状态库字段不全）"
            continue
        fi
        frags+=("$frag")
    done
    if [[ ${#frags[@]} -eq 0 ]]; then
        oc_err "没有可用的已安装协议，无法生成 Loon 订阅"
        return 1
    fi
    body="$(for frag in "${frags[@]}"; do printf '%s\n' "$frag"; done)"
    _share_write "Loon" "$out" "$body"
}

# share_render_singbox [outfile|stdout] —— 完整 sing-box 配置（首个出站是 selector）
# 默认不生成；仅在 --sub --format singbox / 菜单「仅生成 sing-box」时显式调用。
share_render_singbox() {
    local out="${1:-stdout}" key fn frag tag tags_json merged body
    local -a frags=() tags=()
    share_resolve_ips
    for key in "${OC_PROTOS[@]}"; do
        db_is_installed "$key" || continue
        _share_unsupported "$key" singbox && continue
        if ! frag="$(share_dual "$key" singbox)"; then
            oc_warn "跳过 $key：sing-box 片段生成失败（缺公网 IP 或状态库字段不全）"
            continue
        fi
        # share_dual 已保证每行是单行 JSON 对象且 tag 在双栈下唯一，
        # 这里只做合法性兜底。
        local line
        while IFS= read -r line; do
            [[ -n "$line" ]] || continue
            if ! printf '%s' "$line" | jq -e 'type == "object"' >/dev/null 2>&1; then
                oc_warn "跳过 $key：sing-box 片段不是合法 JSON 对象"
                continue
            fi
            tag="$(printf '%s' "$line" | jq -r '.tag // empty' 2>/dev/null)"
            if [[ -z "$tag" ]]; then
                tag="${OC_PROTO_TITLE[$key]:-$key}"
                line="$(printf '%s' "$line" | jq -c --arg t "$tag" '.tag = $t')" || {
                    oc_warn "跳过 $key：无法补 tag"
                    continue
                }
            fi
            frags+=("$line")
            tags+=("$tag")
        done <<< "$frag"
    done
    if [[ ${#frags[@]} -eq 0 ]]; then
        oc_err "没有可用的已安装协议，无法生成 sing-box 订阅"
        return 1
    fi
    tags_json="$(printf '%s\n' "${tags[@]}" | jq -R . | jq -s -c .)"
    merged="$(jq -c -n --argjson tags "$tags_json" \
        '{outbounds: [{type: "selector", tag: "proxy", outbounds: $tags}]}')"
    if [[ -z "$merged" ]]; then
        oc_err "生成 sing-box 骨架失败（jq 出错）"
        return 1
    fi
    for frag in "${frags[@]}"; do
        if ! merged="$(printf '%s' "$merged" | jq -c --argjson o "$frag" '.outbounds += [$o]')"; then
            oc_err "拼接 sing-box outbound 失败"
            return 1
        fi
    done
    body="$(printf '%s' "$merged" | jq .)" || body="$merged"
    _share_write "sing-box" "$out" "$body"
}

# share_render_uri_list [outfile|stdout] —— 一行一个 URI（订阅 uri 格式用）
share_render_uri_list() {
    local out="${1:-stdout}" key fn uri body=""
    share_resolve_ips
    for key in "${OC_PROTOS[@]}"; do
        db_is_installed "$key" || continue
        if ! uri="$(share_dual "$key" link)"; then
            oc_warn "跳过 $key：URI 生成失败（缺公网 IP 或状态库字段不全）"
            continue
        fi
        body+="$uri"$'\n'
    done
    if [[ -z "$body" ]]; then
        oc_err "没有可用的已安装协议，无法生成 URI 列表"
        return 1
    fi
    _share_write "URI 列表" "$out" "${body%$'\n'}"
}

# share_render_sub <format> —— 生成 /etc/oneclick/sub/oneclick-<format>.<ext>，stdout 只打印路径
share_render_sub() {
    local format="${1:-}" path dir ext
    case "$format" in
        clash)   ext="yaml" ;;
        surge)   ext="conf" ;;
        loon)    ext="conf" ;;
        singbox) ext="json" ;;
        uri)     ext="txt" ;;
        *)
            oc_err "未知订阅格式：${format:-<空>}（可选 clash|surge|loon|singbox|uri）"
            return 1
            ;;
    esac
    dir="$OC_SUB_DIR"
    if [[ ! -d "$dir" ]]; then
        mkdir -p "$dir" || {
            oc_err "创建订阅目录失败：$dir"
            return 1
        }
    fi
    path="$dir/oneclick-$format.$ext"
    case "$format" in
        clash)   share_render_clash "$path" >/dev/null || return 1 ;;
        surge)   share_render_surge "$path" >/dev/null || return 1 ;;
        loon)    share_render_loon "$path" >/dev/null || return 1 ;;
        singbox) share_render_singbox "$path" >/dev/null || return 1 ;;
        uri)     share_render_uri_list "$path" >/dev/null || return 1 ;;
    esac
    chmod 600 "$path" 2>/dev/null || true
    printf '%s\n' "$path"
}

# share_qr <text> —— 终端二维码；没有 qrencode 就原样打印文本
share_qr() {
    local text="${1:-}"
    if [[ -z "$text" ]]; then
        oc_err "用法：share_qr <text>"
        return 1
    fi
    if command -v qrencode >/dev/null 2>&1; then
        # ANSIUTF8 用半个字高的块字符，终端里比 ASCII 二维码窄一半
        qrencode -t ANSIUTF8 "$text" || {
            oc_err "qrencode 执行失败，下面给出原始文本"
            printf '%s\n' "$text"
            return 1
        }
    else
        oc_warn "未安装 qrencode（apt install qrencode 后才出二维码），下面直接给出原始文本："
        printf '%s\n' "$text"
    fi
}

# share_print_info <key> [formats] —— 客户端写法。
# formats 为空格分隔列表（uri surge loon），默认三种全给；菜单里只看客户端行时传 "surge loon"。
share_print_info() {
    local key="${1:-}" f fn out formats
    if [[ -z "$key" ]]; then
        oc_err "用法：share_print_info <key> [formats]"
        return 1
    fi
    if [[ $# -gt 1 ]]; then
        shift
        formats="$*"
    else
        formats="uri surge loon"
    fi
    db_is_installed "$key" || return 1
    share_resolve_ips
    oc_title "配置信息：${OC_PROTO_TITLE[$key]:-$key}"

    for f in $formats; do
        case "$f" in
            uri)
                oc_info "URI："
                if out="$(share_dual "$key" link 2>/dev/null)" && [[ -n "$out" ]]; then
                    printf '%s\n' "$out" | sed 's/^/  /'
                else
                    oc_warn "生成失败"
                fi
                ;;
            surge)
                oc_info "Surge："
                case "$key" in
                    mieru) printf '  不支持（Surge 没有 Mieru 协议，请用官方客户端 / mihomo / Loon）\n' ;;
                    *)
                        if out="$(share_dual "$key" surge 2>/dev/null)" && [[ -n "$out" ]]; then
                            printf '%s\n' "$out" | sed 's/^/  /'
                        else
                            oc_warn "生成失败"
                        fi
                        ;;
                esac
                ;;
            loon)
                oc_info "Loon："
                # 不再按协议写死"不支持"：Loon 3.5.4 起就有 Snell v4/v5 与 Mieru，
                # 能否渲染交给各自的 proto_*_loon 判定（v6 会在那里明确报错）。
                if out="$(share_dual "$key" loon 2>/dev/null)" && [[ -n "$out" ]]; then
                    printf '%s\n' "$out" | sed 's/^/  /'
                else
                    oc_warn "不支持或生成失败（该协议/版本在 Loon 上没有对应写法）"
                fi
                ;;
            *)
                oc_warn "未知格式：$f（可选 uri|surge|loon）"
                ;;
        esac
    done
}

