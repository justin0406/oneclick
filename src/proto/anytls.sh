# ============================================================
# proto/anytls.sh —— AnyTLS（服务端用 sing-box 的 anytls inbound 承载自签/ACME 证书）
# 对外：proto_anytls_meta/install/uninstall/status/link/regen/clash/surge/singbox
# 内部辅助函数：见下方定义（私有前缀 ocp）
# 说明：上游 anytls-go 的 anytls-server 不支持外部证书（进程内临时自签），
#       故服务端改用 sing-box 的 anytls inbound，以满足「证书必须由本脚本自主签发」。
#       本文件是 build.sh 拼接的单文件片段，不写 shebang、不 source、不 set -e
# ============================================================

# sing-box 版本钉死（升级只改这一处；已装同版本时复用二进制，不重复下载）
OC_SINGBOX_VER="${OC_SINGBOX_VER:-1.14.10}"

# 钉死版本的资产 SHA256（官方 release 不发布校验文件，故在代码内固定）。
# 升级 OC_SINGBOX_VER 时必须同步更新本表，否则会退回结构校验。
# 取值方式：下载官方 tar.gz 后本地 sha256sum，不采信任何二手记录。
declare -gA OC_SINGBOX_SHA256=(
    [sing-box-1.14.10-linux-amd64.tar.gz]=735c69efe07748af75f29ab5cb6c75b233980cc8591cb8439b037e2d1d1d00ef
    [sing-box-1.14.10-linux-arm64.tar.gz]=93eb704158172adbc85b44670a3dc547db43efd4613a99400e84fdc079de7578
    [sing-box-1.14.10-linux-armv7.tar.gz]=5f33cc0f630952d4440ab578e52155c58db344dfaaae1375c91af99ae8f40f4f
)

# ---------- 内部辅助 ----------

ocp_anytls_dir() {
    oc_proto_dir anytls
}

ocp_anytls_cfg() {
    printf '%s/config.json' "$(oc_proto_dir anytls)"
}

ocp_anytls_bin() {
    printf '%s/sing-box' "${OC_BIN_DIR}"
}

ocp_anytls_default_port() {
    local port
    port="$(db_get anytls port "")"
    printf '%s' "${port:-$(net_port_random)}"
}

ocp_anytls_name() {
    printf '%s' "${OC_PROTO_TITLE[anytls]:-AnyTLS}"
}

# 端口校验统一委托 lib/net.sh 的 _net_port_num（唯一权威实现，含去前导零）
ocp_anytls_port_ok() {
    _net_port_num "${1:-}" >/dev/null
}

# sing-box 资产架构别名：amd64/arm64/armv7（无 i386）
ocp_anytls_arch() {
    case "${OC_ARCH:-}" in
        amd64|arm64) printf '%s' "$OC_ARCH" ;;
        armv7l) printf 'armv7' ;;
        *) return 1 ;;
    esac
}

# 读已装 sing-box 的版本号（首行 "sing-box version x.y.z" 的第 3 列）
ocp_anytls_sb_version() {
    local bin v
    bin="$(ocp_anytls_bin)"
    [[ -x "$bin" ]] || return 1
    v="$("$bin" version 2>/dev/null | awk 'NR==1{print $3}')"
    [[ -n "$v" ]] || return 1
    printf '%s' "$v"
}

