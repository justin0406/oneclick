# ============================================================
# proto/ss_rust.sh —— Shadowsocks-Rust（SS2022 优先）+ 可选 ShadowTLS v3
# 对外：proto_ss_rust_meta / install / uninstall / status / link / regen / clash / surge / singbox
# 内部辅助：ocp_ssrust_*（本文件私有；build.sh 拼接时不允许与之重名）
#
# 选型：用 shadowsocks-rust 官方 release（ssserver），SS2022 优先。
#   SS2022 的密码是"密钥"而不是口令：必须是 base64，解码后 16 字节（aes-128）或
#   32 字节（aes-256 / chacha20-poly1305）。用 openssl rand -base64 生成，
#   菜单里"换凭据"写进来的普通随机串会不兼容——regen 会检测并自动重生。
#
# ShadowTLS v3：可选，安装时询问（默认关）。它借用真实站点的证书完成握手，
#   服务端不需要自己的证书，所以本文件不调用 cert_ensure（证书体系与本协议无关）。
#   客户端连接顺序是 shadow-tls → ssserver，故 unit 起来也是先后端后入口。
#
# 卸载必须 svc_remove：上游 ss-rust.sh 的已知 bug 是只 disable 不删 unit，
#   残留单元会让下次安装的 svc_start 对着旧 ExecStart "假成功"，配置改了也不生效。
# ============================================================

# 下载版本；OC_SSRUST_VER 为空表示取 GitHub 最新，取不到再用下面的已知版本兜底
OC_SSRUST_VER="${OC_SSRUST_VER:-}"
# ShadowTLS 版本；同样为空表示取最新，失败用兜底版本
OC_SSRUST_STLS_VER="${OC_SSRUST_STLS_VER:-}"
OC_SSRUST_FALLBACK_VER="1.25.0"
OC_SSRUST_STLS_FALLBACK_VER="0.2.25"

# 默认方法与兼容退路：默认 SS2022（抗重放、无 IV 复用风险）；老客户端不支持时可选 AEAD
OC_SSRUST_METHOD="${OC_SSRUST_METHOD:-2022-blake3-aes-128-gcm}"
# ShadowTLS 伪装 SNI：需可直连、支持 TLS1.3 的真实 HTTPS 站点。
# 服务端 fallback 必须与客户端 SNI 指向同一站点（见写配置处），否则已认证客户端
# 会被转发到 SNI 不匹配的站点并立刻断开（已在 Debian 13 VPS 上复现）。
OC_SSRUST_STLS_SNI="${OC_SSRUST_STLS_SNI:-cloudflare.com}"

# ---------- 内部辅助 ----------

ocp_ssrust_name() { printf '%s' "${OC_PROTO_TITLE[ss_rust]:-SS-Rust}"; }

# 渲染/重生成前统一校验凭据（OC-05）：主密码 + 启用 ShadowTLS 时的入口密码
ocp_ssrust_creds_ok() {
    oc_cred_ok ss_rust password "$(db_get ss_rust password "")" || return 1
    if [[ "$(db_get ss_rust shadowtls "no")" == "yes" ]]; then
        local stls_pw
        stls_pw="$(db_get ss_rust stls_password "")"
        [[ -z "$stls_pw" ]] || oc_cred_ok ss_rust stls_password "$stls_pw" || return 1
    fi
    return 0
}

ocp_ssrust_dir() { oc_proto_dir ss_rust; }

ocp_ssrust_cfg() { printf '%s/config.json' "$(ocp_ssrust_dir)"; }

ocp_ssrust_stls_cfg() { printf '%s/shadowtls.json' "$(ocp_ssrust_dir)"; }

ocp_ssrust_bin() { printf '%s/ssserver' "$OC_BIN_DIR"; }

ocp_ssrust_stls_bin() { printf '%s/shadow-tls' "$OC_BIN_DIR"; }

ocp_ssrust_unit() { oc_unit_name ss_rust; }

ocp_ssrust_stls_unit() { printf '%s' "$(oc_unit_name ss_rust)-shadowtls"; }

# 端口校验统一委托 lib/net.sh 的 _net_port_num（唯一权威实现，含去前导零）
ocp_ssrust_port_ok() { _net_port_num "${1:-}" >/dev/null; }

# OC_ARCH -> shadowsocks-rust release 的 target 段。
# 一律选 musl 静态版：官方 gnu 版在 Ubuntu 24.04 上构建，要求 GLIBC_2.38+，
# 在 Debian 12 / Ubuntu 22.04 等 glibc 较旧的目标机上会直接报 "GLIBC_2.38 not found"。
ocp_ssrust_arch() {
    case "${OC_ARCH:-}" in
        amd64)  printf 'x86_64-unknown-linux-musl' ;;
        arm64)  printf 'aarch64-unknown-linux-musl' ;;
        armv7l) printf 'armv7-unknown-linux-musleabihf' ;;
        i386)   printf 'i686-unknown-linux-musl' ;;
        *)      oc_err "SS-Rust 不支持当前架构：${OC_ARCH:-未知}" ;;
    esac
}

# OC_ARCH -> shadow-tls release 的 target 段（musl 静态单文件；无 i386 构建）
ocp_ssrust_stls_arch() {
    case "${OC_ARCH:-}" in
        amd64)  printf 'x86_64-unknown-linux-musl' ;;
        arm64)  printf 'aarch64-unknown-linux-musl' ;;
        armv7l) printf 'armv7-unknown-linux-musleabihf' ;;
        i386)   oc_err "ShadowTLS 未提供 i386 构建；安装时 ShadowTLS 提问选 N（--yes 默认不启用）即可跳过" ;;
        *)      oc_err "ShadowTLS 不支持当前架构：${OC_ARCH:-未知}" ;;
    esac
}

