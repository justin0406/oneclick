# ============================================================
# proto/snell.sh —— Snell v6（NSSurge 官方 snell-server）
# 对外：proto_snell_meta / install / uninstall / status / link / regen / clash / surge / singbox
# 内部辅助：ocp_snell_*（本文件私有；build.sh 拼接时不允许与之重名）
#
# 版本：上游 snell.sh 内置的是 6.0.0rc2；dl.nssurge.com 上 6.0.0 正式版早已发布，
#       这里固定装正式版——rc 版的协议/配置行为官方不承诺，不适合当长期安装源。
# 架构：官方 v6.0.0 只发 amd64 / aarch64 / i386 三个包（armv7l 实测 HTTP 404），
#       所以 armv7l 直接报错，不拼一个必然 404 的地址让用户等下载重试耗尽。
#
# v6 配置事实（对 6.0.0 二进制的 strings 静态核对，不是凭记忆）：
#   [snell-server] 只认 listen / psk / mode / dns / dns-ip-preference /
#   egress-interface / ipv6（已标 deprecated）；整个二进制里没有 obfs、也没有 tfo 字样。
#   即 v6 用 mode(default|unshaped|unsafe-raw) 取代了 v4 的 obfs，写 obfs = off 是
#   "无害但无效"的遗留项。故本文件不写 obfs 键、不做 obfs 交互。
#   psk 官方要求 12–255 字节；上游脚本按 16–255 校验，这里沿用更严的 16 下限。
#
# 监听：v6 支持逗号分隔多地址。有 IPv6 栈时写 "0.0.0.0:p,[::]:p"（一份配置同时吃
# IPv4/IPv6，订阅里的 IPv6 节点才连得上）；没有 IPv6 栈只写 0.0.0.0——[::] 在无栈
# 机器上会直接启动失败。探测复用 lib/net.sh 的 oc_ipv6_ready。
# ipv6 键已 deprecated，保留成注释行，需要时用户自己打开。
# ============================================================

# 支持的大版本（v4 / v5 / v6）。默认 v6。
#   v6：纯 TCP，mode 取代 obfs；无 armv7l 构建
#   v5：QUIC，需 TCP+UDP 双协议入站；有 armv7l 构建
#   v4：老版本，只有 TCP，支持 obfs(http|tls)；Loon 等老客户端只认到 v4/v5
OC_SNELL_VER="${OC_SNELL_VER:-6.0.0}"
OC_SNELL_MAJOR="${OC_SNELL_MAJOR:-6}"

# 每个大版本对应的具体发行版（升级只改这里）
declare -gA OC_SNELL_RELEASE=(
    [4]="4.1.1"
    [5]="5.0.1"
    [6]="6.0.0"
)

# 钉死版本的资产 SHA256（dl.nssurge.com 不提供校验文件，故在代码内固定）。
# 新增版本时同步补表；表里没有的资产退回结构校验。
declare -gA OC_SNELL_SHA256=(
    # v6.0.0（无 armv7l 构建）
    [snell-server-v6.0.0-linux-amd64.zip]=8a9c4463ca87cfa5eaa37c6af0d37ab93ea275aa12391985bb2a375ca3abd7f2
    [snell-server-v6.0.0-linux-aarch64.zip]=a0b2915cbc77dc3baf8fa069e741c20808d8a10c3a8a93e709a0a580645c3bd7
    [snell-server-v6.0.0-linux-i386.zip]=67060ef79ac4ef0bb64c520302396620b3a06f8f6d5ceb450be283e4fa749335
    # v5.0.1（有 armv7l）
    [snell-server-v5.0.1-linux-amd64.zip]=9bea1c2b9e35b73b31634856c04d18c393072b9e5dcde6a32781d8b8f908c539
    [snell-server-v5.0.1-linux-aarch64.zip]=2f178bf5ac468ce1a130454efa40a0603fbbe4e47ecc4880a989f4abc7f824cf
    [snell-server-v5.0.1-linux-i386.zip]=6a3e30928315427d6f747f26408d0f74eb88f460344d0e1fcb3f7c32c708a09d
    [snell-server-v5.0.1-linux-armv7l.zip]=14489f3e857569c8835dd3598b7ea6bca5371d4290ac7cf0f6c8dfb3381c1fb2
    # v4.1.1（四个架构都有构建）
    [snell-server-v4.1.1-linux-amd64.zip]=cc2271b79c7506888b34e651e8741b3aa7fc7d5f60aa65ef8bb096f3313a193b
    [snell-server-v4.1.1-linux-aarch64.zip]=38d4cdc03dcdb3608af8594df83e1795265167fafc5d802f815148908902d758
    [snell-server-v4.1.1-linux-i386.zip]=09579fceebf69ff291453b8e252a9f74c7ca82246ec8572a6e2376008df25ae1
    [snell-server-v4.1.1-linux-armv7l.zip]=d00b98ed803be4039f0f0630b810932cd3d3d87ee3e6ed224106fdc63347d8e6
)