# 下载钉死版本的 sing-box 官方 tar.gz 并装到 OC_BIN_DIR
ocp_anytls_fetch_singbox() {
    local ver="${OC_SINGBOX_VER}" arch asset tmpdir bin
    arch="$(ocp_anytls_arch)" || return 1
    asset="sing-box-${ver}-linux-${arch}.tar.gz"
    tmpdir="$(mktemp -d)" || return 1
    # 校验顺序：GitHub release API 的 digest（任意版本都能取）
    #   → 代码内静态表（API 不可用时的离线兜底）
    #   → 结构校验（魔数，仅挡镜像错误页）
    if ! dl_verify_fetch "https://github.com/SagerNet/sing-box/releases/download/v${ver}/${asset}" \
            "$tmpdir/sing-box.tar.gz" none "$asset" "${OC_SINGBOX_SHA256[$asset]:-}"; then
        rm -rf -- "$tmpdir"
        return 1
    fi
    local known_sha
    known_sha="$(dl_asset_digest SagerNet/sing-box "v${ver}" "$asset")"
    [[ -n "$known_sha" ]] || known_sha="${OC_SINGBOX_SHA256[$asset]:-}"
    if [[ -n "$known_sha" ]] && ! dl_verify_sha "$tmpdir/sing-box.tar.gz" "$known_sha"; then
        rm -rf -- "$tmpdir"
        return 1
    fi
    if ! dl_untar "$tmpdir/sing-box.tar.gz" "$tmpdir/x"; then
        rm -rf -- "$tmpdir"
        return 1
    fi
    bin="$tmpdir/x/sing-box-${ver}-linux-${arch}/sing-box"
    if [[ ! -f "$bin" ]]; then
        bin="$(find "$tmpdir/x" -type f -name sing-box 2>/dev/null | head -1)"
    fi
    if [[ -z "$bin" || ! -f "$bin" ]]; then
        rm -rf -- "$tmpdir"
        return 1
    fi
    cp -f -- "$bin" "$(ocp_anytls_bin)" || { rm -rf -- "$tmpdir"; return 1; }
    chmod 755 "$(ocp_anytls_bin)"
    rm -rf -- "$tmpdir"
}

# 写 sing-box 配置（/etc/oneclick/anytls/config.json，600）；内容无变化时不重写
ocp_anytls_write_config() {
    local port="$1" pw="$2" sni="$3" cert="$4" key="$5"
    local dir cfg tmp
    dir="$(ocp_anytls_dir)"
    cfg="$(ocp_anytls_cfg)"
    mkdir -p "$dir" || return 1
    chmod 700 "$dir" 2>/dev/null || true
    tmp="${cfg}.tmp.$$"
    # 密码走环境变量传给 jq，不进 argv（--arg 会让它出现在 ps -ef 里）
    if ! OC_JQ_PW="$pw" jq -n \
        --argjson port "$port" \
        --arg sni "$sni" \
        --arg cert "$cert" \
        --arg key "$key" \
        --arg bind "$(oc_listen_host)" '
        {
            log: {level: "warn", timestamp: true},
            inbounds: [{
                type: "anytls",
                tag: "oneclick-anytls",
                listen: $bind,
                listen_port: $port,
                users: [{name: "oneclick", password: env.OC_JQ_PW}],
                tls: {
                    enabled: true,
                    server_name: $sni,
                    certificate_path: $cert,
                    key_path: $key
                }
            }],
            outbounds: [{type: "direct", tag: "direct"}]
        }
    ' > "$tmp" 2>/dev/null; then
        rm -f -- "$tmp"
        return 1
    fi
    chmod 600 "$tmp" 2>/dev/null || true
    if [[ -f "$cfg" ]] && cmp -s "$tmp" "$cfg"; then
        rm -f -- "$tmp"
        chmod 600 "$cfg" 2>/dev/null || true
        return 0
    fi
    mv -f -- "$tmp" "$cfg" || { rm -f -- "$tmp"; return 1; }
    chmod 600 "$cfg" 2>/dev/null || true
}

ocp_anytls_write_unit() {
    svc_create "$(oc_unit_name anytls)" \
        "$(ocp_anytls_bin) run -c $(ocp_anytls_cfg)" \
        "OneClick AnyTLS"
}

# 启动前用 sing-box 自带 check 校验配置，避免带着坏配置起服务
ocp_anytls_check_config() {
    local out
    if ! out="$("$(ocp_anytls_bin)" check -c "$(ocp_anytls_cfg)" 2>&1)"; then
        oc_err "sing-box 配置校验失败："
        printf '%s\n' "$out" >&2
        return 1
    fi
}

# 对外 IP：优先 db 里缓存的 settings.ip，避免每次外联探测。
# 探测失败返回空串，由调用方报错——绝不能兜底成 0.0.0.0 静默产出坏节点。
ocp_anytls_ip() {
    local ip
    # 双栈输出时由外层设置 OC_IP_OVERRIDE 指定本次渲染用的地址
    if [[ -n "${OC_IP_OVERRIDE:-}" ]]; then
        printf '%s' "$OC_IP_OVERRIDE"
        return 0
    fi
    ip="$(db_setting ip)"
    if [[ -z "$ip" ]]; then
        ip="$(net_primary_ip)"
    fi
    printf '%s' "$ip"
}