# 端口协商（TCP 与 UDP 都要，协议本身 tcp_and_udp）：统一走 oc_port_negotiate（OC-11）
ocp_ssrust_ask_port() { oc_port_negotiate ss_rust tcp,udp --prompt "SS-Rust 监听端口（TCP+UDP）"; }

# ShadowTLS 入口端口：随机高位，重装沿用旧值；必须与 SS 端口不同
ocp_ssrust_ask_stls_port() {
    local ss_port="$1" old port alt
    local def
    old="$(db_get ss_rust stls_port "")"
    def="$old"
    if [[ -z "$def" ]]; then
        def="$(net_port_random)"
        while [[ "$def" == "$ss_port" ]]; do def="$(net_port_random)"; done
    fi
    port="$(oc_ask "ShadowTLS 监听端口（TCP）" "$def")"
    port="${port//[[:space:]]/}"
    local norm
    norm="$(_net_port_num "$port")" || {
        oc_err "端口不合法：${port:-空}"
        return 1
    }
    port="$norm"
    if [[ "$port" == "$ss_port" ]]; then
        oc_err "ShadowTLS 端口不能与 SS-Rust 端口相同（都写 $ss_port）"
        return 1
    fi
    if [[ "$port" != "$old" ]] && net_port_in_use "$port" tcp; then
        alt="$(net_port_pick "${def:-20000}" tcp || true)"
        oc_err "端口 $port/tcp 已被占用；可改用空闲端口，例如 ${alt:-20000}"
        return 1
    fi
    printf '%s' "$port"
}

# 伪装 SNI：OC_ARG_SNI > 状态库 > cloudflare.com；只做基本域名校验，
# 真正的可用性取决于该站点是否支持 TLS1.3（shadow-tls v3 需要）
ocp_ssrust_ask_sni() {
    local def sni
    def="${OC_ARG_SNI:-$(db_get ss_rust stls_sni "$OC_SSRUST_STLS_SNI")}"
    sni="$(oc_ask "ShadowTLS 伪装 SNI（可直连的真实 HTTPS 站点）" "$def")"
    sni="$(printf '%s' "$sni" | tr -d '[:space:]')"
    [[ "$sni" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || {
        oc_err "SNI 不合法：${sni:-空}"
        return 1
    }
    [[ "$sni" == *.* ]] || {
        oc_err "SNI 不合法（需要含点的域名）：$sni"
        return 1
    }
    printf '%s' "$sni"
}

# SS2022 的密码是密钥：必须能 base64 解码且长度正好 16/32 字节。
# 其它 AEAD/流密码没有形状要求，非空即可。
ocp_ssrust_pw_ok() {
    local method="$1" pw="${2:-}" n
    case "$method" in
        2022-blake3-aes-128-gcm)
            n="$(printf '%s' "$pw" | base64 -d 2>/dev/null | wc -c | tr -d ' ')"
            [[ "$n" == "16" ]]
            ;;
        2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305)
            n="$(printf '%s' "$pw" | base64 -d 2>/dev/null | wc -c | tr -d ' ')"
            [[ "$n" == "32" ]]
            ;;
        2022-*)
            # 未来新增的 2022 方法不做形状判断，交给 ssserver 启动校验兜底
            [[ -n "$pw" ]]
            ;;
        *)
            [[ -n "$pw" ]]
            ;;
    esac
}

ocp_ssrust_pw_gen() {
    local method="$1" pw=""
    case "$method" in
        2022-blake3-aes-128-gcm)
            pw="$(openssl rand -base64 16 2>/dev/null)"
            ;;
        2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305)
            pw="$(openssl rand -base64 32 2>/dev/null)"
            ;;
        *)
            pw="$(os_random_token 24)"
            ;;
    esac
    pw="$(printf '%s' "$pw" | tr -d '\r\n')"
    printf '%s' "$pw"
}

# 方法选择：不交互。优先级 --method > 已装方法（密码兼容则沿用）> OC_SSRUST_METHOD > 默认 SS2022。
# 客户端是否支持 SS2022 在服务端无法探测（没有任何握手特征可查），所以默认选更新的
# SS2022，老客户端用 --method chacha20-ietf-poly1305 显式指定。
ocp_ssrust_pick_method() {
    local old_method old_pw method
    method="${OC_ARG_METHOD:-}"
    if [[ -z "$method" ]]; then
        old_method="$(db_get ss_rust method "")"
        old_pw="$(db_get ss_rust password "")"
        if [[ -n "$old_method" ]] && ocp_ssrust_pw_ok "$old_method" "$old_pw"; then
            printf '%s' "$old_method"
            return 0
        fi
        method="$OC_SSRUST_METHOD"
    fi
    case "$method" in
        2022-*|aes-128-gcm|aes-192-gcm|aes-256-gcm|chacha20-ietf-poly1305|chacha20-poly1305|aes-128-ctr|aes-192-ctr|aes-256-ctr|aes-128-cfb|aes-192-cfb|aes-256-cfb|xchacha20-ietf-poly1305|plain)
            ;;
        *)
            oc_err "不支持的加密方式：$method（可用：2022-blake3-aes-128-gcm / chacha20-ietf-poly1305 等）"
            return 1
            ;;
    esac
    printf '%s' "$method"
}

# 写主配置：600；先临时文件再原子替换，避免中断留下半截 JSON
ocp_ssrust_write_config() {
    local port="$1" password="$2" method="$3" timeout="${4:-300}" mode="${5:-tcp_and_udp}"
    local dir cfg tmp
    [[ "$timeout" =~ ^[0-9]+$ ]] || timeout=300
    dir="$(ocp_ssrust_dir)"
    cfg="$(ocp_ssrust_cfg)"
    mkdir -p "$dir" || {
        oc_err "创建目录失败：$dir"
        return 1
    }
    chmod 700 "$dir" 2>/dev/null || true
    tmp="${cfg}.tmp.$$"
    # 密码走环境变量传给 jq，不进 argv（--arg 会让它出现在 ps -ef 里）
    if ! OC_JQ_PASSWORD="$password" jq -n \
        --argjson port "$port" \
        --arg method "$method" \
        --arg mode "$mode" \
        --argjson timeout "$timeout" \
        --arg bind "$(oc_listen_host)" \
        '{
            server: $bind,
            server_port: $port,
            password: env.OC_JQ_PASSWORD,
            method: $method,
            mode: $mode,
            timeout: $timeout
        }' > "$tmp"; then
        rm -f -- "$tmp"
        oc_err "生成 SS-Rust 配置失败（jq 出错）"
        return 1
    fi
    oc_commit_secret "$tmp" "$cfg" || { oc_err "替换配置失败：$cfg"; return 1; }
}

