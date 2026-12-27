# proto/vless_reality.sh —— VLESS + REALITY（Xray-core 官方内核）
# REALITY 不落地证书：借用目标站真实 TLS 握手，不需要证书库参与；
# 私钥只存在于 /etc/oneclick/db.json 与 config.json，两者都是 600，不允许只留在内存。

# 输出两行：私钥、公钥。优先走 cert.sh 的 reality_keypair，失败再自己解析 xray x25519。
ocp_vless_reality_keys() {
    local tmp priv="" pub="" raw
    tmp="$(mktemp "${TMPDIR:-/tmp}/oneclick-x25519.XXXXXX")" || {
        oc_err "创建临时文件失败"
        return 1
    }
    if reality_keypair "$tmp" 2>/dev/null; then
        priv="$(jq -r '.privateKey // empty' "$tmp" 2>/dev/null)"
        pub="$(jq -r '.publicKey // empty' "$tmp" 2>/dev/null)"
    fi
    rm -f "$tmp"
    if [[ -z "$priv" || -z "$pub" ]]; then
        raw="$("$OC_BIN_DIR/xray" x25519 2>/dev/null)"
        # 两代输出格式：PrivateKey/Password（旧）、Private key/Public key（新）
        priv="$(printf '%s\n' "$raw" | awk -F': *' '/^[[:space:]]*[Pp]rivate ?[Kk]ey:/ {print $2; exit}')"
        pub="$(printf '%s\n' "$raw" | awk -F': *' '/^[[:space:]]*([Pp]ublic ?[Kk]ey|[Pp]assword)([[:space:]]*\([^)]*\))?:/ {print $2; exit}')"
    fi
    priv="$(printf '%s' "$priv" | tr -d '[:space:]')"
    pub="$(printf '%s' "$pub" | tr -d '[:space:]')"
    if [[ -z "$priv" || -z "$pub" ]]; then
        oc_err "REALITY 密钥解析失败（xray x25519 输出格式未知）"
        return 1
    fi
    # 只输出两行纯密钥。调用方用 $() 捕获本函数的 stdout，
    # 任何多余输出（提示/日志）都会被当成私钥或公钥写进配置。
    printf '%s\n%s\n' "$priv" "$pub"
}

# 端口协商：统一走 oc_port_negotiate（OC-11）。
# 契约顺序：OC_ARG_PORT -> 已装端口（重装沿用）-> 交互（Y=443，N=随机高位）
ocp_vless_reality_port() {
    oc_port_negotiate vless_reality tcp --prefer 443 \
        --prompt "VLESS-Reality 使用 443 端口（伪装最优，推荐）？选 N 则用随机高位端口"
}

# 询问 dest / SNI，结果写入全局 VLR_SNI、VLR_DEST（dest 缺省补 :443）。
# 不用 $(...) 包住提问：提示与 read 都在当前 shell 里直接执行，
# 终端上一定看得见；以前写成 read ... <<< "$(ocp_vless_reality_dest)" 时，
# 子壳里的提示会丢，表现成"安装无声卡住、按一次回车才继续"。
# 默认伪装目标：www.debian.org。
# 依据（2026-12 实测）：
#   1) Xray 源码 infra/conf/transport_security.go 对 sn 以 .ru/.ir/.cn 结尾、或含 apple/
#      icloud/microsoft 的目标直接告警「会提高服务器 IP 被墙的概率」——所以不能用
#      www.microsoft.com（旧默认）和一切 Apple 域名；
#   2) Xray 文档 transports/reality 明确警告：目标在 Cloudflare 这类 CDN 后面时，服务器
#      会变成 CDN 的端口转发器，可能被扫滥用——所以不用 www.cloudflare.com 这类；
#   3) 它必须是真站点、TLS 1.3、支持 h2、且（我们的链接带 support-x25519mlkem768）
#      最好支持 X25519MLKEM768：www.debian.org 实测 TLSv1.3 + h2 + X25519MLKEM768 全中，
#      且是 MIT 自己的源站（AS3），不经 CDN。
ocp_vless_reality_dest_default() { printf '%s' "${OC_ARG_SNI:-www.debian.org}"; }

