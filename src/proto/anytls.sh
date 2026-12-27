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

ocp_anytls_dir() { oc_proto_dir anytls; }

ocp_anytls_cfg() { printf '%s/config.json' "$(oc_proto_dir anytls)"; }

ocp_anytls_bin() { printf '%s/sing-box' "${OC_BIN_DIR}"; }

ocp_anytls_name() { printf '%s' "${OC_PROTO_TITLE[anytls]:-AnyTLS}"; }

# 端口校验统一委托 lib/net.sh 的 _net_port_num（唯一权威实现，含去前导零）
ocp_anytls_port_ok() { _net_port_num "${1:-}" >/dev/null; }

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
    local ver="${OC_SINGBOX_VER}" arch asset
    arch="$(ocp_anytls_arch)" || return 1
    asset="sing-box-${ver}-linux-${arch}.tar.gz"
    oc_dl_fetch_extract "$(ocp_anytls_bin)" \
        "https://github.com/SagerNet/sing-box/releases/download/v${ver}/${asset}" \
        "$asset" none "${OC_SINGBOX_SHA256[$asset]:-}" \
        "$(dl_asset_digest SagerNet/sing-box "v${ver}" "$asset")" \
        tar sing-box oneclick-sb-dl "压缩包内未找到 sing-box 可执行文件"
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
    oc_commit_secret "$tmp" "$cfg" --keep-same || return 1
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

# 渲染/重生成前统一校验凭据字符集（OC-05）：坏密码拒绝渲染而不是吐坏节点
ocp_anytls_creds_ok() { oc_cred_ok anytls password "$(db_get anytls password "")"; }

# ---------- SPEC §10 契约函数 ----------

proto_anytls_meta() {
    printf 'title=%s\n' "$(ocp_anytls_name)"
    printf 'desc=低特征 TLS 代理（sing-box 实现），支持自签/ACME 证书\n'
    printf 'port=%s\n' "$(db_get anytls port "")"
    printf 'udp=no\n'
    printf 'cert=yes\n'
}