# ---------- 内部辅助 ----------

# OC_ARCH -> dl.nssurge.com 的架构段。注意上游叫 aarch64，而 OC_ARCH 叫 arm64。
# armv7l 只有 v5 及更早有构建，v6 没有——所以架构可用性依赖所选版本。
ocp_snell_dl_arch() {
    local arch="${1:-}" major="${2:-$OC_SNELL_MAJOR}"
    case "$arch" in
        amd64)  printf 'amd64' ;;
        arm64)  printf 'aarch64' ;;
        i386)   printf 'i386' ;;
        armv7l)
            if [[ "$major" == "6" ]]; then
                oc_err "Snell v6 官方未提供 armv7l 构建；本机是 armv7l，请改用 v4/v5（--snell-version 5）"
                return 1
            fi
            printf 'armv7l'
            ;;
        *)
            oc_err "Snell 不支持当前架构：${arch:-未知}"
            return 1
            ;;
    esac
}

# 该大版本在当前架构上是否可用（不打印错误，供版本选择菜单过滤）
ocp_snell_version_supported() {
    local major="$1"
    [[ -n "${OC_ARCH:-}" ]] || return 0
    if [[ "$OC_ARCH" == "armv7l" && "$major" == "6" ]]; then
        return 1
    fi
    case "$OC_ARCH" in
        amd64|arm64|i386|armv7l) return 0 ;;
        *) return 1 ;;
    esac
}

# 从 db 里读当前安装的大版本（未装/无记录时退回默认）
ocp_snell_installed_major() {
    local v
    v="$(db_get snell version "")"
    case "$v" in
        4*) printf '4' ;;
        5*) printf '5' ;;
        6*) printf '6' ;;
        *)  printf '' ;;
    esac
}

# 当前安装实例的大版本（从 db.version 推断，缺记录时按 v6 处理——
# 早期版本只装过 v6，所以"无记录"等价于 v6）
ocp_snell_db_major() {
    local m
    m="$(ocp_snell_installed_major)"
    printf '%s' "${m:-6}"
}

# 把用户输入规范化成大版本号（接受 5 / v5 / 5.0.1 / v5.0.1）
ocp_snell_major_of() {
    local v="${1:-}"
    v="${v#v}"
    case "$v" in
        4|4.*) printf '4' ;;
        5|5.*) printf '5' ;;
        6|6.*) printf '6' ;;
        *)     return 1 ;;
    esac
}

# 节点名带上实际大版本，避免装了 v5 却显示 "Snell v6" 误导用户。
# 未安装时用默认版本号，保持菜单可读。
ocp_snell_name() {
    local major
    major="$(ocp_snell_installed_major)"
    printf 'Snell v%s' "${major:-$OC_SNELL_MAJOR}"
}

ocp_snell_dir() { oc_proto_dir snell; }

ocp_snell_cfg() { printf '%s/snell-server.conf' "$(ocp_snell_dir)"; }

ocp_snell_bin() { printf '%s/snell-server' "$OC_BIN_DIR"; }

ocp_snell_unit() { oc_unit_name snell; }

# 渲染/重生成前统一校验 PSK（OC-05）：非法字符会破坏 Surge 逗号参数表、Loon 引号、URI 与 YAML
ocp_snell_creds_ok() { oc_cred_ok snell psk "$(db_get snell psk "")"; }

# 端口校验统一委托 lib/net.sh 的 _net_port_num（唯一权威实现，含去前导零）
ocp_snell_port_ok() { _net_port_num "${1:-}" >/dev/null; }

# 端口协商：统一走 oc_port_negotiate（OC-11/OC-14）。占用检测按版本区分：
#   v5 是 QUIC 代理，启动时会明确要求"TCP 与 UDP 入站都要放行"，两个协议都要查；
#   v4/v6 只走 TCP。少查一侧会导致装完起不来或悄悄不通。
ocp_snell_ask_port() {
    local major="${1:-$OC_SNELL_MAJOR}" protos="tcp" prompt
    [[ "$major" == "5" ]] && protos="tcp,udp"
    if [[ "$major" == "5" ]]; then
        prompt="Snell v5 监听端口（TCP+UDP）"
    else
        prompt="Snell v${major} 监听端口（TCP）"
    fi
    oc_port_negotiate snell "$protos" --prompt "$prompt"
}