# Xray 会告警的目标特征（命中只提示，不拦——用户可能就是要用某个大站）
ocp_vless_reality_dest_warn() {
    local sn="${1%%:*}"
    local low; low="$(printf '%s' "$sn" | tr '[:upper:]' '[:lower:]')"
    case "$low" in
        *.ru|*.ir|*.cn)
            oc_warn "Xray 对 .ru/.ir/.cn 结尾的 dest 会告警：这类目标更容易让服务器 IP 被墙" ;;
        *apple*|*icloud*|*microsoft*)
            oc_warn "Xray 对含 apple/icloud/microsoft 的 dest 会告警：这类目标更容易让服务器 IP 被墙" ;;
    esac
}

ocp_vless_reality_dest() {
    local def input sni dest
    def="$(ocp_vless_reality_dest_default)"
    VLR_SNI=""
    VLR_DEST=""
    oc_info "REALITY 需要一个未过 CDN 的真实站点做伪装目标（dest）"
    oc_ask_into input "REALITY 伪装域名（回车用默认，真实域名不能过 CDN）" "$def"
    input="$(printf '%s' "$input" | tr -d '[:space:]')"
    [[ -z "$input" ]] && input="$def"
    if [[ "$input" == *:* ]]; then
        sni="${input%%:*}"
        dest="$input"
    else
        sni="$input"
        dest="$input:443"
    fi
    [[ "$sni" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || oc_die "域名格式不合法：$sni"
    [[ "$sni" == *.* ]] || oc_die "域名格式不合法（需要含点）：$sni"
    ocp_vless_reality_dest_warn "$dest"
    VLR_SNI="$sni"
    VLR_DEST="$dest"
}

# OC_ARCH -> Xray release 资产名（安装与升级共用）
ocp_vless_reality_asset() {
    case "${OC_ARCH:-}" in
        amd64)  printf 'Xray-linux-64.zip' ;;
        arm64)  printf 'Xray-linux-arm64-v8a.zip' ;;
        armv7l) printf 'Xray-linux-arm32-v7a.zip' ;;
        i386)   printf 'Xray-linux-32.zip' ;;
        *)      return 1 ;;
    esac
}

# 写 inbounds[0] + 基本 direct/block 出站；600；先写临时文件再 mv。
# 第 7/8 个参数是传输方式与 XHTTP 路径（tcp 时 path 传空），第 9 个参数可指定目标文件
# （regen 用它先写 staging 验证，验不过就不动在线配置）。
# XHTTP 下 clients 的 flow 必须为空串：xtls-rprx-vision 只适用于 RAW/TCP，
# 配上 XHTTP 会被 Xray 拒绝启动（REALITY only supports RAW, XHTTP and gRPC for now）。
ocp_vless_reality_cfg_write() {
    local port="$1" uuid="$2" priv="$3" sni="$4" sid="$5" dest="$6" transport="$7" path="$8" out="${9:-}"
    local dir cfg tmp xhttp=0
    [[ "$transport" == "xhttp" ]] && xhttp=1
    dir="$(oc_proto_dir vless_reality)"
    cfg="${out:-$dir/config.json}"
    mkdir -p "$dir"
    [[ -n "$out" ]] && mkdir -p "$(dirname -- "$out")"
    tmp="${cfg}.tmp.$$"
    # 凭据（VLESS uuid / x25519 私钥 / shortId）走环境变量传给 jq，不进 argv：
    # --arg 会把值放到命令行上，同机任何用户 ps -ef 都能读到明文私钥。
    if ! OC_JQ_UUID="$uuid" OC_JQ_PRIV="$priv" OC_JQ_SID="$sid" jq -n \
        --argjson port "$port" \
        --arg sni "$sni" \
        --arg dest "$dest" \
        --arg path "${path:-/}" \
        --argjson xhttp "$xhttp" \
        --arg bind "$(oc_listen_host)" \
        '{
            log: {loglevel: "warning"},
            inbounds: [{
                listen: $bind,
                port: $port,
                protocol: "vless",
                settings: {
                    clients: [{
                        id: env.OC_JQ_UUID,
                        flow: (if $xhttp == 1 then "" else "xtls-rprx-vision" end)
                    }],
                    decryption: "none"
                },
                streamSettings: ({
                    network: (if $xhttp == 1 then "xhttp" else "tcp" end),
                    security: "reality",
                    realitySettings: {
                        show: false,
                        dest: $dest,
                        xver: 0,
                        serverNames: [$sni],
                        privateKey: env.OC_JQ_PRIV,
                        shortIds: [env.OC_JQ_SID]
                    }
                } + (if $xhttp == 1
                     then {xhttpSettings: {path: $path, mode: "auto"}}
                     else {}
                     end)),
                sniffing: {enabled: true, destOverride: ["http", "tls"]}
            }],
            outbounds: [
                {protocol: "freedom", tag: "direct"},
                {protocol: "blackhole", tag: "block"}
            ]
        }' > "$tmp"; then
        rm -f "$tmp"
        oc_err "生成 Xray 配置失败（jq 出错）"
        return 1
    fi
    if ! oc_commit_secret "$tmp" "$cfg"; then
        oc_err "写入 Xray 配置失败：$cfg"
        return 1
    fi
    printf '%s' "$cfg"
}