# 写 ShadowTLS 配置：JSON 里带密码，600；密码经环境变量传给 jq，不进 argv
# （--arg 会让值出现在 ps -ef 里，同机任何用户都读得到）。
# 结构照上游：v3 客户端先与 dispatch 里的 SNI 握手，未认证流量走 fallback。
ocp_ssrust_write_stls_config() {
    local stls_port="$1" ss_port="$2" sni="$3" password="$4"
    local dir cfg tmp
    dir="$(ocp_ssrust_dir)"
    cfg="$(ocp_ssrust_stls_cfg)"
    mkdir -p "$dir" || {
        oc_err "创建目录失败：$dir"
        return 1
    }
    chmod 700 "$dir" 2>/dev/null || true
    tmp="${cfg}.tmp.$$"
    if ! OC_JQ_PASSWORD="$password" jq -n \
        --argjson stls_port "$stls_port" \
        --arg ss_addr "127.0.0.1:${ss_port}" \
        --arg sni "${sni}:443" \
        --arg bind "$(oc_listen_addr "$stls_port")" \
        '{
            v3: true,
            strict: true,
            fastopen: false,
            disable_nodelay: false,
            server: {
                listen: $bind,
                server_addr: $ss_addr,
                tls_addr: {
                    wildcard_sni: "authed",
                    dispatch: { ($sni): $sni },
                    fallback: $sni
                },
                password: env.OC_JQ_PASSWORD
            }
        }' > "$tmp"; then
        rm -f -- "$tmp"
        oc_err "生成 ShadowTLS 配置失败（jq 出错）"
        return 1
    fi
    oc_commit_secret "$tmp" "$cfg" || { oc_err "替换配置失败：$cfg"; return 1; }
}

# 从已有配置读端口：重装/改端口时用来撤旧端口规则，避免规则越积越多
ocp_ssrust_cfg_port() {
    local cfg="$1"
    [[ -f "$cfg" ]] || return 0
    jq -r '.server_port // empty' "$cfg" 2>/dev/null
}

ocp_ssrust_cfg_stls_port() {
    local cfg="$1"
    [[ -f "$cfg" ]] || return 0
    jq -r '.server.listen // empty' "$cfg" 2>/dev/null |
        sed -n 's/.*:\([0-9][0-9]*\)$/\1/p' | head -n1
}

# SIP002 userinfo：base64url(method:password) 且去掉 padding。
# SS2022 密钥里会出现 + 和 /，URL-safe 编码才能安全放进 URI。
ocp_ssrust_b64url() { printf '%s' "$1" | base64 | tr -d '\r\n' | tr '+/' '-_' | tr -d '='; }

# SIP002 userinfo，按加密方式选择编码（SIP022 有强制要求）：
#   - SS2022（2022-*）：userinfo MUST NOT 用 Base64URL，必须明文且 method/password
#     各自百分号编码。否则严格实现的客户端（mihomo/sing-box/Shadowrocket）解析失败。
#   - 传统 AEAD/stream：Base64URL 推荐但不强制，沿用 base64url 保持向后兼容。
ocp_ssrust_userinfo() {
    local method="$1" password="$2"
    case "$method" in
        2022-*)
            # 百分号编码：除 unreserved 字符外全部转义
            printf '%s:%s' \
                "$(ocp_ssrust_pct "$method")" \
                "$(ocp_ssrust_pct "$password")"
            ;;
        *)
            ocp_ssrust_b64url "${method}:${password}"
            ;;
    esac
}