# 主机名片段：取不到 IP 返回 1（调用方据此报错，不产出坏节点）；
# IPv6 必须加方括号才能拼进 URI/Surge/Loon 行。
ocp_anytls_host() {
    local ip
    ip="$(ocp_anytls_ip)"
    [[ -z "$ip" ]] && return 1
    [[ "$ip" == *:* ]] && ip="[${ip}]"
    printf '%s' "$ip"
}

# 自签证书才跳过校验；acme/existing 为真实证书
ocp_anytls_insecure() {
    if [[ "$(db_get anytls tls_mode self)" == "self" ]]; then
        printf '1'
    else
        printf '0'
    fi
}

# ---------- SPEC §10 契约函数 ----------

proto_anytls_meta() {
    printf 'title=%s\n' "$(ocp_anytls_name)"
    printf 'desc=低特征 TLS 代理（sing-box 实现），支持自签/ACME 证书\n'
    printf 'port=%s\n' "$(db_get anytls port "")"
    printf 'udp=no\n'
    printf 'cert=yes\n'
}

proto_anytls_install() {
    local unit port mode sni_hint crt_file key_file sni pw have arch old

    oc_require_root
    [[ -n "${OC_ARCH:-}" ]] || os_detect

    # 1. 判重：以 installed 登记为准，只有残留配置视为上次未完成
    if db_has anytls; then
        if ! db_is_installed anytls; then
            oc_warn "检测到上次未完成的 AnyTLS 安装（配置残留），本次将覆盖"
        elif [[ "${OC_YES:-0}" == "1" ]]; then
            oc_die "AnyTLS 已安装；非交互模式不覆盖，请先卸载后重装"
        elif ! oc_confirm "AnyTLS 已安装，是否重新安装（覆盖配置）？" n; then
            oc_info "已取消"
            return 0
        fi
    fi

    # 2. 端口（TCP，先判占用再下载）
    port="${OC_ARG_PORT:-}"
    if [[ -z "$port" ]]; then
        port="$(oc_ask "AnyTLS 监听端口" "$(ocp_anytls_default_port)")"
    fi
    ocp_anytls_port_ok "$port" || oc_die "端口无效：${port:-空}（需 1-65535）"
    port=$((10#$port))
    # 重装且端口等于旧端口时跳过占用检查：那是我们自己的监听，稍后会 stop。
    old="$(db_get anytls port "")"
    if [[ "$port" != "$old" ]] && net_port_in_use "$port" tcp; then
        oc_die "TCP 端口 ${port} 已被占用；建议改用空闲端口：$(net_port_pick "$port" tcp)"
    fi

    # 3. 依赖与二进制（sing-box 复用，版本不一致才重下）
    case "${OC_ARCH:-}" in
        amd64|arm64|armv7l) ;;
        i386) oc_die "AnyTLS 不支持 i386（sing-box 未提供 linux-386 构建）" ;;
        *) oc_die "AnyTLS 不支持当前架构：${OC_ARCH:-未知}（支持 amd64/arm64/armv7l）" ;;
    esac
    arch="$(ocp_anytls_arch)"
    os_dep_install base || oc_die "基础依赖安装失败，无法继续"

    have="$(ocp_anytls_sb_version || true)"
    if [[ "$have" == "$OC_SINGBOX_VER" ]]; then
        oc_ok "复用已安装的 sing-box ${have}：$(ocp_anytls_bin)"
    else
        oc_info "下载 sing-box ${OC_SINGBOX_VER}（SagerNet/sing-box，linux-${arch}）..."
        if ! ocp_anytls_fetch_singbox; then
            oc_die "sing-box 下载失败；请检查网络或设置 GitHub 镜像后重试（也可手动放二进制到 $(ocp_anytls_bin)）"
        fi
        have="$(ocp_anytls_sb_version || true)"
        [[ -n "$have" ]] || oc_die "sing-box 已落盘但无法执行（架构不匹配或缺少依赖），请检查 $(ocp_anytls_bin)"
        oc_ok "sing-box 已安装：$(ocp_anytls_bin)（${have}）"
    fi

    # 4. 证书（先拿证书，失败不写半截配置）
    # 方式选择交给 cert_ensure 统一处理（编号菜单），这里不重复问，
    # 否则会先弹一个要打英文单词的提示，再弹真正的菜单。
    mode="${OC_ARG_CERT_MODE:-}"
    case "$mode" in
        ''|self|acme|existing) ;;
        *) oc_die "无效的证书方式：${mode}（可选 self/acme/existing）" ;;
    esac
    sni_hint="${OC_ARG_SNI:-${OC_ARG_DOMAIN:-}}"
    if ! cert_ensure "$sni_hint" "$mode"; then
        oc_die "证书准备失败，安装已中止（未写入任何配置）"
    fi
    crt_file="${CERT_PATH:-}"
    key_file="${KEY_PATH:-}"
    sni="${SNI:-}"
    mode="${CERT_MODE:-$mode}"
    if [[ -z "$crt_file" || -z "$key_file" || ! -f "$crt_file" || ! -f "$key_file" ]]; then
        oc_die "证书文件缺失（cert=${crt_file:-空} key=${key_file:-空}），安装已中止"
    fi
    # 5. 凭据
    pw="$(os_random_token 16)"
    if [[ ${#pw} -lt 16 ]]; then
        pw="$(os_random_hex 16)"
    fi
    [[ -n "$pw" ]] || oc_die "随机密码生成失败"

    # 6. 写配置并校验
    ocp_anytls_write_config "$port" "$pw" "$sni" "$crt_file" "$key_file" ||
        oc_die "写入配置失败：$(ocp_anytls_cfg)"
    ocp_anytls_check_config || oc_die "配置校验未通过，安装已中止：$(ocp_anytls_cfg)"
    oc_ok "配置已写入：$(ocp_anytls_cfg)"

    # 7. 服务
    unit="$(oc_unit_name anytls)"
    ocp_anytls_write_unit
    svc_enable "$unit"
    # 重装必须先 stop，否则 svc_start 空操作、继续跑旧配置
    svc_stop "$unit"
    svc_start "$unit"
    sleep 1
    if ! svc_is_active "$unit"; then
        oc_err "AnyTLS 启动失败，最近日志："
        svc_logs "$unit" 30
        oc_die "服务未能启动；请检查证书路径、TCP ${port} 是否被占用后重试"
    fi
    oc_ok "服务已启动：${unit}"
    # 登记证书使用者：ACME 续期后据此自动重启本服务
    # 先摘掉旧登记（重装可能换了域名），再按当前域名登记
    cert_unregister_user "$unit" 2>/dev/null || true
    cert_register_user "$sni" "$unit" 2>/dev/null || true

    # 9. 落库（sing-box 二进制共享，卸载时保留）
    db_set anytls port "$port"
    db_set anytls password "$pw"
    db_set anytls sni "$sni"
    db_set anytls tls_mode "$mode"
    db_set anytls tls_cert "$crt_file"
    db_set anytls tls_key "$key_file"
    db_set anytls singbox_ver "$OC_SINGBOX_VER"
    db_set anytls created "$(os_now)"
    db_mark_installed anytls
    local pubip
    pubip="$(net_primary_ip)"
    [[ -n "$pubip" ]] && db_setting ip "$pubip"

    # 10. 收尾
    oc_ok "AnyTLS 安装完成"
    if [[ "${OC_YES:-0}" == "1" ]]; then
        proto_anytls_link
        return 0
    fi
    oc_hr
    oc_kv "协议" "AnyTLS（sing-box ${OC_SINGBOX_VER}）"
    oc_kv "端口(TCP)" "${port}"
    oc_kv "密码" "${pw}"
    oc_kv "SNI" "${sni}"
    oc_kv "证书方式" "${mode}"
    oc_kv "证书" "${crt_file}"
    oc_kv "服务状态" "$(proto_anytls_status | head -1)"
    oc_hr
    share_print_info anytls
}

proto_anytls_uninstall() {
    local unit dir
    oc_require_root
    unit="$(oc_unit_name anytls)"
    # 状态库没了但 unit 还在（恢复备份/手工删库）也允许卸载，否则残留服务永远清不掉
    if ! db_has anytls && [[ "$(svc_status "$unit")" == "not-found" ]]; then
        oc_warn "AnyTLS 未安装"
        return 0
    fi
    # 默认 n（回车取消）。OC_YES=1 必须跳过询问：oc_confirm 在 def=n 下会返回"否"，
    # 不跳过的话无人值守卸载会被自己的确认框拒掉。
    if [[ "${OC_YES:-0}" != "1" ]]; then
        oc_confirm "确认卸载 AnyTLS（停止服务并删除配置）？" n || {
            oc_info "已取消"
            return 0
        }
    fi
    svc_remove "$unit"
    dir="$(ocp_anytls_dir)"
    if [[ -n "$dir" && "$dir" == "${OC_ROOT}/"* && -d "$dir" ]]; then
        rm -rf -- "$dir"
    fi
    # 注销证书使用登记：卸载后不该再被 reloadcmd 重启
    cert_unregister_user "$unit" 2>/dev/null || true
    db_unmark_installed anytls
    db_del anytls
    oc_ok "AnyTLS 已卸载（sing-box 二进制与证书保留，其它协议可复用）"
}

# 升级 sing-box 内核（AnyTLS 的服务端）。sing-box 有 `check` 子命令，
# 所以可以先用新二进制校验现有配置，再重启。
proto_anytls_upgrade() {
    local bin cfg unit asset tag digest tmp cur newver bak now
    oc_require_root
    [[ -n "${OC_ARCH:-}" ]] || os_detect
    if ! db_is_installed anytls; then
        oc_err "AnyTLS 未安装；请用 --install anytls"
        return 1
    fi
    bin="$(ocp_anytls_bin)"
    cfg="$(ocp_anytls_cfg)"
    unit="$(oc_unit_name anytls)"
    local was_active=0
    svc_is_active "$unit" && was_active=1
    case "${OC_ARCH:-}" in
        amd64|arm64|armv7l) ;;
        *) oc_err "当前架构 ${OC_ARCH} 无 sing-box 构建"; return 1 ;;
    esac
    local arch; arch="$(ocp_anytls_arch)" || return 1

    cur="$(oc_bin_version "$bin" || true)"
    tag="$(dl_latest_tag SagerNet/sing-box)"
    [[ -n "$tag" ]] || { oc_err "取不到 sing-box 最新版本号（网络或 API 限流）"; return 1; }
    newver="${tag#v}"
    if [[ -n "$cur" && "$cur" == "$newver" ]]; then
        oc_ok "sing-box 已是最新：$cur"
        return 0
    fi
    oc_info "sing-box：${cur:-未知} → ${newver}"

    asset="sing-box-${newver}-linux-${arch}.tar.gz"
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/oneclick-sb-up.XXXXXX")" || return 1
    digest="$(dl_asset_digest SagerNet/sing-box "$tag" "$asset")"
    if [[ -n "$digest" ]]; then
        dl_verify_fetch "https://github.com/SagerNet/sing-box/releases/download/$tag/$asset" \
            "$tmp/sb.tar.gz" none "$asset" "${OC_SINGBOX_SHA256[$asset]:-}" || { rm -rf "$tmp"; return 1; }
        dl_verify_sha "$tmp/sb.tar.gz" "$digest" || { rm -rf "$tmp"; return 1; }
    else
        dl_verify_fetch "https://github.com/SagerNet/sing-box/releases/download/$tag/$asset" \
            "$tmp/sb.tar.gz" none "$asset" "${OC_SINGBOX_SHA256[$asset]:-}" || { rm -rf "$tmp"; return 1; }
    fi
    if ! dl_untar "$tmp/sb.tar.gz" "$tmp/x"; then
        rm -rf "$tmp"; oc_err "sing-box 解压失败"; return 1
    fi
    local newbin
    newbin="$(find "$tmp/x" -type f -name sing-box 2>/dev/null | head -1)"
    if [[ -z "$newbin" || ! -f "$newbin" ]]; then
        rm -rf "$tmp"; oc_err "压缩包内未找到 sing-box 可执行文件"; return 1
    fi

    bak="$(oc_upgrade_begin "$bin")" || { rm -rf "$tmp"; return 1; }
    if ! oc_upgrade_install "$newbin" "$bin"; then
        rm -rf "$tmp"; oc_upgrade_rollback "$bak" "$bin"; return 1
    fi
    rm -rf "$tmp"

    # 关卡一：新版本能否解析现有配置
    if ! "$bin" check -c "$cfg" >/dev/null 2>&1; then
        oc_err "新版本 sing-box 无法通过现有配置校验，正在回滚："
        "$bin" check -c "$cfg" 2>&1 | tail -n 10 >&2
        oc_upgrade_rollback "$bak" "$bin" && oc_upgrade_service_restart "$unit" "$was_active"
        oc_err "已回滚到 ${cur:-旧版本}"
        return 1
    fi

    # 关卡二：重启后存活
    if ! oc_upgrade_service_restart "$unit" "$was_active"; then
        oc_err "新版本 sing-box 启动失败，正在回滚："
        svc_logs "$unit" 20 >&2
        oc_upgrade_rollback "$bak" "$bin" && oc_upgrade_service_restart "$unit" "$was_active"
        oc_err "已回滚到 ${cur:-旧版本}"
        return 1
    fi

    oc_upgrade_commit "$bak"
    db_set anytls singbox_ver "$newver"
    now="$(oc_bin_version "$bin" || true)"
    _oc_upgrade_report "sing-box" "$cur" "$now"
    oc_ok "AnyTLS 内核已升级并重启"
}