# 选择要安装/切换的 Snell 大版本。
# 优先级：--snell-version 参数 > 已装版本（重装沿用）> 交互 > 默认 v6。
# 交互时把当前架构不支持的版本直接排除，避免选了才发现下不了。
ocp_snell_choose_major() {
    local asked="${OC_ARG_SNELL_MAJOR:-}" installed avail=""
    if [[ -n "$asked" ]]; then
        # 注意：不能写成 `ocp_snell_major_of "$asked" || { ... }`——这个函数是"打印版本号"
        # 的取值函数，裸调用会把 "5" 直接漏进本函数的 stdout，调用方 $(...) 拿到 "55"，
        # 于是 release 表查不到、回落到默认 v6（用户选了 5 却装成 v6 的事故）。
        local m
        m="$(ocp_snell_major_of "$asked")" || {
            oc_err "不支持的 Snell 版本：$asked（可选 4、5 或 6）"
            return 1
        }
        ocp_snell_version_supported "$m" || {
            oc_err "Snell v$m 在 ${OC_ARCH} 上没有官方构建"
            return 1
        }
        printf '%s' "$m"
        return 0
    fi
    installed="$(ocp_snell_installed_major)"
    if [[ -n "$installed" ]]; then
        printf '%s' "$installed"
        return 0
    fi
    if [[ "$OC_YES" == "1" ]]; then
        printf '%s' "$OC_SNELL_MAJOR"
        return 0
    fi
    # 交互：只列出当前架构能装的
    [[ "$(ocp_snell_version_supported 6 && echo y)" == "y" ]] && avail+="6 "
    [[ "$(ocp_snell_version_supported 5 && echo y)" == "y" ]] && avail+="5 "
    [[ "$(ocp_snell_version_supported 4 && echo y)" == "y" ]] && avail+="4 "
    local sel
    sel="$(oc_ask "Snell 大版本（6=纯 TCP 抗探测强；5=QUIC 需 TCP+UDP；4=老版本，只有 TCP，老客户端只认到 v4/v5）[可选：${avail}]" "$OC_SNELL_MAJOR")"
    local m
    m="$(ocp_snell_major_of "$sel")" || {
        oc_err "无效版本：$sel（可选 4、5 或 6）"
        return 1
    }
    ocp_snell_version_supported "$m" || {
        oc_err "Snell v$m 在 ${OC_ARCH} 上没有官方构建"
        return 1
    }
    printf '%s' "$m"
}

# PSK：重装沿用状态库旧值（客户端不用重新导入），只有坏值才重新生成
ocp_snell_psk() {
    local psk
    psk="$(db_get snell psk "")"
    if oc_cred_ok snell psk "$psk" 2>/dev/null; then
        printf '%s' "$psk"
        return 0
    fi
    psk="$(os_random_token 20)"
    [[ ${#psk} -ge 16 ]] || return 1
    printf '%s' "$psk"
}

# DNS 解析偏好（Surge 手册 policies/snell.html 的可选值：default / prefer-ipv4 /
# prefer-ipv6 / ipv4-only / ipv6-only）。服务器 IPv6 出口不通时，Snell 解析目标域名
# 若优先拿到 AAAA 会白等一个连接超时，写成 ipv4-only 能明显改善首包延迟。
ocp_snell_dns_valid() {
    case "${1:-}" in
        default|prefer-ipv4|prefer-ipv6|ipv4-only|ipv6-only) return 0 ;;
        *) return 1 ;;
    esac
}

ocp_snell_dns() {
    local v
    v="$(db_get snell dns default)"
    ocp_snell_dns_valid "$v" || v="default"
    printf '%s' "$v"
}

# 写配置：600；先写临时文件再原子替换，中断不会留下半截配置
# 写配置。v5 与 v6 的配置键不同：
#   v6：mode(default|unshaped|unsafe-raw) 取代了 obfs，二进制里没有 obfs 键；
#   v5：仍支持 obfs(http|tls)，没有 mode 键（写了也被忽略）。
# 所以按版本分别生成，不写对方不认识的键。
ocp_snell_write_config() {
    local port="$1" psk="$2" major="${3:-$OC_SNELL_MAJOR}" obfs="${4:-off}" obfs_host="${5:-}"
    local dns="${6:-default}" dir cfg tmp
    dir="$(ocp_snell_dir)"
    cfg="$(ocp_snell_cfg)"
    mkdir -p "$dir" || {
        oc_err "创建目录失败：$dir"
        return 1
    }
    chmod 700 "$dir" 2>/dev/null || true
    tmp="${cfg}.tmp.$$"
    {
        printf '# OneClick 生成（Snell v%s）；改动后执行 oneclick --regen snell 让服务重载\n' "$major"
        printf '[snell-server]\n'
        if [[ "$major" == "4" || "$major" == "5" ]]; then
            # 只有 v6 的 listen 认 "0.0.0.0:p,[::]:p" 这种多地址写法；
            # v4.1.1 与 v5.0.1 都会直接 "Invalid listen address" 起不来
            # （v4 的 ipv6 = true 也不生效）。老版本统一只绑 IPv4。
            printf 'listen = 0.0.0.0:%s\n' "$port"
        elif oc_ipv6_ready; then
            printf 'listen = 0.0.0.0:%s,[::]:%s\n' "$port" "$port"
        else
            printf 'listen = 0.0.0.0:%s\n' "$port"
        fi
        printf 'psk = %s\n' "$psk"
        if [[ "$major" == "5" || "$major" == "4" ]]; then
            # v4/v5 都支持 obfs，没有 mode 键
            if [[ "$obfs" == "http" || "$obfs" == "tls" ]]; then
                printf 'obfs = %s\n' "$obfs"
                [[ -n "$obfs_host" ]] && printf 'obfs-host = %s\n' "$obfs_host"
            fi
            # dns-ip-preference 是 v5 才引入的键，v4 不写
            [[ "$major" == "5" ]] && printf "dns-ip-preference = %s\n" "$dns"
        else
            printf "mode = default\n"
            printf "dns-ip-preference = %s\n" "$dns"
        fi
        printf '# ipv6 = false\n'
    } > "$tmp" || {
        rm -f -- "$tmp"
        oc_err "写入配置失败：$cfg"
        return 1
    }
    oc_commit_secret "$tmp" "$cfg" || { oc_err "替换配置失败：$cfg"; return 1; }
}

# 从已有配置里读监听端口（重装/改端口时用来撤掉旧端口规则，避免规则越积越多）
ocp_snell_cfg_port() {
    local cfg="$1"
    [[ -f "$cfg" ]] || return 0
    # listen 可能是 "0.0.0.0:p" 或 "0.0.0.0:p,[::]:p"（双栈）：取第一个端点的端口。
    sed -n 's/^[[:space:]]*listen[[:space:]]*=[[:space:]]*[^,]*:\([0-9][0-9]*\).*/\1/p' "$cfg" | head -n1
}

# ---------- SPEC §10 契约函数 ----------

proto_snell_meta() {
    local major
    major="$(ocp_snell_db_major)"
    printf 'title=%s\n' "$(ocp_snell_name)"
    case "$major" in
        4) printf 'desc=Snell v4 单端口 TCP（老版本，支持 obfs，仅 IPv4 监听；Loon 等老客户端只认到 v4/v5）\n' ;;
        5) printf 'desc=Snell v5 QUIC，需 TCP+UDP 入站，支持 obfs 与 armv7l（仅 IPv4 监听）\n' ;;
        *) printf 'desc=Snell v6 单端口 TCP，抗主动探测强；v6 用 mode 取代 obfs\n' ;;
    esac
    printf 'port=%s\n' "$(db_get snell port "")"
    # v5 是 QUIC，TCP+UDP 都要；菜单改端口靠这个字段决定查几侧占用
    [[ "$major" == "5" ]] && printf 'udp=yes\n' || printf 'udp=no\n'
    printf 'cert=no\n'
}