# RFC3986 百分号编码（保留 unreserved：A-Z a-z 0-9 - . _ ~）
ocp_ssrust_pct() {
    local s="$1" out="" c i
    LC_ALL=C
    for ((i = 0; i < ${#s}; i++)); do
        c="${s:i:1}"
        case "$c" in
            [A-Za-z0-9._~-]) out+="$c" ;;
            *) out+="$(printf '%%%02X' "'$c")" ;;
        esac
    done
    printf '%s' "$out"
}

# 下载并安装 ssserver。<ver> 由调用方给出（含 v 的 tag 名由本函数自己拼）。
# 不用 dl_gh：它拿 dl_latest_tag 去掉 v 的版本号去拼 /download/<ver>/，会 404。
ocp_ssrust_fetch_ss() {
    local ver="$1" arch bin asset
    arch="$(ocp_ssrust_arch)" || return 1
    bin="$(ocp_ssrust_bin)"
    asset="shadowsocks-v${ver}.${arch}.tar.xz"
    oc_info "下载 Shadowsocks-Rust v${ver}（${arch}）..."
    # 每个资产都有同名 .sha256（内容 "<hex>  <asset>"）；解压/补 xz 交给统一入口
    if ! oc_dl_fetch_extract "$bin" \
            "https://github.com/shadowsocks/shadowsocks-rust/releases/download/v${ver}/${asset}" \
            "$asset" plain "" "" tarxz ssserver oneclick-ssrust-dl "压缩包内未找到 ssserver"; then
        oc_err "Shadowsocks-Rust 下载或校验失败（GitHub 可能不可达）"
        return 1
    fi
    # 硬校验：能执行才算装好。-h 会把 "GLIBC_x.y not found" 打到 stderr，只看有无输出会误判，必须看退出码。
    if ! "$bin" -V >/dev/null 2>&1 && ! "$bin" -h >/dev/null 2>&1; then
        oc_err "ssserver 无法执行（架构不匹配或依赖缺失）：$bin"
        "$bin" -V 2>&1 | head -n3 >&2 || true
        return 1
    fi
}

# 下载并安装 shadow-tls（release 里是单个静态可执行文件，无压缩）
ocp_ssrust_fetch_stls() {
    local ver="$1" tar_arch bin asset
    tar_arch="$(ocp_ssrust_stls_arch)" || return 1
    bin="$(ocp_ssrust_stls_bin)"
    asset="shadow-tls-${tar_arch}"
    oc_info "下载 ShadowTLS v${ver}（${tar_arch}）..."
    # shadow-tls 的 release 不提供校验文件，只能做结构校验（ELF 魔数）
    if ! oc_dl_fetch_extract "$bin" \
            "https://github.com/ihciah/shadow-tls/releases/download/v${ver}/${asset}" \
            "$asset" none "" "" raw "" oneclick-stls-dl; then
        oc_err "ShadowTLS 下载失败（GitHub 可能不可达，或镜像返回了错误页）"
        return 1
    fi
    if ! "$bin" -V >/dev/null 2>&1 && ! "$bin" --version >/dev/null 2>&1; then
        oc_warn "shadow-tls 已落盘但无法执行（架构或依赖问题）：$bin"
    fi
}

# ---------- SPEC §10 契约函数 ----------

proto_ss_rust_meta() {
    printf 'title=%s\n' "$(ocp_ssrust_name)"
    printf 'desc=Shadowsocks-Rust（SS2022 优先，TCP+UDP；可选 ShadowTLS v3 伪装）\n'
    printf 'port=%s\n' "$(db_get ss_rust port "")"
    printf 'udp=yes\n'
    printf 'cert=no\n'
}

proto_ss_rust_install() {
    local unit stl_unit bin stbin dir cfg stcfg ver stver
    local port method password timeout mode stls stls_port stls_pw stls_sni
    local -a kv=()
    oc_require_root
    [[ -n "${OC_ARCH:-}" ]] || os_detect
    # 1. 判重：以 installed 登记为准，只有残留配置视为上次未完成
    oc_install_guard ss_rust SS-Rust \
        --yes-msg "SS-Rust 已安装；非交互模式不覆盖，请先卸载（oneclick --uninstall ss_rust --yes）" || return 0
    oc_title "安装 SS-Rust"
    unit="$(ocp_ssrust_unit)"
    stl_unit="$(ocp_ssrust_stls_unit)"
    # 2. 上次中断可能留下 unit 而状态库没记录：先清掉，否则端口占用检查会把上次的监听当成别人的
    if ! db_has ss_rust; then
        local stale_u
        for stale_u in "$stl_unit" "$unit"; do
            if [[ "$(svc_status "$stale_u")" != "not-found" ]]; then
                oc_warn "发现残留的 systemd 单元 $stale_u，先清理"; svc_remove "$stale_u"
            fi
        done
    fi
    # 3. 端口：先判占用（ss 的 tcp 与可选 udp），避免下载完才发现不可用
    port="$(ocp_ssrust_ask_port)" || return 1
    # 4. 依赖：.tar.xz 需要 xz，base 里没有，先补；架构先判（ss 与 shadow-tls 支持面不同）
    os_dep_install base || oc_die "基础依赖安装失败，无法继续"
    dl_ensure_xz || oc_die "缺少 xz，无法解开 .tar.xz；请手动安装 xz 后重试"
    ocp_ssrust_arch >/dev/null || return 1
    # 4. 二进制：GitHub 版本取不到就用已知版本兜底；下载失败但本机已有可执行的 ssserver 才沿用
    bin="$(ocp_ssrust_bin)"
    ver="${OC_SSRUST_VER:-}"
    [[ -n "$ver" ]] || ver="$(dl_latest_tag shadowsocks/shadowsocks-rust)"
    ver="${ver#v}"   # dl_latest_tag 返回原始 tag（v1.25.0），拼 URL 由本函数补 v
    if [[ -z "$ver" ]]; then
        ver="$OC_SSRUST_FALLBACK_VER"; oc_warn "取不到最新版本号（GitHub API 限流？），回退到已知版本 v${ver}"
    fi
    if ocp_ssrust_fetch_ss "$ver"; then
        oc_ok "ssserver 已安装：$bin（v${ver}）"
    elif [[ -x "$bin" ]]; then
        oc_warn "下载失败，沿用本机已有的 ssserver（版本按状态库记录）"; ver="$(db_get ss_rust version "$ver")"
    else
        oc_die "Shadowsocks-Rust 下载失败，且本机没有可用的 $bin"
    fi
    # 5. 凭据：方法优先沿用旧值；密码形状与新方法不匹配时生成
    method="$(ocp_ssrust_pick_method)" || return 1
    password="$(db_get ss_rust password "")"
    if ! ocp_ssrust_pw_ok "$method" "$password" || ! oc_cred_ok ss_rust password "$password" "$method" 2>/dev/null; then
        password="$(ocp_ssrust_pw_gen "$method")"
    fi
    if ! ocp_ssrust_pw_ok "$method" "$password" || ! oc_cred_ok ss_rust password "$password" "$method" 2>/dev/null; then
        oc_die "生成 method=${method} 需要的密码失败（openssl 不可用？）"
    fi
    timeout="$(db_get ss_rust timeout "300")"
    mode="tcp_and_udp"
    oc_ok "加密方式：${method}；密码已就绪"
    # 6. ShadowTLS（默认关）：重装沿用上一次的选择，避免升级时把入口悄悄关掉
    stls="no"
    if [[ "$(db_get ss_rust shadowtls "no")" == "yes" ]]; then
        if [[ "${OC_YES:-0}" == "1" ]] ||
            oc_confirm "保持 ShadowTLS v3 伪装（沿用现有端口/SNI/密码）？" y; then
            stls="yes"
        fi
    elif oc_confirm "同时部署 ShadowTLS v3 伪装（额外 TCP 入口，客户端需支持）？" n; then
        stls="yes"
    fi
    if [[ "$stls" == "yes" ]]; then
        ocp_ssrust_stls_arch >/dev/null || return 1
        stls_port="$(ocp_ssrust_ask_stls_port "$port")" || return 1
        stls_sni="$(ocp_ssrust_ask_sni)" || return 1
        stls_pw="$(db_get ss_rust stls_password "")"
        oc_cred_ok ss_rust stls_password "$stls_pw" 2>/dev/null || stls_pw="$(os_random_token 16)"
        [[ -n "$stls_pw" ]] || oc_die "生成 ShadowTLS 密码失败"
        oc_cred_ok ss_rust stls_password "$stls_pw" || oc_die "生成的 ShadowTLS 密码不合法，请重试"
        stbin="$(ocp_ssrust_stls_bin)"
        if [[ -x "$stbin" ]]; then
            oc_ok "复用已安装的 shadow-tls：$stbin"
        else
            stver="${OC_SSRUST_STLS_VER:-}"
            [[ -z "$stver" ]] && stver="$(dl_latest_tag ihciah/shadow-tls)"
            stver="${stver#v}"
            if [[ -z "$stver" ]]; then
                stver="$OC_SSRUST_STLS_FALLBACK_VER"; oc_warn "取不到 ShadowTLS 最新版本号，回退到已知版本 v${stver}"
            fi
            ocp_ssrust_fetch_stls "$stver" ||
                oc_die "ShadowTLS 下载失败；可先重装并选择不启用 ShadowTLS，或手动放到 $stbin"
            oc_ok "shadow-tls 已安装：$stbin（v${stver}）"
        fi
    fi
    # 7. 写配置（600）
    dir="$(ocp_ssrust_dir)"; cfg="$(ocp_ssrust_cfg)"; stcfg="$(ocp_ssrust_stls_cfg)"
    mkdir -p "$dir" || oc_die "创建目录失败：$dir"
    ocp_ssrust_write_config "$port" "$password" "$method" "$timeout" "$mode" || oc_die "写入 SS-Rust 配置失败"
    oc_ok "配置已写入：$cfg"
    if [[ "$stls" == "yes" ]]; then
        ocp_ssrust_write_stls_config "$stls_port" "$port" "$stls_sni" "$stls_pw" || oc_die "写入 ShadowTLS 配置失败"
        oc_ok "配置已写入：$stcfg"
    fi
    # 8. 服务：先后端 ssserver，再入口 shadow-tls（入口把流量转给 127.0.0.1:ss_port）
    svc_create "$unit" "$bin -c $cfg" "OneClick SS-Rust (Shadowsocks-Rust)"
    oc_install_start_unit "$unit" "SS-Rust" "安装中止（配置保留在 $cfg，修正后可用 oneclick --regen ss_rust 重试）"
    if [[ "$stls" == "yes" ]]; then
        svc_create "$stl_unit" "$stbin config --config $stcfg" "OneClick SS-Rust ShadowTLS" \
            "Environment=MONOIO_FORCE_LEGACY_DRIVER=1"
        if ! oc_service_cycle "$stl_unit" start; then
            oc_err "ShadowTLS 启动失败，最近日志："; svc_logs "$stl_unit" 30 >&2
            # 回滚入口单元，否则它会被 Restart=on-failure 反复拉起刷日志；SS 本体保留，直连仍可用
            svc_remove "$stl_unit"; oc_die "ShadowTLS 已回滚（SS-Rust 本体仍在运行）；可重装并在提问时选择不启用"
        fi
        oc_ok "服务已启动：$stl_unit"
    elif [[ "$(svc_status "$stl_unit")" != "not-found" ]]; then
        # 重装时选择关掉 ShadowTLS：清掉旧单元，别让它继续占端口
        svc_remove "$stl_unit"; oc_ok "已移除旧的 ShadowTLS 服务：$stl_unit"
    fi
    # 9. 状态库：一次批量写全，最后才 mark_installed
    kv=(port "$port" method "$method" password "$password" mode "$mode" timeout "$timeout" \
        version "$ver" shadowtls "$stls" created "$(os_now)")
    if [[ "$stls" == "yes" ]]; then
        db_set_many ss_rust "${kv[@]}" \
            stls_port "$stls_port" stls_password "$stls_pw" stls_sni "$stls_sni" stls_version "3"
    else
        db_set_many ss_rust "${kv[@]}"
        db_del ss_rust stls_port
        db_del ss_rust stls_password
        db_del ss_rust stls_sni
        db_del ss_rust stls_version
    fi
    db_mark_installed ss_rust
    oc_save_public_ip
    # 11. 收尾
    oc_hr
    oc_ok "SS-Rust 安装完成"
    if [[ "$stls" == "yes" ]]; then oc_kv "服务单元" "${unit}、${stl_unit}"; else oc_kv "服务单元" "$unit"; fi
    oc_kv "配置文件" "$cfg"
    oc_kv "加密方式" "$method"
    oc_kv "密码" "$password"
    oc_kv "监听端口" "${port}/tcp+udp"
    oc_kv "ShadowTLS" "$([[ "$stls" == "yes" ]] && printf 'v3（入口 %s/tcp，SNI %s）' "$stls_port" "$stls_sni" || printf '未启用')"
    oc_kv "服务状态" "$(proto_ss_rust_status | head -n1)"
    oc_hr
    share_print_info ss_rust || oc_warn "暂时取不到公网 IP，稍后可用 oneclick --link ss_rust 查看"
}

proto_ss_rust_uninstall() {
    local stl_unit
    stl_unit="$(ocp_ssrust_stls_unit)"
    # 上游 ss-rust.sh 的已知 bug：卸载只 disable 不删 unit。两个单元都必须 svc_remove，
    # 否则下次安装的 svc_start 会对着旧 ExecStart 直接"成功"，改了配置也不生效。
    # （proto_uninstall_std 先移除 --extra-unit，再移除主 unit。）
    # 默认保留二进制（可能被面板复用）：--bin-prompt 默认 n；要清理交互选 y 或走 --purge。
    proto_uninstall_std ss_rust SS-Rust \
        --extra-unit "$stl_unit" \
        --bins "$(ocp_ssrust_bin)" --bins "$(ocp_ssrust_stls_bin)" \
        --bin-prompt "同时删除 ssserver 与 shadow-tls 二进制？" \
        --bin-warn "检测到其他 systemd 服务仍在引用 ssserver/shadow-tls，保留不删" \
        --done "SS-Rust 已卸载"
}

# 升级 SS-Rust 内核（模板方法见 oc_upgrade_flow）。ssserver 与 shadow-tls 各自独立升级：
# ssserver 是本体（走统一模板）；shadow-tls 只在启用伪装且二进制存在时升级，
# 取不到 tag 只警告并跳过，不拖累本体升级结果。
proto_ss_rust_upgrade() {
    local shadowtls
    oc_require_root
    [[ -n "${OC_ARCH:-}" ]] || os_detect
    if ! db_is_installed ss_rust; then
        oc_err "SS-Rust 未安装；请用 --install ss_rust"
        return 1
    fi
    shadowtls="$(db_get ss_rust shadowtls "no")"

    # ---- 1. ssserver（本体）----
    oc_upgrade_flow "ssserver" \
        --key ss_rust --title "SS-Rust" --bin "$(ocp_ssrust_bin)" \
        --repo shadowsocks/shadowsocks-rust \
        --arch-fn ocp_ssrust_arch --arch-err "当前架构 ${OC_ARCH} 无 SS-Rust 构建" \
        --asset-tpl 'shadowsocks-v{ver}.{arch}.tar.xz' \
        --style plain --extract tarxz --member ssserver --tmp-prefix oneclick-ss-up \
        --missing-err "压缩包内未找到 ssserver" \
        --report ssserver --quiet-ok --db-field version || return 1

    # ---- 2. shadow-tls（仅启用时）----
    if [[ "$shadowtls" == "yes" && -x "$(ocp_ssrust_stls_bin)" ]]; then
        ocp_ssrust_upgrade_stls || return 1
    fi
    oc_ok "SS-Rust 内核升级流程完成"
}

# shadow-tls 单二进制升级：取不到 tag 时警告跳过（返回 0）；下载/重启失败回滚并返回 1
ocp_ssrust_upgrade_stls() {
    local bin stcur tag newver asset sarch tmp digest bak now unit was_active=0
    bin="$(ocp_ssrust_stls_bin)"
    unit="$(ocp_ssrust_stls_unit)"
    svc_is_active "$unit" && was_active=1
    stcur="$(oc_bin_version "$bin" || true)"
    tag="$(dl_latest_tag ihciah/shadow-tls)"
    if [[ -z "$tag" ]]; then
        oc_warn "取不到 shadow-tls 最新版本号，跳过其升级"
        return 0
    fi
    newver="${tag#v}"
    if [[ -n "$stcur" && "$stcur" == "$newver" ]]; then
        oc_ok "shadow-tls 已是最新：$stcur"
        return 0
    fi
    oc_info "shadow-tls：${stcur:-未知} → ${newver}"
    sarch="$(ocp_ssrust_stls_arch)" || return 1
    asset="shadow-tls-${sarch}"
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/oneclick-stls-up.XXXXXX")" || return 1
    digest="$(dl_asset_digest ihciah/shadow-tls "$tag" "$asset")"
    if ! oc_dl_fetch_extract "$tmp/shadow-tls" \
            "https://github.com/ihciah/shadow-tls/releases/download/$tag/$asset" \
            "$asset" none "" "$digest" raw "" oneclick-stls; then
        rm -rf "$tmp"; return 1
    fi
    bak="$(oc_upgrade_begin "$bin")" || { rm -rf "$tmp"; return 1; }
    if ! oc_upgrade_install "$tmp/shadow-tls" "$bin"; then
        rm -rf "$tmp"; oc_upgrade_rollback "$bak" "$bin"; return 1
    fi
    rm -rf "$tmp"
    if ! oc_upgrade_service_restart "$unit" "$was_active"; then
        oc_err "新版本 shadow-tls 启动失败，正在回滚："
        svc_logs "$unit" 20 >&2
        oc_upgrade_rollback "$bak" "$bin" && oc_upgrade_service_restart "$unit" "$was_active"
        oc_err "已回滚到 ${stcur:-旧版本}"
        return 1
    fi
    oc_upgrade_commit "$bak"
    now="$(oc_bin_version "$bin" || true)"
    _oc_upgrade_report "shadow-tls" "$stcur" "$now"
    return 0
}

proto_ss_rust_status() { proto_status_std ss_rust; }

# 渲染公共装载（OC-11 二期）：已装/凭据校验 + 节点字段载入 N_* 全局
# 用法：ocp_ssrust_load host|ip
ocp_ssrust_load() {
    if ! db_has ss_rust; then oc_err "SS-Rust 未安装"; return 1; fi
    ocp_ssrust_creds_ok || return 1
    N_PORT="$(db_get ss_rust port "")"; N_METHOD="$(db_get ss_rust method "$OC_SSRUST_METHOD")"
    N_PW="$(db_get ss_rust password "")"
    [[ -n "$N_PORT" && -n "$N_PW" ]] || { oc_err "状态库缺少 port/password，请重新安装"; return 1; }
    if [[ "${1:-ip}" == "host" ]]; then
        N_HOST="$(oc_server_host)" || { oc_err "取不到公网 IP，请检查网络或手动设置 settings.ip"; return 1; }
    else
        N_HOST="$(oc_server_ip)"
        [[ -n "$N_HOST" ]] || { oc_err "取不到公网 IP，请检查网络或手动设置 settings.ip"; return 1; }
    fi
    N_NAME="$(ocp_ssrust_name)"
    N_STLS="$(db_get ss_rust shadowtls "no")"
    N_STLS_PORT="$(db_get ss_rust stls_port "")"
    N_STLS_PW="$(db_get ss_rust stls_password "")"; N_STLS_SNI="$(db_get ss_rust stls_sni "")"
    N_STLS_OK=0
    if [[ "$N_STLS" == "yes" && -n "$N_STLS_PORT" && -n "$N_STLS_PW" && -n "$N_STLS_SNI" ]]; then N_STLS_OK=1; fi
}

proto_ss_rust_link() {
    ocp_ssrust_load host || return 1
    local userinfo; userinfo="$(ocp_ssrust_userinfo "$N_METHOD" "$N_PW")"
    if [[ "$N_STLS_OK" == "1" ]]; then
        # SIP002 的 plugin 参数：分号原样写，客户端自己解析 shadow-tls 参数
        printf 'ss://%s@%s:%s?plugin=shadow-tls;host=%s;password=%s#%s\n' \
            "$userinfo" "$N_HOST" "$N_STLS_PORT" "$N_STLS_SNI" "$N_STLS_PW" "$N_NAME"
        # 公网 SS 端口本身也开着（UDP 中继要靠它），再给一条直连兜底
        printf 'ss://%s@%s:%s#%s-direct\n' "$userinfo" "$N_HOST" "$N_PORT" "${N_NAME// /-}"
        return 0
    fi
    printf 'ss://%s@%s:%s#%s\n' "$userinfo" "$N_HOST" "$N_PORT" "${N_NAME// /-}"
}

proto_ss_rust_regen() {
    local unit stl_unit bin stbin dir cfg stcfg
    local port method password timeout mode shadowtls stls_port stls_pw stls_sni
    oc_require_root
    if ! db_has ss_rust; then oc_err "SS-Rust 未安装，无法重生成配置"; return 1; fi
    port="$(db_get ss_rust port "")"; method="$(db_get ss_rust method "$OC_SSRUST_METHOD")"
    password="$(db_get ss_rust password "")"; timeout="$(db_get ss_rust timeout "300")"
    mode="$(db_get ss_rust mode "tcp_and_udp")"; shadowtls="$(db_get ss_rust shadowtls "no")"
    stls_port="$(db_get ss_rust stls_port "")"; stls_pw="$(db_get ss_rust stls_password "")"
    stls_sni="$(db_get ss_rust stls_sni "")"
    ocp_ssrust_port_ok "$port" || { oc_err "状态库里的端口不合法：${port:-空}（请重新安装）"; return 1; }
    [[ -n "$password" ]] || { oc_err "状态库里的密码为空，请重新安装或先换凭据"; return 1; }
    # 菜单「换凭据」对 SS-Rust 写的是 os_random_token 20 的普通串，而 SS2022 要求
    # base64 且解码后 16/32 字节。这里检测到不兼容就自动生成新密钥并写回状态库，
    # 否则 ssserver 会直接起不来（菜单那边只提示"请检查日志"）。
    if ! ocp_ssrust_pw_ok "$method" "$password"; then
        password="$(ocp_ssrust_pw_gen "$method")"
        if ! ocp_ssrust_pw_ok "$method" "$password"; then
            oc_err "method=${method} 的密码生成失败（openssl 不可用？）"; return 1
        fi
        db_set ss_rust password "$password"
        oc_warn "原密码与 method=${method} 不兼容，已自动生成新密码：${password}（请同步更新客户端）"
    fi
    # AEAD/stream 的现用密码也要过安全字符集（OC-05）：含逗号/引号/空白会吐出坏节点
    oc_cred_ok ss_rust password "$password" "$method" || {
        oc_err "状态库里的密码不合法，请用「换凭据」重设"; return 1
    }
    bin="$(ocp_ssrust_bin)"
    [[ -x "$bin" ]] || { oc_err "缺少 $bin，请重新安装"; return 1; }
    dir="$(ocp_ssrust_dir)"; cfg="$(ocp_ssrust_cfg)"; stcfg="$(ocp_ssrust_stls_cfg)"
    mkdir -p "$dir" || { oc_err "创建目录失败：$dir"; return 1; }
    ocp_ssrust_write_config "$port" "$password" "$method" "$timeout" "$mode" || {
        oc_err "写入 SS-Rust 配置失败"; return 1
    }
    unit="$(ocp_ssrust_unit)"; stl_unit="$(ocp_ssrust_stls_unit)"
    if [[ "$shadowtls" == "yes" ]]; then
        stbin="$(ocp_ssrust_stls_bin)"
        [[ -x "$stbin" ]] || { oc_err "ShadowTLS 已启用但缺少 $stbin，请重新安装"; return 1; }
        ocp_ssrust_port_ok "$stls_port" || { oc_err "状态库里的 ShadowTLS 端口不合法：${stls_port:-空}"; return 1; }
        [[ -n "$stls_pw" && -n "$stls_sni" ]] || { oc_err "状态库缺少 ShadowTLS 密码/SNI，请重新安装"; return 1; }
        oc_cred_ok ss_rust stls_password "$stls_pw" || { oc_err "状态库里的 ShadowTLS 密码不合法，请重新安装"; return 1; }
        ocp_ssrust_write_stls_config "$stls_port" "$port" "$stls_sni" "$stls_pw" || {
            oc_err "写入 ShadowTLS 配置失败"; return 1
        }
    fi
    # 单元文件可能被删（恢复备份/手工清理）：regen 顺手重建，改端口/换凭据才能生效
    svc_create "$unit" "$bin -c $cfg" "OneClick SS-Rust (Shadowsocks-Rust)"
    if ! oc_service_cycle "$unit" restart; then
        oc_err "重启后 SS-Rust 未运行，最近日志："; svc_logs "$unit" 30 >&2; return 1
    fi
    if [[ "$shadowtls" == "yes" ]]; then
        svc_create "$stl_unit" "$stbin config --config $stcfg" "OneClick SS-Rust ShadowTLS" \
            "Environment=MONOIO_FORCE_LEGACY_DRIVER=1"
        if ! oc_service_cycle "$stl_unit" restart; then
            oc_err "重启后 ShadowTLS 未运行，最近日志："; svc_logs "$stl_unit" 30 >&2; return 1
        fi
    elif [[ "$(svc_status "$stl_unit")" != "not-found" ]]; then
        # 状态库里已关掉 ShadowTLS，但旧单元还在：清掉，别让它继续占端口
        svc_remove "$stl_unit"; oc_ok "已移除旧的 ShadowTLS 服务：$stl_unit"
    fi
    oc_ok "配置已重生成并重启：$cfg"
    proto_ss_rust_status | head -n1
    return 0
}

proto_ss_rust_clash() {
    ocp_ssrust_load ip || return 1
    if [[ "$N_STLS_OK" == "1" ]]; then
        printf '  - name: "%s"\n' "$N_NAME"
        printf '    type: ss\n'
        printf '    server: "%s"\n' "$N_HOST"
        printf '    port: %s\n' "$N_STLS_PORT"
        printf '    cipher: %s\n' "$N_METHOD"
        printf '    password: "%s"\n' "$N_PW"
        printf '    udp: true\n'
        printf '    plugin: shadow-tls\n'
        printf '    plugin-opts:\n'
        printf '      host: %s\n' "$N_STLS_SNI"
        printf '      password: "%s"\n' "$N_STLS_PW"
        printf '      version: 3\n'
        return 0
    fi
    printf '  - name: "%s"\n' "$N_NAME"
    printf '    type: ss\n'
    printf '    server: "%s"\n' "$N_HOST"
    printf '    port: %s\n' "$N_PORT"
    printf '    cipher: %s\n' "$N_METHOD"
    printf '    password: "%s"\n' "$N_PW"
    printf '    udp: true\n'
}

proto_ss_rust_surge() {
    ocp_ssrust_load ip || return 1
    if [[ "$N_STLS_OK" == "1" ]]; then
        # Surge 侧顺序沿用上游 ss-rust.sh：入口端口 + shadow-tls-* 参数 + udp-port 指回 SS
        printf '%s = ss, %s, %s, encrypt-method=%s, password=%s, tfo=false, udp-relay=true, ecn=true, shadow-tls-password=%s, shadow-tls-sni=%s, shadow-tls-version=3, udp-port=%s\n' \
            "$N_NAME" "$N_HOST" "$N_STLS_PORT" "$N_METHOD" "$N_PW" "$N_STLS_PW" "$N_STLS_SNI" "$N_PORT"
        return 0
    fi
    printf '%s = ss, %s, %s, encrypt-method=%s, password=%s, tfo=false, udp-relay=true, ecn=true\n' \
        "$N_NAME" "$N_HOST" "$N_PORT" "$N_METHOD" "$N_PW"
}

proto_ss_rust_singbox() {
    ocp_ssrust_load ip || return 1
    if [[ "$N_STLS" == "yes" ]]; then
        # sing-box 的 ShadowTLS 要 shadowtls + shadowsocks 两段 outbound（detour 串联），
        # 单个片段表达不了。这里给出直连 SS 出站（SS 端口本身 tcp+udp 都开放），
        # 并把需要手写的两段提示到 stderr——不影响片段本身是合法 JSON。
        oc_warn "sing-box 的 ShadowTLS 需 shadowtls + shadowsocks 两段 outbound（detour 串联），单片段无法表达；本片段为直连 SS 出站，要伪装请用 Clash/Surge 或手写两段"
    fi
    # 密码走环境变量传给 jq，不进 argv（--arg 会让它出现在 ps -ef 里）
    OC_JQ_PASSWORD="$N_PW" jq -c -n \
        --argjson port "$N_PORT" --arg server "$N_HOST" --arg method "$N_METHOD" --arg tag "$N_NAME" '
        {
            type: "shadowsocks",
            tag: $tag,
            server: $server,
            server_port: $port,
            method: $method,
            password: env.OC_JQ_PASSWORD
        }'
}

# Loon 片段：SS 行是 `名称=shadowsocks,主机,端口,加密方式,"密码"`；开 ShadowTLS 时
# 连 ShadowTLS 入口端口，UDP 用 udp-port 指回 SS 自己的端口（Sub-Store 的 loon producer 同款写法）。
# Loon 片段：SS 行是 `名称=shadowsocks,主机,端口,加密方式,"密码"`；开 ShadowTLS 时
# 连 ShadowTLS 入口端口，UDP 用 udp-port 指回 SS 自己的端口（Sub-Store 的 loon producer 同款写法）。
proto_ss_rust_loon() {
    ocp_ssrust_load ip || return 1
    if [[ "$N_STLS_OK" == "1" ]]; then
        printf '%s = Shadowsocks,%s,%s,%s,"%s",shadow-tls-password=\"%s\",shadow-tls-sni=%s,shadow-tls-version=3,udp-port=%s,udp=true\n' \
            "$(oc_loon_name ss_rust)" "$N_HOST" "$N_STLS_PORT" "$N_METHOD" "$N_PW" "$N_STLS_PW" "$N_STLS_SNI" "$N_PORT"
        return 0
    fi
    printf '%s = Shadowsocks,%s,%s,%s,"%s",udp=true\n' \
        "$(oc_loon_name ss_rust)" "$N_HOST" "$N_PORT" "$N_METHOD" "$N_PW"
}