# 渲染/重生成前统一校验 UUID（OC-05）：必须是标准 8-4-4-4-12 十六进制
ocp_vless_reality_creds_ok() { oc_cred_ok vless_reality uuid "$(db_get vless_reality uuid "")"; }

# 传输方式：tcp（TCP + xtls-rprx-vision，默认）或 xhttp（Xray ≥24.10.31）。
# 老版本状态库里没有 transport 字段，一律按 tcp 处理，保证既有安装行为不变。
ocp_vless_reality_transport() {
    case "$(db_get vless_reality transport tcp)" in
        xhttp) printf 'xhttp' ;;
        *)     printf 'tcp' ;;
    esac
}

# XHTTP 路径：安装时随机生成并落库，渲染时只读；拿不到就退回根路径（Xray 默认值）
ocp_vless_reality_path() {
    local p
    p="$(db_get vless_reality xhttp_path "")"
    printf '%s' "${p:-/}"
}

# 传输方式协商：OC_ARG_TRANSPORT > 已装选择（重装沿用）/ --yes 默认 > 交互（默认 tcp）
ocp_vless_reality_decide_transport() {
    local arg="${OC_ARG_TRANSPORT:-}" def
    case "$arg" in
        tcp|xhttp) printf '%s' "$arg"; return 0 ;;
        '') ;;
        *) oc_err "无效的传输方式：${arg}（可选 tcp / xhttp）"; return 1 ;;
    esac
    def="$(ocp_vless_reality_transport)"
    # --yes 非交互：沿用既有选择（新装即 tcp），绝不擅自换传输方式
    if [[ "$OC_YES" == "1" ]]; then
        printf '%s' "$def"
        return 0
    fi
    # 重装时默认值跟着既有选择走，连按回车的操作不会把 xhttp 悄悄降级成 tcp
    local hint="n"
    [[ "$def" == "xhttp" ]] && hint="y"
    if oc_confirm "使用 XHTTP 传输（需 Xray ≥24.10.31，抗主动探测更强；N 则用 TCP + Vision，兼容性最好）？" "$hint"; then
        printf 'xhttp'
    else
        printf 'tcp'
    fi
}

proto_vless_reality_meta() {
    local port
    port="$(db_get vless_reality port "")"
    printf 'title=%s\n' "${OC_PROTO_TITLE[vless_reality]:-VLESS-Reality}"
    printf 'desc=%s\n' "Xray-core REALITY 抗封锁强，无需证书，建议独占端口"
    printf 'port=%s\n' "$port"
    printf 'udp=no\n'
    printf 'cert=no\n'
}