proto_snell_install() {
    local unit bin cfg port psk ver arch asset cur major release dns prev_major=""
    local -a kv=()
    oc_require_root
    [[ -n "${OC_ARCH:-}" ]] || os_detect
    # 1. 判重：以 installed 登记为准，只有残留配置视为上次未完成
    oc_install_guard snell Snell \
        --yes-msg "Snell 已安装；非交互模式不覆盖，请先卸载（oneclick --uninstall snell --yes）" || return 0
    # 0. 选版本：--snell-version > 已装版本（重装沿用）> 交互 > 默认 v6
    prev_major="$(ocp_snell_installed_major)"
    major="$(ocp_snell_choose_major)" || return 1
    release="${OC_SNELL_RELEASE[$major]:-$OC_SNELL_VER}"
    [[ -n "$prev_major" && "$prev_major" != "$major" ]] && oc_warn "将从 v${prev_major} 切换到 v${major}（配置文件与客户端参数都会相应改变）"
    oc_title "安装 Snell v${major}"
    # 2. 残留清理与端口：先清上次中断留下的 unit（否则它自己的监听会被当成别人占用），
    #    再判端口，最后才下载，避免白下 10MB 才发现端口不可用。
    unit="$(ocp_snell_unit)"
    if ! db_has snell && [[ "$(svc_status "$unit")" != "not-found" ]]; then
        oc_warn "发现上次安装残留的 systemd 单元 $unit，先清理"; svc_remove "$unit"
    fi
    port="$(ocp_snell_ask_port "$major")" || return 1
    # 3. 依赖：Snell 是 zip 包，base 里的 unzip 已够用（dl_unzip 还会兜底安装）
    os_dep_install base || oc_die "基础依赖安装失败，无法继续"
    arch="$(ocp_snell_dl_arch "${OC_ARCH:-}" "$major")" || return 1
    bin="$(ocp_snell_bin)"
    ver=""
    # 已装同主版本的二进制就复用；主版本不符（如上游脚本装的 v4）必须覆盖，否则配置键会打架。
    if [[ -x "$bin" ]]; then
        # snell-server 把版本打到 stderr（[server_main] <NOTIFY> ...），必须合流才能读到；
        # 输出形如 "2026-11-09 00:02:34.504121 ... snell-server v6.0.0"，只认 v 前缀版本号。
        cur="$("$bin" --version 2>&1 | head -n1 || true)"
        cur="$(printf '%s' "$cur" | grep -oE 'v[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1)"
        cur="${cur#v}"
        if [[ "${cur%%.*}" == "$major" ]]; then
            ver="$cur"; oc_ok "复用已安装的 snell-server ${cur}：$bin"
        elif [[ -n "$cur" ]]; then
            oc_warn "已有 snell-server ${cur} 与所选大版本 v${major} 不符，将覆盖为 v${release}"
        fi
    fi
    if [[ -z "$ver" ]]; then
        asset="snell-server-v${release}-linux-${arch}.zip"
        oc_info "下载 Snell v${release}（linux-${arch}）..."
        # 静态表兜底：dl.nssurge.com 不提供校验文件或 API，只能对代码内置版本做哈希校验。
        if ! oc_dl_fetch_extract "$bin" "https://dl.nssurge.com/snell/${asset}" "$asset" \
                none "${OC_SNELL_SHA256[$asset]:-}" "" zip snell-server oneclick-snell-dl \
                "压缩包内未找到 snell-server"; then
            oc_die "Snell 下载或校验失败（dl.nssurge.com 可能限流或不可达）；可稍后重试或手动放到 $bin"
        fi
        # 不直接判死：静态 Go 二进制正常都能跑，真跑不起来时下面启动校验会带日志报错，更好排查。
        "$bin" --version >/dev/null 2>&1 || oc_warn "snell-server 版本自检失败（继续，启动阶段会暴露真实原因）"
        ver="$release"; oc_ok "snell-server v${ver} 已安装：$bin"
    fi
    # 4. 凭据
    psk="$(ocp_snell_psk)" || oc_die "生成 PSK 失败（os_random_token / openssl 不可用？）"
    [[ -n "$psk" ]] || oc_die "PSK 为空，已中止"
    # 5. 配置（600）：--snell-dns 优先；否则沿用已装值，都没写就 default（Surge 官方默认）
    if [[ -n "${OC_ARG_SNELL_DNS:-}" ]]; then
        ocp_snell_dns_valid "$OC_ARG_SNELL_DNS" || oc_die "--snell-dns 只能是 default / prefer-ipv4 / prefer-ipv6 / ipv4-only / ipv6-only（收到：$OC_ARG_SNELL_DNS）"
        dns="$OC_ARG_SNELL_DNS"
    else dns="$(ocp_snell_dns)"; fi
    cfg="$(ocp_snell_cfg)"
    ocp_snell_write_config "$port" "$psk" "$major" \
        "$(db_get snell obfs "off")" "$(db_get snell obfs_host "")" "$dns" || oc_die "写入 Snell 配置失败"
    oc_ok "配置已写入：$cfg"
    # 6. systemd：重装先 stop（oc_service_cycle start），否则 svc_start 空操作、继续跑旧配置
    svc_create "$unit" "$bin -c $cfg" "OneClick Snell v${major} (snell-server)"
    oc_install_start_unit "$unit" "Snell" "安装中止（配置保留在 $cfg，修正后可用 oneclick --regen snell 重试）" 2
    # 8. 状态库：一次批量写全（单次加锁 + 单次 jq），最后才 mark_installed
    kv=(port "$port" psk "$psk" major "$major")
    if [[ "$major" == "5" ]]; then kv+=(obfs "$(db_get snell obfs "off")"); else kv+=(mode "default"); fi
    kv+=(dns "$dns" version "$ver" created "$(os_now)")
    db_set_many snell "${kv[@]}"
    db_mark_installed snell
    oc_save_public_ip
    # 9. 收尾
    oc_hr
    oc_ok "Snell v${major} 安装完成"
    oc_kv "服务单元" "$unit"
    oc_kv "配置文件" "$cfg"
    oc_kv "监听端口" "${port}/tcp"
    oc_kv "PSK" "$psk"
    oc_kv "协议版本" "v${major}（$( [[ "$major" == "5" ]] && printf "QUIC，TCP+UDP" || printf "TCP" )）"
    oc_kv "服务状态" "$(proto_snell_status | head -n1)"
    oc_hr
    share_print_info snell || oc_warn "暂时取不到公网 IP，稍后可用 oneclick --link snell 查看"
}

