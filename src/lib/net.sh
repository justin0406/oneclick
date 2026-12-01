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
net_ipv6() {
    local ip url
    ip="$(db_get settings ip6 "")"
    if _net_is_ipv6 "$ip"; then
        printf '%s' "$ip"
        return 0
    fi
    command -v curl >/dev/null 2>&1 || return 0
    for url in https://api6.ipify.org https://ipv6.icanhazip.com https://v6.ip.sb; do
        ip="$(curl -6 -fsS --connect-timeout 5 --max-time 10 "$url" 2>/dev/null | tr -d '[:space:]')"
        if _net_is_ipv6 "$ip"; then
            # 探测成功就落缓存：订阅渲染每种格式都会调 share_ip_list，
            # 不缓存 then 每次都走一遍多源 curl，慢且容易触发服务限流。
            db_setting ip6 "$ip" >/dev/null 2>&1 || true
            printf '%s' "$ip"
            return 0
        fi
    done
    return 0
}

# ===========================================================================
# 端口占用：ss -> netstat -> /proc（容器/精简系统最后兜底）
# ===========================================================================

_net_proc_port_in_use() {
    local port="$1" proto="$2" hex f
    hex="$(printf '%04X' "$port")" || return 1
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
            if awk -v h=":$hex" 'NR > 1 && index(toupper($2), h) && $4 == "0A" { f = 1 } END { exit !f }' "$f"; then
                return 0
            fi
        done
    fi
    return 1
}

# net_port_in_use <port> <tcp|udp>：0 = 已占用
net_port_in_use() {
    local port proto
    port="$(_net_port_num "$1")" || return 1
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

# IPv6 栈可用性：有栈才敢绑 ::（Linux 下绑 :: 默认双栈，IPv4 连接也能进来）
oc_ipv6_ready() {
    [[ -r /proc/net/if_inet6 && -s /proc/net/if_inet6 ]] && return 0
    command -v ip >/dev/null 2>&1 && ip -6 addr show 2>/dev/null | grep -q 'inet6 ' && return 0
    return 1
}

# 监听主机：有 IPv6 栈用 "::"（双栈），否则 "0.0.0.0"
oc_listen_host() {
    if oc_ipv6_ready; then
        printf '::'
    else
        printf '0.0.0.0'
    fi
}

# 监听地址:端口：有 IPv6 栈用 "[::]:port"，否则 "0.0.0.0:port"
oc_listen_addr() {
    local port="$1"
    if oc_ipv6_ready; then
        printf '[::]:%s' "$port"
    else
        printf '0.0.0.0:%s' "$port"
    fi
}