proto_anytls_status() {
    local unit port pid st
    unit="$(oc_unit_name anytls)"
    # 状态库没了但 unit 还在（恢复备份/手工删库）时也要给出真实状态，
    # 否则残留服务在菜单里永远显示"未安装"、永远清不掉。
    if ! db_has anytls && [[ "$(svc_status "$unit")" == "not-found" ]]; then
        printf '未安装\n'
        return 0
    fi
    port="$(db_get anytls port '-')"
    st="$(svc_status "$unit")"
    if [[ "$st" == "active" ]]; then
        pid="$(systemctl show -p MainPID --value "$unit" 2>/dev/null || true)"
        printf '运行中 pid=%s port=%s\n' "${pid:-0}" "$port"
    elif [[ "$st" == "failed" ]]; then
        printf '已停止（failed）\n'
    elif [[ "$st" == "not-found" ]]; then
        printf '已停止（unit 缺失）\n'
    else
        printf '已停止\n'
    fi
}

proto_anytls_link() {
    local pw port sni host q
    pw="$(db_get anytls password "")"
    port="$(db_get anytls port "")"
    [[ -n "$pw" && -n "$port" ]] || return 1
    sni="$(db_get anytls sni bing.com)"
    host="$(ocp_anytls_host)" || return 1
    q="sni=${sni}"
    if [[ "$(ocp_anytls_insecure)" == "1" ]]; then
        q+="&insecure=1"
    fi
    printf 'anytls://%s@%s:%s?%s#%s\n' "$pw" "$host" "$port" "$q" "$(ocp_anytls_name)"
}