proto_snell_uninstall() {
    local label="Snell" major=""
    # 文案别写死 v6：v4/v5 也走这里，写死会让人以为装的是 v6
    if db_has snell; then
        major="$(ocp_snell_db_major 2>/dev/null || true)"
    fi
    [[ -n "$major" ]] && label="Snell v$major"
    # 默认保留二进制：它可能被面板/其它脚本复用（--bin-prompt 默认 n）；
    # 需要清理时交互里选 y，或用 --purge 走彻底卸载。
    proto_uninstall_std snell "$label" \
        --bins "$(ocp_snell_bin)" \
        --bin-prompt "同时删除 snell-server 二进制 $(ocp_snell_bin) ？" \
        --bin-warn "检测到其他 systemd 服务仍引用 $(ocp_snell_bin)（可能是你原有的 Snell 服务），保留不删" \
        --done "${label} 已卸载"
}

# 升级 / 切换 snell-server 版本。
# dl.nssurge.com 没有版本索引，所以"最新版"无从查询——但支持切大版本：
# 不给版本时用当前大版本的钉死发行版；给 --kernel-version 可升到指定发行版，
# 给 --snell-version 4|5|6 可整体切换大版本（配置键与客户端参数会随之改变）。
# 换版本后配置必须按新版本重写；重启失败时二进制与配置一起回滚到旧版本格式。
proto_snell_upgrade() {
    local bin cfg unit cur major prev_major target_ver release asset tmp bak now
    local arg="${1:-}"
    local -a kv=()
    oc_require_root
    [[ -n "${OC_ARCH:-}" ]] || os_detect
    if ! db_is_installed snell; then
        oc_err "Snell 未安装；请用 --install snell"
        return 1
    fi
    bin="$(ocp_snell_bin)"
    cfg="$(ocp_snell_cfg)"
    unit="$(ocp_snell_unit)"
    local was_active=0
    svc_is_active "$unit" && was_active=1
    cur="$(oc_bin_version "$bin" || true)"
    prev_major="$(ocp_snell_db_major)"

    # 目标版本：显式指定 > 当前大版本的发行版
    if [[ -n "$arg" ]]; then
        target_ver="$arg"
    else
        target_ver="${OC_SNELL_RELEASE[$prev_major]:-}"
    fi
    if [[ -z "$target_ver" ]]; then
        oc_warn "dl.nssurge.com 不提供版本列表，无法自动查询最新版"
        oc_info "当前版本：${cur:-未知}；已知发行版：v5→${OC_SNELL_RELEASE[5]}  v6→${OC_SNELL_RELEASE[6]}"
        oc_info "升级到指定版本：oneclick --upgrade snell --kernel-version <x.y.z>"
        oc_info "切换大版本：    oneclick --upgrade snell --snell-version 4|5|6"
        return 0
    fi

    # 版本号里可能带 v 前缀，统一去掉；同时推断目标大版本
    target_ver="${target_ver#v}"
    major="$(ocp_snell_major_of "$target_ver")" || { oc_err "无法识别版本 ${target_ver} 的大版本（应为 5.x 或 6.x）"; return 1; }
    ocp_snell_version_supported "$major" || { oc_err "Snell v${major} 在 ${OC_ARCH} 上没有官方构建"; return 1; }
    if [[ -n "$cur" && "$cur" == "$target_ver" && "$major" == "$prev_major" ]]; then
        oc_ok "snell-server 已是 ${cur}"; return 0
    fi
    oc_info "snell-server：${cur:-未知} → ${target_ver}（v${major}）"
    [[ "$major" != "$prev_major" ]] && oc_warn "大版本切换：配置键与客户端参数会相应改变（v5 用 obfs，v6 用 mode）"

    local dl_arch
    dl_arch="$(ocp_snell_dl_arch "${OC_ARCH:-}" "$major")" || return 1
    asset="snell-server-v${target_ver}-linux-${dl_arch}"
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/oneclick-snell-up.XXXXXX")" || return 1
    if ! oc_dl_fetch_extract "$tmp/snell-server" "https://dl.nssurge.com/snell/${asset}.zip" \
            "${asset}.zip" none "${OC_SNELL_SHA256[${asset}.zip]:-}" "" zip snell-server \
            oneclick-snell-dl "压缩包内未找到 snell-server"; then
        rm -rf "$tmp"; return 1
    fi
    if ! oc_bin_runnable "$tmp/snell-server"; then
        rm -rf "$tmp"; oc_err "下载的 snell-server 无法执行（版本不存在或架构不匹配）"; return 1
    fi

    bak="$(oc_upgrade_begin "$bin")" || { rm -rf "$tmp"; return 1; }
    if ! oc_upgrade_install "$tmp/snell-server" "$bin"; then
        rm -rf "$tmp"; oc_upgrade_rollback "$bak" "$bin"; return 1
    fi
    rm -rf "$tmp"

    local port psk
    port="$(db_get snell port "")"
    psk="$(db_get snell psk "")"
    if ! ocp_snell_write_config "$port" "$psk" "$major" \
            "$(db_get snell obfs "off")" "$(db_get snell obfs_host "")" "$(ocp_snell_dns)"; then
        oc_upgrade_rollback "$bak" "$bin"; oc_err "按新版本重写配置失败，已回滚"; return 1
    fi

    if ! oc_upgrade_service_restart "$unit" "$was_active"; then
        oc_err "新版本 snell-server 启动失败，正在回滚："; svc_logs "$unit" 20 >&2
        oc_upgrade_rollback "$bak" "$bin"
        # 配置也要回滚到旧版本格式
        ocp_snell_write_config "$port" "$psk" "$prev_major" \
            "$(db_get snell obfs "off")" "$(db_get snell obfs_host "")" "$(ocp_snell_dns)" >/dev/null 2>&1
        oc_upgrade_service_restart "$unit" "$was_active"
        oc_err "已回滚到 ${cur:-旧版本}"; return 1
    fi

    oc_upgrade_commit "$bak"
    kv=(version "$target_ver" major "$major")
    [[ "$major" == "6" ]] && kv+=(mode "default")
    db_set_many snell "${kv[@]}"
    now="$(oc_bin_version "$bin" || true)"
    _oc_upgrade_report "snell-server" "$cur" "$now"
    oc_ok "Snell 内核已升级并重启（v${major}）"
}