proto_vless_reality_install() {
    local key="vless_reality"
    local dir unit bin cfg port uuid sid sni dest priv pub transport path
    local ver="" asset tmp kp
    local -a kv=()
    oc_require_root
    os_detect
    oc_install_guard "$key" "VLESS-Reality" \
        --yes-msg "VLESS-Reality 已安装（--yes 模式不覆盖；请先 --uninstall）" || return 0
    oc_title "安装 VLESS-Reality"
    os_dep_install base || oc_die "系统依赖安装失败"
    # 端口先判，避免下载完才发现被占用
    port="$(ocp_vless_reality_port)" || return 1
    # dest 与端口一起问完再下载：以前放在下载之后，是唯一"下载完才突然要输入"的提问，
    # 提示又被 $({...}) 吞掉，实际表现就是安装无声卡住、按一次回车才继续。
    ocp_vless_reality_dest
    sni="$VLR_SNI"; dest="$VLR_DEST"
    [[ -n "$sni" && -n "$dest" ]] || oc_die "REALITY dest 获取失败"
    oc_kv "伪装目标" "$dest"
    # 传输方式与 dest 一起在下载前问完，避免"下载完才突然要输入"
    transport="$(ocp_vless_reality_decide_transport)" || return 1
    path=""
    if [[ "$transport" == "xhttp" ]]; then
        path="/$(os_random_hex 4)"
        [[ "$path" == /* && ${#path} -gt 1 ]] || oc_die "生成 XHTTP 路径失败"
        oc_kv "传输方式" "XHTTP（path=${path}）"
    else
        oc_kv "传输方式" "TCP + Vision"
    fi
    bin="$OC_BIN_DIR/xray"
    if [[ -x "$bin" ]] && "$bin" version >/dev/null 2>&1; then
        ver="$("$bin" version 2>/dev/null | head -n1 | awk '{print $2}')"
        oc_ok "复用已安装 xray：$("$bin" version 2>/dev/null | head -n1)"
    else
        asset="$(ocp_vless_reality_asset)" || oc_die "Xray 官方未提供该架构的预编译包：$OC_ARCH"
        ver="$(dl_latest_tag XTLS/Xray-core)"
        [[ -z "$ver" ]] && oc_die "获取 Xray-core 版本失败（网络或 GitHub API 限流），可设环境变量 OC_GH_PROXY=<镜像前缀> 后重试"
        oc_info "下载 Xray-core $ver（$asset）..."
        # Xray 每个资产都有同名 .dgst（内含 SHA2-256），下载即校验
        oc_dl_fetch_extract "$bin" "https://github.com/XTLS/Xray-core/releases/download/$ver/$asset" \
            "$asset" dgst "" "" zip xray oneclick-xray-dl "压缩包内未找到 xray 可执行文件" ||
            oc_die "Xray-core 下载或校验失败"
        if ! "$bin" version >/dev/null 2>&1; then
            oc_die "xray 无法执行（CPU 架构不匹配？）"
        fi
        oc_ok "xray 已安装：$("$bin" version 2>/dev/null | head -n1)"
    fi
    # XHTTP 传输自 Xray v24.10.31 才有；提前给出可执行的结论
    if [[ "$transport" == "xhttp" && -n "$ver" ]] && oc_version_gt 24.10.31 "$ver"; then
        oc_die "XHTTP 传输需要 Xray ≥24.10.31，当前 ${ver}；请先升级内核（--upgrade vless_reality）或改用 --transport tcp"
    fi
    uuid="$(os_uuid)"
    sid="$(os_random_hex 4)"
    sid="${sid:0:8}"
    [[ -n "$sid" ]] || oc_die "生成 shortId 失败"
    kp="$(ocp_vless_reality_keys)" || oc_die "REALITY 密钥对生成失败"
    priv="$(printf '%s\n' "$kp" | sed -n '1p')"
    pub="$(printf '%s\n' "$kp" | sed -n '2p')"
    [[ -n "$priv" && -n "$pub" ]] || oc_die "REALITY 密钥为空"
    # 私钥第一时间落库（一次批量写），避免安装中断后私钥只剩内存/半截文件
    db_set_many "$key" private_key "$priv" public_key "$pub" uuid "$uuid" short_id "$sid"
    dir="$(oc_proto_dir "$key")"
    cfg="$(ocp_vless_reality_cfg_write "$port" "$uuid" "$priv" "$sni" "$sid" "$dest" "$transport" "$path")" ||
        oc_die "写入配置失败（目录：$dir）"
    oc_ok "配置已写入：$cfg"
    if ! "$bin" run -test -c "$cfg" >/dev/null 2>&1; then
        oc_err "Xray 配置自检失败，输出如下："
        "$bin" run -test -c "$cfg" 2>&1 | tail -n 20 >&2
        oc_die "已中止（配置保留在 $cfg 供排查）"
    fi
    unit="$(oc_unit_name "$key")"
    svc_create "$unit" "$bin run -c $cfg" "OneClick VLESS-Reality (Xray-core)"
    oc_install_start_unit "$unit" "VLESS-Reality" "安装中止（配置保留在 $cfg）" 2
    kv=(port "$port" server_name "$sni" dest "$dest" transport "$transport" xhttp_path "$path")
    if [[ "$transport" == "xhttp" ]]; then kv+=(flow ""); else kv+=(flow "xtls-rprx-vision"); fi
    kv+=(version "$ver" created "$(os_now)")
    db_set_many "$key" "${kv[@]}"
    db_mark_installed "$key"
    oc_save_public_ip
    oc_hr
    oc_ok "VLESS-Reality 安装完成"
    oc_kv "服务单元" "$unit"
    oc_kv "配置文件" "$cfg"
    oc_kv "监听端口" "$port"
    oc_kv "UUID" "$uuid"
    oc_kv "传输方式" "$([[ "$transport" == "xhttp" ]] && printf 'XHTTP（path=%s）' "$path" || printf 'TCP + Vision')"
    oc_kv "SNI / dest" "$sni / $dest"
    oc_kv "ShortId" "$sid"
    oc_kv "公钥 (pbk)" "$pub"
    oc_kv "状态" "$(proto_vless_reality_status)"
    printf '\n'
    # 拿不到公网 IP 不该让整个安装报失败，装好后 oneclick --link 还能再取
    share_print_info vless_reality || oc_warn "暂时取不到公网 IP，稍后用 oneclick --link vless_reality 查看配置信息"
    oc_warn "REALITY 需要客户端直连该端口，套 CDN 或前置反代会失效"
}

proto_vless_reality_uninstall() {
    # xray 二进制可能被 x-ui 等其它服务引用：默认保留（--bin-prompt 默认 n）
    proto_uninstall_std vless_reality "VLESS-Reality" \
        --bins "$OC_BIN_DIR/xray" \
        --bin-prompt "同时删除 xray 二进制 $OC_BIN_DIR/xray ？" \
        --bin-warn "检测到其他 systemd 服务仍在引用 $OC_BIN_DIR/xray（如 x-ui），保留不删" \
        --done "VLESS-Reality 已卸载"
}

# 升级 xray 内核（模板方法见 oc_upgrade_flow）。只换二进制，不动配置；
# 关卡一用新二进制跑 `xray run -test` 校验现有配置，关卡二重启判活，
# 任一关失败都还原旧版本并重启，备份保留到确认存活为止。
proto_vless_reality_upgrade() {
    oc_upgrade_flow "xray" \
        --key vless_reality --title "VLESS-Reality" --bin "$OC_BIN_DIR/xray" \
        --cfg "$(oc_proto_dir vless_reality)/config.json" \
        --repo XTLS/Xray-core --asset-fn ocp_vless_reality_asset \
        --arch-err "当前架构 ${OC_ARCH} 无 Xray 预编译包" \
        --style dgst --extract zip --member xray --tmp-prefix oneclick-xray-up \
        --missing-err "解压后未找到 xray 可执行文件" \
        --check-fn oc_check_xray_config \
        --report xray --ok-msg "VLESS-Reality 内核已升级并重启"
}

proto_vless_reality_status() { proto_status_std vless_reality; }

# 渲染公共装载（OC-11 二期）：已装/凭据校验 + 节点字段载入 N_* 全局
# 用法：ocp_vless_reality_load host|ip
ocp_vless_reality_load() {
    local key="vless_reality"
    if ! db_has "$key"; then oc_err "VLESS-Reality 未安装"; return 1; fi
    ocp_vless_reality_creds_ok || return 1
    if [[ "${1:-ip}" == "host" ]]; then
        N_HOST="$(oc_server_host)" || { oc_err "无法获取服务器公网 IP（可执行 oneclick --check-ip 后重试）"; return 1; }
    else
        N_HOST="$(oc_server_ip)"
        [[ -n "$N_HOST" ]] || return 1
    fi
    N_PORT="$(db_get "$key" port "")"; N_UUID="$(db_get "$key" uuid "")"
    N_SNI="$(db_get "$key" server_name "www.debian.org")"
    N_SID="$(db_get "$key" short_id "")"; N_PUB="$(db_get "$key" public_key "")"
    N_TRANSPORT="$(ocp_vless_reality_transport)"; N_PATH="$(ocp_vless_reality_path)"
    N_NAME="${OC_PROTO_TITLE[$key]:-VLESS-Reality}"; N_LOON_NAME="$(oc_loon_name "$key")"
}

proto_vless_reality_link() {
    ocp_vless_reality_load host || return 1
    if [[ -z "$N_UUID" || -z "$N_SID" || -z "$N_PUB" ]]; then
        oc_err "状态库缺少 uuid / short_id / public_key，请重新安装"
        return 1
    fi
    # support-x25519mlkem768=true：Xray >= 26.9.9 的 REALITY 服务端强制要求 ClientHello 带
    # X25519MLKEM768；mihomo v1.19.31+ 从链接读取该开关，老客户端会忽略。
    # XHTTP 的 flow 必须缺省（只对 RAW/TCP 生效），路径按 RFC3986 编码后再进 query。
    if [[ "$N_TRANSPORT" == "xhttp" ]]; then
        printf 'vless://%s@%s:%s?encryption=none&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&support-x25519mlkem768=true&type=xhttp&path=%s&mode=auto#%s\n' \
            "$N_UUID" "$N_HOST" "$N_PORT" "$N_SNI" "$N_PUB" "$N_SID" "${N_PATH//\//%2F}" "$N_NAME"
        return 0
    fi
    printf 'vless://%s@%s:%s?encryption=none&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&support-x25519mlkem768=true&type=tcp&flow=xtls-rprx-vision#%s\n' \
        "$N_UUID" "$N_HOST" "$N_PORT" "$N_SNI" "$N_PUB" "$N_SID" "$N_NAME"
}

proto_vless_reality_regen() {
    local key="vless_reality" port uuid priv pub sni sid dest cfg unit bin transport path missing=""
    oc_require_root
    if ! db_has "$key"; then oc_err "VLESS-Reality 未安装，无法重生成配置"; return 1; fi
    port="$(db_get "$key" port "")"; uuid="$(db_get "$key" uuid "")"
    priv="$(db_get "$key" private_key "")"; pub="$(db_get "$key" public_key "")"
    sni="$(db_get "$key" server_name "")"; sid="$(db_get "$key" short_id "")"
    dest="$(db_get "$key" dest "")"
    transport="$(ocp_vless_reality_transport)"; path="$(ocp_vless_reality_path)"
    # regen 是可恢复操作：预期失败一律 oc_err + return 1，让菜单/CLI 拿到退出码并走回滚
    [[ -z "$port" ]] && missing+=" port"
    [[ -z "$uuid" ]] && missing+=" uuid"
    [[ -z "$priv" ]] && missing+=" private_key"
    [[ -z "$pub" ]] && missing+=" public_key"
    [[ -z "$sni" ]] && missing+=" server_name"
    [[ -z "$sid" ]] && missing+=" short_id"
    [[ -z "$dest" ]] && missing+=" dest"
    [[ -n "$missing" ]] && { oc_err "状态库缺少字段：${missing# }（请重新安装）"; return 1; }
    oc_cred_ok vless_reality uuid "$uuid" || { oc_err "状态库里的 UUID 不合法，请用「换凭据」重设"; return 1; }
    if [[ "$transport" == "xhttp" && "$path" != /* ]]; then
        oc_err "XHTTP 路径无效：${path}（需以 / 开头，请重新安装）"; return 1
    fi
    bin="$OC_BIN_DIR/xray"
    [[ -x "$bin" ]] || { oc_err "缺少 $bin，请重新安装"; return 1; }
    if [[ "$transport" == "xhttp" ]]; then
        local v; v="$(oc_bin_version "$bin" || true)"
        if [[ -n "$v" ]] && oc_version_gt 24.10.31 "$v"; then
            oc_err "当前 Xray ${v} 不支持 XHTTP（需 ≥24.10.31），请先升级内核"; return 1
        fi
    fi
    local dir staging
    dir="$(oc_proto_dir "$key")"; cfg="$dir/config.json"
    # staging 必须保留 .json 扩展名：xray 按扩展名判断配置格式（config.json.new 会 Failed to get format）
    staging="$dir/config.staging.json"
    # 先写 staging 再自检：校验不过时在线配置原封不动，服务继续用旧配置跑
    if ! ocp_vless_reality_cfg_write "$port" "$uuid" "$priv" "$sni" "$sid" "$dest" "$transport" "$path" "$staging" >/dev/null; then
        rm -f "$staging"; oc_err "写入配置失败"; return 1
    fi
    if ! "$bin" run -test -c "$staging" >/dev/null 2>&1; then
        "$bin" run -test -c "$staging" 2>&1 | tail -n 20 >&2
        rm -f "$staging"; oc_err "新配置自检失败，已保留旧配置（请检查状态库字段）"; return 1
    fi
    mv -f "$staging" "$cfg" || { oc_err "替换配置失败：$cfg"; return 1; }
    chmod 600 "$cfg" 2>/dev/null || true
    unit="$(oc_unit_name "$key")"
    if ! oc_service_cycle "$unit" restart; then
        oc_err "重启失败，最近日志："; svc_logs "$unit" 30 >&2; return 1
    fi
    oc_ok "配置已重写并重启：$cfg"
    proto_vless_reality_status
}

proto_vless_reality_clash() {
    ocp_vless_reality_load ip || return 1
    printf '  - name: "%s"\n' "$N_NAME"
    printf '    type: vless\n'
    printf '    server: "%s"\n' "$N_HOST"
    printf '    port: %s\n' "$N_PORT"
    printf '    uuid: %s\n' "$N_UUID"
    # mihomo 自 v1.19.22 起支持 xhttp 传输（在此之前 network: xhttp 会被拒）
    if [[ "$N_TRANSPORT" == "xhttp" ]]; then printf '    network: xhttp\n'; else printf '    network: tcp\n'; fi
    printf '    tls: true\n'
    printf '    udp: true\n'
    # XHTTP 不能带 flow：xtls-rprx-vision 只在 RAW/TCP 下有效
    [[ "$N_TRANSPORT" == "xhttp" ]] || printf '    flow: xtls-rprx-vision\n'
    printf '    servername: %s\n' "$N_SNI"
    printf '    reality-opts:\n'
    printf '      public-key: %s\n' "$N_PUB"
    printf '      short-id: %s\n' "$N_SID"
    # mihomo 默认会剥掉 uTLS 的 ML-KEM key share，而 Xray >= 26.9.9 的 REALITY 服务端强制要求
    # X25519MLKEM768（XTLS/REALITY 8cdf7bf）；不开这个开关就是握手被拒（mihomo v1.19.31+ 才认）。
    printf '      support-x25519mlkem768: true\n'
    printf '    client-fingerprint: chrome\n'
    if [[ "$N_TRANSPORT" == "xhttp" ]]; then
        printf '    xhttp-opts:\n'
        printf '      path: %s\n' "$N_PATH"
        printf '      mode: auto\n'
    fi
}

# Surge 自 iOS 6.0.0 / Mac 6.12.0 起支持 VLESS，含 REALITY。
# 参数名以官方手册 policies/vless.html 为准：REALITY 由 reality-public-key 开启，
# 没有独立的 reality=true 开关；short-id 对应 reality-short-id；用户名参数叫 username。
# Surge 自 iOS 6.0.0 / Mac 6.12.0 起支持 VLESS（含 REALITY）。参数名以官方手册
# policies/vless.html 为准：reality-public-key 隐含 TLS（不需要 tls=true），short-id 叫
# reality-short-id，用户名参数叫 username。
proto_vless_reality_surge() {
    ocp_vless_reality_load ip || return 1
    [[ -n "$N_PORT" && -n "$N_UUID" && -n "$N_SID" && -n "$N_PUB" ]] || return 1
    local line="$N_NAME = vless, $N_HOST, $N_PORT, username=$N_UUID"
    if [[ "$N_TRANSPORT" == "xhttp" ]]; then
        line+=", sni=$N_SNI, reality-public-key=$N_PUB, reality-short-id=$N_SID"
        line+=", xhttp=true, xhttp-path=$N_PATH"
    else
        line+=", flow=xtls-rprx-vision"
        line+=", reality-public-key=$N_PUB, reality-short-id=$N_SID, sni=$N_SNI"
    fi
    printf '%s\n' "$line"
}

proto_vless_reality_singbox() {
    # 先判传输方式（不支持的组合无需地址）；跨客户端不支持约定见 _share_unsup（OC-12）
    if ! db_has vless_reality; then oc_err "VLESS-Reality 未安装"; return 1; fi
    ocp_vless_reality_creds_ok || return 1
    if [[ "$(ocp_vless_reality_transport)" == "xhttp" ]]; then
        # sing-box 的 VLESS outbound 只支持 tcp/ws/http/h2/grpc/quic，文档里没有 xhttp
        _share_unsup "sing-box 客户端不支持 XHTTP 传输；该节点请用 Surge/Loon/mihomo"
        return 2
    fi
    ocp_vless_reality_load ip || return 1
    # Xray >= 26.9.8 的 REALITY 要求 ClientHello 的 key_share 里 X25519MLKEM768 排在 X25519 之前
    # （SagerNet/sing-box#4520）。sing-box <= 1.14.4 的 uTLS 还在过滤这个 group，连本项目服务端会被
    # 静默 fallback 到 dest；1.14.5 起已修复。片段仍按标准格式输出，但必须让用户知道版本边界。
    oc_warn "sing-box ≤1.14.4 连不上 Xray ≥26.9.8 的 REALITY（上游 issue #4520），≥1.14.5 已修复；部分网络下大 ClientHello 可能被 DPI 拦截，可把 fingerprint 改成 firefox" >&2
    # uuid / shortId 是凭据，走环境变量传给 jq，不进 argv（--arg 会让它出现在 ps -ef 里）
    OC_JQ_UUID="$N_UUID" OC_JQ_SID="$N_SID" jq -c -n \
        --arg tag "$N_NAME" --arg server "$N_HOST" --argjson port "$N_PORT" \
        --arg sni "$N_SNI" --arg pbk "$N_PUB" '
        {
            type: "vless",
            tag: $tag,
            server: $server,
            server_port: $port,
            uuid: env.OC_JQ_UUID,
            flow: "xtls-rprx-vision",
            tls: {
                enabled: true,
                server_name: $sni,
                reality: {enabled: true, public_key: $pbk, short_id: env.OC_JQ_SID},
                utls: {enabled: true, fingerprint: "chrome"}
            }
        }'
}

# Loon 片段：Loon 用 sni + public-key + short-id 表达 REALITY，
# tls-profile=chrome 对应客户端的 client-fingerprint（见 Sub-Store 的 loon producer）。
# Loon 片段：Loon 用 sni + public-key + short-id 表达 REALITY（tls-profile=chrome 对应
# client-fingerprint）；Loon 3.5.4 起支持 XHTTP（需显式 over-tls=true，REALITY 固定 alpn=h2，
# xhttp-mode=auto 取 stream-one，XHTTP 下不带 flow）。
proto_vless_reality_loon() {
    ocp_vless_reality_load ip || return 1
    [[ -n "$N_UUID" && -n "$N_SID" && -n "$N_PUB" ]] || return 1
    if [[ "$N_TRANSPORT" == "xhttp" ]]; then
        printf '%s = VLESS,%s,%s,"%s",transport=xhttp,path=%s,host=%s,alpn=h2,over-tls=true,public-key="%s",short-id=%s,sni=%s,tls-profile=chrome147,xhttp-mode=auto,udp=true,block-quic=false\n' \
            "$N_LOON_NAME" "$N_HOST" "$N_PORT" "$N_UUID" "$N_PATH" "$N_SNI" "$N_PUB" "$N_SID" "$N_SNI"
        return 0
    fi
    # 参数对齐 Loon 官方示例（flow 紧跟 transport，public-key/short-id 在 sni 之前）
    printf '%s = VLESS,%s,%s,"%s",transport=tcp,flow=xtls-rprx-vision,over-tls=true,public-key="%s",short-id=%s,sni=%s,tls-profile=chrome147,udp=true,block-quic=false\n' \
        "$N_LOON_NAME" "$N_HOST" "$N_PORT" "$N_UUID" "$N_PUB" "$N_SID" "$N_SNI"
}
