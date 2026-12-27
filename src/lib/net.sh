# lib/net.sh —— 公网 IP 探测 / 端口占用检查
#
# 本脚本不修改系统防火墙：不写 iptables/nftables/firewalld/ufw 规则，端口是否
# 可达由你自己的防火墙策略决定。唯一例外是 hysteria2 的端口跳跃——那由 hysteria
# 按其 listen 端口段自行安装/清理转发规则（见 src/proto/hysteria2.sh）。

# ===========================================================================
# 内部工具：公网 IP 校验 / 端口数字校验
# ===========================================================================

_net_is_ipv4() {
    local rest="$1" octet
    [[ "$rest" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    while [[ -n "$rest" ]]; do
        octet="${rest%%.*}"
        ((10#$octet <= 255)) || return 1
        [[ "$rest" == *.* ]] || break
        rest="${rest#*.}"
    done
    return 0
}

# 端口合法则规范化输出（去前导零），否则返回 1
_net_port_num() {
    local p="$1" n
    [[ "$p" =~ ^[0-9]{1,5}$ ]] || return 1
    n=$((10#$p))
    ((n >= 1 && n <= 65535)) || return 1
    printf '%s' "$n"
}

# ===========================================================================
# 公网 IPv4（多源兜底；全失败输出空，绝不 exit）
# ===========================================================================

net_primary_ip() {
    local ip url
    if ! command -v curl >/dev/null 2>&1; then
        oc_warn "缺少 curl，无法探测公网 IP"
        return 0
    fi
    for url in https://ip.sb https://ifconfig.me https://api.ipify.org https://4.ipw.cn; do
        ip="$(curl -4 -fsS --connect-timeout 5 --max-time 10 "$url" 2>/dev/null | tr -d '[:space:]')"
        if _net_is_ipv4 "$ip"; then
            printf '%s' "$ip"
            return 0
        fi
    done
    # 全部源失败时输出空串，由调用方决定是否提示（安装流程不能因此中断）
    return 0
}

# ===========================================================================
# 公网 IPv6（多源兜底；无 IPv6 出口时输出空）
# ===========================================================================

_net_is_ipv6() {
    local a="${1:-}"
    [[ -n "$a" ]] || return 1
    # 必须是含冒号的十六进制组；排除 IPv4 映射形式
    [[ "$a" == *:* ]] || return 1
    [[ "$a" =~ ^[0-9a-fA-F:]+$ ]] || return 1
    [[ "$a" != *::ffff:* ]]
}

# 公网 IPv6 地址。优先 db 缓存，其次多源探测。
# 探测失败返回空串——单栈机器上这是正常情况，不报错。
# 负缓存：探测失败也记 settings.ip6_probed_at（epoch 秒），TTL（默认 24h）内不再重试；
# 否则单栈机器每次 --sub/--link 都要串行试 3 个 v6 源（每个最多 10s）。--check-ip 清缓存强制重探。
net_ipv6() {
    local ip url now last ttl="${OC_IP6_TTL:-86400}"
    ip="$(db_get settings ip6 "")"
    if _net_is_ipv6 "$ip"; then
        printf '%s' "$ip"
        return 0
    fi
    now="$(date +%s 2>/dev/null || echo 0)"
    [[ "$now" =~ ^[0-9]+$ ]] || now=0
    last="$(db_get settings ip6_probed_at "")"
    if [[ "${OC_IP6_FORCE:-0}" != "1" && "$now" -gt 0 && "$last" =~ ^[0-9]+$ ]]; then
        if (( now >= last && now - last < ttl )); then
            return 0
        fi
    fi
    command -v curl >/dev/null 2>&1 || return 0
    for url in https://api6.ipify.org https://ipv6.icanhazip.com https://v6.ip.sb; do
        ip="$(curl -6 -fsS --connect-timeout 5 --max-time 10 "$url" 2>/dev/null | tr -d '[:space:]')"
        if _net_is_ipv6 "$ip"; then
            # 探测成功就落缓存：订阅渲染每种格式都会调 share_ip_list，
            # 不缓存 then 每次都走一遍多源 curl，慢且容易触发服务限流。
            db_setting ip6 "$ip" >/dev/null 2>&1 || true
            [[ "$now" -gt 0 ]] && db_setting ip6_probed_at "$now" >/dev/null 2>&1 || true
            printf '%s' "$ip"
            return 0
        fi
    done
    # 失败同样记探测时间（负缓存）：TTL 内不再重试，--check-ip 删掉这两个键
    [[ "$now" -gt 0 ]] && db_setting ip6_probed_at "$now" >/dev/null 2>&1 || true
    return 0
}

# ===========================================================================
# 端口占用：ss -> netstat -> /proc（容器/精简系统最后兜底）
# ===========================================================================

_net_proc_port_in_use() {
    local port="$1" proto="$2" hex f
    hex="$(printf '%04X' "$port")" || return 1
    # 口径与上面的 ss -tan / netstat -tan 对齐：只要本地端口被任何套接字占着就算
    # 已占用，**不过滤 TCP 状态**。原来这里只认 $4 == "0A"（LISTEN），会把
    # TIME_WAIT / FIN_WAIT / ESTABLISHED 判成空闲，而 ss 分支判成占用——同一台机器
    # 换条探测路径结论就相反，装完 bind 立刻 EADDRINUSE。
    # /proc/net/udp{,6} 同理：任何以该端口为本地端口的条目都算占用。
    if [[ "$proto" == "udp" ]]; then
        for f in /proc/net/udp /proc/net/udp6; do
            [[ -r "$f" ]] || continue
            if awk -v h=":$hex" 'NR > 1 && index(toupper($2), h) { f = 1 } END { exit !f }' "$f"; then
                return 0
            fi
        done
    else
        for f in /proc/net/tcp /proc/net/tcp6; do
            [[ -r "$f" ]] || continue
            if awk -v h=":$hex" 'NR > 1 && index(toupper($2), h) { f = 1 } END { exit !f }' "$f"; then
                return 0
            fi
        done
    fi
    return 1
}

# net_port_in_use <port> <tcp|udp>
#   0 = 已占用（不可用）；1 = 空闲；2 = 参数非法（端口不是 1..65535 的数字）
# 非法端口必须报错并返回 2，不能像原来那样 return 1：return 1 的含义是"空闲"，
# 调用方（菜单改端口、各协议装前自检）会据此把 "abc"/"70000" 当成可用端口写进配置，
# 装完必然起不来。需要严格区分的调用方请判断 $? -eq 2。
net_port_in_use() {
    local port proto
    if ! port="$(_net_port_num "${1:-}")"; then
        oc_err "非法端口：${1:-<空>}（必须是 1..65535 的数字）"
        return 2
    fi
    proto="${2:-tcp}"
    if command -v ss >/dev/null 2>&1; then
        if [[ "$proto" == "udp" ]]; then
            ss -lun 2>/dev/null | awk -v p=":$port" '$4 ~ (p "$") { f = 1 } END { exit !f }'
        else
            # -tan 而不是 -ltn：TIME_WAIT / FIN_WAIT 这类非监听套接字同样会让 bind 失败，
            # 只看 LISTEN 会把这种端口当空闲，安装后立刻 EADDRINUSE。
            ss -tan 2>/dev/null | awk -v p=":$port" '$4 ~ (p "$") { f = 1 } END { exit !f }'
        fi
        return
    fi
    if command -v netstat >/dev/null 2>&1; then
        if [[ "$proto" == "udp" ]]; then
            netstat -lnu 2>/dev/null | awk -v p=":$port" '$4 ~ (p "$") { f = 1 } END { exit !f }'
        else
            netstat -tan 2>/dev/null | awk -v p=":$port" '$4 ~ (p "$") { f = 1 } END { exit !f }'
        fi
        return
    fi
    _net_proc_port_in_use "$port" "$proto"
}

# net_port_random：在 OC_PORT_MIN..OC_PORT_MAX 内随机挑一个 tcp/udp 都空闲的端口
# 内核临时端口段（Linux 出站连接会从这里随机占端口）。随机挑监听端口时必须避开，
# 否则服务 bind 时可能正好撞上别人正在用的临时端口——表现为"装完随机起不来"，
# 而且这种失败不可复现。读不到（macOS / 受限容器）就输出空，调用方跳过排除。
_net_ephemeral_range() {
    local low high
    [[ -r /proc/sys/net/ipv4/ip_local_port_range ]] || return 0
    read -r low high < /proc/sys/net/ipv4/ip_local_port_range 2>/dev/null || return 0
    [[ "$low" =~ ^[0-9]+$ && "$high" =~ ^[0-9]+$ ]] || return 0
    printf '%s %s' "$low" "$high"
}

net_port_random() {
    local min="${OC_PORT_MIN:-20000}" max="${OC_PORT_MAX:-60000}"
    local i p span low high attempt
    # 区间必须先校验：非数字会让 $(( )) 直接语法错误，越界 / MIN>MAX 会算出
    # 负 span 或 0/65536 这种根本 bind 不了的端口，然后一路"成功"返回。
    if [[ ! "$min" =~ ^[0-9]+$ || ! "$max" =~ ^[0-9]+$ ]]; then
        oc_err "端口区间非法：OC_PORT_MIN=$min OC_PORT_MAX=$max（必须都是数字）"
        return 1
    fi
    min=$((10#$min)); max=$((10#$max))
    if (( min < 1 || max > 65535 || min > max )); then
        oc_err "端口区间非法：OC_PORT_MIN=$min OC_PORT_MAX=$max（要求 1 <= MIN <= MAX <= 65535）"
        return 1
    fi
    span=$((max - min + 1))
    read -r low high <<< "$(_net_ephemeral_range)"
    # 两轮：第一轮避开临时端口段，第二轮（回退）不再排除——端口区间被临时段整段
    # 覆盖的机器上宁可冒小概率冲突，也不能直接报"找不到端口"。
    for attempt in 1 2; do
        for ((i = 0; i < 50; i++)); do
            p=$(( (RANDOM * 32768 + RANDOM) % span + min ))
            if [[ "$attempt" -eq 1 && -n "$low" && "$p" -ge "$low" && "$p" -le "$high" ]]; then
                continue
            fi
            if ! net_port_in_use "$p" tcp && ! net_port_in_use "$p" udp; then
                printf '%s' "$p"
                return 0
            fi
        done
    done
    return 1
}

# net_port_pick <start_hint> <tcp|udp>：从 hint 起找空闲端口（先向上，再回头扫 1024+）
# 每个候选都 spawn 一次 ss+awk，最坏情况逐端口扫 6.5 万次会拖死安装；
# 封顶 500 个候选，正常机器第一个就命中，极端情况宁可让调用方报错。
# 注：n 是两轮共用的候选预算，不是死代码——第一轮在 p > 65535 时会提前结束
# （hint 靠近 65535 时第一轮扫不满 500 个），第二轮要接着用剩下的预算；
# 若第一轮已经用满 500，第二轮的 `n < 500` 才真正拦住它。删掉会退化成无上限扫描。
net_port_pick() {
    local start proto p n=0
    start="$(_net_port_num "${1:-8443}")" || start=8443
    proto="${2:-tcp}"
    for ((p = start; p <= 65535 && n < 500; p++, n++)); do
        if ! net_port_in_use "$p" "$proto"; then
            printf '%s' "$p"
            return 0
        fi
    done
    for ((p = 1024; p < start && n < 500; p++, n++)); do
        if ! net_port_in_use "$p" "$proto"; then
            printf '%s' "$p"
            return 0
        fi
    done
    # 一个都找不到属于极端情况：输出空，由调用方报错
    return 1
}

# net.ipv6.bindv6only：0 = 绑 :: 同时接管 IPv4（双栈）；1 = :: 只管 IPv6。
# 读不到（内核没开 IPv6 / 没有 /proc / 值不是 0/1）时返回 1 表示"未知"。
_net_bindv6only() {
    local v
    [[ -r /proc/sys/net/ipv6/bindv6only ]] || return 1
    read -r v < /proc/sys/net/ipv6/bindv6only 2>/dev/null || return 1
    [[ "$v" =~ ^[01]$ ]] || return 1
    printf '%s' "$v"
    return 0
}

# IPv6 栈可用性：有栈才敢绑 ::（Linux 下绑 :: 默认双栈，IPv4 连接也能进来）。
# 这里只回答"有没有 IPv6 栈"，**不**看 net.ipv6.bindv6only：bindv6only=1 时仍然可以同时
# 写 0.0.0.0 与 [::] 两条监听（snell 就是这么做的，见 proto/snell.sh 的 listen 行），只有
# "只能写一个监听地址"的配置才需要为它退回 v4，那个判断放在 oc_listen_host / oc_listen_addr。
oc_ipv6_ready() {
    if [[ -r /proc/net/if_inet6 && -s /proc/net/if_inet6 ]]; then
        return 0
    fi
    if command -v ip >/dev/null 2>&1 && ip -6 addr show 2>/dev/null | grep -q 'inet6 '; then
        return 0
    fi
    return 1
}

# 单监听地址的兜底：bindv6only=1 时绑 :: 不接管 IPv4，只绑 :: 会让所有 IPv4 客户端连不上，
# 所以这种机器退回 0.0.0.0（IPv6 客户端会连不上，但 IPv4 是绝大多数）；sysctl 读不到
# （未知）时维持原来的双栈假设。
# 调用方都是 `$(oc_listen_host)` 这种子壳，变量守卫跨不过去，所以每次调用都会提示一次；
# 一次安装/重生成最多 2~3 条，不做去重。
_net_v6only_warn() {
    oc_warn "net.ipv6.bindv6only=1：绑定 :: 不会接管 IPv4，已退回 0.0.0.0（仅 IPv4 可连）；要双栈请把该 sysctl 设为 0"
}

# 监听主机：有 IPv6 栈且 bindv6only != 1 用 "::"（双栈），否则 "0.0.0.0"
oc_listen_host() {
    if oc_ipv6_ready; then
        if [[ "$(_net_bindv6only)" == "1" ]]; then
            _net_v6only_warn
            printf '0.0.0.0'
            return 0
        fi
        printf '::'
    else
        printf '0.0.0.0'
    fi
}

# 监听地址:端口：有 IPv6 栈且 bindv6only != 1 用 "[::]:port"，否则 "0.0.0.0:port"
oc_listen_addr() {
    local port="$1"
    if oc_ipv6_ready; then
        if [[ "$(_net_bindv6only)" == "1" ]]; then
            _net_v6only_warn
            printf '0.0.0.0:%s' "$port"
            return 0
        fi
        printf '[::]:%s' "$port"
    else
        printf '0.0.0.0:%s' "$port"
    fi
}