proto_snell_status() { proto_status_std snell; }

# 渲染公共装载（OC-11 二期）：已装/凭据校验 + 节点字段载入 N_* 全局
# 用法：ocp_snell_load host|ip
ocp_snell_load() {
    if ! db_has snell; then oc_err "Snell 未安装"; return 1; fi
    ocp_snell_creds_ok || return 1
    N_PORT="$(db_get snell port "")"; N_PSK="$(db_get snell psk "")"
    [[ -n "$N_PORT" && -n "$N_PSK" ]] || { oc_err "状态库缺少 port/psk，请重新安装"; return 1; }
    if [[ "${1:-ip}" == "host" ]]; then
        N_HOST="$(oc_server_host)" || { oc_err "取不到公网 IP，请检查网络或手动设置 settings.ip"; return 1; }
    else
        N_HOST="$(oc_server_ip)"
        [[ -n "$N_HOST" ]] || { oc_err "取不到公网 IP，请检查网络或手动设置 settings.ip"; return 1; }
    fi
    N_NAME="$(ocp_snell_name)"; N_MAJOR="$(ocp_snell_db_major)"
    N_OBFS="$(db_get snell obfs "off")"; N_OBFS_HOST="$(db_get snell obfs_host "")"
}

proto_snell_link() {
    ocp_snell_load host || return 1
    local q
    # 官方没有标准化 URI。PSK 直接放 userinfo（不 base64）。v6 带 mode；v4/v5 带 version 与可选 obfs。
    if [[ "$N_MAJOR" == "4" || "$N_MAJOR" == "5" ]]; then
        q="version=${N_MAJOR}"
        [[ "$N_OBFS" == "http" || "$N_OBFS" == "tls" ]] && q+="&obfs=${N_OBFS}"
    else
        q="version=6&mode=default"
    fi
    printf 'snell://%s@%s:%s?%s#%s\n' "$N_PSK" "$N_HOST" "$N_PORT" "$q" "${N_NAME// /%20}"
}

