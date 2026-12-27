#!/usr/bin/env bash
# lib/svc.sh —— systemd 单后端封装

svc_unit_path() { printf '%s/%s.service' "$OC_UNIT_DIR" "$1"; }

# svc_create <unit> <ExecStart> <Description> [额外 Service 行...]
# 每个额外参数独占一行。曾经用 extra="$*" 拼成一行，传多个参数时
# 全部挤进同一个指令里（如 Environment=... CapabilityBoundingSet=...），
# systemd 报 "Invalid environment assignment" 并整行忽略，沙箱静默失效。
#
# 模板里的键（Type/User/ExecStart/Restart/RestartSec/LimitNOFILE）如果调用方也给了，
# 模板那行就不写：systemd 对重复键取最后一条，写两遍能跑，但读 unit 时看不出
# 哪条生效（mieru 曾同时出现 RestartSec=3 和 RestartSec=30）。
svc_create() {
    local unit="$1" exec="$2" desc="$3"; shift 3
    local path line key keep
    local -a extra_keys=() tmpl=() shown=()
    path="$(svc_unit_path "$unit")"
    for line in "$@"; do
        [[ "$line" == *=* ]] && extra_keys+=("${line%%=*}")
    done
    tmpl=(
        "Type=simple"
        "User=root"
        "ExecStart=$exec"
        "Restart=on-failure"
        "RestartSec=3"
        # 32767 对高并发代理（Hysteria2/ShadowTLS 双进程 + 大量 UDP 会话）偏低，
        # 容易过早 EMFILE；systemd 默认 HardLimit 是 524288，这里取 1048576（需 systemd 放宽
        # 上限时由 systemd 自行截断），调用方仍可用额外参数覆盖本键。
        "LimitNOFILE=1048576"
    )
    for line in "${tmpl[@]}"; do
        keep=1
        for key in "${extra_keys[@]}"; do
            [[ "$key" == "${line%%=*}" ]] && { keep=0; break; }
        done
        [[ "$keep" == 1 ]] && shown+=("$line")
    done
    {
        cat <<EOF
[Unit]
Description=$desc
After=network-online.target
Wants=network-online.target

[Service]
EOF
        for line in "${shown[@]}"; do
            printf '%s\n' "$line"
        done
        cat <<EOF
# 通用加固：六个内核都不需要写家目录/系统目录、加载内核模块、提权，也不需要
# 设备节点/改时钟/改 cgroup/读内核日志/实时调度。hysteria 的 CAP_NET_ADMIN 走 netlink
# 管 nft 规则，不受 ProtectKernelTunables/ProtectControlGroups 影响。
# 深度加固（ProtectSystem=strict、RestrictAddressFamilies 等）尚未在真机逐协议验证，
# 不在这里全局启用；逐协议验证清单见本文件末尾注释（OC §4.8）。
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
RestrictSUIDSGID=true
PrivateDevices=true
ProtectClock=true
ProtectControlGroups=true
ProtectKernelLogs=true
ProtectHostname=true
RestrictRealtime=true
EOF
        for line in "$@"; do
            printf '%s\n' "$line"
        done
        cat <<EOF

[Install]
WantedBy=multi-user.target
EOF
    } > "$path"
    chmod 644 "$path"
    # SELinux：enforcing 的 RHEL 上，新写的 unit 若上下文不对会拒绝加载。
    # 官方 get.hy2.sh 用 chcon 显式设上下文；restorecon 是更通用的等价做法，
    # 没有 SELinux 的系统上该命令不存在，直接跳过。
    if command -v restorecon >/dev/null 2>&1; then
        restorecon "$path" 2>/dev/null || true
    fi
    os_service_reload
}

svc_start()   { systemctl start "$1" >/dev/null 2>&1; }
svc_stop()    { systemctl stop "$1" >/dev/null 2>&1; }
svc_restart() { systemctl restart "$1" >/dev/null 2>&1; }
svc_enable()  { systemctl enable "$1" >/dev/null 2>&1; }
svc_disable() { systemctl disable "$1" >/dev/null 2>&1; }
# 清 systemd 的启动限流计数：unit 撞过 StartLimitBurst 之后 systemctl start/restart 会被
# 直接拒（start request repeated too quickly），必须先 reset-failed 才允许再试一次。
svc_reset_failed() { systemctl reset-failed "$1" >/dev/null 2>&1 || true; }

svc_is_active() { systemctl is-active --quiet "$1" 2>/dev/null; }