proto_anytls_regen() {
    local unit port pw sni crt_file key_file
    oc_require_root
    if ! db_is_installed anytls; then
        oc_err "AnyTLS 未安装，无法重生成配置"
        return 1
    fi
    port="$(db_get anytls port "")"
    pw="$(db_get anytls password "")"
    sni="$(db_get anytls sni bing.com)"
    crt_file="$(db_get anytls tls_cert "")"
    key_file="$(db_get anytls tls_key "")"

    # regen 是可恢复操作：预期失败一律 oc_err + return 1，让菜单/CLI 拿到退出码
    # 并走回滚（oc_die 会 exit 整个进程，菜单里的失败提示与回滚都执行不到）
    ocp_anytls_port_ok "$port" || { oc_err "数据库中的端口无效：${port:-空}"; return 1; }
    [[ -n "$pw" ]] || { oc_err "数据库中的密码为空，请重新安装"; return 1; }
    if [[ -z "$crt_file" || -z "$key_file" || ! -f "$crt_file" || ! -f "$key_file" ]]; then
        oc_err "数据库记录的证书不存在（cert=${crt_file:-空} key=${key_file:-空}），请重新安装以重新签发"
        return 1
    fi

    ocp_anytls_write_config "$port" "$pw" "$sni" "$crt_file" "$key_file" || {
        oc_err "写入配置失败：$(ocp_anytls_cfg)"
        return 1
    }
    ocp_anytls_check_config || { oc_err "配置校验未通过：$(ocp_anytls_cfg)"; return 1; }
    ocp_anytls_write_unit
    unit="$(oc_unit_name anytls)"
    svc_enable "$unit"
    svc_restart "$unit"
    sleep 1
    if ! svc_is_active "$unit"; then
        oc_err "重启后服务未运行，最近日志："
        svc_logs "$unit" 30
        return 1
    fi
    oc_ok "配置已重生成并重启：$(ocp_anytls_cfg)"
}