proto_snell_regen() {
    local unit bin cfg port psk major
    oc_require_root
    if ! db_has snell; then oc_err "Snell 未安装，无法重生成配置"; return 1; fi
    port="$(db_get snell port "")"
    psk="$(db_get snell psk "")"
    ocp_snell_port_ok "$port" || {
        oc_err "状态库里的端口不合法：${port:-空}（请重新安装）"
        return 1
    }
    oc_cred_ok snell psk "$psk" || {
        oc_err "状态库里的 PSK 不合法（需 16-255 字节且不含空白/引号/逗号/#/@ 等），请重新安装或先换凭据"
        return 1
    }
    bin="$(ocp_snell_bin)"
    [[ -x "$bin" ]] || {
        oc_err "缺少 $bin，请重新安装"
        return 1
    }

    cfg="$(ocp_snell_cfg)"
    major="$(ocp_snell_db_major)"
    ocp_snell_write_config "$port" "$psk" "$major" \
        "$(db_get snell obfs "off")" "$(db_get snell obfs_host "")" "$(ocp_snell_dns)" || {
        oc_err "写入配置失败：$cfg"
        return 1
    }

    # 单元文件可能被手工删掉（或从备份恢复的状态库）：regen 顺手重建，
    # 这样菜单里的"改端口/换凭据"在任何情况下都能生效。
    unit="$(ocp_snell_unit)"
    svc_create "$unit" "$bin -c $cfg" "OneClick Snell v${major} (snell-server)"
    oc_regen_restart "$unit" 2 || return 1

    oc_ok "配置已重生成并重启：$cfg"
    proto_snell_status | head -n1
    return 0
}