# oc_wait_active <unit> [tries] —— 等待服务进入 active（OC-22）。
# 先立即查一次，随后每 100ms 轮询一次（最多 tries 次，默认 20 → 约 2 秒上限）。
# 替代安装/重生成里的固定 sleep 1 + 一次判活：守护进程通常 50–150ms 就 active，
# 固定等 1 秒在 6 个协议 × (install + regen) 里线性累积。个别环境的 sleep 不认小数
# （busybox 等）时退回 1 秒粒度；慢启动内核在升级路径仍由 0.5/1/2/4 秒退避覆盖。
oc_wait_active() {
    local unit="$1" tries="${2:-20}" i
    svc_is_active "$unit" && return 0
    for ((i = 1; i <= tries; i++)); do
        sleep 0.1 2>/dev/null || sleep 1
        svc_is_active "$unit" && return 0
    done
    return 1
}

svc_status() {
    local unit="$1"
    if [[ ! -f "$(svc_unit_path "$unit")" ]]; then
        printf 'not-found'; return 0
    fi
    local s
    s="$(systemctl is-active "$unit" 2>/dev/null || true)"
    printf '%s' "${s:-inactive}"
}

# 停止 + 禁用 + 删 unit + 清理失败状态
svc_remove() {
    local unit="$1"
    svc_stop "$unit"
    svc_disable "$unit"
    rm -f "$(svc_unit_path "$unit")"
    os_service_reload
    svc_reset_failed "$unit"
}

svc_logs() {
    local unit="$1" lines="${2:-30}"
    journalctl -u "$unit" -n "$lines" --no-pager -o cat 2>/dev/null || true
}

# 二进制是否仍被"非 OneClick"的 systemd 单元引用（例如 x-ui 也用 /usr/local/bin/xray，
# 用户原有 snell-server.service 也用 /usr/local/bin/snell-server）。卸载时用它决定删不删。
svc_bin_referenced() {
    local bin="$1" f
    [[ -n "$bin" && -e "$bin" ]] || return 1
    for f in /etc/systemd/system/*.service /lib/systemd/system/*.service /usr/lib/systemd/system/*.service; do
        [[ -f "$f" ]] || continue
        case "$(basename -- "$f")" in oneclick-*) continue ;; esac
        grep -qF -- "$bin" "$f" 2>/dev/null && return 0
    done
    return 1
}


# ===========================================================================
# systemd 深度加固逐协议验证清单（OC §4.8，未在真机验证前不启用）
# ===========================================================================
# 规则：以下强加固项必须在 Debian 12 / Debian 13 / Ubuntu 22.04 / RHEL 9 上逐协议
# 实测「安装 → 重启 → 客户端连通 → 升级回滚 → 卸载清理」全过后才能进 svc_create：
#   1) ProtectSystem=strict（+ 需要的 ReadWritePaths=）
#   2) RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX（+ 协议特例）
#   3) PrivateUsers=true / MemoryDenyWriteExecute=true / SystemCallFilter=@system-service
#   4) 非 root 动态用户（DynamicUser=yes / 专用用户）+ AmbientCapabilities=CAP_NET_BIND_SERVICE
# 逐协议已知边界（实测前不要改）：
#   - vless_reality（xray）：不写盘；需读 /etc/oneclick 证书/配置与 /etc/resolv.conf。
#     候选：ProtectSystem=strict、RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX。
#   - hysteria2（hysteria）：端口跳跃用 CAP_NET_ADMIN 经 netlink 管 nft 规则，
#     RestrictAddressFamilies 必须含 AF_NETLINK；候选：ProtectSystem=strict（若需写
#     nft 状态则配 ReadWritePaths）；验证 nft 表创建/清理与 masquerade HTTPS。
#   - snell（snell-server）：不写盘；v4/v5 仅 IPv4 监听、v6 双栈，验证监听地址不被 namespace 影响。
#   - ss_rust（ssserver + shadow-tls）：均不写盘；ShadowTLS 需出站 TLS1.3，
#     AF_UNIX 用于 Go 解析器 nscd 兜底；验证 ShadowTLS 入口与 ssserver 双服务。
#   - anytls（sing-box）：不写盘，日志走 stderr；验证 check 与证书路径在 strict 下可读。
#   - mieru（mita）：写 /var/lib/mita（StateDirectory）与 /var/run/mita（RuntimeDirectory），
#     ExecStartPost 的启动脚本还会写 /etc/oneclick/mieru/start.log —— ProtectSystem=strict
#     下 /etc 只读，会写日志失败；启用前需把日志移到 /var/log/oneclick 或加
#     ReadWritePaths=/etc/oneclick/mieru，并在真机验证 ExecStartPost 与 UDS 权限。