proto_anytls_clash() {
    local pw port sni ip
    pw="$(db_get anytls password "")"
    port="$(db_get anytls port "")"
    [[ -n "$pw" && -n "$port" ]] || return 1
    sni="$(db_get anytls sni bing.com)"
    ip="$(ocp_anytls_ip)"
    [[ -n "$ip" ]] || return 1

    printf '  - name: "%s"\n' "$(ocp_anytls_name)"
    printf '    type: anytls\n'
    printf '    server: "%s"\n' "$ip"
    printf '    port: %s\n' "$port"
    printf '    password: "%s"\n' "$pw"
    printf '    sni: "%s"\n' "$sni"
    if [[ "$(ocp_anytls_insecure)" == "1" ]]; then
        printf '    skip-cert-verify: true\n'
    fi
    printf '    udp: true\n'
}

proto_anytls_surge() {
    local pw port sni line host
    pw="$(db_get anytls password "")"
    port="$(db_get anytls port "")"
    [[ -n "$pw" && -n "$port" ]] || return 1
    sni="$(db_get anytls sni bing.com)"
    host="$(ocp_anytls_ip)"
    [[ -n "$host" ]] || return 1
    line="$(ocp_anytls_name) = anytls, ${host}, ${port}, password=${pw}, sni=${sni}"
    if [[ "$(ocp_anytls_insecure)" == "1" ]]; then
        line+=", skip-cert-verify=true"
    fi
    printf '%s\n' "$line"
}