proto_snell_clash() {
    ocp_snell_load ip || return 1
    printf '  - name: "%s"\n' "$N_NAME"
    printf '    type: snell\n'
    printf '    server: "%s"\n' "$N_HOST"
    printf '    port: %s\n' "$N_PORT"
    printf '    psk: "%s"\n' "$N_PSK"
    printf '    version: %s\n' "$N_MAJOR"
    if [[ "$N_MAJOR" == "5" || "$N_MAJOR" == "4" ]]; then
        if [[ "$N_OBFS" == "http" || "$N_OBFS" == "tls" ]]; then
            printf '    obfs-opts:\n'
            printf '      mode: %s\n' "$N_OBFS"
            [[ -n "$N_OBFS_HOST" ]] && printf '      host: %s\n' "$N_OBFS_HOST"
        fi
        # v4 只有 TCP，不声明 UDP；v5 才有（写成 if 而不是 &&，避免 v4 返回 1 把批量渲染判成失败）
        if [[ "$N_MAJOR" == "5" ]]; then printf '    udp: true\n'; fi
    else
        # mihomo 支持 Snell v1-v6（v6 的 mode 可选，省略即 default，需与服务端一致）；v6 也可用 Surge 或 sing-box >= 1.14
        printf '  # mihomo 支持 Snell v1-v6（v6 的 mode 可选，省略即 default，需与服务端一致）；v6 也可用 Surge 或 sing-box >= 1.14\n'
        printf '    udp: true\n'
    fi
}

proto_snell_surge() {
    ocp_snell_load ip || return 1
    local line
    # v6 用 mode；v4/v5 用 obfs。reuse/ecn 是 Surge 侧优化项，对端不支持会自动忽略。
    if [[ "$N_MAJOR" == "5" || "$N_MAJOR" == "4" ]]; then
        line="$N_NAME = snell, $N_HOST, $N_PORT, psk=$N_PSK, version=$N_MAJOR"
        [[ "$N_OBFS" == "http" || "$N_OBFS" == "tls" ]] && line+=", obfs=$N_OBFS"
        [[ -n "$N_OBFS_HOST" && "$N_OBFS" != "off" ]] && line+=", obfs-host=$N_OBFS_HOST"
    else
        line="$N_NAME = snell, $N_HOST, $N_PORT, psk=$N_PSK, version=6, mode=default"
    fi
    line+=", reuse=true, tfo=true, ecn=true"
    printf '%s\n' "$line"
}

proto_snell_singbox() {
    ocp_snell_load ip || return 1
    # sing-box 的 snell outbound 只支持 v4/v6，不认 v5（实测 1.14.4：version=5 直接 "unsupported version: 5"）
    if [[ "$N_MAJOR" == "5" ]]; then
        _share_unsup "sing-box 不支持 Snell v5（仅支持 v4/v6）；请改用 Surge 或 Loon，或把节点切到 v4/v6"
        return 2
    fi
    # PSK 走环境变量传给 jq，不进 argv（同 OC-02 约定）
    OC_JQ_PSK="$N_PSK" jq -c -n \
        --argjson port "$N_PORT" --argjson ver "$N_MAJOR" --arg server "$N_HOST" --arg tag "$N_NAME" '
        {
            type: "snell",
            tag: $tag,
            server: $server,
            server_port: $port,
            version: $ver,
            psk: env.OC_JQ_PSK
        }
        + (if $ver == 6 then {mode: "default"} else {} end)'
}

# Loon 自 3.5.4(1017) 起支持 Snell v4/v5（官方文档 docs/Node，标题 Snell）：
#   名称 = Snell,服务器,端口,"PSK",version=5
# 本脚本只装 v5/v6，所以只有 v5 能渲染；v6 Loon 还没实现，必须报错而不是产出
# 一条起不来的节点。Loon 侧只实现了 obfs=http（没有 obfs-uri 之外的 tls 混淆）。
# Loon 自 3.5.4(1017) 起支持 Snell v4/v5（官方文档 docs/Node，标题 Snell）：
#   名称 = Snell,服务器,端口,"PSK",version=5
# v6 尚未实现，必须报不支持而不是产出起不来的节点；Loon 只实现 obfs=http。
proto_snell_loon() {
    ocp_snell_load ip || return 1
    if [[ "$N_MAJOR" != "4" && "$N_MAJOR" != "5" ]]; then
        _share_unsup "Loon 只支持 Snell v4/v5，不支持 v${N_MAJOR}；该节点请用 Surge"
        return 2
    fi
    local line
    line="$(oc_loon_name snell) = Snell,${N_HOST},${N_PORT},\"${N_PSK}\",version=${N_MAJOR}"
    case "$N_OBFS" in
        http)
            line+=",obfs=http"
            [[ -n "$N_OBFS_HOST" ]] && line+=",obfs-host=${N_OBFS_HOST}"
            ;;
        tls)
            _share_unsup "Loon 只实现了 Snell 的 http 混淆，tls 混淆无法渲染；请改用 Surge 或关掉混淆"
            return 2
            ;;
    esac
    # v4 只有 TCP，不声明 UDP；v5 才有 UDP 转发
    [[ "$N_MAJOR" == "5" ]] && line+=",udp=true"
    printf '%s\n' "$line"
}