proto_anytls_install() {
    local unit port crt_file key_file sni pw mode have arch
    oc_require_root
    [[ -n "${OC_ARCH:-}" ]] || os_detect
    # 1. 判重：以 installed 登记为准，只有残留配置视为上次未完成
    oc_install_guard anytls AnyTLS || return 0
    # 2. 端口（TCP，先判占用再下载）：统一走 oc_port_negotiate（OC-11）
    port="$(oc_port_negotiate anytls tcp --prompt "AnyTLS 监听端口")" || oc_die "AnyTLS 端口协商失败，安装已中止"
    # 3. 依赖与二进制（sing-box 复用，版本不一致才重下）
    oc_arch_require "amd64 arm64 armv7l" "AnyTLS 不支持当前架构：${OC_ARCH:-未知}（支持 amd64/arm64/armv7l；i386 无 sing-box 构建）"
    arch="$(ocp_anytls_arch)"
    os_dep_install base || oc_die "基础依赖安装失败，无法继续"
    have="$(ocp_anytls_sb_version || true)"
    if [[ "$have" == "$OC_SINGBOX_VER" ]]; then
        oc_ok "复用已安装的 sing-box ${have}：$(ocp_anytls_bin)"
    else
        oc_info "下载 sing-box ${OC_SINGBOX_VER}（SagerNet/sing-box，linux-${arch}）..."
        ocp_anytls_fetch_singbox || oc_die "sing-box 下载失败；请检查网络或设置 GitHub 镜像后重试（也可手动放二进制到 $(ocp_anytls_bin)）"
        have="$(ocp_anytls_sb_version || true)"
        [[ -n "$have" ]] || oc_die "sing-box 已落盘但无法执行（架构不匹配或缺少依赖），请检查 $(ocp_anytls_bin)"
        oc_ok "sing-box 已安装：$(ocp_anytls_bin)（${have}）"
    fi
    # 4. 证书（先拿证书，失败不写半截配置）：方式选择交给 cert_ensure 编号菜单
    oc_install_cert_ensure
    crt_file="$CERT_PATH"; key_file="$KEY_PATH"; sni="$SNI"; mode="$CERT_MODE"
    # 5. 凭据
    pw="$(os_random_token 16)"
    [[ ${#pw} -ge 16 ]] || pw="$(os_random_hex 16)"
    [[ -n "$pw" ]] || oc_die "随机密码生成失败"
    # 6. 写配置并校验；7. 服务（enable → stop → start → 轮询判活）；8. 证书使用者登记
    ocp_anytls_write_config "$port" "$pw" "$sni" "$crt_file" "$key_file" || oc_die "写入配置失败：$(ocp_anytls_cfg)"
    ocp_anytls_check_config || oc_die "配置校验未通过，安装已中止：$(ocp_anytls_cfg)"
    oc_ok "配置已写入：$(ocp_anytls_cfg)"
    unit="$(oc_unit_name anytls)"; ocp_anytls_write_unit
    oc_install_start_unit "$unit" "AnyTLS" "服务未能启动；请检查证书路径、TCP ${port} 是否被占用后重试"
    oc_cert_register_unit "$sni" "$unit"
    # 9. 落库（一次批量写；sing-box 二进制共享，卸载时保留）
    db_set_many anytls \
        port "$port" password "$pw" sni "$sni" tls_mode "$mode" \
        tls_cert "$crt_file" tls_key "$key_file" singbox_ver "$OC_SINGBOX_VER" created "$(os_now)"
    db_mark_installed anytls
    oc_save_public_ip
    # 10. 收尾
    oc_ok "AnyTLS 安装完成"
    if [[ "${OC_YES:-0}" == "1" ]]; then proto_anytls_link; return 0; fi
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
    # singleton 服务：公共卸载骨架 + 注销证书登记；sing-box 二进制与证书保留（其它协议可复用）
    proto_uninstall_std anytls AnyTLS \
        --cert-unregister \
        --done "AnyTLS 已卸载（sing-box 二进制与证书保留，其它协议可复用）"
}

# 升级 sing-box 内核（AnyTLS 的服务端）。sing-box 有 `check` 子命令，
# 所以可以先用新二进制校验现有配置，再重启。模板方法见 oc_upgrade_flow（OC-11 二期）。
proto_anytls_upgrade() {
    oc_upgrade_flow "sing-box" \
        --key anytls --title "AnyTLS" --bin "$(ocp_anytls_bin)" --cfg "$(ocp_anytls_cfg)" \
        --repo SagerNet/sing-box --arch-fn ocp_anytls_arch \
        --arch-err "当前架构 ${OC_ARCH} 无 sing-box 构建" \
        --asset-tpl 'sing-box-{ver}-linux-{arch}.tar.gz' \
        --style none --extract tar --member sing-box --tmp-prefix oneclick-sb-up \
        --missing-err "压缩包内未找到 sing-box 可执行文件" \
        --static-fn ocp_anytls_static_sha --check-fn oc_check_singbox_config \
        --report sing-box --ok-msg "AnyTLS 内核已升级并重启" --db-field singbox_ver
}

# 钉死版本的静态哈希查询（--static-fn 回调：$1=asset）
ocp_anytls_static_sha() { printf '%s' "${OC_SINGBOX_SHA256[$1]:-}"; }

proto_anytls_status() { proto_status_std anytls; }

# 渲染公共装载（OC-11 二期）：校验凭据并把节点字段载入 N_* 全局（单线程渲染安全）
# 用法：ocp_anytls_load host|ip；成功后可用 N_PW/N_PORT/N_SNI/N_NAME/N_INS/N_HOST
ocp_anytls_load() {
    N_PW="$(db_get anytls password "")"; N_PORT="$(db_get anytls port "")"
    [[ -n "$N_PW" && -n "$N_PORT" ]] || return 1
    ocp_anytls_creds_ok || return 1
    N_SNI="$(db_get anytls sni bing.com)"
    N_NAME="$(ocp_anytls_name)"
    N_INS="$(oc_tls_insecure anytls)"
    if [[ "${1:-ip}" == "host" ]]; then
        N_HOST="$(oc_server_host)" || return 1
    else
        N_HOST="$(oc_server_ip)"; [[ -n "$N_HOST" ]] || return 1
    fi
}

proto_anytls_link() {
    ocp_anytls_load host || return 1
    local q="sni=${N_SNI}"
    [[ "$N_INS" == "1" ]] && q+="&insecure=1"
    printf 'anytls://%s@%s:%s?%s#%s\n' "$N_PW" "$N_HOST" "$N_PORT" "$q" "$N_NAME"
}

proto_anytls_regen() {
    local unit port pw sni crt_file key_file
    oc_regen_begin anytls AnyTLS || return 1
    port="$(db_get anytls port "")"; pw="$(db_get anytls password "")"
    sni="$(db_get anytls sni bing.com)"
    crt_file="$(db_get anytls tls_cert "")"; key_file="$(db_get anytls tls_key "")"
    # regen 是可恢复操作：预期失败一律 oc_err + return 1，让菜单/CLI 拿到退出码并走回滚
    ocp_anytls_port_ok "$port" || { oc_err "数据库中的端口无效：${port:-空}"; return 1; }
    ocp_anytls_creds_ok || { oc_err "数据库中的密码不合法，请重新安装或先换凭据"; return 1; }
    if [[ -z "$crt_file" || -z "$key_file" || ! -f "$crt_file" || ! -f "$key_file" ]]; then
        oc_err "数据库记录的证书不存在（cert=${crt_file:-空} key=${key_file:-空}），请重新安装以重新签发"
        return 1
    fi
    ocp_anytls_write_config "$port" "$pw" "$sni" "$crt_file" "$key_file" || { oc_err "写入配置失败：$(ocp_anytls_cfg)"; return 1; }
    ocp_anytls_check_config || { oc_err "配置校验未通过：$(ocp_anytls_cfg)"; return 1; }
    ocp_anytls_write_unit
    oc_regen_restart "$(oc_unit_name anytls)" || return 1
    oc_ok "配置已重生成并重启：$(ocp_anytls_cfg)"
}

proto_anytls_clash() {
    ocp_anytls_load ip || return 1
    printf '  - name: "%s"\n' "$N_NAME"
    printf '    type: anytls\n'
    printf '    server: "%s"\n' "$N_HOST"
    printf '    port: %s\n' "$N_PORT"
    printf '    password: "%s"\n' "$N_PW"
    printf '    sni: "%s"\n' "$N_SNI"
    if [[ "$N_INS" == "1" ]]; then printf '    skip-cert-verify: true\n'; fi
    printf '    udp: true\n'
}

proto_anytls_surge() {
    ocp_anytls_load ip || return 1
    local line="$N_NAME = anytls, ${N_HOST}, ${N_PORT}, password=${N_PW}, sni=${N_SNI}"
    if [[ "$N_INS" == "1" ]]; then line+=", skip-cert-verify=true"; fi
    printf '%s\n' "$line"
}

proto_anytls_singbox() {
    ocp_anytls_load ip || return 1
    # 密码走环境变量传给 jq，不进 argv（--arg 会让它出现在 ps -ef 里）
    OC_JQ_PW="$N_PW" jq -n \
        --argjson port "$N_PORT" --arg server "$N_HOST" --arg tag "$N_NAME" \
        --arg sni "$N_SNI" --argjson insecure "$N_INS" '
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
# Loon 片段：AnyTLS 在 Loon 里类型名是小写 anytls，SNI 参数叫 tls-name。
proto_anytls_loon() {
    ocp_anytls_load ip || return 1
    local line
    line="$(oc_loon_name anytls) = AnyTLS,${N_HOST},${N_PORT},\"${N_PW}\""
    line+=",sni=${N_SNI}"
    [[ "$N_INS" == "1" ]] && line+=",skip-cert-verify=true"
    line+=",udp=true"
    printf '%s\n' "$line"
}