proto_anytls_singbox() {
    local pw port sni ins host name
    pw="$(db_get anytls password "")"
    port="$(db_get anytls port "")"
    [[ -n "$pw" && -n "$port" ]] || return 1
    sni="$(db_get anytls sni bing.com)"
    ins="$(ocp_anytls_insecure)"
    host="$(ocp_anytls_ip)"
    [[ -n "$host" ]] || return 1
    # tag 与 Clash/Surge/Loon 侧节点名保持一致
    name="$(ocp_anytls_name)"

    # 密码走环境变量传给 jq，不进 argv（--arg 会让它出现在 ps -ef 里）
    OC_JQ_PW="$pw" jq -n \
        --argjson port "$port" --arg server "$host" --arg tag "$name" \
        --arg sni "$sni" --argjson insecure "$ins" '
        {
            type: "anytls",
            tag: $tag,
            server: $server,
            server_port: $port,
            password: env.OC_JQ_PW,
            tls: ({enabled: true, server_name: $sni}
                  + (if $insecure == 1 then {insecure: true} else {} end)
                  + {utls: {enabled: true, fingerprint: "chrome"}})
        }
    '
}

# Loon 片段：AnyTLS 在 Loon 里类型名是小写 anytls，SNI 参数叫 tls-name。
proto_anytls_loon() {
    local pw port sni line host
    pw="$(db_get anytls password "")"
    port="$(db_get anytls port "")"
    [[ -n "$pw" && -n "$port" ]] || return 1
    sni="$(db_get anytls sni bing.com)"
    host="$(ocp_anytls_ip)"
    [[ -n "$host" ]] || return 1
    line="$(oc_loon_name anytls) = AnyTLS,${host},${port},\"${pw}\""
    line+=",sni=${sni}"
    [[ "$(ocp_anytls_insecure)" == "1" ]] && line+=",skip-cert-verify=true"
    line+=",udp=true"
    printf '%s\n' "$line"
}
