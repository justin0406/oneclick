#!/usr/bin/env bash
# shellcheck disable=SC2034  # 全局常量/参数表由后续拼接模块使用，单独检查本文件时看不到引用
# =============================================================================
# OneClick —— 一键多协议代理安装器
# 支持：VLESS-Reality（TCP/XHTTP）/ Hysteria2 / Snell v6 / SS-Rust(+ShadowTLS v3)
#       / AnyTLS / Mieru
# 仓库：https://github.com/justin0406/oneclick
# 说明：单用户设计。融合自 hysteria-install / Snell.sh / Shadowsocks-Rust /
#       jinqians menu / surge，署名与授权边界见 NOTICE.md。
# =============================================================================

umask 077

# 本脚本用到了 bash 4+ 的特性（declare -gA 关联数组、${var,,} 大小写转换），
# 在 bash 3.2（macOS 自带）上会以难懂的 unbound variable 崩掉，这里提前给明确提示。
if (( BASH_VERSINFO[0] < 4 )); then
    printf '[✗] 需要 bash 4.0 或更高版本（当前 %s）。\n' "${BASH_VERSION:-未知}" >&2
    printf '    Debian/Ubuntu 上请用 bash 运行本脚本；CentOS 7 需先安装 bash5。\n' >&2
    exit 1
fi

OC_VERSION="1.0.7"
OC_ROOT="${OC_ROOT:-/etc/oneclick}"
OC_DB="${OC_DB:-$OC_ROOT/db.json}"
OC_CERT_DIR="$OC_ROOT/certs"
OC_SUB_DIR="$OC_ROOT/sub"
# 日志目录只用于卸载清理（运行日志在 journald）；备份 tar.gz 输出目录
OC_LOG_DIR="${OC_LOG_DIR:-/var/log/oneclick}"
OC_BACKUP_DIR="${OC_BACKUP_DIR:-/root}"
# 内核放私有目录，不碰 /usr/local/bin；/usr/local/bin 只放一个入口（卸载时删除）
OC_BIN_ROOT="${OC_BIN_ROOT:-/opt/oneclick}"
OC_BIN_DIR="${OC_BIN_DIR:-$OC_BIN_ROOT/bin}"
OC_ENTRY_DIR="${OC_ENTRY_DIR:-/usr/local/bin}"
OC_ENTRY="$OC_ENTRY_DIR/oneclick"
OC_UNIT_DIR="${OC_UNIT_DIR:-/etc/systemd/system}"

OC_OS_ID=""
OC_OS_VER=""
OC_ARCH=""
OC_YES="${OC_YES:-0}"
OC_GH_PROXY="${OC_GH_PROXY:-}"
# 默认端口不再写死：新装协议从该区间随机挑空闲高位端口
OC_PORT_MIN="${OC_PORT_MIN:-20000}"
OC_PORT_MAX="${OC_PORT_MAX:-60000}"
# 自动更新：每次运行读取该地址的 OC_VERSION，比本地新则自动替换自身
OC_UPDATE_URL="${OC_UPDATE_URL:-https://raw.githubusercontent.com/justin0406/oneclick/main/dist/oneclick.sh}"
OC_NO_UPDATE="${OC_NO_UPDATE:-0}"

OC_ARG_PORT=""
OC_ARG_DOMAIN=""
OC_ARG_SNI=""
OC_ARG_METHOD=""
OC_ARG_CERT_MODE=""
OC_ARG_FORMAT=""
OC_ARG_VERSION=""
OC_ARG_SNELL_MAJOR=""
OC_ARG_SNELL_DNS=""
OC_ARG_TRANSPORT=""
OC_CLI_ACTION=""
OC_CLI_KEY=""
# 原始参数（自动更新后 exec 自身时复用）
OC_ARGV=()

# 协议注册表：key 用下划线（函数名可用），展示名与 unit 用连字符
OC_PROTOS=(vless_reality hysteria2 snell ss_rust anytls mieru)

declare -gA OC_PROTO_TITLE=(
    [vless_reality]="VLESS-Reality"
    [hysteria2]="Hysteria2"
    [snell]="Snell"
    [ss_rust]="SS-Rust"
    [anytls]="AnyTLS"
    [mieru]="Mieru"
)
declare -gA OC_PROTO_ORDER=(
    [vless_reality]=10
    [hysteria2]=20
    [snell]=30
    [ss_rust]=40
    [anytls]=50
    [mieru]=60
)

# 协议 key -> unit 名：vless_reality -> oneclick-vless-reality
oc_unit_name() { printf 'oneclick-%s' "${1//_/-}"; }
# 协议 key -> 配置目录：/etc/oneclick/vless_reality
oc_proto_dir() { printf '%s/%s' "$OC_ROOT" "$1"; }

# ===== src/lib/os.sh =====
# lib/os.sh —— 系统识别、包管理、随机数、通用小工具

# shellcheck disable=SC2034  # OC_OS_ID/OC_OS_VER/OC_ARCH 等为跨模块全局（status/各 proto 读取）
os_detect() {
    if [[ -f /etc/os-release ]]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        OC_OS_ID="${ID:-unknown}"
        OC_OS_VER="${VERSION_ID:-unknown}"
        # 衍生版（Anolis / openEuler / alinux / amzn …）的 ID 不在支持列表里，
        # 但会在 ID_LIKE 里写上游发行版；os_family 用它兜底。
        OC_OS_LIKE="${ID_LIKE:-}"
    elif [[ -f /etc/redhat-release ]]; then
        OC_OS_ID="centos"; OC_OS_VER="unknown"; OC_OS_LIKE=""
    else
        OC_OS_ID="unknown"; OC_OS_VER="unknown"; OC_OS_LIKE=""
    fi
    case "$(uname -m)" in
        x86_64|amd64)   OC_ARCH="amd64" ;;
        aarch64|arm64)  OC_ARCH="arm64" ;;
        armv7l|armv7*)  OC_ARCH="armv7l" ;;
        i386|i686)      OC_ARCH="i386" ;;
        *)              OC_ARCH="$(uname -m)" ;;
    esac
}

os_family() {
    local id
    # ID 优先、ID_LIKE 兜底：ID_LIKE 是空格分隔的上游发行版列表（如
    # "rhel centos fedora"），Anolis / openEuler / alinux / amzn 这类 RHEL
    # 衍生版只看 ID 会被判成 unknown，装依赖第一步就退出。
    # 支持列表保持不变：ID_LIKE 只能命中下面已列出的发行版，不放宽到未验证的。
    # 未加进列表的发行版（gentoo / arch / alpine 等）仍然返回 unknown。
    for id in "$OC_OS_ID" ${OC_OS_LIKE:-}; do
        case "$id" in
            debian|ubuntu|armbian|raspbian|linuxmint|pop) printf 'debian'; return 0 ;;
            centos|rhel|rocky|almalinux|fedora|ol)        printf 'rhel';   return 0 ;;
        esac
    done
    printf 'unknown'
}

os_pkg_has() {
    case "$(os_family)" in
        debian) dpkg -s "$1" >/dev/null 2>&1 ;;
        rhel)   rpm -q "$1" >/dev/null 2>&1 ;;
        *)      return 1 ;;
    esac
}

# 脚本内部用统一包名，安装时按发行族映射到真实包名。
# Debian 的 iproute2 / cron 在 RHEL 系叫 iproute / cronie；不映射会让
# "RHEL 9 compatible" 的承诺在第一步装依赖时就失败。
_os_pkg_name() {
    local p="$1"
    if [[ "$(os_family)" == "rhel" ]]; then
        case "$p" in
            iproute2) p="iproute" ;;
            cron)     p="cronie" ;;
        esac
    fi
    printf '%s' "$p"
}

os_pkg_install() {
    local -a need=() p
    for p in "$@"; do
        p="$(_os_pkg_name "$p")"
        os_pkg_has "$p" && continue
        need+=("$p")
    done
    [[ ${#need[@]} -eq 0 ]] && return 0
    oc_info "安装系统依赖：${need[*]}"
    case "$(os_family)" in
        debian)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -qq >/dev/null 2>&1 || oc_warn "apt-get update 失败，继续尝试安装"
            if ! apt-get install -y -qq "${need[@]}" >/dev/null 2>&1; then
                oc_err "依赖安装失败：${need[*]}"
                return 1
            fi
            ;;
        rhel)
            if command -v dnf >/dev/null 2>&1; then
                dnf install -y -q "${need[@]}" >/dev/null 2>&1 || { oc_err "dnf 安装失败"; return 1; }
            else
                yum install -y -q "${need[@]}" >/dev/null 2>&1 || { oc_err "yum 安装失败"; return 1; }
            fi
            ;;
        *)
            oc_err "不支持的发行版：$OC_OS_ID，请手动安装：${need[*]}"
            return 1
            ;;
    esac
    return 0
}

# os_dep_install <feature...>；feature: base qr cert acme
os_dep_install() {
    local -a want=() f
    for f in "$@"; do
        case "$f" in
            base) want+=(curl tar jq openssl ca-certificates unzip iproute2) ;;
            qr)   want+=(qrencode) ;;
            cert) want+=(openssl) ;;
            acme) want+=(socat cron) ;;
            *)    oc_warn "未知依赖项：$f" ;;
        esac
    done
    [ ${#want[@]} -eq 0 ] && return 0
    os_pkg_install "${want[@]}"
}

os_service_reload() { systemctl daemon-reload >/dev/null 2>&1 || true; }

# 本脚本只用 systemd 管服务。容器/LXC/WSL 里没有 systemd 时，
# 以前会一路装完 unit、二进制、证书，最后服务起不来；这里提前拒绝。
oc_require_systemd() {
    [[ -d /run/systemd/system ]] && return 0
    if command -v systemctl >/dev/null 2>&1 && systemctl list-units >/dev/null 2>&1; then
        return 0
    fi
    oc_die "未检测到运行中的 systemd（容器 / LXC / WSL？）。
  本脚本通过 systemd 管理服务，请换到带 systemd 的系统运行。
  若只想清理旧安装，可用 oneclick --purge"
}

os_random_token() {
    local len="${1:-16}" out=""
    out="$(LC_ALL=C tr -dc 'A-HJ-NP-Za-km-z2-9' < /dev/urandom 2>/dev/null | head -c "$len" || true)"
    # tr 在某些环境被 SIGPIPE 提前终止，兜底用 openssl
    if [[ ${#out} -lt $len ]]; then
        out="$(openssl rand -base64 $((len * 2)) 2>/dev/null | tr -dc 'A-HJ-NP-Za-km-z2-9' | head -c "$len" || true)"
    fi
    printf '%s' "$out"
}

os_random_hex() {
    openssl rand -hex "${1:-16}" 2>/dev/null || od -An -tx1 -N "${1:-16}" /dev/urandom | tr -d ' \n'
}

os_uuid() {
    if [[ -r /proc/sys/kernel/random/uuid ]]; then
        cat /proc/sys/kernel/random/uuid
    else
        openssl rand -hex 16 | sed -E 's/(.{8})(.{4})(.{4})(.{4})(.{12})/\1-\2-\3-\4-\5/'
    fi
}

os_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

oc_require_root() {
    [[ "${EUID:-$(id -u)}" -eq 0 ]] || oc_die "请用 root 运行（sudo -i 后重试）"
}

# ===== src/lib/ui.sh =====
# lib/ui.sh —— 颜色、日志、交互、菜单

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    C_R=$'\033[31m'; C_G=$'\033[32m'; C_Y=$'\033[33m'
    C_C=$'\033[36m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'; C_N=$'\033[0m'
else
    C_R=""; C_G=""; C_Y=""; C_C=""; C_BOLD=""; C_DIM=""; C_N=""
fi

oc_info() { printf '%b[*]%b %s\n' "$C_C" "$C_N" "$*"; }
oc_ok()   { printf '%b[✓]%b %s\n' "$C_G" "$C_N" "$*"; }
oc_warn() { printf '%b[!]%b %s\n' "$C_Y" "$C_N" "$*" >&2; }
oc_err()  { printf '%b[✗]%b %s\n' "$C_R" "$C_N" "$*" >&2; }
oc_die()  { oc_err "$1"; exit "${2:-1}"; }

oc_hr() { printf '%b%s%b\n' "$C_DIM" "────────────────────────────────────────────────────────" "$C_N"; }

oc_title() {
    printf '\n%b%s%b\n' "$C_BOLD$C_C" "== $* ==" "$C_N"
}

# 终端显示宽度：CJK 一个字符占 2 列，printf 的 %-Ns 按字节补齐会对不齐。
# GNU wc -L 能给出显示宽度（coreutils），没有该选项时退回字符数。
oc_display_width() {
    local s="$1" w
    # 注意补换行：macOS 的 BSD wc -L 对无结尾换行的输入返回 0
    if w="$(printf '%s\n' "$s" | wc -L 2>/dev/null)"; then
        w="${w//[[:space:]]/}"
        if [[ "$w" =~ ^[0-9]+$ ]]; then
            printf '%s' "$w"
            return 0
        fi
    fi
    printf '%s' "${#s}"
}

oc_kv() {
    local label="$1" val="$2" w pad
    w="$(oc_display_width "$label")"
    pad=$((24 - w))
    ((pad < 1)) && pad=1
    printf '  %b%s%b%*s%s\n' "$C_DIM" "$label" "$C_N" "$pad" "" "$val"
}

# ---------- 版式 ----------

# 终端宽度：优先 tput，其次 COLUMNS，最后 80
oc_term_cols() {
    local c=""
    [[ -t 1 ]] && c="$(tput cols 2>/dev/null || true)"
    [[ "$c" =~ ^[0-9]+$ ]] || c="${COLUMNS:-80}"
    [[ "$c" =~ ^[0-9]+$ ]] || c=80
    printf '%s' "$c"
}

# 面板总宽：留 2 列边距，限制 48~74，窄屏自动收窄
oc_panel_width() {
    local w
    w=$(( $(oc_term_cols) - 2 ))
    ((w > 74)) && w=74
    ((w < 48)) && w=48
    printf '%s' "$w"
}

oc_repeat() {
    local ch="$1" n="$2" i out=""
    for ((i = 0; i < n; i++)); do out+="$ch"; done
    printf '%s' "$out"
}

oc_truncate() {
    local s="$1" max="$2"
    while [[ -n "$s" ]] && (( $(oc_display_width "$s") > max )); do
        s="${s%?}"
    done
    printf '%s' "$s"
}

oc_clear() {
    if [[ -t 1 && "${OC_NO_CLEAR:-0}" != "1" ]]; then
        printf '\033[H\033[2J'
    else
        printf '\n'
    fi
}

# 标题框：左标题加粗、右标题暗色，按显示宽度对齐
oc_panel() {
    local left="$1" right="${2:-}" w iw lw rw pad bar
    w="$(oc_panel_width)"; iw=$((w - 4))
    rw="$(oc_display_width "$right")"
    lw="$(oc_display_width "$left")"
    if ((lw + rw + 1 > iw)); then
        right="$(oc_truncate "$right" $((iw - lw - 1)))"
        rw="$(oc_display_width "$right")"
    fi
    pad=$((iw - lw - rw)); ((pad < 1)) && pad=1
    bar="$(oc_repeat '─' "$((w - 2))")"
    printf '%b╭%s╮%b\n' "$C_DIM" "$bar" "$C_N"
    printf '%b│%b %b%s%b%*s%b%s%b %b│%b\n' \
        "$C_DIM" "$C_N" "$C_BOLD$C_C" "$left" "$C_N" "$pad" "" \
        "$C_DIM" "$right" "$C_N" "$C_DIM" "$C_N"
    printf '%b╰%s╯%b\n' "$C_DIM" "$bar" "$C_N"
}

# 系统状态：负载 / 内存 / 运行时长（Linux 读 /proc，macOS 走 uptime/sysctl）
oc_stat_load() {
    local l=""
    [[ -r /proc/loadavg ]] && read -r l _ < /proc/loadavg
    [[ -z "$l" ]] && l="$(uptime 2>/dev/null | sed -n 's/.*load averages*: *\([0-9.]*\).*/\1/p')"
    printf '%s' "$l"
}

oc_stat_mem() {
    local total avail pct=""
    if [[ -r /proc/meminfo ]]; then
        total="$(awk '/^MemTotal:/{print $2}' /proc/meminfo 2>/dev/null)"
        avail="$(awk '/^MemAvailable:/{print $2}' /proc/meminfo 2>/dev/null)"
        if [[ "$total" =~ ^[0-9]+$ && "$avail" =~ ^[0-9]+$ ]] && ((total > 0)); then
            pct=$(((total - avail) * 100 / total))
        fi
    fi
    printf '%s' "$pct"
}

oc_stat_uptime() {
    local s="" d h m
    if [[ -r /proc/uptime ]]; then
        read -r s _ < /proc/uptime
        s="${s%%.*}"
    fi
    if [[ -z "$s" ]]; then
        # 注意避开 usec 里的 "sec = "（贪婪匹配会取到 usec）
        s="$(sysctl -n kern.boottime 2>/dev/null | sed -n 's/.*[{ ]sec = \([0-9]*\).*/\1/p')"
        [[ -n "$s" ]] && s=$(( $(date +%s) - s ))
    fi
    [[ "$s" =~ ^[0-9]+$ ]] || return 0
    d=$((s / 86400)); h=$((s % 86400 / 3600)); m=$((s % 3600 / 60))
    if ((d > 0)); then printf '%dd %dh' "$d" "$h"
    elif ((h > 0)); then printf '%dh %dm' "$h" "$m"
    else printf '%dm' "$m"; fi
}

# 单行状态：IP   负载 x   内存 x%   运行 x
oc_sysline() {
    local ip="$1" load mem up first=1 seg label val
    load="$(oc_stat_load)"; mem="$(oc_stat_mem)"; up="$(oc_stat_uptime)"
    printf '  '
    if [[ -n "$ip" ]]; then
        printf '%s' "$ip"; first=0
    fi
    for seg in "负载:$load" "内存:${mem:+$mem%}" "运行:$up"; do
        label="${seg%%:*}"; val="${seg#*:}"
        [[ -z "$val" ]] && continue
        [[ "$first" == "1" ]] || printf '    '
        printf '%b%s%b %s' "$C_DIM" "$label" "$C_N" "$val"
        first=0
    done
    [[ "$first" == "1" ]] && printf '%b无系统信息%b' "$C_DIM" "$C_N"
    printf '\n'
}

oc_dot_symbol() {
    case "$1" in
        运行中)        printf '%b●%b' "$C_G" "$C_N" ;;
        已停止)        printf '%b●%b' "$C_Y" "$C_N" ;;
        failed|未知)   printf '%b●%b' "$C_R" "$C_N" ;;
        *)             printf '%b○%b' "$C_DIM" "$C_N" ;;
    esac
}

# 节点点阵：参数为 "状态|名称:端口"，按面板宽度自动换行
oc_dots() {
    local w iw line_w=0 first=1 it st tx item_w
    w="$(oc_panel_width)"; iw=$((w - 2))
    if (($# == 0)); then
        printf '  %b无节点%b\n' "$C_DIM" "$C_N"
        return 0
    fi
    printf '  '
    for it in "$@"; do
        st="${it%%|*}"; tx="${it#*|}"
        item_w=$((3 + $(oc_display_width "$tx")))
        if ((!first && line_w + 3 + item_w > iw)); then
            printf '\n  '; line_w=0; first=1
        fi
        [[ "$first" == "1" ]] || printf '   '
        oc_dot_symbol "$st"
        printf ' %s' "$tx"
        if [[ "$first" == "1" ]]; then
            line_w=$((line_w + item_w))
        else
            line_w=$((line_w + item_w + 3))
        fi
        first=0
    done
    printf '\n'
}

# 确认：OC_YES=1 时直接按默认值返回
oc_confirm() {
    local prompt="$1" def="${2:-y}" ans
    if [[ "$OC_YES" == "1" ]]; then
        [[ "$def" == "y" ]] && return 0 || return 1
    fi
    local hint="[Y/n]"
    [[ "$def" == "n" ]] && hint="[y/N]"
    while true; do
        printf '%b%s%b %s ' "$C_Y" "$prompt" "$C_N" "$hint" >&2
        if ! read -r ans; then return 1; fi
        ans="${ans//[[:space:]]/}"
        ans="${ans:-$def}"
        case "${ans,,}" in
            y|yes|是) return 0 ;;
            n|no|否)  return 1 ;;
            *) oc_warn "请输入 y 或 n" ;;
        esac
    done
}

# 提问：stdout 输出答案（空则默认值）
oc_ask() {
    local prompt="$1" def="${2:-}" ans
    if [[ "$OC_YES" == "1" && -n "$def" ]]; then
        printf '%s' "$def"
        return 0
    fi
    if [[ -n "$def" ]]; then
        printf '%b%s%b [%s]: ' "$C_Y" "$prompt" "$C_N" "$def" >&2
    else
        printf '%b%s%b: ' "$C_Y" "$prompt" "$C_N" >&2
    fi
    read -r ans || ans=""
    printf '%s' "${ans:-$def}"
}

# 提问并把答案写进指定变量：不经 $(...) 子壳，提示和 read 都在当前 shell 里跑。
# oc_ask "$(...)" 在部分终端/重定向下会丢掉提示，只剩一个看不见的等待。
# oc_ask_into <变量名> <提示> [默认值]
oc_ask_into() {
    local __var="$1" prompt="$2" def="${3:-}" ans
    if [[ "$OC_YES" == "1" && -n "$def" ]]; then
        printf -v "$__var" '%s' "$def"
        return 0
    fi
    if [[ -n "$def" ]]; then
        printf '%b%s%b [%s]: ' "$C_Y" "$prompt" "$C_N" "$def" >&2
    else
        printf '%b%s%b: ' "$C_Y" "$prompt" "$C_N" >&2
    fi
    read -r ans || ans=""
    printf -v "$__var" '%s' "${ans:-$def}"
}

# 菜单：stdout 输出编号（0 = 返回）
oc_menu() {
    local title="$1"; shift
    local -a items=("$@")
    local i sel nw
    nw=1
    ((${#items[@]} + 1 >= 10)) && nw=2
    printf '\n  %b%s%b\n' "$C_BOLD" "$title" "$C_N" >&2
    for i in "${!items[@]}"; do
        printf '  %b%*d%b  %s\n' "$C_C" "$nw" "$((i + 1))" "$C_N" "${items[$i]}" >&2
    done
    printf '  %b%*d%b  %b%s%b\n' "$C_C" "$nw" 0 "$C_N" "$C_DIM" "${OC_MENU_ZERO_LABEL:-返回}" "$C_N" >&2
    while true; do
        printf '%b请选择 [0-%d]: %b' "$C_Y" "${#items[@]}" "$C_N" >&2
        if ! read -r sel; then return 1; fi
        sel="${sel//[[:space:]]/}"
        # 10# 强制十进制：bash 的算术比较会把 08 / 09 当八进制，报
        # "value too great for base" 并让整个菜单崩掉。输出也走 10# 归一化，
        # 否则调用方的 $((sel - 1)) 会在同一个输入上再崩一次。
        # 限长 9 位：超过 18 位的数字会按 64 位回绕（18446744073709551616
        # 会被算成 0），误选成"返回"；菜单项数远小于 10^9，直接判非法重试。
        if [[ "$sel" =~ ^[0-9]+$ && ${#sel} -le 9 ]] \
                && ((10#$sel >= 0 && 10#$sel <= ${#items[@]})); then
            printf '%s' "$((10#$sel))"
            return 0
        fi
        oc_warn "输入无效，请重新选择"
    done
}

oc_pause() {
    [[ "$OC_YES" == "1" ]] && return 0
    printf '%b按回车继续...%b' "$C_DIM" "$C_N"
    read -r _ || true
}

# ===== src/lib/store.sh =====
# lib/store.sh —— 状态库 /etc/oneclick/db.json（jq + flock，原子写）

db_init() {
    # 派生目录随 OC_ROOT 重算，便于测试时改根目录
    OC_CERT_DIR="$OC_ROOT/certs"
    OC_SUB_DIR="$OC_ROOT/sub"
    mkdir -p "$OC_ROOT" "$OC_CERT_DIR" "$OC_SUB_DIR" 2>/dev/null || true
    mkdir -p "$OC_BIN_DIR" 2>/dev/null || true
    chmod 700 "$OC_ROOT" 2>/dev/null || true
    if [[ ! -f "$OC_DB" ]]; then
        # 首次建库同样要原子：先写临时文件再 mv。
        # 直接 `> "$OC_DB"` 在并发/被中断时会留下半截 JSON，之后所有读路径都会
        # 把它当"库坏了"拒绝服务，比"没建库"更糟。
        local tmp
        tmp="$(mktemp "$OC_ROOT/.db.XXXXXX")" || {
            oc_err "状态库初始化失败：无法在 $OC_ROOT 创建临时文件"
            return 1
        }
        if ! printf '{"installed":[],"settings":{}}\n' > "$tmp" || ! mv -f "$tmp" "$OC_DB"; then
            rm -f "$tmp"
            oc_err "状态库初始化失败：无法写入 $OC_DB"
            return 1
        fi
    fi
    chmod 600 "$OC_DB" 2>/dev/null || true
}

# 内部：原子应用一个 jq 过滤器。$1=过滤器，其余为 jq 参数（--arg 等）
_db_apply() {
    local filter="$1"; shift
    local lockfd="" tmp
    # 锁文件要落在 OC_ROOT 里，先保证目录存在（db_init 在锁内再跑一遍）
    mkdir -p "$OC_ROOT" 2>/dev/null || true
    if command -v flock >/dev/null 2>&1; then
        if ! exec {lockfd}>"$OC_ROOT/.db.lock"; then
            oc_err "状态库加锁失败：无法打开 $OC_ROOT/.db.lock"
            return 1
        fi
        # 取锁失败必须中止：没拿到锁就写，等于放弃"串行 + 原子替换"的全部保证，
        # 两个进程会互相覆盖对方的临时文件。
        if ! flock "$lockfd"; then
            oc_err "状态库加锁失败：$OC_ROOT/.db.lock"
            _db_unlock "$lockfd"
            return 1
        fi
    fi
    # 建库放到锁内：并发首次建库时不会各自写出半截文件
    if ! db_init; then
        _db_unlock "$lockfd"
        return 1
    fi
    tmp="$(mktemp "$OC_ROOT/.db.XXXXXX")" || { _db_unlock "$lockfd"; return 1; }
    if jq "$@" "$filter" "$OC_DB" > "$tmp" 2>/dev/null; then
        chmod 600 "$tmp"
        if mv -f "$tmp" "$OC_DB"; then
            _db_unlock "$lockfd"
            return 0
        fi
        # mv 失败必须可见：原来这里无条件 return 0，调用方会以为写成功了
        rm -f "$tmp"
        _db_unlock "$lockfd"
        oc_err "状态库写入失败：无法替换 $OC_DB"
        return 1
    fi
    rm -f "$tmp"
    _db_unlock "$lockfd"
    oc_err "状态库写入失败（db.json 格式异常？）"
    return 1
}

_db_unlock() {
    local fd="$1"
    [[ -n "$fd" ]] || return 0
    flock -u "$fd" 2>/dev/null || true
    # 关闭锁 fd。这里不能写成 `exec {fd}>&- 2>/dev/null`：exec 的重定向作用于
    # **当前 shell 且永久生效**，那个 2>/dev/null 会把整条进程的 stderr 换成
    # /dev/null。历史症状：删完节点后回到主菜单，只见 banner 不见菜单项——
    # 菜单项全走 stderr，被这里吞掉了，看起来像"卡死"。见 unit.bats 的
    # db_unlock_keeps_stderr 用例。
    exec {fd}>&- || true
}

# 状态库读取：每个函数只起 1 个 jq，并把"是不是 JSON 对象"的校验合进同一个过滤器。
# 旧实现先 _db_check（jq #1）再取值（jq #2），单次 db_get 实测 5.1ms；现在减半。
# 语义（不变，勿改）：
#   文件不存在 = 空库（db_get 给默认值，db_has/db_is_installed 返回 1，不报错）；
#   文件为空 / 不是合法 JSON 对象 = 库损坏，必须 oc_err 并返回 1，绝不能伪装成"没装"。

_db_corrupt() {
    oc_err "状态库损坏：$OC_DB 不是合法的 JSON 对象"
}

# db_get <sec> <key> [default]
# 语义（保持不变，勿改）：键不存在 **或** 值为空串时都返回 default。
# 目前没有调用方需要区分这两者（调用方一律靠 default 兜底，如 db_get "$k" port '-'）；
# 将来真要区分，请新增 db_has_field 之类的新函数，不要改这里的行为。
db_get() {
    local sec="$1" key="$2" def="${3:-}" out rc
    [[ -f "$OC_DB" ]] || { printf '%s' "$def"; return 0; }
    if [[ ! -s "$OC_DB" ]]; then
        oc_err "状态库损坏：$OC_DB 是空文件"
        return 1
    fi
    out="$(jq -r --arg s "$sec" --arg k "$key" '
        if type != "object" then error("not object")
        else (.[$s][$k] as $v | if $v == null then "" else ($v | tostring) end)
        end
    ' "$OC_DB" 2>/dev/null)"; rc=$?
    if (( rc != 0 )); then
        _db_corrupt
        return 1
    fi
    printf '%s\n' "${out:-$def}"
}

db_set() {
    # 值走环境变量而不是 --arg：--arg 会把值放进 jq 的 argv，同机任何用户
    # ps -ef / /proc/<pid>/cmdline 都能读到明文私钥/密码/UUID（与 OC_JQ_* 同做法）。
    OC_DB_V="$3" _db_apply '.[$s][$k] = env.OC_DB_V' --arg s "$1" --arg k "$2"
}

# db_set_many <sec> k1 v1 [k2 v2 ...] —— 一轮加锁 + 一次 jq + 一次原子替换写多个字段。
# 安装/升级收尾原来连续写 8–12 次 db_set = 8–12 轮 flock+mktemp+jq+mv；
# 值同样走环境变量（OC_DB_MV_<n>），不进 argv；键不是秘密，走 --arg。
db_set_many() {
    local sec="$1"; shift
    if (( $# < 2 || $# % 2 != 0 )); then
        oc_err "db_set_many 参数错误：需要 key value 成对"
        return 1
    fi
    local i=0 k v j rc filter='.[$s] = ((.[$s] // {})'
    local -a args=(--arg s "$sec")
    while (( $# >= 2 )); do
        k="$1"; v="$2"; shift 2
        export "OC_DB_MV_$i=$v"
        filter+=" | .[\$k$i] = (env.OC_DB_MV_$i // \"\")"
        args+=(--arg "k$i" "$k")
        i=$((i + 1))
    done
    filter+=')'
    _db_apply "$filter" "${args[@]}"
    rc=$?
    for ((j = 0; j < i; j++)); do unset "OC_DB_MV_$j"; done
    return $rc
}

db_del() {
    local sec="$1" key="${2:-}"
    if [[ -n "$key" ]]; then
        _db_apply 'del(.[$s][$k])' --arg s "$sec" --arg k "$key"
    else
        _db_apply 'del(.[$s])' --arg s "$sec"
    fi
}

db_has() {
    local sec="$1" key="${2:-}" rc
    [[ -f "$OC_DB" ]] || return 1
    if [[ ! -s "$OC_DB" ]]; then
        oc_err "状态库损坏：$OC_DB 是空文件"
        return 1
    fi
    if [[ -n "$key" ]]; then
        jq -e --arg s "$sec" --arg k "$key" '
            if type != "object" then error("not object") else (.[$s][$k] != null) end
        ' "$OC_DB" >/dev/null 2>&1; rc=$?
    else
        jq -e --arg s "$sec" '
            if type != "object" then error("not object") else has($s) end
        ' "$OC_DB" >/dev/null 2>&1; rc=$?
    fi
    # jq -e：0 = true，1 = false/null（正常"没有"），其它 = 解析/类型错误（库损坏）
    (( rc == 0 )) && return 0
    (( rc == 1 )) && return 1
    _db_corrupt
    return 1
}

db_is_installed() {
    local rc
    [[ -f "$OC_DB" ]] || return 1
    if [[ ! -s "$OC_DB" ]]; then
        oc_err "状态库损坏：$OC_DB 是空文件"
        return 1
    fi
    jq -e --arg k "$1" '
        if type != "object" then error("not object")
        else ((.installed // []) | index($k) != null) end
    ' "$OC_DB" >/dev/null 2>&1; rc=$?
    (( rc == 0 )) && return 0
    (( rc == 1 )) && return 1
    _db_corrupt
    return 1
}

# db_banner_snapshot —— oc_banner 的一次性快照（1 个 jq 拿完 ip + 已装列表 + 各端口）。
# 输出 TSV 行：
#   IP<TAB><settings.ip>
#   P<TAB><key><TAB><port>      （每个已安装协议一行）
db_banner_snapshot() {
    [[ -f "$OC_DB" ]] || return 0
    if [[ ! -s "$OC_DB" ]]; then
        oc_err "状态库损坏：$OC_DB 是空文件"
        return 1
    fi
    jq -r '
        if type != "object" then error("not object")
        else
            . as $root
            | ("IP\t" + (($root.settings.ip // "") | tostring)),
              (($root.installed // [])[] as $k
               | "P\t" + $k + "\t"
                 + (($root[$k] | if type == "object" then (.port // "") else "" end) | tostring))
        end
    ' "$OC_DB" 2>/dev/null
    return 0
}

db_mark_installed() {
    _db_apply '.installed = (((.installed // []) + [$k]) | unique)' --arg k "$1"
}

db_unmark_installed() {
    _db_apply '.installed = ((.installed // []) - [$k])' --arg k "$1"
}

# settings：db_setting <key> [value]；无 value 为读取
db_setting() {
    local key="$1" val="${2:-}"
    if [[ $# -ge 2 ]]; then
        OC_DB_V="$val" _db_apply '.settings = ((.settings // {}) | .[$k] = env.OC_DB_V)' --arg k "$key"
    else
        db_get settings "$key" ""
    fi
}

# ===== src/lib/dl.sh =====
# lib/dl.sh —— 统一下载器（镜像前缀 + SHA256 + 重试 + 原子替换）

# 是否 GitHub 直连域名（只有这些走镜像）
_dl_is_gh() {
    case "$1" in
        *github.com*|*githubusercontent.com*|*githubassets.com*) return 0 ;;
        *) return 1 ;;
    esac
}

# _dl_mirror_prefix —— 取当前生效的 GitHub 镜像前缀（OC_GH_PROXY > settings.gh_proxy）
_dl_mirror_prefix() {
    local prefix="${OC_GH_PROXY:-}"
    [[ -n "$prefix" ]] || prefix="$(db_get settings gh_proxy "")"
    printf '%s' "$prefix"
}

# _dl_warn_insecure_mirror <prefix> —— 非 https 镜像前缀告警（OC-17）
# 只告警不阻断解析：真正的下载默认被 --proto '=https' 拦下，用户显式
# OC_ALLOW_HTTP=1 才放行明文源。提示走 stderr，不污染 $() 返回值。
_dl_warn_insecure_mirror() {
    local prefix="$1"
    [[ -n "$prefix" ]] || return 0
    [[ "$prefix" == https://* ]] && return 0
    oc_warn "GitHub 镜像前缀不是 https://（${prefix%/}）：明文镜像可被篡改，默认拒绝下载；确认可信可设 OC_ALLOW_HTTP=1 放行" >&2
    return 0
}

# _dl_curl_proto —— 设置全局数组 OC_DL_CURL_PROTO 为下载/查询用 curl 的协议限制参数（OC-17）
# 默认只允许 https（含重定向），防降级到 http；OC_ALLOW_HTTP=1 时只放开 http/https。
# 用法：_dl_curl_proto; local -a cproto=("${OC_DL_CURL_PROTO[@]}"); curl "${cproto[@]}" ...
_dl_curl_proto() {
    if [[ "${OC_ALLOW_HTTP:-0}" == "1" ]]; then
        OC_DL_CURL_PROTO=(--proto '=http,https' --proto-redir '=http,https')
    else
        OC_DL_CURL_PROTO=(--proto '=https' --proto-redir '=https')
    fi
}

dl_mirror_url() {
    local url="$1" prefix=""
    prefix="$(_dl_mirror_prefix)"
    [[ -z "$prefix" ]] && { printf '%s' "$url"; return 0; }
    _dl_is_gh "$url" || { printf '%s' "$url"; return 0; }
    printf '%s/%s' "${prefix%/}" "$url"
}

# dl_fetch <url> <out> [sha256] [direct]
#   direct=1：只走直连，不经镜像。校验文件（sidecar）必须用它——镜像既能替换二进制，
#   也能替换同名 .dgst/.sha256，两边都走镜像等于没校验。
dl_fetch() {
    local url="$1" out="$2" sha="${3:-}" direct="${4:-0}"
    local -a urls=() cproto=()
    local m tmp src ok=0
    if [[ "$direct" == "1" ]]; then
        urls=("$url")
    else
        m="$(dl_mirror_url "$url")"
        # 配了镜像就优先走镜像：国内用户设镜像正是因为直连不通，
        # 先试直连要白耗 3×10s 连接超时才轮到镜像。镜像失败再回退直连。
        if [[ "$m" != "$url" ]]; then
            _dl_warn_insecure_mirror "$(_dl_mirror_prefix)"
            urls=("$m" "$url")
        else
            urls=("$url")
        fi
    fi
    _dl_curl_proto; cproto=("${OC_DL_CURL_PROTO[@]}")
    mkdir -p "$(dirname "$out")" 2>/dev/null || true
    tmp="${out}.part.$$"
    for src in "${urls[@]}"; do
        for _ in 1 2 3; do
            # no-cache：get.hy2.sh 同款，防止镜像/CDN 缓存返回旧版本二进制
            if curl -fL "${cproto[@]}" -H 'Cache-Control: no-cache' --connect-timeout 10 --max-time 900 --retry 1 -o "$tmp" "$src" >/dev/null 2>&1; then
                ok=1; break 2
            fi
            rm -f "$tmp"; sleep 1
        done
    done
    if ((ok == 0)); then
        rm -f "$tmp"
        oc_err "下载失败：$url"
        return 1
    fi
    if [[ -n "$sha" ]]; then
        local got
        got="$(sha256sum "$tmp" 2>/dev/null | awk '{print $1}')"
        if [[ "${got,,}" != "${sha,,}" ]]; then
            rm -f "$tmp"
            oc_err "SHA256 校验失败：$(basename "$out")"
            return 1
        fi
    fi
    mv -f "$tmp" "$out"
}

# dl_latest_tag <owner/repo> -> 输出 Release tag 原样（通常带 v，失败输出空）
# 需要不带 v 的纯版本号用 dl_latest_ver
dl_latest_tag() {
    local repo="$1" api tag prefix
    local -a cproto=()
    api="https://api.github.com/repos/$repo/releases/latest"
    prefix="$(_dl_mirror_prefix)"
    _dl_curl_proto; cproto=("${OC_DL_CURL_PROTO[@]}")
    # 与 dl_fetch 同一顺序：配了镜像就镜像优先，镜像失败（空 tag）再直连兜底。
    # 先试直连时，被墙用户每次都要白等 --connect-timeout 10 才轮到镜像。
    tag=""
    if [[ -n "$prefix" ]]; then
        _dl_warn_insecure_mirror "$prefix"
        tag="$(curl -fsSL "${cproto[@]}" --connect-timeout 10 --max-time 30 "${prefix%/}/$api" 2>/dev/null \
            | jq -r '.tag_name // empty' 2>/dev/null)"
        # 版本号来自镜像：二进制仍会被直连的官方哈希校验，但"哪个是最新的"由镜像说了算，
        # 它可以把版本钉回一个已知有漏洞的旧版。提示必须走 stderr（stdout 是返回值，会被 $() 吃掉）。
        [[ -n "$tag" ]] && oc_warn "版本号来自镜像（${prefix%/}）：$repo → $tag" >&2
    fi
    if [[ -z "$tag" ]]; then
        tag="$(curl -fsSL "${cproto[@]}" --connect-timeout 10 --max-time 30 "$api" 2>/dev/null \
            | jq -r '.tag_name // empty' 2>/dev/null)"
    fi
    printf '%s' "$tag"
}

# dl_latest_ver <owner/repo> -> 输出去 v 的版本号（失败输出空）
dl_latest_ver() {
    local t
    t="$(dl_latest_tag "$1")"
    printf '%s' "${t#v}"
}

# dl_hy2_latest_tag -> hysteria 官方 update API 的最新 tag（app/vX.Y.Z）
# GitHub API 有匿名限流（60 次/小时），官方 api.hy2.io 没有限流且离 GitHub
# 更近——get.hy2.sh 就是用它查版本的。作为 dl_latest_tag 失败时的备用源。
dl_hy2_latest_tag() {
    local out
    local -a cproto=()
    _dl_curl_proto; cproto=("${OC_DL_CURL_PROTO[@]}")
    out="$(curl -fsS "${cproto[@]}" --connect-timeout 10 --max-time 30 \
        "https://api.hy2.io/v1/update?cver=installscript&plat=linux&arch=${OC_ARCH:-amd64}&chan=release&side=server" 2>/dev/null \
        | jq -r '.lver // empty' 2>/dev/null)"
    printf '%s' "$out"
}

# dl_asset_digest <owner/repo> <tag> <asset-name> -> 输出该资产的 sha256（小写十六进制）
#
# GitHub 的 release API 为每个资产提供 digest 字段（形如 "sha256:<hex>"），
# 这样任意版本都能动态取到官方哈希，不必在代码里维护"版本 → 哈希"静态表。
# tag 传 latest 时先解析成真实 tag。取不到（老资产无 digest / API 限流）输出空。
dl_asset_digest() {
    local repo="$1" tag="$2" asset="$3" api json
    local -a cproto=()
    [[ "$tag" == "latest" ]] && tag="$(dl_latest_tag "$repo")"
    [[ -n "$tag" ]] || return 0
    api="https://api.github.com/repos/$repo/releases/tags/$tag"
    _dl_curl_proto; cproto=("${OC_DL_CURL_PROTO[@]}")
    # 只走直连 api.github.com：镜像返回的 digest 可以和它自己替换过的二进制配套，
    # 等于让镜像给自己发合格证。取不到就输出空，由调用方降级到静态表 / 结构校验。
    json="$(curl -fsSL "${cproto[@]}" --connect-timeout 10 --max-time 30 "$api" 2>/dev/null)"
    [[ -n "$json" ]] || return 0
    printf '%s' "$json" | jq -r --arg a "$asset" '
        (.assets[]? | select(.name == $a) | .digest // empty)
        | sub("^sha256:"; "")
    ' 2>/dev/null | head -n1
}

# dl_gh <owner/repo> <tag|latest> <asset> <out> —— 便捷封装，不做校验。
# 注意：安装内核不要用它，改用 dl_verify_fetch（会校验上游 sidecar 或静态哈希表）。
dl_gh() {
    local repo="$1" tag="$2" asset="$3" out="$4"
    if [[ "$tag" == "latest" ]]; then
        tag="$(dl_latest_tag "$repo")"
        [[ -z "$tag" ]] && { oc_err "无法获取 $repo 最新版本号（网络或 API 限流）"; return 1; }
    fi
    dl_fetch "https://github.com/$repo/releases/download/$tag/$asset" "$out"
}

# dl_unzip <zip> <destdir>
dl_unzip() {
    local zip="$1" dest="$2"
    mkdir -p "$dest"
    if ! command -v unzip >/dev/null 2>&1; then
        os_pkg_install unzip || return 1
    fi
    unzip -o -q "$zip" -d "$dest"
}

# 解压 tar.*：dl_untar <tar> <destdir>
dl_untar() {
    local tar="$1" dest="$2" bad
    mkdir -p "$dest" || return 1
    # 成员预扫：绝对路径与 .. 组件都能写到 dest 之外（GNU tar 只剥前导 /，不剥 ..）。
    # 报出的成员名只用于提示，先截断长度，避免超长名字撑爆错误输出。
    bad="$(tar -tf "$tar" 2>/dev/null \
        | awk '/^\// || /(^|\/)\.\.(\/|$)/ { print substr($0, 1, 120); exit }')"
    if [[ -n "$bad" ]]; then
        oc_err "压缩包含越界路径，已拒绝解压：$bad"
        return 1
    fi
    # 本脚本以 root 运行：默认会保留成员自带的属主与权限（4755 成员直接落成 setuid），
    # 换成当前用户与 umask 派生的权限。
    tar -xf "$tar" -C "$dest" --no-same-owner --no-same-permissions
}

# ===========================================================================
# 上游校验文件（sidecar）解析
# ===========================================================================
#
# 各上游发布的校验文件格式互不相同，统一在这里归一化成纯 sha256 十六进制串：
#   Xray     <asset>.dgst  ->  "SHA2-256= <hex>"
#   Hysteria "hashes.txt"  ->  "<hex>  build/<asset>"
#   ss-rust  <asset>.sha256->  "<hex>  <asset>"
# 取不到校验文件时输出空串（调用方据此决定是否降级为结构校验）。

# _dl_sha_from_dgst <file> —— 从 Xray 的 .dgst 里取 SHA2-256
_dl_sha_from_dgst() {
    sed -n 's/^SHA2-256=[[:space:]]*\([0-9a-fA-F]\{64\}\).*/\1/p' "$1" 2>/dev/null | head -n1
}

# _dl_sha_from_hashlist <file> <asset-basename> —— 从 "hex  path" 清单里取该资产的哈希
_dl_sha_from_hashlist() {
    local f="$1" base="$2" h p
    while read -r h p; do
        [[ "$h" =~ ^[0-9a-fA-F]{64}$ ]] || continue
        # 清单里的路径可能带 build/ 前缀，按 basename 比对
        [[ "${p##*/}" == "$base" ]] || continue
        printf '%s' "$h"
        return 0
    done < "$f"
    return 1
}

# dl_sidecar_sha <asset-url> <asset-name> <style> <workdir>
#   style: dgst | hashlist | plain
#   成功输出小写 sha256；取不到或解析失败输出空串（不视为错误）
dl_sidecar_sha() {
    local url="$1" asset="$2" style="$3" dir="$4"
    local tmp sha=""
    # 用 mktemp 而不是 .sidecar.$$：后者在并发/残留 PID 下会互相覆盖，
    # 且失败路径一旦漏删就永久留垃圾文件在配置目录里。
    tmp="$(mktemp "$dir/.sidecar.XXXXXX" 2>/dev/null)" || return 0
    case "$style" in
        dgst)
            # direct=1：校验文件只从上游直连取，不经镜像
            if dl_fetch "$url.dgst" "$tmp" "" 1 >/dev/null 2>&1; then
                sha="$(_dl_sha_from_dgst "$tmp")"
            fi
            ;;
        hashlist)
            # hysteria 的清单是整个 release 共用一个 hashes.txt
            if dl_fetch "${url%/*}/hashes.txt" "$tmp" "" 1 >/dev/null 2>&1; then
                sha="$(_dl_sha_from_hashlist "$tmp" "$asset")"
            fi
            ;;
        plain)
            if dl_fetch "$url.sha256" "$tmp" "" 1 >/dev/null 2>&1; then
                sha="$(_dl_sha_from_hashlist "$tmp" "$asset")"
                # 有些项目只写裸哈希一行
                [[ -z "$sha" ]] && sha="$(sed -n 's/^\([0-9a-fA-F]\{64\}\)$/\1/p' "$tmp" | head -n1)"
            fi
            ;;
    esac
    rm -f -- "$tmp" 2>/dev/null || true
    printf '%s' "${sha,,}"
}

# _dl_gh_repo_tag <url> -> "owner/repo<TAB>tag"，仅对 GitHub release 下载地址输出
_dl_gh_repo_tag() {
    local url="$1"
    [[ "$url" =~ ^https://github\.com/([^/]+)/([^/]+)/releases/download/([^/]+)/ ]] || return 1
    printf '%s/%s\t%s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}"
}

# 下载校验失败时是否必须阻断。判据：这次下载可能走了第三方镜像
# （镜像可替换二进制，又没有官方哈希可对），且用户没有显式放行。
# 直连 GitHub / 官方站时不阻断——结构校验 + TLS 已是既有基线的合理水平。
_dl_unverified_blocked() {
    local url="$1"
    [[ "${OC_ALLOW_UNVERIFIED:-0}" == "1" ]] && return 1
    local m
    m="$(dl_mirror_url "$url")"
    [[ "$m" != "$url" ]]
}

# dl_verify_fetch <url> <out> <style> <asset-name> [static-sha256] [known-digest]
#   下载资产并校验。哈希来源按可靠性递降：
#     1) 上游 sidecar 校验文件（dgst / hashes.txt / .sha256）——只走直连
#     2) 调用方已取到的 release digest（known-digest，来自直连 dl_asset_digest）——不再重复请求 API
#     3) GitHub release API 的 per-asset digest——只走直连
#     4) 调用方传入的代码内静态哈希表（钉死版本的官方哈希，与镜像无关）
#     5) 都拿不到：直连时退化为结构校验；走了镜像则默认阻断（可被
#        OC_ALLOW_UNVERIFIED=1 显式放行），避免镜像静默替换二进制。
#   style: dgst | hashlist | plain（有上游校验文件）| none（该上游不发布校验文件）
#   static-sha256：可选，proto 文件里钉死版本的官方哈希。sidecar 与 API 都拿不到时
#     用它兜底，这样"配了镜像 + GitHub API 限流"仍能装上被钉死版本的资产，
#     不必靠 OC_ALLOW_UNVERIFIED=1 永久关掉守卫。
#   known-digest：可选，升级/安装路径先用 dl_asset_digest（只走直连）取到的 digest。
#     传进来后这里就不再打第二次 releases/tags API（匿名限流 60 次/小时，省一半）；
#     只复用外部已取到的值，不会经镜像获取 digest——安全属性不变。
dl_verify_fetch() {
    local url="$1" out="$2" style="$3" asset="$4" static_sha="${5:-}" known_digest="${6:-}"
    local dir sha="" rt=""
    local static_used=0
    dir="$(dirname -- "$out")"
    mkdir -p "$dir" 2>/dev/null || true
    if ! dl_fetch "$url" "$out"; then
        return 1
    fi
    if [[ "$style" != "none" ]]; then
        sha="$(dl_sidecar_sha "$url" "$asset" "$style" "$dir")"
    fi
    # 调用方已经直连取过 digest：直接复用，跳过第二次 GitHub API 调用
    if [[ -z "$sha" && -n "$known_digest" ]]; then
        sha="$known_digest"
    fi
    # sidecar 缺失/解析失败时回退 release API digest（sing-box、shadow-tls
    # 这类不发校验文件的资产也能拿到官方哈希，不必只靠魔数）
    if [[ -z "$sha" ]] && rt="$(_dl_gh_repo_tag "$url")"; then
        sha="$(dl_asset_digest "${rt%%$'\t'*}" "${rt#*$'\t'}" "$asset")"
    fi
    # 静态表只补位，不覆盖上游哈希：上游拿得到就以上游为准
    if [[ -z "$sha" && -n "$static_sha" ]]; then
        sha="$static_sha"
        static_used=1
    fi
    if [[ -n "$sha" ]]; then
        if ! dl_verify_sha "$out" "$sha"; then
            rm -f -- "$out"
            return 1
        fi
        if (( static_used )); then
            oc_ok "SHA256 校验通过（代码内置哈希表）：$(basename "$out")"
        else
            oc_ok "SHA256 校验通过：$(basename "$out")"
        fi
        return 0
    fi
    if _dl_unverified_blocked "$url"; then
        oc_err "取不到任何官方哈希，且本次下载可能经第三方镜像：$(basename "$out")"
        oc_err "  镜像可以替换二进制，无法校验就不能装。可选："
        oc_err "  1) 清除镜像设置（settings.gh_proxy）后重试直连"
        oc_err "  2) 确认镜像可信时设 OC_ALLOW_UNVERIFIED=1 放行"
        rm -f -- "$out"
        return 1
    fi
    oc_warn "取不到官方哈希，仅做结构校验：$(basename "$out")"
    if ! _dl_check_archive "$out"; then
        oc_err "下载内容不是有效的压缩包/二进制（可能是镜像返回了错误页）：$(basename "$out")"
        rm -f -- "$out"
        return 1
    fi
    return 0
}

# dl_verify_sha <file> <expected-hex>；expected 为空表示无期望值，直接通过（调用方已做结构校验）
dl_verify_sha() {
    local f="$1" hex="$2" got
    [[ -n "$hex" ]] || return 0
    got="$( (sha256sum "$f" 2>/dev/null || shasum -a 256 "$f" 2>/dev/null) | awk '{print $1}')"
    if [[ "${got,,}" != "${hex,,}" ]]; then
        oc_err "SHA256 校验失败：$(basename "$f")"
        oc_err "  期望 ${hex,,}"
        oc_err "  实际 ${got,,}"
        return 1
    fi
    return 0
}

# _dl_check_elf <file> —— 只适用于裸二进制资产
_dl_check_elf() {
    local f="$1" magic
    [[ -f "$f" && -s "$f" ]] || return 1
    magic="$(od -An -tx1 -N4 "$f" 2>/dev/null | tr -d ' \n')"
    [[ "$magic" == "7f454c46" ]]
}

# _dl_check_archive <file> —— 压缩包资产的结构校验：按魔数确认是 zip / gzip / xz，
# 挡住镜像返回的 HTML 错误页。裸 ELF 也放行（部分上游直接发未压缩二进制）。
_dl_check_archive() {
    local f="$1" magic
    [[ -f "$f" && -s "$f" ]] || return 1
    magic="$(od -An -tx1 -N6 "$f" 2>/dev/null | tr -d ' \n')"
    case "$magic" in
        504b0304*)          return 0 ;;  # zip: PK\x03\x04
        1f8b*)              return 0 ;;  # gzip
        fd377a585a00)       return 0 ;;  # xz
        7f454c46*)          return 0 ;;  # ELF（未压缩二进制）
        *)                  return 1 ;;
    esac
}

# ===== src/lib/net.sh =====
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

# ===== src/lib/cert.sh =====
# lib/cert.sh —— 证书：复用已有 / ACME(HTTP-01) / 自签（EC P-256）
#
# 约定（SPEC §8）：证书固定放 /etc/oneclick/certs/<name>/cert.pem + key.pem，
# 目录 700、私钥 600。证书缺失时绝不静默生成——必须显式走 cert_ensure。
# 三种来源都先写临时文件再原子替换，任何一步失败都不留半成品。

# acme.sh 固定版本与源码包 SHA256（OC-01）。升级版本时必须同步更新哈希，
# 与 Snell/sing-box 的静态哈希表同模式；取值方式：下载对应 tag 的源码包本地 sha256sum。
# 固定 tag 的 GitHub 归档：https://github.com/acmesh-official/acme.sh/archive/refs/tags/<ver>.tar.gz
OC_ACME_VER="3.1.8"
OC_ACME_TARBALL_SHA256="86aaff8ad8b4fd1c93a3fd376d2f7a90640d904fd84ccb28fdb60bdd72a1a3a7"

# ===========================================================================
# 内部工具
# ===========================================================================

# acme.sh 的安装位置随安装方式而变，按"用户目录 -> root -> PATH"查找
_cert_acme_bin() {
    local c
    for c in "$HOME/.acme.sh/acme.sh" /root/.acme.sh/acme.sh /usr/local/bin/acme.sh; do
        if [[ -x "$c" ]]; then
            printf '%s' "$c"
            return 0
        fi
    done
    c="$(command -v acme.sh 2>/dev/null || true)"
    [[ -n "$c" ]] || return 1
    printf '%s' "$c"
}

# 目录名只保留安全字符；通配符 *.example.com 归档到 example.com
_cert_dir_name() {
    local n="$1"
    n="${n#\*.}"
    n="${n//[^A-Za-z0-9._-]/_}"
    n="${n#.}"
    [[ -n "$n" ]] || n="default"
    printf '%s' "$n"
}

_cert_valid_domain() {
    local d="${1:-}"
    [[ -n "$d" && ${#d} -le 253 ]] || return 1
    [[ "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]]
}

_cert_mkdir_secure() {
    mkdir -p "$1" 2>/dev/null || return 1
    chmod 700 "$1" 2>/dev/null || true
    return 0
}

# 证书与私钥必须成对：都能解析，且公钥一致
_cert_pair_ok() {
    local crt="$1" key="$2" a b
    [[ -s "$crt" && -s "$key" ]] || return 1
    openssl x509 -in "$crt" -noout >/dev/null 2>&1 || return 1
    openssl pkey -in "$key" -noout >/dev/null 2>&1 || return 1
    a="$(openssl x509 -in "$crt" -noout -pubkey 2>/dev/null)" || return 1
    b="$(openssl pkey -in "$key" -pubout 2>/dev/null)" || return 1
    [[ -n "$a" && "$a" == "$b" ]]
}

# SAN 里的全部 DNS 名（优先 -ext，老版本退回 -text 解析）
_cert_sans() {
    local crt="$1" out
    out="$(openssl x509 -in "$crt" -noout -ext subjectAltName 2>/dev/null || true)"
    if [[ -z "$out" ]]; then
        out="$(openssl x509 -in "$crt" -noout -text 2>/dev/null || true)"
    fi
    printf '%s\n' "$out" | tr ',' '\n' \
        | sed -n 's/.*[Dd][Nn][Ss]:[[:space:]]*//p' \
        | sed 's/[[:space:]]*$//' \
        | grep -v '^$' || true
}

_cert_cn() {
    local crt="$1"
    openssl x509 -in "$crt" -noout -subject 2>/dev/null \
        | sed -n 's/.*[Cc][Nn][[:space:]]*=[[:space:]]*\([^,/]*\).*/\1/p' \
        | head -n1 | sed 's/[[:space:]]*$//'
}

# 证书是否覆盖该域名（精确匹配或单级通配）
_cert_covers() {
    local crt="$1" d="$2" n suffix label
    # 先把 SAN/CN 全读进变量再判断。原先在 while 里直接 return，
    # 会让上游 _cert_sans 的 sed 管道提前收到 SIGPIPE，在某些环境下
    # 往 stderr 写 "couldn't flush stdout"，污染调用方的 $() 捕获。
    local names
    names="$(_cert_sans "$crt"; _cert_cn "$crt")"
    while IFS= read -r n; do
        [[ -n "$n" ]] || continue
        if [[ "$n" == "$d" ]]; then
            return 0
        fi
        if [[ "$n" == '*.'* ]]; then
            suffix="${n#\*}"
            label="${d%"$suffix"}"
            if [[ "$d" == *"$suffix" && "$d" != "$suffix" && -n "$label" && "$label" != *.* ]]; then
                return 0
            fi
        fi
    done <<< "$names"
    return 1
}

# 老版本 openssl 没有 -addext，走临时配置文件补 SAN
_cert_sign_self() {
    local sni="$1" key="$2" crt="$3" cfg rc=0
    if openssl req -new -x509 -key "$key" -out "$crt" -days 36500 -sha256 \
            -subj "/CN=$sni" -addext "subjectAltName=DNS:$sni" >/dev/null 2>&1; then
        return 0
    fi
    cfg="$(mktemp)" || return 1
    cat > "$cfg" <<EOF
[req]
distinguished_name = dn
x509_extensions = v3
prompt = no

[dn]
CN = $sni

[v3]
subjectAltName = DNS:$sni
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
EOF
    openssl req -new -x509 -key "$key" -out "$crt" -days 36500 -sha256 -config "$cfg" >/dev/null 2>&1 || rc=1
    rm -f "$cfg"
    return "$rc"
}

_cert_write_json() {
    local outfile="$1" priv="$2" pub="$3" tmp
    tmp="${outfile}.tmp.$$"
    if command -v jq >/dev/null 2>&1; then
        # 密钥走环境变量，不进 jq argv
        OC_CERT_PRIV="$priv" OC_CERT_PUB="$pub" \
            jq -n '{privateKey: env.OC_CERT_PRIV, publicKey: env.OC_CERT_PUB}' > "$tmp" 2>/dev/null \
            || { rm -f "$tmp"; return 1; }
    else
        printf '{"privateKey":"%s","publicKey":"%s"}\n' "$priv" "$pub" > "$tmp" || { rm -f "$tmp"; return 1; }
    fi
    chmod 600 "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$outfile" 2>/dev/null || { rm -f "$tmp"; return 1; }
    return 0
}

_cert_write_priv_json() {
    local outfile="$1" priv="$2" tmp
    tmp="${outfile}.tmp.$$"
    if command -v jq >/dev/null 2>&1; then
        # 密钥走环境变量，不进 jq argv
        OC_CERT_PRIV="$priv" \
            jq -n '{privateKey: env.OC_CERT_PRIV}' > "$tmp" 2>/dev/null \
            || { rm -f "$tmp"; return 1; }
    else
        printf '{"privateKey":"%s"}\n' "$priv" > "$tmp" || { rm -f "$tmp"; return 1; }
    fi
    chmod 600 "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$outfile" 2>/dev/null || { rm -f "$tmp"; return 1; }
    return 0
}

# ===========================================================================
# 证书识别
# ===========================================================================

# cert_detect <crt>：stdout 主域名（SAN 第一个，退化到 CN）
cert_detect() {
    local crt="$1" d
    [[ -f "$crt" ]] || return 1
    d="$(_cert_sans "$crt" | head -n1)"
    if [[ -z "$d" ]]; then
        d="$(_cert_cn "$crt")"
    fi
    [[ -n "$d" ]] || return 1
    printf '%s' "$d"
}

# 证书是否为自签（issuer == subject，且自签名验证通过）。
# 用于防止 ACME 模式误复用之前生成的自签证书——自签证书有效期可以很长、
# 域名也匹配，光看"配对+域名+有效期"会把它当成正式证书。
_cert_is_selfsigned() {
    local crt="$1" subj iss
    [[ -s "$crt" ]] || return 1
    subj="$(openssl x509 -in "$crt" -noout -subject -nameopt RFC2253 2>/dev/null | sed 's/^subject=//')"
    iss="$(openssl x509 -in "$crt" -noout -issuer -nameopt RFC2253 2>/dev/null | sed 's/^issuer=//')"
    [[ -n "$subj" && "$subj" == "$iss" ]]
}

# cert_reuse <domain> <outdir> [require_ca]：stdout 0=可复用 1=需重签
# 第二个参数 require_ca=1 时，自签证书不算可复用（ACME 模式必须用这个）。
cert_reuse() {
    local domain="$1" outdir="$2" require_ca="${3:-0}" crt key
    crt="$outdir/cert.pem"
    key="$outdir/key.pem"
    if ! _cert_pair_ok "$crt" "$key"; then
        printf '1'
        return 0
    fi
    if [[ "$require_ca" == "1" ]] && _cert_is_selfsigned "$crt"; then
        # 自签证书不能冒充 ACME 签发的证书
        printf '1'
        return 0
    fi
    # 证书必须覆盖调用方要用的域名，否则复用会直接导致握手失败
    if [[ -n "$domain" ]] && ! _cert_covers "$crt" "$domain"; then
        printf '1'
        return 0
    fi
    if openssl x509 -in "$crt" -noout -checkend $((30 * 86400)) >/dev/null 2>&1; then
        printf '0'
    else
        printf '1'
    fi
    return 0
}

# ===========================================================================
# 三种签发/复用方式
# ===========================================================================

# cert_self <sni> <outdir>：EC prime256v1 + SAN，36500 天；始终重签（SPEC）
cert_self() {
    local sni="$1" outdir="$2" crt key kt ct
    if [[ -z "$sni" || -z "$outdir" ]]; then
        oc_err "cert_self: 用法 cert_self <sni> <outdir>"
        return 1
    fi
    if ! _cert_valid_domain "$sni"; then
        oc_err "cert_self: SNI 必须是域名（收到：$sni）"
        return 1
    fi
    _cert_mkdir_secure "$outdir" || { oc_err "cert_self: 无法创建目录 $outdir"; return 1; }
    crt="$outdir/cert.pem"
    key="$outdir/key.pem"
    kt="$outdir/key.pem.tmp.$$"
    ct="$outdir/cert.pem.tmp.$$"
    if ! openssl ecparam -genkey -name prime256v1 -out "$kt" 2>/dev/null; then
        oc_err "cert_self: 生成 EC P-256 私钥失败（openssl 不可用？）"
        rm -f "$kt"
        return 1
    fi
    chmod 600 "$kt" 2>/dev/null || true
    if ! _cert_sign_self "$sni" "$kt" "$ct" || ! _cert_pair_ok "$ct" "$kt"; then
        oc_err "cert_self: 自签证书生成失败（openssl 版本过旧？）"
        rm -f "$kt" "$ct"
        return 1
    fi
    chmod 644 "$ct" 2>/dev/null || true
    # 强制重签：先落私钥再落证书，最后再验一次成对；失败就都删掉，不留半成品
    if ! mv -f "$kt" "$key" 2>/dev/null; then
        oc_err "cert_self: 写入私钥失败：$key"
        rm -f "$kt" "$ct"
        return 1
    fi
    if ! mv -f "$ct" "$crt" 2>/dev/null; then
        oc_err "cert_self: 写入证书失败：$crt"
        rm -f "$key"
        return 1
    fi
    chmod 600 "$key" 2>/dev/null || true
    chmod 644 "$crt" 2>/dev/null || true
    if ! _cert_pair_ok "$crt" "$key"; then
        oc_err "cert_self: 落盘后校验失败，已清理"
        rm -f "$crt" "$key"
        return 1
    fi
    oc_ok "自签证书已生成：$crt（SNI=$sni，36500 天）"
    return 0
}

# HTTP-01 前置检查：域名必须解析到本机，且 80 端口没被别的进程占着。
# 返回 0 表示可以继续申请；返回 1 并说明原因。
_cert_acme_precheck() {
    local domain="$1" myip resolved have_resolver=0
    # 1. 域名解析
    if command -v dig >/dev/null 2>&1; then
        resolved="$(dig +short "$domain" A 2>/dev/null | tail -n1)"
        have_resolver=1
    elif command -v getent >/dev/null 2>&1; then
        resolved="$(getent ahostsv4 "$domain" 2>/dev/null | awk 'NR==1{print $1}')"
        have_resolver=1
    else
        # 工具缺失时不能无声跳过：预检只是"提前失败"的手段，但跳过了必须让用户知道，
        # 否则「域名没解析到本机」会一路跑到 acme.sh 报错才暴露。
        oc_warn "预检被跳过：缺少 dig 与 getent，无法确认 $domain 是否解析到本机"
    fi
    myip="$(net_primary_ip)"
    if [[ "$have_resolver" == "1" && -z "$resolved" ]]; then
        oc_warn "预检未通过（仅告警）：$domain 查不到任何 A 记录，HTTP-01 很可能失败"
    fi
    if [[ -n "$resolved" && -n "$myip" && "$resolved" != "$myip" ]]; then
        oc_err "域名解析与本机公网 IP 不一致，HTTP-01 必然失败："
        oc_kv "  $domain 解析到" "$resolved"
        oc_kv "  本机公网 IP" "$myip"
        oc_info "请把 $domain 的 A 记录指向 $myip 后重试"
        return 1
    fi
    # 2. 80 端口占用（standalone 需要独占）
    # net_port_in_use 依次退到 ss / netstat / /proc/net/tcp，三者都没有时它会当成"空闲"，
    # 这里把这种"查不了"的情况说清楚，别让占用 80 的必然失败静默通过。
    if ! command -v ss >/dev/null 2>&1 && ! command -v netstat >/dev/null 2>&1 \
            && [[ ! -r /proc/net/tcp && ! -r /proc/net/tcp6 ]]; then
        oc_warn "预检被跳过：缺少 ss / netstat 且读不到 /proc/net/tcp，无法确认 80 端口是否空闲"
    fi
    if net_port_in_use 80 tcp; then
        oc_err "80 端口已被占用，acme.sh 的 standalone 模式需要独占 80："
        if command -v ss >/dev/null 2>&1; then
            ss -ltnp 2>/dev/null | awk '$4 ~ /:80$/ {print "    " $0}' >&2 || true
        else
            oc_info "（未安装 ss，列不出占用进程；可手动用 netstat -ltnp 或 lsof -i :80 查）"
        fi
        oc_info "先停掉占用 80 的服务，或改用 --cert-mode self"
        return 1
    fi
    return 0
}

# 登记"某个服务使用某域名证书"，供 acme.sh 续期时统一重载。
# 存储在 db.settings.cert_users.<domain> 里，逗号分隔的 systemd unit 名。
cert_register_user() {
    local domain="$1" unit="$2"
    local cur new
    cur="$(db_get settings "cert_users_${domain}" "")"
    case ",$cur," in
        *",$unit,"*) return 0 ;;   # 已登记
    esac
    if [[ -z "$cur" ]]; then
        new="$unit"
    else
        new="$cur,$unit"
    fi
    db_set settings "cert_users_${domain}" "$new"
}

# 注销某个服务在所有域名下的证书使用登记。
# 重装/卸载时调用，否则服务换了域名或卸载后，旧域名下仍留着它的记录，
# reloadcmd 会去重启一个已经不存在（或已换证书）的 unit。
cert_unregister_user() {
    local unit="$1" name cur new
    [[ -n "$unit" ]] || return 0
    # 遍历 db 里的登记键，而不是证书目录：证书目录可能已被删除
    # （例如换域名后旧目录清掉），但登记记录还在，必须一并清理。
    local -a keys=()
    if [[ -f "$OC_DB" ]]; then
        while IFS= read -r name; do
            [[ -n "$name" ]] && keys+=("$name")
        done < <(jq -r '.settings // {} | keys[] | select(startswith("cert_users_"))' "$OC_DB" 2>/dev/null)
    fi
    for name in "${keys[@]}"; do
        name="${name#cert_users_}"
        cur="$(db_get settings "cert_users_${name}" "")"
        [[ -n "$cur" ]] || continue
        case ",$cur," in
            *",$unit,"*) ;;
            *) continue ;;
        esac
        # 从列表里摘掉这个 unit
        new=""
        local u
        for u in ${cur//,/ }; do
            [[ "$u" == "$unit" ]] && continue
            new+="${new:+,}$u"
        done
        if [[ -z "$new" ]]; then
            db_del settings "cert_users_${name}" >/dev/null 2>&1 || true
        else
            db_set settings "cert_users_${name}" "$new" >/dev/null 2>&1 || true
        fi
    done
}

# 生成 acme.sh 的 reloadcmd：重启所有登记在案的 unit。
# 用 restart 而非 reload：这些内核多数没有真正的 reload 语义，
# restart 是唯一能确保读到新证书的方式。
#
# unit 名来自 db.json 的 cert_users_<domain>，而 db.json 可能被手工编辑或从
# 备份恢复，所以这里必须按白名单过滤：这个名字会被拼进 crontab 以 root 执行的
# 命令串，允许任意字符等于把 root 命令注入权交给任何能改 db 的人。
_cert_unit_name_ok() {
    local u="${1:-}"
    # 登记的是 oc_unit_name 的输出，形态为 oneclick-<key>（不带 .service 后缀），
    # 也允许显式带后缀的写法。字符集限定小写字母数字与 - _，杜绝空格/引号/分号
    # 这类能把参数变成新命令的字符。
    [[ "$u" =~ ^oneclick-[a-z0-9_-]+(\.service)?$ ]]
}

cert_reload_cmd() {
    local domain="$1" users u cmd=""
    users="$(db_get settings "cert_users_${domain}" "")"
    if [[ -z "$users" ]]; then
        # 没有登记使用者时给一个无害命令，避免 acme.sh 报参数为空
        printf 'true'
        return 0
    fi
    for u in ${users//,/ }; do
        [[ -n "$u" ]] || continue
        if ! _cert_unit_name_ok "$u"; then
            oc_warn "忽略非法证书使用者登记：$u（应为 oneclick-*.service）"
            continue
        fi
        cmd+="systemctl restart '$u' 2>/dev/null || true; "
    done
    [[ -n "$cmd" ]] || { printf 'true'; return 0; }
    printf '%s' "${cmd%; }"
}

# 还原被 --install-cert 写坏的证书对。acme.sh 是"截断再写"到最终路径，中途失败
# 会留下半截 key/cert，把原来能用的那一对也毁掉。bak_* 为空表示安装前没有证书，
# 直接删掉半成品。
_cert_recover_pair() {
    local key="$1" crt="$2" bak_key="$3" bak_crt="$4"
    if [[ -n "$bak_key" && -f "$bak_key" && -n "$bak_crt" && -f "$bak_crt" ]]; then
        mv -f -- "$bak_key" "$key" 2>/dev/null || rm -f -- "$bak_key"
        mv -f -- "$bak_crt" "$crt" 2>/dev/null || rm -f -- "$bak_crt"
        oc_warn "已还原安装前的证书对：$crt"
        return 0
    fi
    rm -f -- "$key" "$crt"
    return 0
}

# 下载并安装固定版本 acme.sh（OC-01：不再 root 执行 get.acme.sh 动态引导脚本）。
# 流程：下载钉死 tag 的源码包 → 与代码内 SHA256 比对（不符立即拒绝，绝不执行）→
# 解压（不保留属主/权限位）→ 执行校验通过包内自带的 acme.sh --install。
_cert_install_acme() {
    local email="${1:-}" try rc=1 tmpdir tgz srcdir script plog
    local url="https://github.com/acmesh-official/acme.sh/archive/refs/tags/${OC_ACME_VER}.tar.gz"
    plog="$(mktemp)" || plog="/tmp/oneclick-acme-install.$$.log"
    for try in 1 2; do
        tmpdir="$(mktemp -d)" || { oc_err "cert_acme: 无法创建临时目录"; break; }
        tgz="$tmpdir/acme.sh.tar.gz"
        if dl_fetch "$url" "$tgz" >/dev/null 2>&1; then
            # 安全闸门：哈希不符直接返回，不重试、不执行包里的任何内容
            if ! dl_verify_sha "$tgz" "$OC_ACME_TARBALL_SHA256"; then
                oc_err "cert_acme: acme.sh v${OC_ACME_VER} 源码包 SHA256 与代码内置值不符，已拒绝安装"
                rm -rf -- "$tmpdir"
                rm -f -- "$plog"
                return 1
            fi
            if tar -xzf "$tgz" -C "$tmpdir" --no-same-owner --no-same-permissions 2>/dev/null; then
                srcdir="$tmpdir/acme.sh-${OC_ACME_VER}"
                script="$srcdir/acme.sh"
                if [[ -s "$script" ]] && bash -n "$script" 2>/dev/null; then
                    # --install 把自身装到 ~/.acme.sh 并登记续期 cron；--noprofile 不改 shell rc。
                    # 在解压目录里以相对路径调用（acme.sh --install 会 cp ./acme.sh）。
                    if ( cd "$srcdir" && sh ./acme.sh --install --home "$HOME/.acme.sh" \
                            --accountemail "${email:-admin@localhost}" --noprofile ) >"$plog" 2>&1; then
                        rc=0
                    fi
                fi
            fi
        fi
        rm -rf -- "$tmpdir"
        (( rc == 0 )) && break
        oc_warn "acme.sh 安装失败（第 ${try} 次），10 秒后重试"
        (( try < 2 )) && sleep 10
    done
    if (( rc != 0 )); then
        oc_err "cert_acme: acme.sh v${OC_ACME_VER} 安装失败（下载/解压/安装未成功），最后几行日志："
        tail -5 "$plog" >&2 2>/dev/null || true
        rm -f -- "$plog"
        return 1
    fi
    rm -f -- "$plog"
    return 0
}

# cert_acme <domain> <outdir>：acme.sh + HTTP-01（--standalone --httpport 80）
cert_acme() {
    local domain="$1" outdir="$2" acme crt key email
    if [[ -z "$domain" || -z "$outdir" ]]; then
        oc_err "cert_acme: 用法 cert_acme <domain> <outdir>"
        return 1
    fi
    if ! _cert_valid_domain "$domain"; then
        oc_err "cert_acme: ACME 需要真实域名（收到：$domain）"
        return 1
    fi
    _cert_mkdir_secure "$outdir" || { oc_err "cert_acme: 无法创建目录 $outdir"; return 1; }
    crt="$outdir/cert.pem"
    key="$outdir/key.pem"
    # 剩余 >30 天直接复用（域名已校验覆盖），别浪费 Let's Encrypt 的签发限额
    # require_ca=1：自签证书不算可复用，否则用户以为拿到 Let's Encrypt
    # 实际还是之前那张自签证书。
    if [[ "$(cert_reuse "$domain" "$outdir" 1)" == "0" ]]; then
        oc_ok "已有 CA 签发的可用证书（域名匹配且剩余 >30 天），直接复用：$crt"
        return 0
    fi
    if ! acme="$(_cert_acme_bin)"; then
        if ! command -v curl >/dev/null 2>&1; then
            oc_err "cert_acme: 缺少 curl，无法安装 acme.sh"
            return 1
        fi
        oc_info "安装 acme.sh（socat + cron 用于 HTTP-01 与自动续期）..."
        # Debian 包名 cron，RHEL 是 cronie；哪个能装就用哪个
        os_pkg_install socat cron >/dev/null 2>&1 \
            || os_pkg_install socat cronie >/dev/null 2>&1 \
            || oc_warn "socat/cron 安装失败，ACME 可能不可用"
        email="admin@$domain"
        # 只走固定版本 + 哈希校验的安装路径（见 _cert_install_acme）；失败不落盘、
        # 不执行任何未校验的第三方代码。
        _cert_install_acme "$email" || return 1
        acme="$(_cert_acme_bin)" || { oc_err "cert_acme: 安装后仍未找到 acme.sh"; return 1; }
        # 记账：卸载时据此清掉续期任务与 ~/.acme.sh，避免残留
        db_setting acme_installed 1 >/dev/null 2>&1 || true
    fi
    # 默认 CA 是 ZeroSSL，需要 EAB；脚本化一律用 Let's Encrypt
    "$acme" --set-default-ca --server letsencrypt >/dev/null 2>&1 || true
    if net_port_in_use 80 tcp; then
        oc_warn "80 端口已被占用，HTTP-01 校验很可能失败"
    fi
    oc_info "申请证书：$domain（HTTP-01，需 80 端口可被公网访问）..."
    # 申请前先做前置检查：域名是否解析到本机、80 端口是否可用。
    # 这两条是 HTTP-01 失败的绝大多数原因，提前查能给出确定结论，
    # 而不是等 acme.sh 跑完再猜。
    _cert_acme_precheck "$domain" || return 1

    # 保留 acme.sh 的真实输出：失败时它是唯一能说明原因的线索，
    # 之前直接丢进 /dev/null，用户只看到一句笼统提示。
    local acme_log; acme_log="$(mktemp)" || acme_log="/tmp/oneclick-acme.$$.log"
    if ! "$acme" --issue -d "$domain" --standalone --httpport 80 -k ec-256 >"$acme_log" 2>&1; then
        # issue 失败不得再走 install-cert：那会把 acme.sh 仓库里上一张旧证书
        # （可能已过期或不覆盖当前域名）装到最终路径，服务拿过期证书启动后
        # 握手必败，却打印"ACME 证书已就绪"。失败就如实报错并保留旧证书对。
        oc_err "ACME 申请失败。acme.sh 输出（末尾 15 行）："
        tail -n 15 "$acme_log" 2>/dev/null | sed 's/^/    /' >&2
        printf '\n' >&2
        oc_info "常见原因：80 端口被云安全组挡住 / 域名未解析到本机 / 域名不属于你"
        oc_info "确认解析：dig +short $domain（应等于本机公网 IP）"
        oc_info "或改用自签：--cert-mode self"
        rm -f -- "$acme_log"
        return 1
    fi
    # reloadcmd：续期后重启所有使用这张证书的服务。
    # 这是 acme.sh 官方推荐的续期落地方式——没有它，证书虽续期成功，
    # 服务仍在用旧证书，到期就断（官方 README 明确警告这一点）。
    local reloadcmd
    reloadcmd="$(cert_reload_cmd "$domain")"
    # 装之前先备份旧证书对：--install-cert 是"截断再写"到最终路径，失败会留下半截
    # key/cert，把原来能用的那一对也毁掉。不能改成"写临时文件再 mv"——acme.sh 会把
    # --key-file/--fullchain-file 记进它自己的 conf 供续期用，改了续期就写不到最终
    # 路径，证书到期即断。
    local bak_key="" bak_crt=""
    if [[ -f "$key" && -f "$crt" ]] \
        && cp -f -- "$key" "${key}.old.$$" 2>/dev/null \
        && cp -f -- "$crt" "${crt}.old.$$" 2>/dev/null; then
        bak_key="${key}.old.$$"; bak_crt="${crt}.old.$$"
    else
        rm -f -- "${key}.old.$$" "${crt}.old.$$" 2>/dev/null || true
    fi
    if ! "$acme" --install-cert -d "$domain" --ecc \
            --key-file "$key" \
            --fullchain-file "$crt" \
            --reloadcmd "$reloadcmd" >/dev/null 2>&1; then
        oc_err "cert_acme: 证书安装到 $outdir 失败"
        tail -n 5 "$acme_log" 2>/dev/null | sed 's/^/    /' >&2
        _cert_recover_pair "$key" "$crt" "$bak_key" "$bak_crt"
        rm -f -- "$acme_log"
        return 1
    fi
    chmod 600 "$key" 2>/dev/null || true
    chmod 644 "$crt" 2>/dev/null || true
    if ! _cert_pair_ok "$crt" "$key"; then
        oc_err "cert_acme: 安装后证书/私钥校验失败"
        _cert_recover_pair "$key" "$crt" "$bak_key" "$bak_crt"
        rm -f -- "$acme_log"
        return 1
    fi
    # 成对还不够：必须未过期且覆盖本次域名，否则安装"成功"却连不上。
    if ! openssl x509 -in "$crt" -noout -checkend 0 >/dev/null 2>&1; then
        oc_err "cert_acme: 安装出的证书已过期（$crt）"
        _cert_recover_pair "$key" "$crt" "$bak_key" "$bak_crt"
        rm -f -- "$acme_log"
        return 1
    fi
    if ! _cert_covers "$crt" "$domain"; then
        oc_err "cert_acme: 安装出的证书不覆盖域名 $domain"
        _cert_recover_pair "$key" "$crt" "$bak_key" "$bak_crt"
        rm -f -- "$acme_log"
        return 1
    fi
    rm -f -- "$bak_key" "$bak_crt" "$acme_log" 2>/dev/null || true
    oc_ok "ACME 证书已就绪：$crt（续期由 acme.sh cron 负责）"
    return 0
}

# ===========================================================================
# cert_ensure：三种模式的统一入口（设置全局 CERT_PATH/KEY_PATH/SNI）
# ===========================================================================

_cert_ensure_existing() {
    local hint="$1" dir="$2" crt key d
    crt="$dir/cert.pem"
    key="$dir/key.pem"
    if [[ ! -f "$crt" || ! -f "$key" ]]; then
        oc_err "cert_ensure: 未找到已有证书 $crt"
        oc_info "请把 cert.pem + key.pem 放进 $dir，或改用 acme/self 模式"
        return 1
    fi
    if ! _cert_pair_ok "$crt" "$key"; then
        oc_err "cert_ensure: 已有证书与私钥不匹配或已损坏：$dir"
        return 1
    fi
    d="$(cert_detect "$crt" 2>/dev/null || true)"
    CERT_PATH="$crt"
    KEY_PATH="$key"
    SNI="${d:-$hint}"
    # 复用是用户明确选择，临期只提醒不阻断
    if ! openssl x509 -in "$crt" -noout -checkend $((30 * 86400)) >/dev/null 2>&1; then
        oc_warn "复用的证书将在 30 天内到期，请提前更新：$crt"
    fi
    return 0
}

_cert_ensure_self() {
    local hint="$1" dir="$2" sni
    sni="$hint"
    if ! _cert_valid_domain "$sni"; then
        if [[ "${OC_YES:-0}" == "1" ]]; then
            oc_warn "SNI 不是合法域名（${sni}），自签改用默认伪装域名 www.bing.com"
            sni="www.bing.com"
        else
            sni="$(oc_ask "自签证书的伪装 SNI（随便一个知名域名即可）" "www.bing.com")"
        fi
    fi
    if ! _cert_valid_domain "$sni"; then
        oc_err "cert_ensure: 自签 SNI 非法（${sni}）"
        return 1
    fi
    # 目录以 hint 为准（共用逻辑按 hint 归档）；hint 为空时才按最终 SNI 落盘。
    [[ -z "$hint" ]] && dir="$OC_CERT_DIR/$(_cert_dir_name "$sni")"
    cert_self "$sni" "$dir" || return 1
    CERT_PATH="$dir/cert.pem"
    KEY_PATH="$dir/key.pem"
    SNI="$sni"
    return 0
}

_cert_ensure_acme() {
    local domain="$1" dir="$2"
    # ACME 的域名必须是调用方真正拥有、且已解析到本机的域名。
    # 调用方传进来的 hint 往往是占位值（bing.com 之类），拿它去申请
    # HTTP-01 必然失败——那是别人的域名，80 端口校验不可能通过。
    # 所以这里要求显式提供域名，不接受占位默认值。
    if [[ -z "$domain" ]]; then
        if [[ "$OC_YES" == "1" ]]; then
            oc_err "ACME 模式需要 --domain 指定你的域名（非交互模式下没有默认值）"
            return 1
        fi
        oc_warn "ACME 需要你自己拥有、且已解析到本机的域名（不能填 bing.com 这类公共域名）"
        domain="$(oc_ask "你的域名（必须已解析到本机，且 80 端口可从公网访问）" "")"
    fi
    if [[ -z "$domain" ]]; then
        oc_err "ACME 模式必须提供域名"
        return 1
    fi
    if ! _cert_valid_domain "$domain"; then
        oc_err "域名格式不合法：$domain"
        return 1
    fi
    # 目录必须按真实域名重算：调用方传进来的 dir 是按 hint 算的（没给 hint 时是
    # certs/pending），沿用它会把证书落到 pending/，之后 --domain 同一个域名在
    # certs/<域名>/ 找不到，于是重复签发、白烧 Let's Encrypt 配额——而 cert_ensure
    # 里那段"已有证书就复用"的逻辑正是为了防这个。菜单路径（99-menu.sh）本来就
    # 是按域名算目录的，这里补齐一致。
    dir="$OC_CERT_DIR/$(_cert_dir_name "$domain")"
    cert_acme "$domain" "$dir" || return 1
    CERT_PATH="$dir/cert.pem"
    KEY_PATH="$dir/key.pem"
    SNI="$domain"
    return 0
}

# 列出已有可用证书，让用户选一个复用。无可用证书时输出空。
# 输出的是证书的域名（即目录名），供 cert_ensure 当作 hint。
_cert_pick_existing() {
    local base="$OC_CERT_DIR" d crt key name
    local -a names=()
    [[ -d "$base" ]] || return 0
    for d in "$base"/*/; do
        [[ -d "$d" ]] || continue
        crt="$d/cert.pem"; key="$d/key.pem"
        [[ -f "$crt" && -f "$key" ]] || continue
        _cert_pair_ok "$crt" "$key" || continue
        openssl x509 -in "$crt" -noout -checkend $((30 * 86400)) >/dev/null 2>&1 || continue
        names+=("$(basename "$d")")
    done
    if [[ ${#names[@]} -eq 0 ]]; then
        return 0
    fi
    if [[ "$OC_YES" == "1" ]]; then
        printf '%s' "${names[0]}"
        return 0
    fi
    # 只有一张证书时默认用它，不再多问
    if [[ ${#names[@]} -eq 1 ]]; then
        printf '%s' "${names[0]}"
        return 0
    fi
    local -a labels=()
    for name in "${names[@]}"; do
        labels+=("$name（$(openssl x509 -in "$base/$name/cert.pem" -noout -enddate 2>/dev/null | cut -d= -f2)）")
    done
    local sel
    oc_info "已有可用证书，可直接复用：" >&2
    sel="$(oc_menu "选择证书" "${labels[@]}")" || return 1
    [[ "$sel" == "0" ]] && return 0
    printf '%s' "${names[$((sel - 1))]}"
}

# 交互式选择证书方式：用编号菜单而不是让人背英文单词。
# 默认项排在最前并在标签里标出，回车即选它。
_cert_choose_mode() {
    local def="${1:-self}"
    local -a labels=() keys=()
    local k label sel i default_idx=1
    # 固定顺序，默认项提前
    local -a order=(self acme existing)
    for k in "${order[@]}"; do
        case "$k" in
            self)     label="自签证书（无需域名，浏览器会提示不受信任）" ;;
            acme)     label="Let's Encrypt 正式证书（需自有域名解析到本机 + 80 端口放行）" ;;
            existing) label="使用已有证书（需先把 cert.pem/key.pem 放进证书目录）" ;;
        esac
        [[ "$k" == "$def" ]] && label+="  ← 默认"
        labels+=("$label")
        keys+=("$k")
    done
    for i in "${!keys[@]}"; do
        [[ "${keys[$i]}" == "$def" ]] && default_idx=$((i + 1))
    done
    printf '\n' >&2
    for i in "${!labels[@]}"; do
        printf '  %b%d%b  %s\n' "$C_C" "$((i + 1))" "$C_N" "${labels[$i]}" >&2
    done
    while true; do
        printf '%b请选择证书方式 [1-%d，回车=%d]: %b' "$C_Y" "${#keys[@]}" "$default_idx" "$C_N" >&2
        if ! read -r sel; then return 1; fi
        sel="${sel//[[:space:]]/}"
        [[ -z "$sel" ]] && sel="$default_idx"
        if [[ "$sel" =~ ^[0-9]{1,9}$ ]] && ((10#$sel >= 1 && 10#$sel <= ${#keys[@]})); then
            printf '%s' "${keys[$((10#$sel - 1))]}"
            return 0
        fi
        oc_warn "输入无效，请重新选择"
    done
}

# cert_ensure <sni-hint> [mode]；mode=existing|acme|self，省略则交互
cert_ensure() {
    local hint="${1:-}" mode="${2:-}" name dir
    CERT_PATH=""
    KEY_PATH=""
    SNI=""
    CERT_MODE=""
    if [[ -z "$hint" ]]; then
        hint="${OC_ARG_SNI:-${OC_ARG_DOMAIN:-}}"
    fi
    if [[ -z "$mode" ]]; then
        mode="${OC_ARG_CERT_MODE:-}"
    fi
    case "$mode" in
        ''|existing|acme|self) ;;
        *) oc_err "cert_ensure: mode 只能是 existing|acme|self（收到：$mode）"; return 1 ;;
    esac

    # ---- 证书共用（优先于一切交互）----
    # 上游主流做法：证书按域名归档在固定目录，同一域名的第二个协议直接
    # 指向同一份文件，不重复申请（避免撞 Let's Encrypt 每周 5 次的限额）。
    # 顺序上必须先于"选证书方式"：否则第二个协议还要再选一遍方式，
    # 共用就形同虚设。
    local shared_crt="" shared_key="" shared_dir=""
    if [[ -n "$hint" ]]; then
        shared_dir="$OC_CERT_DIR/$(_cert_dir_name "$hint")"
        shared_crt="$shared_dir/cert.pem"
        shared_key="$shared_dir/key.pem"
    elif [[ -z "$mode" || "$mode" != "acme" ]]; then
        # 没指定域名时，若已有证书则列出来让用户直接选（最常见的路径：
        # 装第二个协议，想沿用第一张证书）
        local pick
        pick="$(_cert_pick_existing)" || return 1
        if [[ -n "$pick" ]]; then
            hint="$pick"
            shared_dir="$OC_CERT_DIR/$(_cert_dir_name "$hint")"
            shared_crt="$shared_dir/cert.pem"
            shared_key="$shared_dir/key.pem"
        fi
    fi
    if [[ -n "$shared_crt" && -f "$shared_crt" && -f "$shared_key" ]] &&
       _cert_pair_ok "$shared_crt" "$shared_key"; then
        # ACME 模式只认 CA 签发的证书，自签的不算复用
        if [[ "$mode" != "acme" ]] || ! _cert_is_selfsigned "$shared_crt"; then
            if _cert_covers "$shared_crt" "$hint" &&
               openssl x509 -in "$shared_crt" -noout -checkend $((30 * 86400)) >/dev/null 2>&1; then
                local reused_self=0
                _cert_is_selfsigned "$shared_crt" && reused_self=1
                CERT_PATH="$shared_crt"
                KEY_PATH="$shared_key"
                SNI="$(cert_detect "$shared_crt" 2>/dev/null || printf '%s' "$hint")"
                # 复用的自签证书必须仍标记成 self：hy2/anytls 据此在客户端链接里
                # 写 insecure=1。误标成 existing 会让客户端校验自签证书而连接失败。
                CERT_MODE="$([[ $reused_self == 1 ]] && printf 'self' || printf 'existing')"
                oc_ok "复用已有证书（$hint，$([[ $reused_self == 1 ]] && printf '自签' || printf 'CA 签发')）：$shared_crt"
                return 0
            fi
        fi
    fi

    # 没有可复用的证书：这时才问方式
    if [[ -z "$mode" ]]; then
        local def="self"
        if [[ "$OC_YES" == "1" ]]; then
            mode="$def"
        else
            mode="$(_cert_choose_mode "$def")" || return 1
        fi
    fi
    name="$(_cert_dir_name "${hint:-pending}")"
    dir="$OC_CERT_DIR/$name"
    case "$mode" in
        existing) _cert_ensure_existing "$hint" "$dir" || return 1 ;;
        acme)     _cert_ensure_acme "$hint" "$dir" || return 1 ;;
        self)     _cert_ensure_self "$hint" "$dir" || return 1 ;;
    esac
    # 最终统一校验：半成品一律拒绝，并清空全局变量避免调用方误用
    if ! _cert_pair_ok "$CERT_PATH" "$KEY_PATH"; then
        oc_err "cert_ensure: 证书/私钥校验失败：$CERT_PATH"
        CERT_PATH=""
        KEY_PATH=""
        SNI=""
        return 1
    fi
    chmod 600 "$KEY_PATH" 2>/dev/null || true
    chmod 644 "$CERT_PATH" 2>/dev/null || true
    # 导出最终采用的方式：调用方交互时 mode 是在本函数内部选定的，
    # 不导出的话调用方那边的变量还是空（显示成"证书方式："）。
    # shellcheck disable=SC2034  # 导出给调用方（install 读 ${CERT_MODE}）
    CERT_MODE="$mode"
    oc_ok "证书就绪：SNI=${SNI}（$CERT_PATH）"
    return 0
}

# ===========================================================================
# 状态 / REALITY 密钥 / 指纹
# ===========================================================================

# cert_status：打印各证书剩余天数
cert_status() {
    local base="${OC_CERT_DIR:-/etc/oneclick/certs}" d crt name end epoch now days n=0
    if [[ ! -d "$base" ]]; then
        oc_info "暂无证书目录（$base）"
        return 0
    fi
    oc_title "证书状态"
    for d in "$base"/*/; do
        [[ -d "$d" ]] || continue
        crt="$d/cert.pem"
        [[ -f "$crt" ]] || continue
        name="$(basename "$d")"
        n=$((n + 1))
        end="$(openssl x509 -in "$crt" -noout -enddate 2>/dev/null | cut -d= -f2)"
        if [[ -z "$end" ]]; then
            oc_kv "$name" "无法解析证书"
            continue
        fi
        epoch="$(date -d "$end" +%s 2>/dev/null || true)"
        if [[ -n "$epoch" ]]; then
            now="$(date +%s)"
            days=$(( (epoch - now) / 86400 ))
            if ((days < 0)); then
                oc_kv "$name" "已过期（$end）"
            else
                oc_kv "$name" "剩余 ${days} 天（$end）"
            fi
        elif openssl x509 -in "$crt" -noout -checkend 0 >/dev/null 2>&1; then
            # 没有 GNU date 的环境退化成区间提示
            if openssl x509 -in "$crt" -noout -checkend $((30 * 86400)) >/dev/null 2>&1; then
                oc_kv "$name" "有效（>30 天，至 $end）"
            else
                oc_kv "$name" "有效（<30 天，至 $end）"
            fi
        else
            oc_kv "$name" "已过期（$end）"
        fi
    done
    if ((n == 0)); then
        oc_info "暂无证书"
    fi
    return 0
}

# reality_keypair <outfile>：写 {"privateKey":"...","publicKey":"..."}，600
# 返回 0=成功；2=只有私钥（缺 xray，公钥无法用 openssl 导出）；1=失败
reality_keypair() {
    local outfile="$1" xray out priv pub tmpdir privraw
    if [[ -z "$outfile" ]]; then
        oc_err "reality_keypair: 用法 reality_keypair <outfile>"
        return 1
    fi
    xray=""
    # 本脚本把内核装在私有目录，这里必须优先看它；
    # 以前只看 /usr/local/bin 和 PATH，装完 xray 也会被判成"没有 xray"。
    if [[ -n "${OC_BIN_DIR:-}" && -x "$OC_BIN_DIR/xray" ]]; then
        xray="$OC_BIN_DIR/xray"
    elif [[ -x /usr/local/bin/xray ]]; then
        xray="/usr/local/bin/xray"
    elif command -v xray >/dev/null 2>&1; then
        xray="$(command -v xray)"
    fi
    if [[ -n "$xray" ]]; then
        out="$("$xray" x25519 2>/dev/null || true)"
        priv="$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*[Pp]rivate[[:space:]]*[Kk]ey[[:space:]]*:[[:space:]]*//p' | head -n1)"
        pub="$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*[Pp]ublic[[:space:]]*[Kk]ey[^:]*:[[:space:]]*//p' | head -n1)"
        if [[ -z "$pub" ]]; then
            # 新版 xray 的格式是 "Password (PublicKey): xxx"，
            # 旧正则要求 Password 后面紧跟冒号，26.x 起再也匹配不上。
            pub="$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*[Pp]assword[^:]*:[[:space:]]*//p' | head -n1)"
        fi
        if [[ -n "$priv" && -z "$pub" ]]; then
            out="$("$xray" x25519 -i "$priv" 2>/dev/null || true)"
            pub="$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*[Pp]ublic[[:space:]]*[Kk]ey[^:]*:[[:space:]]*//p' | head -n1)"
            if [[ -z "$pub" ]]; then
                pub="$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*[Pp]assword[^:]*:[[:space:]]*//p' | head -n1)"
            fi
        fi
        if [[ -n "$priv" && -n "$pub" ]]; then
            _cert_write_json "$outfile" "$priv" "$pub" || { oc_err "reality_keypair: 写入 $outfile 失败"; return 1; }
            # 本函数的 stdout 会被调用方用 $() 捕获（ocp_vless_reality_keys），
            # 提示必须走 stderr，否则这行文字会被当成密钥内容。
            oc_ok "REALITY 密钥对已写入：$outfile" >&2
            return 0
        fi
        oc_warn "xray x25519 输出无法解析，改用 openssl 生成私钥"
    fi
    command -v openssl >/dev/null 2>&1 || { oc_err "reality_keypair: 缺少 openssl 且未安装 xray"; return 1; }
    tmpdir="$(mktemp -d 2>/dev/null)" || return 1
    if ! openssl genpkey -algorithm X25519 -out "$tmpdir/k.pem" 2>/dev/null; then
        rm -rf "$tmpdir"
        oc_err "reality_keypair: openssl 无法生成 X25519 私钥（版本过旧？）"
        return 1
    fi
    # X25519 私钥在 PKCS#8 DER 里就是最后 32 字节；xray 用的是 base64url 无填充
    privraw="$(openssl pkey -in "$tmpdir/k.pem" -outform DER 2>/dev/null | tail -c 32 | base64 2>/dev/null | tr -d '\n=' | tr '+/' '-_')"
    rm -rf "$tmpdir"
    if [[ -z "$privraw" ]]; then
        oc_err "reality_keypair: 私钥编码失败"
        return 1
    fi
    _cert_write_priv_json "$outfile" "$privraw" || { oc_err "reality_keypair: 写入 $outfile 失败"; return 1; }
    oc_warn "当前没有 xray，仅生成了私钥；安装 xray 后可用 xray x25519 -i <私钥> 导出公钥"
    return 2
}

# cert_fingerprint <crt>：stdout SHA256 pin（小写、冒号分隔）
cert_fingerprint() {
    local crt="$1" fp
    if [[ -z "$crt" || ! -f "$crt" ]]; then
        oc_err "cert_fingerprint: 证书不存在：${crt:-<空>}"
        return 1
    fi
    fp="$(openssl x509 -in "$crt" -noout -fingerprint -sha256 2>/dev/null | sed 's/^[^=]*=//')"
    if [[ -z "$fp" ]] || [[ "$fp" == "SHA256"* ]]; then
        oc_err "cert_fingerprint: 无法计算 SHA256 指纹（openssl 过旧？）"
        return 1
    fi
    fp="$(printf '%s' "$fp" | tr -d '[:space:]' | tr 'A-F' 'a-f')"
    printf '%s\n' "$fp"
    return 0
}

# ===== src/lib/svc.sh =====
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
# 通用加固：五个内核都不需要写家目录/系统目录、加载内核模块或提权。
# hysteria 的 CAP_NET_ADMIN 走 netlink 管 nft 规则，不受 ProtectKernelTunables 影响。
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
RestrictSUIDSGID=true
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


# ===== src/lib/share.sh =====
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


# ===== src/lib/upgrade.sh =====
# lib/upgrade.sh —— 内核升级的通用骨架
#
# 设计原则（与安装路径区分开）：
#   - 安装只负责"装到能跑"，升级要负责"换了还能跑，跑不了就退回去"。
#   - 流程：下载到临时位置 → 校验 → 备份旧二进制 → 替换 → 配置自检（若有）
#     → 重启并确认存活 → 失败则还原并重启旧版 → 成功才删备份。
#   - 备份必须留到"重启后确认存活"为止：hysteria / ssserver 没有配置自检命令，
#     唯一能发现不兼容的时刻就是启动失败，那时备份若已删就没法回滚。
#   - 升级不改配置、不换端口/凭据，只换二进制。

# 已装二进制能否正常执行（不同内核参数不同，逐个试）
oc_bin_runnable() {
    local bin="$1"
    [[ -x "$bin" ]] || return 1
    "$bin" version >/dev/null 2>&1 && return 0
    "$bin" --version >/dev/null 2>&1 && return 0
    "$bin" -V >/dev/null 2>&1 && return 0
    "$bin" -h >/dev/null 2>&1 && return 0
    return 1
}

# 从二进制的版本输出里抓第一个形如 x.y.z 的版本号
# （各内核输出格式差异大：hysteria 带 ASCII art，snell 带时间戳）
oc_bin_version() {
    local bin="$1" out=""
    [[ -x "$bin" ]] || return 1
    # 三种参数都试并合并输出：不同内核支持的子命令不同，且不支持的参数会
    # 打印错误文本而不是空（如 ssserver version 报 unexpected argument），
    # 逐次判断"是否为空"会被错误文本骗过去，拿不到真正的版本号。
    out+="$("$bin" version 2>&1 || true)"$'\n'
    out+="$("$bin" --version 2>&1 || true)"$'\n'
    out+="$("$bin" -V 2>&1 || true)"$'\n'
    # 只认 v 前缀或独立的 x.y.z，避开时间戳里的小数（如 34.504121）
    printf '%s' "$out" | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+|[0-9]+\.[0-9]+\.[0-9]+' \
        | head -n1 | sed 's/^v//'
}

# 升级会话：备份路径由调用方持有，成功收尾（commit）或还原成功（rollback）时删除
# 用法：
#   bak="$(oc_upgrade_begin "$target")" || return 1
#   oc_upgrade_install "$newbin" "$target" || { 失败已自动还原; return 1; }
#   oc_upgrade_commit "$bak"          # 确认新版本可用后调用
#   oc_upgrade_rollback "$bak" "$target"

# oc_upgrade_begin <target> -> stdout 输出备份路径
oc_upgrade_begin() {
    local target="$1" bak
    [[ -x "$target" ]] || { oc_err "目标二进制不存在：$target"; return 1; }
    bak="${target}.bak.$$"
    if ! cp -f -- "$target" "$bak" 2>/dev/null; then
        oc_err "备份旧二进制失败：$target"
        return 1
    fi
    printf '%s' "$bak"
}

# oc_upgrade_install <newbin> <target>：原子替换，失败自动还原
# 不用 install 直接写目标：它边写边 truncate，中途失败（磁盘满、被信号打断）
# 会留下半截二进制，服务下次启动直接崩。改成"同目录临时文件 → chmod → mv"，
# 同一文件系统内 mv 是原子的，目标要么是旧版要么是新版。
oc_upgrade_install() {
    local newbin="$1" target="$2" tmp bak
    # 与 oc_upgrade_begin 同一个备份名（$$ 在 $(...) 子壳里仍是父 shell 的 PID）
    bak="${target}.bak.$$"
    tmp="${target}.new.$$"
    if cp -f -- "$newbin" "$tmp" 2>/dev/null \
            && chmod 755 "$tmp" 2>/dev/null \
            && mv -f -- "$tmp" "$target" 2>/dev/null; then
        return 0
    fi
    rm -f -- "$tmp" 2>/dev/null || true
    oc_err "替换二进制失败：$target"
    # 失败自动还原：目标可能已被写坏，用备份覆盖回去。
    # 这里只 cp 不删备份——调用方随后的 oc_upgrade_rollback 还要用它。
    if [[ -f "$bak" ]] && cp -f -- "$bak" "$target" 2>/dev/null; then
        chmod 755 "$target" 2>/dev/null || true
    fi
    return 1
}

# oc_upgrade_commit <bak>：删除备份，升级完成
oc_upgrade_commit() {
    local bak="$1"
    [[ -n "$bak" && -f "$bak" ]] && rm -f -- "$bak"
    return 0
}

# oc_upgrade_rollback <bak> <target>：还原并清理
# 用 cp 而不是 mv：还原本身失败时备份必须还在，调用方可以重试或留现场排查；
# 只有还原成功后才删备份，避免 /opt/oneclick/bin 里堆 .bak.<pid> 垃圾。
oc_upgrade_rollback() {
    local bak="$1" target="$2"
    if [[ -n "$bak" && -f "$bak" ]]; then
        if cp -f -- "$bak" "$target" 2>/dev/null; then
            chmod 755 "$target" 2>/dev/null || true
            rm -f -- "$bak" 2>/dev/null || true
            return 0
        fi
    fi
    return 1
}

# oc_upgrade_service_restart <unit> <was_active>
# 只在升级前处于运行状态的服务才重启（get.hy2.sh 的 restart_running_services
# 同款语义）：用户手动停掉的服务，升级不该把它拉起来——新二进制在下次
# 手动启动时自然生效。was_active=1 时重启并确认存活，0 时什么都不做。
oc_upgrade_service_restart() {
    local unit="$1" was_active="${2:-1}" d
    [[ "$was_active" == "1" ]] || return 0
    svc_restart "$unit"
    # 重启后立刻判活会误判：systemctl restart 返回时单元可能还在 activating
    # （ExecStartPre、端口还没释放），慢启动的内核会被当成"启动失败"而白白回滚。
    # 用退避重试覆盖慢启动：0.5 / 1 / 2 / 4 秒共 4 次，累计约 7.5 秒。
    # 个别环境的 sleep 不接受小数，退回 1 秒。
    for d in 0.5 1 2 4; do
        sleep "$d" 2>/dev/null || sleep 1
        svc_is_active "$unit" && return 0
    done
    return 1
}

# 打印升级前后版本对照
_oc_upgrade_report() {
    local name="$1" old="$2" new="$3"
    oc_kv "$name" "${old:-未知} → ${new:-未知}"
}

# ===== src/lib/proto_common.sh =====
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

# ===== src/proto/vless_reality.sh =====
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
ocp_vless_reality_dest_default() {
    printf '%s' "${OC_ARG_SNI:-www.debian.org}"
}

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
    chmod 600 "$tmp"
    if ! mv -f "$tmp" "$cfg"; then
        rm -f "$tmp"
        oc_err "写入 Xray 配置失败：$cfg"
        return 1
    fi
    chmod 600 "$cfg"
    printf '%s' "$cfg"
}

# 服务器地址：db.settings.ip 优先，其次实时探测（IPv6 原样返回，由调用方决定是否加方括号）
ocp_vless_reality_ip() {
    local ip
    # 双栈输出时由外层设置 OC_IP_OVERRIDE 指定本次渲染用的地址
    if [[ -n "${OC_IP_OVERRIDE:-}" ]]; then
        printf '%s' "$OC_IP_OVERRIDE"
        return 0
    fi
    # share 层已解析过地址列表且结果为空：这里不再各自重新探测（OC-07）
    [[ "${OC_IPS_RESOLVED:-0}" == "1" ]] && return 0
    ip="$(db_get settings ip "")"
    [[ -z "$ip" ]] && ip="$(net_primary_ip)"
    printf '%s' "$ip"
}

# 主机名片段：取不到 IP 返回 1（调用方据此报错，不产出坏节点）；
# IPv6 加方括号后才能拼进 URI / Surge / Loon 行。
ocp_vless_reality_host() {
    local ip
    ip="$(ocp_vless_reality_ip)"
    [[ -z "$ip" ]] && return 1
    [[ "$ip" == *:* ]] && ip="[${ip}]"
    printf '%s' "$ip"
}

# 渲染/重生成前统一校验 UUID（OC-05）：必须是标准 8-4-4-4-12 十六进制
ocp_vless_reality_creds_ok() {
    oc_cred_ok vless_reality uuid "$(db_get vless_reality uuid "")"
}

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
    local dir unit bin cfg port uuid sid sni dest priv pub ip transport path
    local ver="" asset tmp kp
    local -a kv=()

    oc_require_root
    os_detect

    if db_has "$key"; then
        if ! db_is_installed "$key"; then
            oc_warn "检测到上次未完成的 VLESS-Reality 安装（配置残留），本次将覆盖"
        elif [[ "$OC_YES" == "1" ]]; then
            oc_die "VLESS-Reality 已安装（--yes 模式不覆盖；请先 --uninstall）"
        elif ! oc_confirm "VLESS-Reality 已安装，是否重新安装（覆盖配置）？" n; then
            oc_info "已取消安装"
            return 0
        fi
    fi

    oc_title "安装 VLESS-Reality"
    os_dep_install base || oc_die "系统依赖安装失败"

    # 端口先判，避免下载完才发现被占用
    port="$(ocp_vless_reality_port)" || return 1

    # dest 与端口一起问完再下载：以前放在下载之后，是唯一"下载完才突然要输入"的提问，
    # 提示又被 $(...) 吞掉，实际表现就是安装无声卡住、按一次回车才继续。
    ocp_vless_reality_dest
    sni="$VLR_SNI"
    dest="$VLR_DEST"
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
        tmp="$(mktemp -d "${TMPDIR:-/tmp}/oneclick-xray.XXXXXX")" || oc_die "创建临时目录失败"
        # Xray 每个资产都有同名 .dgst（内含 SHA2-256），下载即校验
        if ! dl_verify_fetch "https://github.com/XTLS/Xray-core/releases/download/$ver/$asset" \
                "$tmp/xray.zip" dgst "$asset"; then
            rm -rf "$tmp"
            oc_die "Xray-core 下载或校验失败"
        fi
        if ! dl_unzip "$tmp/xray.zip" "$tmp/unzip"; then
            rm -rf "$tmp"
            oc_die "Xray-core 解压失败"
        fi
        if [[ ! -f "$tmp/unzip/xray" ]]; then
            rm -rf "$tmp"
            oc_die "压缩包内未找到 xray 可执行文件"
        fi
        if ! cp -f "$tmp/unzip/xray" "$bin" || ! chmod 755 "$bin"; then
            rm -rf "$tmp"
            oc_die "安装 xray 到 $bin 失败"
        fi
        rm -rf "$tmp"
        if ! "$bin" version >/dev/null 2>&1; then
            oc_die "xray 无法执行（CPU 架构不匹配？）"
        fi
        oc_ok "xray 已安装：$("$bin" version 2>/dev/null | head -n1)"
    fi

    # XHTTP 传输自 Xray v24.10.31 才有；老内核会在配置自检时报
    # "unknown transport protocol: xhttp"，这里提前给出可执行的结论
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
    if ! cfg="$(ocp_vless_reality_cfg_write "$port" "$uuid" "$priv" "$sni" "$sid" "$dest" "$transport" "$path")"; then
        oc_die "写入配置失败（目录：$dir）"
    fi
    oc_ok "配置已写入：$cfg"

    if ! "$bin" run -test -c "$cfg" >/dev/null 2>&1; then
        oc_err "Xray 配置自检失败，输出如下："
        "$bin" run -test -c "$cfg" 2>&1 | tail -n 20 >&2
        oc_die "已中止（配置保留在 $cfg 供排查）"
    fi

    unit="$(oc_unit_name "$key")"
    svc_create "$unit" "$bin run -c $cfg" "OneClick VLESS-Reality (Xray-core)"
    # 重装时先 stop 再 start（oc_service_cycle start），否则 svc_start 空操作、仍跑旧配置
    if ! oc_service_cycle "$unit" start; then
        oc_err "VLESS-Reality 启动失败，最近日志："
        svc_logs "$unit" 30 >&2
        oc_die "安装中止（配置保留在 $cfg）"
    fi
    oc_ok "服务已启动：$unit"

    kv=(port "$port" server_name "$sni" dest "$dest" transport "$transport" xhttp_path "$path")
    if [[ "$transport" == "xhttp" ]]; then
        kv+=(flow "")
    else
        kv+=(flow "xtls-rprx-vision")
    fi
    kv+=(version "$ver" created "$(os_now)")
    db_set_many "$key" "${kv[@]}"
    db_mark_installed "$key"
    ip="$(net_primary_ip)"
    [[ -n "$ip" ]] && db_setting ip "$ip"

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

# 升级 xray 内核。只换二进制，不动配置。
# 两道关卡：换完先用新二进制跑 `xray run -test` 校验现有配置；重启后确认存活。
# 任一关失败都还原旧版本并重启，备份保留到确认存活为止。
proto_vless_reality_upgrade() {
    local key="vless_reality" bin cfg unit asset tag digest tmp cur newver bak now
    oc_require_root
    os_detect
    if ! db_is_installed "$key"; then
        oc_err "VLESS-Reality 未安装；请用 --install vless_reality"
        return 1
    fi
    bin="$OC_BIN_DIR/xray"
    cfg="$(oc_proto_dir "$key")/config.json"
    unit="$(oc_unit_name "$key")"
    local was_active=0
    svc_is_active "$unit" && was_active=1
    asset="$(ocp_vless_reality_asset)" || { oc_err "当前架构 ${OC_ARCH} 无 Xray 预编译包"; return 1; }

    cur="$(oc_bin_version "$bin" || true)"
    tag="$(dl_latest_tag XTLS/Xray-core)"
    [[ -n "$tag" ]] || { oc_err "取不到 Xray-core 最新版本号（网络或 API 限流）"; return 1; }
    newver="${tag#v}"
    if [[ -n "$cur" && "$cur" == "$newver" ]]; then
        oc_ok "xray 已是最新：$cur"
        return 0
    fi
    oc_info "xray：${cur:-未知} → ${newver}"

    tmp="$(mktemp -d "${TMPDIR:-/tmp}/oneclick-xray-up.XXXXXX")" || return 1
    digest="$(dl_asset_digest XTLS/Xray-core "$tag" "$asset")"
    if [[ -n "$digest" ]]; then
        dl_verify_fetch "https://github.com/XTLS/Xray-core/releases/download/$tag/$asset" \
            "$tmp/xray.zip" none "$asset" "" "$digest" || { rm -rf "$tmp"; return 1; }
    else
        dl_verify_fetch "https://github.com/XTLS/Xray-core/releases/download/$tag/$asset" \
            "$tmp/xray.zip" dgst "$asset" || { rm -rf "$tmp"; return 1; }
    fi
    if ! dl_unzip "$tmp/xray.zip" "$tmp/x" || [[ ! -f "$tmp/x/xray" ]]; then
        rm -rf "$tmp"; oc_err "解压后未找到 xray 可执行文件"; return 1
    fi

    bak="$(oc_upgrade_begin "$bin")" || { rm -rf "$tmp"; return 1; }
    if ! oc_upgrade_install "$tmp/x/xray" "$bin"; then
        rm -rf "$tmp"; oc_upgrade_rollback "$bak" "$bin"
        return 1
    fi
    rm -rf "$tmp"

    # 关卡一：新二进制能否解析现有配置
    if ! "$bin" run -test -c "$cfg" >/dev/null 2>&1; then
        oc_err "新版本 xray 无法通过现有配置自检，正在回滚："
        "$bin" run -test -c "$cfg" 2>&1 | tail -n 10 >&2
        oc_upgrade_rollback "$bak" "$bin" && oc_upgrade_service_restart "$unit" "$was_active"
        oc_err "已回滚到 ${cur:-旧版本}"
        return 1
    fi

    # 关卡二：重启后是否存活
    if ! oc_upgrade_service_restart "$unit" "$was_active"; then
        oc_err "新版本 xray 启动失败，正在回滚："
        svc_logs "$unit" 20 >&2
        oc_upgrade_rollback "$bak" "$bin" && oc_upgrade_service_restart "$unit" "$was_active"
        oc_err "已回滚到 ${cur:-旧版本}"
        return 1
    fi

    oc_upgrade_commit "$bak"
    now="$(oc_bin_version "$bin" || true)"
    _oc_upgrade_report "xray" "$cur" "$now"
    oc_ok "VLESS-Reality 内核已升级并重启"
}

proto_vless_reality_status() {
    proto_status_std vless_reality
}

proto_vless_reality_link() {
    local key="vless_reality" uuid ip port sni sid pub name transport path qpath
    if ! db_has "$key"; then
        oc_err "VLESS-Reality 未安装"
        return 1
    fi
    ocp_vless_reality_creds_ok || return 1
    uuid="$(db_get "$key" uuid "")"
    port="$(db_get "$key" port "")"
    sni="$(db_get "$key" server_name "www.debian.org")"
    sid="$(db_get "$key" short_id "")"
    pub="$(db_get "$key" public_key "")"
    transport="$(ocp_vless_reality_transport)"
    path="$(ocp_vless_reality_path)"
    if [[ -z "$uuid" || -z "$sid" || -z "$pub" ]]; then
        oc_err "状态库缺少 uuid / short_id / public_key，请重新安装"
        return 1
    fi
    # URI 是 host:port 连写，IPv6 必须加方括号
    ip="$(ocp_vless_reality_host)" || {
        oc_err "无法获取服务器公网 IP（可执行 oneclick --check-ip 后重试）"
        return 1
    }
    name="${OC_PROTO_TITLE[$key]:-VLESS-Reality}"
    # support-x25519mlkem768=true：Xray >= 26.9.9 的 REALITY 服务端强制要求
    # ClientHello 带 X25519MLKEM768；mihomo v1.19.31+ 从链接读取该开关，
    # 未识别该参数的老客户端会直接忽略，不影响兼容性。
    # XHTTP 的 flow 必须缺省（只对 RAW/TCP 生效），路径按 RFC3986 编码后再进 query。
    if [[ "$transport" == "xhttp" ]]; then
        qpath="${path//\//%2F}"
        printf 'vless://%s@%s:%s?encryption=none&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&support-x25519mlkem768=true&type=xhttp&path=%s&mode=auto#%s\n' \
            "$uuid" "$ip" "$port" "$sni" "$pub" "$sid" "$qpath" "$name"
        return 0
    fi
    printf 'vless://%s@%s:%s?encryption=none&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&support-x25519mlkem768=true&type=tcp&flow=xtls-rprx-vision#%s\n' \
        "$uuid" "$ip" "$port" "$sni" "$pub" "$sid" "$name"
}

proto_vless_reality_regen() {
    local key="vless_reality" port uuid priv pub sni sid dest cfg unit bin transport path
    oc_require_root
    if ! db_has "$key"; then
        oc_err "VLESS-Reality 未安装，无法重生成配置"
        return 1
    fi
    port="$(db_get "$key" port "")"
    uuid="$(db_get "$key" uuid "")"
    priv="$(db_get "$key" private_key "")"
    pub="$(db_get "$key" public_key "")"
    sni="$(db_get "$key" server_name "")"
    sid="$(db_get "$key" short_id "")"
    dest="$(db_get "$key" dest "")"
    transport="$(ocp_vless_reality_transport)"
    path="$(ocp_vless_reality_path)"

    # regen 是可恢复操作：预期失败一律 oc_err + return 1，让菜单/CLI 拿到退出码
    # 并走回滚（oc_die 会 exit 整个进程，菜单里的失败提示与回滚都执行不到）
    local missing=""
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
        oc_err "XHTTP 路径无效：${path}（需以 / 开头，请重新安装）"
        return 1
    fi

    bin="$OC_BIN_DIR/xray"
    [[ -x "$bin" ]] || { oc_err "缺少 $bin，请重新安装"; return 1; }
    if [[ "$transport" == "xhttp" ]]; then
        local v
        v="$(oc_bin_version "$bin" || true)"
        if [[ -n "$v" ]] && oc_version_gt 24.10.31 "$v"; then
            oc_err "当前 Xray ${v} 不支持 XHTTP（需 ≥24.10.31），请先升级内核"
            return 1
        fi
    fi

    local dir staging
    dir="$(oc_proto_dir "$key")"
    cfg="$dir/config.json"
    # staging 必须保留 .json 扩展名：xray 按扩展名判断配置格式，
    # config.json.new 会被判成未知格式（Failed to get format），自检必然失败。
    staging="$dir/config.staging.json"
    # 先写 staging 再自检：校验不过时在线配置原封不动，服务继续用旧配置跑
    if ! ocp_vless_reality_cfg_write "$port" "$uuid" "$priv" "$sni" "$sid" "$dest" "$transport" "$path" "$staging" >/dev/null; then
        rm -f "$staging"
        oc_err "写入配置失败"
        return 1
    fi
    if ! "$bin" run -test -c "$staging" >/dev/null 2>&1; then
        "$bin" run -test -c "$staging" 2>&1 | tail -n 20 >&2
        rm -f "$staging"
        oc_err "新配置自检失败，已保留旧配置（请检查状态库字段）"
        return 1
    fi
    mv -f "$staging" "$cfg" || { oc_err "替换配置失败：$cfg"; return 1; }
    chmod 600 "$cfg" 2>/dev/null || true

    unit="$(oc_unit_name "$key")"
    if ! oc_service_cycle "$unit" restart; then
        oc_err "重启失败，最近日志："
        svc_logs "$unit" 30 >&2
        return 1
    fi
    oc_ok "配置已重写并重启：$cfg"
    proto_vless_reality_status
}

proto_vless_reality_clash() {
    local key="vless_reality" ip port uuid sni sid pub name transport path
    if ! db_has "$key"; then
        oc_err "VLESS-Reality 未安装"
        return 1
    fi
    ocp_vless_reality_creds_ok || return 1
    ip="$(ocp_vless_reality_ip)"
    port="$(db_get "$key" port "")"
    uuid="$(db_get "$key" uuid "")"
    sni="$(db_get "$key" server_name "www.debian.org")"
    sid="$(db_get "$key" short_id "")"
    pub="$(db_get "$key" public_key "")"
    transport="$(ocp_vless_reality_transport)"
    path="$(ocp_vless_reality_path)"
    name="${OC_PROTO_TITLE[$key]:-VLESS-Reality}"
    [[ -z "$ip" ]] && return 1
    printf '  - name: "%s"\n' "$name"
    printf '    type: vless\n'
    printf '    server: "%s"\n' "$ip"
    printf '    port: %s\n' "$port"
    printf '    uuid: %s\n' "$uuid"
    if [[ "$transport" == "xhttp" ]]; then
        # mihomo 自 v1.19.22 起支持 xhttp 传输（在此之前 network: xhttp 会被拒）
        printf '    network: xhttp\n'
    else
        printf '    network: tcp\n'
    fi
    printf '    tls: true\n'
    printf '    udp: true\n'
    # XHTTP 不能带 flow：xtls-rprx-vision 只在 RAW/TCP 下有效
    [[ "$transport" == "xhttp" ]] || printf '    flow: xtls-rprx-vision\n'
    printf '    servername: %s\n' "$sni"
    printf '    reality-opts:\n'
    printf '      public-key: %s\n' "$pub"
    printf '      short-id: %s\n' "$sid"
    # mihomo 默认会把 uTLS 的 ML-KEM 密钥共享剥掉，而 Xray >= 26.9.9 的 REALITY
    # 服务端强制要求 ClientHello 带 X25519MLKEM768（XTLS/REALITY 8cdf7bf），
    # 不开这个开关就是握手被拒。mihomo v1.19.31+ 才认该字段，旧版忽略。
    printf '      support-x25519mlkem768: true\n'
    printf '    client-fingerprint: chrome\n'
    if [[ "$transport" == "xhttp" ]]; then
        printf '    xhttp-opts:\n'
        printf '      path: %s\n' "$path"
        printf '      mode: auto\n'
    fi
}

# Surge 自 iOS 6.0.0 / Mac 6.12.0 起支持 VLESS，含 REALITY。
# 参数名以官方手册 policies/vless.html 为准：REALITY 由 reality-public-key 开启，
# 没有独立的 reality=true 开关；short-id 对应 reality-short-id；用户名参数叫 username。
proto_vless_reality_surge() {
    local key="vless_reality" ip port uuid sni sid pub name line transport path
    if ! db_has "$key"; then
        oc_err "VLESS-Reality 未安装"
        return 1
    fi
    ocp_vless_reality_creds_ok || return 1
    ip="$(ocp_vless_reality_ip)"
    [[ -n "$ip" ]] || return 1
    port="$(db_get "$key" port "")"
    uuid="$(db_get "$key" uuid "")"
    sni="$(db_get "$key" server_name "www.debian.org")"
    sid="$(db_get "$key" short_id "")"
    pub="$(db_get "$key" public_key "")"
    transport="$(ocp_vless_reality_transport)"
    path="$(ocp_vless_reality_path)"
    [[ -n "$port" && -n "$uuid" && -n "$sid" && -n "$pub" ]] || return 1
    name="${OC_PROTO_TITLE[$key]:-VLESS-Reality}"
    # reality-public-key 隐含 TLS，不需要 tls=true（手册明确说明）
    line="$name = vless, $ip, $port, username=$uuid"
    # XHTTP 下没有 flow（Vision 在 XHTTP 上要配 VLESS Encryption 才生效，不用）；
    # 该传输需 Surge iOS 6.0.0+ / Mac 6.12.0+ 的版本才支持 xhttp 参数。
    if [[ "$transport" == "xhttp" ]]; then
        line+=", sni=$sni, reality-public-key=$pub, reality-short-id=$sid"
        line+=", xhttp=true, xhttp-path=$path"
    else
        line+=", flow=xtls-rprx-vision"
        line+=", reality-public-key=$pub, reality-short-id=$sid, sni=$sni"
    fi
    printf '%s\n' "$line"
}

proto_vless_reality_singbox() {
    local key="vless_reality" ip port uuid sni sid pub name transport
    if ! db_has "$key"; then
        oc_err "VLESS-Reality 未安装"
        return 1
    fi
    ocp_vless_reality_creds_ok || return 1
    transport="$(ocp_vless_reality_transport)"
    if [[ "$transport" == "xhttp" ]]; then
        # sing-box 的 VLESS outbound 只支持 tcp/ws/http/h2/grpc/quic，文档里没有 xhttp
        oc_err "sing-box 客户端不支持 XHTTP 传输；该节点请用 Surge/Loon/mihomo"
        return 1
    fi
    ip="$(ocp_vless_reality_ip)"
    port="$(db_get "$key" port "")"
    uuid="$(db_get "$key" uuid "")"
    sni="$(db_get "$key" server_name "www.debian.org")"
    sid="$(db_get "$key" short_id "")"
    pub="$(db_get "$key" public_key "")"
    name="${OC_PROTO_TITLE[$key]:-VLESS-Reality}"
    [[ -z "$ip" ]] && return 1
    # Xray >= 26.9.8 的 REALITY 要求 ClientHello 的 key_share 里 X25519MLKEM768 排在 X25519 之前
    # （SagerNet/sing-box#4520，issue 仍 open）。sing-box <= 1.14.4 的 uTLS 还在过滤这个 group，
    # 连本项目服务端会被静默 fallback 到 dest、客户端报 reality verification failed；1.14.5 起
    # 已删掉这段过滤（只覆盖 chrome 指纹，firefox/safari/edge/ios/qq 仍无混合密钥共享、
    # randomized 不稳定）。片段仍按标准格式输出，但必须让用户知道版本边界。
    # 另：1.14.5+ 的 ClientHello 从约 500 字节涨到约 1.7KB，部分网络（如俄区 DPI）会截断 TLS
    # 记录甚至整 IP 封禁，临时规避是把 utls.fingerprint 改成 firefox。
    oc_warn "sing-box ≤1.14.4 连不上 Xray ≥26.9.8 的 REALITY（上游 issue #4520），≥1.14.5 已修复；部分网络下大 ClientHello 可能被 DPI 拦截，可把 fingerprint 改成 firefox" >&2
    # uuid / shortId 是凭据，走环境变量传给 jq，不进 argv（--arg 会让它出现在 ps -ef 里）
    OC_JQ_UUID="$uuid" OC_JQ_SID="$sid" jq -c -n \
        --arg tag "$name" \
        --arg server "$ip" \
        --argjson port "$port" \
        --arg sni "$sni" \
        --arg pbk "$pub" \
        '{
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
proto_vless_reality_loon() {
    local key="vless_reality" ip port uuid sni sid pub name transport path
    if ! db_has "$key"; then
        oc_err "VLESS-Reality 未安装"
        return 1
    fi
    ocp_vless_reality_creds_ok || return 1
    ip="$(ocp_vless_reality_ip)"
    port="$(db_get "$key" port "")"
    uuid="$(db_get "$key" uuid "")"
    sni="$(db_get "$key" server_name "www.debian.org")"
    sid="$(db_get "$key" short_id "")"
    pub="$(db_get "$key" public_key "")"
    transport="$(ocp_vless_reality_transport)"
    path="$(ocp_vless_reality_path)"
    [[ -n "$ip" && -n "$uuid" && -n "$sid" && -n "$pub" ]] || return 1
    name="$(oc_loon_name "$key")"
    if [[ "$transport" == "xhttp" ]]; then
        # Loon 3.5.4 起支持 XHTTP（官方文档 docs/Node 的 XHTTP 一节，DL/2026-12 更新）。
        # 参数依据官方「基础参数 / 传输模式 / ALPN 与 HTTP 版本」：
        #   - VLESS + REALITY 要显式 over-tls=true（public-key 并不自动开启 TLS）
        #   - REALITY 固定走 HTTP/2 → alpn=h2
        #   - 没配置独立下行时 xhttp-mode=auto 取 stream-one（服务端 mode=auto 接受）
        #   - XHTTP 下不带 flow（Vision 只用于 RAW/TCP）
        # 其余 TLS/REALITY 参数与 tcp 分支一致（tls-profile=chrome147 等）。
        printf '%s = VLESS,%s,%s,"%s",transport=xhttp,path=%s,host=%s,alpn=h2,over-tls=true,public-key="%s",short-id=%s,sni=%s,tls-profile=chrome147,xhttp-mode=auto,udp=true,block-quic=false\n' \
            "$name" "$ip" "$port" "$uuid" "$path" "$sni" "$pub" "$sid" "$sni"
        return 0
    fi
    # 参数对齐 Loon 官方示例（LoonExampleConfig/Nodes/ExampleNodes.list 的
    # vlessReality 行）：flow 紧跟 transport，public-key/short-id 在 sni 之前。
    # tls-profile 的合法值见该文件注释：global/default/safari-ios18/
    # safari-ios-26/chrome/chrome147 —— chrome 与 chrome147 都合法。
    printf '%s = VLESS,%s,%s,"%s",transport=tcp,flow=xtls-rprx-vision,over-tls=true,public-key="%s",short-id=%s,sni=%s,tls-profile=chrome147,udp=true,block-quic=false\n' \
        "$name" "$ip" "$port" "$uuid" "$pub" "$sid" "$sni"
}

# ===== src/proto/hysteria2.sh =====
# ============================================================
# proto/hysteria2.sh —— Hysteria2（apernet/hysteria v2 官方二进制）
# 对外：proto_hysteria2_meta/install/uninstall/status/link/regen/clash/surge/singbox
# 内部辅助函数：见下方定义（私有前缀 ocp）
# 说明：本文件是 build.sh 拼接的单文件片段，不写 shebang、不 source、不 set -e
# ============================================================

# ---------- 内部辅助 ----------

ocp_hy2_dir() {
    oc_proto_dir hysteria2
}

ocp_hy2_cfg() {
    printf '%s/config.yaml' "$(oc_proto_dir hysteria2)"
}

ocp_hy2_default_port() {
    local port
    port="$(db_get hysteria2 port "")"
    printf '%s' "${port:-$(net_port_random)}"
}

# 端口校验统一委托 lib/net.sh 的 _net_port_num（唯一权威实现，含去前导零）
ocp_hy2_port_ok() {
    _net_port_num "${1:-}" >/dev/null
}

# 端口段校验，合法则归一化为 "start-end"
ocp_hy2_hop_ok() {
    local start="${1:-}" end="${2:-}"
    ocp_hy2_port_ok "$start" || return 1
    ocp_hy2_port_ok "$end" || return 1
    start=$((10#$start))
    end=$((10#$end))
    (( start < end )) || return 1
    printf '%s-%s' "$start" "$end"
}

# 密码与混淆密码的字符集校验：非法就拒绝，绝不静默改写用户输入。
# 依据是这两个值在输出里的四处裸插位置，凡是能破坏这些格式的字符一律禁：
#   - URI（proto_hysteria2_link）：hysteria2://<pw>@host:port/?query#name，密码在用户信息段，
#     @ / ? # & = : % + 与空白都会截断或改写 URI 语义；
#   - Clash/mihomo YAML（proto_hysteria2_clash）：password: "<pw>" 是双引号标量，
#     " \ 与换行/控制字符会让整份配置解析失败；
#   - Surge 行（proto_hysteria2_surge）：password=<pw> 在逗号分隔的参数表里，逗号与空白会被
#     当成下一个参数；
#   - Loon 行（proto_hysteria2_loon）："<pw>" 被双引号包住，" 与逗号同样致命。
# sing-box 侧走 jq 环境变量本身安全，但服务端与客户端必须是同一个密码，所以统一取最严交集：
# 只放行 URI 非保留字符 A-Za-z0-9-._~（os_random_token / os_random_hex 的输出天然满足）。
ocp_hy2_pw_ok() {
    local s="${1:-}"
    [[ -n "$s" && "$s" != *[!A-Za-z0-9._~-]* ]]
}

# 渲染前的最后一道门：库里若是历史遗留的非法密码/混淆密码（早期版本没做字符集校验），
# 裸插进 URI / Clash YAML / Surge 参数表 / Loon 行会产出解析不了的坏节点；宁可不给这个
# 格式的节点，也不给一份坏配置。混淆密码为空（没开 salamander）时不校验。
ocp_hy2_creds_ok() {
    local pw="${1:-}" obfs_pw
    obfs_pw="$(db_get hysteria2 obfs_password "")"
    oc_cred_ok hysteria2 password "$pw" || return 1
    [[ -z "$obfs_pw" ]] || oc_cred_ok hysteria2 obfs_password "$obfs_pw" || return 1
    return 0
}

# 上游资产架构别名：amd64/arm64/arm(armv7l)/386
ocp_hy2_arch() {
    case "${OC_ARCH:-}" in
        amd64|arm64) printf '%s' "$OC_ARCH" ;;
        armv7l) printf 'arm' ;;
        i386) printf '386' ;;
        *) return 1 ;;
    esac
}

# 下载结果必须是有效二进制（镜像/代理常返回 HTML 错误页）——复用 dl.sh 的统一结构校验
ocp_hy2_check_elf() {
    _dl_check_elf "${1:-}"
}

ocp_hy2_yaml_escape() {
    local s="${1:-}"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    printf '%s' "$s"
}

# 取 latest 失败时让用户手输版本标签（GitHub API 可能限流）
ocp_hy2_fetch_bin() {
    local out="${1:-}" arch asset tag url
    arch="$(ocp_hy2_arch)" || return 1
    asset="hysteria-linux-${arch}"
    tag="$(dl_latest_tag apernet/hysteria)"
    if [[ -z "$tag" ]]; then
        # GitHub API 限流时退官方 update API（get.hy2.sh 同款，无限流）
        tag="$(dl_hy2_latest_tag)"
    fi
    if [[ -z "$tag" ]]; then
        oc_warn "直接从 GitHub 获取最新版失败（网络或 API 受限）"
        tag="$(oc_ask "请手动输入 Hysteria 版本标签（例如 app/v2.13.0）" "app/v2.13.0")"
        [[ -n "$tag" ]] || return 1
    fi
    url="https://github.com/apernet/hysteria/releases/download/${tag}/${asset}"
    # 整个 release 共用一份 hashes.txt，按资产 basename 匹配
    dl_verify_fetch "$url" "$out" hashlist "$asset"
}

# 写服务端 YAML（/etc/oneclick/hysteria2/config.yaml，600）；内容无变化时不重写
ocp_hy2_write_config() {
    local port="$1" pw="$2" cert="$3" key="$4" obfs="$5" obfs_pw="$6" hop="${7:-}"
    local dir cfg tmp epw eopw listen
    dir="$(ocp_hy2_dir)"
    cfg="$(ocp_hy2_cfg)"
    epw="$(ocp_hy2_yaml_escape "$pw")"
    mkdir -p "$dir" || return 1
    chmod 700 "$dir" 2>/dev/null || true
    tmp="${cfg}.tmp.$$"
    listen="$port"
    [[ -n "$hop" ]] && listen="${port},${hop}"
    {
        cat <<EOF
listen: :${listen}

auth:
  type: password
  password: "${epw}"

tls:
  cert: ${cert}
  key: ${key}
EOF
        if [[ "$obfs" == "salamander" ]]; then
            eopw="$(ocp_hy2_yaml_escape "$obfs_pw")"
            cat <<EOF

obfs:
  type: salamander
  salamander:
    password: "${eopw}"
EOF
        fi
        cat <<EOF

masquerade:
  type: proxy
  proxy:
    url: https://news.ycombinator.com/
    rewriteHost: true
EOF
    } > "$tmp" || { rm -f -- "$tmp"; return 1; }
    chmod 600 "$tmp" 2>/dev/null || true
    if [[ -f "$cfg" ]] && cmp -s "$tmp" "$cfg"; then
        rm -f -- "$tmp"
        chmod 600 "$cfg" 2>/dev/null || true
        return 0
    fi
    mv -f -- "$tmp" "$cfg" || { rm -f -- "$tmp"; return 1; }
    chmod 600 "$cfg" 2>/dev/null || true
}

ocp_hy2_write_unit() {
    # 沙箱参数与官方 get.hy2.sh 生成的 unit 一致：hysteria 需要三个能力
    # （NET_ADMIN 管端口跳跃的 nft 转发、NET_BIND_SERVICE 绑低端口、NET_RAW）。
    # 其余加固项（NoNewPrivileges 等）已由 svc_create 统一写入。
    svc_create "$(oc_unit_name hysteria2)" \
        "${OC_BIN_DIR}/hysteria server -c $(ocp_hy2_cfg)" \
        "OneClick Hysteria2" \
        "Environment=HYSTERIA_LOG_LEVEL=info" \
        "CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW" \
        "AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW"
}

# 清理 hysteria 端口跳跃留下的 nft 表（table ip/ip6 hysteria_<hash>）。
# hysteria 退出时会尝试自清，但 systemctl stop 后实测 IPv6 表仍残留。
# 只删名字以 hysteria_ 开头的表，不碰用户自己的规则。
ocp_hy2_clean_hop_rules() {
    command -v nft >/dev/null 2>&1 || return 0
    local fam t
    for fam in ip ip6; do
        # nft list tables 输出形如 "table ip6 hysteria_e7aaa587"
        while read -r t; do
            [[ -n "$t" ]] || continue
            nft delete table "$fam" "$t" 2>/dev/null \
                && oc_info "已清理端口跳跃转发规则：table $fam $t"
        done < <(nft list tables 2>/dev/null | awk -v f="$fam" '$1=="table" && $2==f && $3 ~ /^hysteria_/ {print $3}')
    done
    return 0
}

# 对外 IP：优先 db 里缓存的 settings.ip，避免每次外联探测。
# 探测失败返回空串，由调用方报错——绝不能兜底成 0.0.0.0 静默产出坏节点。
ocp_hy2_ip() {
    local ip
    # 双栈输出时由外层设置 OC_IP_OVERRIDE 指定本次渲染用的地址
    if [[ -n "${OC_IP_OVERRIDE:-}" ]]; then
        printf '%s' "$OC_IP_OVERRIDE"
        return 0
    fi
    # share 层已解析过地址列表且结果为空：这里不再各自重新探测（OC-07）
    [[ "${OC_IPS_RESOLVED:-0}" == "1" ]] && return 0
    ip="$(db_setting ip)"
    if [[ -z "$ip" ]]; then
        ip="$(net_primary_ip)"
    fi
    printf '%s' "$ip"
}

# 主机名片段：取不到 IP 返回 1（调用方据此报错，不产出坏节点）；
# IPv6 必须加方括号才能拼进 URI/Surge/Loon 行。
ocp_hy2_host() {
    local ip
    ip="$(ocp_hy2_ip)"
    [[ -z "$ip" ]] && return 1
    [[ "$ip" == *:* ]] && ip="[${ip}]"
    printf '%s' "$ip"
}

# 自签证书才跳过校验；acme/existing 为真实证书
ocp_hy2_insecure() {
    if [[ "$(db_get hysteria2 tls_mode self)" == "self" ]]; then
        printf '1'
    else
        printf '0'
    fi
}

ocp_hy2_name() {
    printf '%s' "${OC_PROTO_TITLE[hysteria2]:-Hysteria2}"
}

# ---------- SPEC §10 契约函数 ----------

proto_hysteria2_meta() {
    printf 'title=%s\n' "$(ocp_hy2_name)"
    printf 'desc=UDP/QUIC 高丢包抗性协议，支持 salamander 混淆与端口跳跃\n'
    printf 'port=%s\n' "$(db_get hysteria2 port "")"
    printf 'udp=yes\n'
    printf 'cert=yes\n'
}

proto_hysteria2_install() {
    local unit port mode sni_hint crt_file key_file sni pw obfs obfs_pw
    local hop pubip tmpbin arch

    oc_require_root
    [[ -n "${OC_ARCH:-}" ]] || os_detect

    # 1. 判重：以 installed 登记为准，只有残留配置视为上次未完成
    if db_has hysteria2; then
        if ! db_is_installed hysteria2; then
            oc_warn "检测到上次未完成的 Hysteria2 安装（配置残留），本次将覆盖"
        elif [[ "${OC_YES:-0}" == "1" ]]; then
            oc_die "Hysteria2 已安装；非交互模式不覆盖，请先卸载后重装"
        elif ! oc_confirm "Hysteria2 已安装，是否重新安装（覆盖配置）？" n; then
            oc_info "已取消"
            return 0
        fi
    fi

    # 2. 端口（UDP，先判占用再下载，避免白下几十 MB）：统一走 oc_port_negotiate
    if ! port="$(oc_port_negotiate hysteria2 udp --prompt "Hysteria2 监听端口（UDP）")"; then
        oc_die "Hysteria2 端口协商失败，安装已中止"
    fi

    # 3. 依赖与二进制
    arch="$(ocp_hy2_arch)" || oc_die "Hysteria2 不支持当前架构：${OC_ARCH:-未知}（支持 amd64/arm64/armv7l/i386）"
    os_dep_install base || oc_die "基础依赖安装失败，无法继续"

    oc_info "下载 Hysteria2 官方二进制（apernet/hysteria，linux-${arch}）..."
    tmpbin="$(mktemp)" || oc_die "无法创建临时文件"
    if ! ocp_hy2_fetch_bin "$tmpbin"; then
        rm -f -- "$tmpbin"
        oc_die "Hysteria2 下载失败；请检查网络，或设环境变量 OC_GH_PROXY=<镜像前缀> 后重试"
    fi
    if ! ocp_hy2_check_elf "$tmpbin"; then
        rm -f -- "$tmpbin"
        oc_die "下载内容不是有效 ELF 二进制（可能是镜像返回了错误页），请更换镜像重试"
    fi
    cp -f -- "$tmpbin" "${OC_BIN_DIR}/hysteria" || {
        rm -f -- "$tmpbin"
        oc_die "写入 ${OC_BIN_DIR}/hysteria 失败"
    }
    chmod 755 "${OC_BIN_DIR}/hysteria"
    rm -f -- "$tmpbin"
    oc_ok "二进制已安装：${OC_BIN_DIR}/hysteria"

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
    ocp_hy2_pw_ok "$pw" || oc_die "随机密码含非法字符（只允许 A-Z a-z 0-9 . _ ~ -），请重试"

    obfs="off"
    obfs_pw=""
    if oc_confirm "是否启用 salamander 混淆（obfs，抗主动探测，推荐）？" n; then
        obfs="salamander"
        obfs_pw="$(os_random_token 16)"
        if [[ ${#obfs_pw} -lt 16 ]]; then
            obfs_pw="$(os_random_hex 16)"
        fi
        ocp_hy2_pw_ok "$obfs_pw" || oc_die "随机混淆密码含非法字符（只允许 A-Z a-z 0-9 . _ ~ -），请重试"
    fi

    hop=""
    if oc_confirm "是否启用端口跳跃（UDP 端口段，由 hysteria 自身安排转发，停止时自动清理）？" n; then
        local hs he try=0
        # 端口段避开主端口：落在 20000-30000 内就改用 40000-50000
        hs=20000; he=30000
        if ((port >= hs && port <= he)); then hs=40000; he=50000; fi
        # 主端口落进端口段时 listen: :<port>,<起-止> 会让 hysteria 自身监听与端口跳跃的
        # nft 转发抢同一批 UDP 端口（服务起不来或转发错乱）。默认值已经避开主端口，但用户
        # 手输的段可能包含它：最多重问 3 次，仍冲突就跳过端口跳跃（宁可不开也不写坏配置）。
        while :; do
            hs="$(oc_ask "端口段起始" "$hs")"
            he="$(oc_ask "端口段结束" "$he")"
            hop="$(ocp_hy2_hop_ok "$hs" "$he" || true)"
            if [[ -z "$hop" ]]; then
                oc_warn "端口段无效（需 1-65535 且起始 < 结束），已跳过端口跳跃"
                break
            fi
            if (( port >= 10#${hop%%-*} && port <= 10#${hop##*-} )); then
                try=$((try + 1))
                if (( try >= 3 )); then
                    oc_warn "端口段 ${hop} 仍包含主端口 ${port}，已跳过端口跳跃（避免 listen 与转发规则冲突）"
                    hop=""
                    break
                fi
                oc_err "端口段 ${hop} 不能包含主端口 ${port}（会与 listen 冲突），请重新输入"
                continue
            fi
            break
        done
    fi

    # 6. 写配置
    ocp_hy2_write_config "$port" "$pw" "$crt_file" "$key_file" "$obfs" "$obfs_pw" "$hop" ||
        oc_die "写入配置失败：$(ocp_hy2_cfg)"
    oc_ok "配置已写入：$(ocp_hy2_cfg)"

    # 7. 服务（enable → stop → start → 轮询判活）
    unit="$(oc_unit_name hysteria2)"
    ocp_hy2_write_unit
    if ! oc_service_cycle "$unit" start; then
        oc_err "Hysteria2 启动失败，最近日志："
        svc_logs "$unit" 30 >&2
        oc_die "服务未能启动；请检查证书路径、UDP ${port} 是否被占用后重试"
    fi
    oc_ok "服务已启动：${unit}"
    # 登记证书使用者：ACME 续期后据此自动重启本服务
    # 先摘掉旧登记（重装可能换了域名），再按当前域名登记
    cert_unregister_user "$unit" 2>/dev/null || true
    cert_register_user "$sni" "$unit" 2>/dev/null || true

    [[ -n "$hop" ]] && oc_ok "端口跳跃已启用：UDP ${hop}（转发规则由 hysteria 管理）"

    # 9. 落库（一次批量写）
    db_set_many hysteria2 \
        port "$port" password "$pw" sni "$sni" tls_mode "$mode" \
        tls_cert "$crt_file" tls_key "$key_file" \
        obfs "$obfs" obfs_password "$obfs_pw" hop "$hop" created "$(os_now)"
    db_mark_installed hysteria2
    pubip="$(net_primary_ip)"
    [[ -n "$pubip" ]] && db_setting ip "$pubip"

    # 10. 收尾
    oc_ok "Hysteria2 安装完成"
    if [[ "${OC_YES:-0}" == "1" ]]; then
        proto_hysteria2_link
        return 0
    fi
    oc_hr
    oc_kv "协议" "Hysteria2（QUIC/UDP）"
    oc_kv "端口(UDP)" "${port}"
    oc_kv "密码" "${pw}"
    oc_kv "SNI" "${sni}"
    oc_kv "证书方式" "${mode}"
    if [[ "$obfs" == "salamander" ]]; then
        oc_kv "混淆" "salamander（已启用）"
        oc_kv "混淆密码" "${obfs_pw}"
    else
        oc_kv "混淆" "未启用"
    fi
    if [[ -n "$hop" ]]; then
        oc_kv "端口跳跃" "UDP ${hop}"
    else
        oc_kv "端口跳跃" "未启用"
    fi
    oc_kv "服务状态" "$(proto_hysteria2_status | head -1)"
    oc_hr
    share_print_info hysteria2
}

proto_hysteria2_uninstall() {
    # 公共卸载骨架 + 清 nft 端口跳跃规则（stop 后实测 IPv6 表仍残留）+ 注销证书登记
    proto_uninstall_std hysteria2 Hysteria2 \
        --pre-rm ocp_hy2_clean_hop_rules \
        --bins "${OC_BIN_DIR}/hysteria" \
        --bin-prompt "同时删除二进制 ${OC_BIN_DIR}/hysteria？" \
        --bin-warn "检测到其他 systemd 服务仍在引用 ${OC_BIN_DIR}/hysteria，保留不删" \
        --cert-unregister \
        --done "Hysteria2 已卸载（证书保留在 ${OC_CERT_DIR}，可复用）"
}

# 升级 hysteria 内核。hysteria 没有配置自检命令，唯一的不兼容信号就是
# "换完起不来"，所以备份必须留到重启确认存活之后。
proto_hysteria2_upgrade() {
    local bin cfg unit asset tag digest tmp cur newver bak now
    oc_require_root
    [[ -n "${OC_ARCH:-}" ]] || os_detect
    if ! db_is_installed hysteria2; then
        oc_err "Hysteria2 未安装；请用 --install hysteria2"
        return 1
    fi
    bin="${OC_BIN_DIR}/hysteria"
    cfg="$(ocp_hy2_cfg)"
    unit="$(oc_unit_name hysteria2)"
    local was_active=0
    svc_is_active "$unit" && was_active=1
    asset="hysteria-linux-$(ocp_hy2_arch)" || { oc_err "当前架构 ${OC_ARCH} 无 Hysteria2 构建"; return 1; }

    cur="$(oc_bin_version "$bin" || true)"
    tag="$(dl_latest_tag apernet/hysteria)"
    if [[ -z "$tag" ]]; then
        tag="$(dl_hy2_latest_tag)"
    fi
    [[ -n "$tag" ]] || { oc_err "取不到 Hysteria 最新版本号（网络或 API 限流）"; return 1; }
    newver="${tag##*/}"; newver="${newver#v}"
    if [[ -n "$cur" && "$cur" == "$newver" ]]; then
        oc_ok "hysteria 已是最新：$cur"
        return 0
    fi
    oc_info "hysteria：${cur:-未知} → ${newver}"

    tmp="$(mktemp -d "${TMPDIR:-/tmp}/oneclick-hy-up.XXXXXX")" || return 1
    digest="$(dl_asset_digest apernet/hysteria "$tag" "$asset")"
    if [[ -n "$digest" ]]; then
        dl_verify_fetch "https://github.com/apernet/hysteria/releases/download/$tag/$asset" \
            "$tmp/hysteria" none "$asset" "" "$digest" || { rm -rf "$tmp"; return 1; }
    else
        dl_verify_fetch "https://github.com/apernet/hysteria/releases/download/$tag/$asset" \
            "$tmp/hysteria" hashlist "$asset" || { rm -rf "$tmp"; return 1; }
    fi

    bak="$(oc_upgrade_begin "$bin")" || { rm -rf "$tmp"; return 1; }
    if ! oc_upgrade_install "$tmp/hysteria" "$bin"; then
        rm -rf "$tmp"; oc_upgrade_rollback "$bak" "$bin"; return 1
    fi
    rm -rf "$tmp"

    if ! oc_upgrade_service_restart "$unit" "$was_active"; then
        oc_err "新版本 hysteria 启动失败（配置可能不兼容），正在回滚："
        svc_logs "$unit" 20 >&2
        oc_upgrade_rollback "$bak" "$bin" && oc_upgrade_service_restart "$unit" "$was_active"
        oc_err "已回滚到 ${cur:-旧版本}"
        return 1
    fi

    oc_upgrade_commit "$bak"
    now="$(oc_bin_version "$bin" || true)"
    _oc_upgrade_report "hysteria" "$cur" "$now"
    oc_ok "Hysteria2 内核已升级并重启"
}

proto_hysteria2_status() {
    proto_status_std hysteria2
}

proto_hysteria2_link() {
    local pw port sni mode obfs obfs_pw hop host q
    pw="$(db_get hysteria2 password "")"
    port="$(db_get hysteria2 port "")"
    [[ -n "$pw" && -n "$port" ]] || return 1
    ocp_hy2_creds_ok "$pw" || return 1
    sni="$(db_get hysteria2 sni bing.com)"
    mode="$(db_get hysteria2 tls_mode self)"
    obfs="$(db_get hysteria2 obfs off)"
    obfs_pw="$(db_get hysteria2 obfs_password "")"
    hop="$(db_get hysteria2 hop "")"
    host="$(ocp_hy2_host)" || return 1
    q="sni=${sni}"
    if [[ "$mode" == "self" ]]; then
        q+="&insecure=1"
    fi
    if [[ "$obfs" == "salamander" && -n "$obfs_pw" ]]; then
        q+="&obfs=salamander&obfs-password=${obfs_pw}"
    fi
    # 端口跳跃按官方 URI 规范写进端口组件（:port,start-end），不是 mport 查询参数：
    # https://v2.hysteria.network/docs/developers/URI-Scheme/
    local portpart="$port"
    [[ -n "$hop" ]] && portpart="${port},${hop}"
    printf 'hysteria2://%s@%s:%s/?%s#%s\n' "$pw" "$host" "$portpart" "$q" "$(ocp_hy2_name)"
}

proto_hysteria2_regen() {
    local unit port pw sni crt_file key_file obfs obfs_pw hop hs he
    oc_require_root
    if ! db_is_installed hysteria2; then
        oc_err "Hysteria2 未安装，无法重生成配置"
        return 1
    fi
    port="$(db_get hysteria2 port "")"
    pw="$(db_get hysteria2 password "")"
    sni="$(db_get hysteria2 sni bing.com)"
    crt_file="$(db_get hysteria2 tls_cert "")"
    key_file="$(db_get hysteria2 tls_key "")"
    obfs="$(db_get hysteria2 obfs off)"
    obfs_pw="$(db_get hysteria2 obfs_password "")"
    hop="$(db_get hysteria2 hop "")"

    # regen 是可恢复操作：预期失败一律 oc_err + return 1，让菜单/CLI 拿到退出码
    # 并走回滚（oc_die 会 exit 整个进程，菜单里的失败提示与回滚都执行不到）
    ocp_hy2_port_ok "$port" || { oc_err "数据库中的端口无效：${port:-空}"; return 1; }
    [[ -n "$pw" ]] || { oc_err "数据库中的密码为空，请重新安装"; return 1; }
    # 密码来自菜单「换凭据」的手输值，会被裸插进 URI / Clash YAML / Surge 行 / Loon 行，
    # 非法字符直接产出坏节点；这里拒绝（不改写），让菜单回滚到原凭据。
    oc_cred_ok hysteria2 password "$pw" || {
        oc_err "密码不合法，会破坏订阅与节点输出，请用「换凭据」重设"
        return 1
    }
    if [[ -n "$obfs_pw" ]]; then
        oc_cred_ok hysteria2 obfs_password "$obfs_pw" || {
            oc_err "混淆密码不合法，会破坏订阅与节点输出，请重新安装"
            return 1
        }
    fi
    # hop 在库里是 ocp_hy2_hop_ok 归一化后的单个 "起-止" 区间。主端口落进这个区间时，写出的
    # listen: :<port>,<起-止> 会让 hysteria 自身监听与端口跳跃的 nft 转发抢同一批 UDP 端口
    # （服务起不来或转发错乱），所以改端口必须在这里拒绝，让菜单/CLI 拿到退出码去回滚。
    # 库里 hop 是脏数据（不是 "数字-数字"）时不做判断，保持既有行为，不因脏数据让 regen 失败。
    if [[ -n "$hop" ]]; then
        hs="${hop%%-*}"
        he="${hop##*-}"
        if [[ "$hs" =~ ^[0-9]+$ && "$he" =~ ^[0-9]+$ ]] &&
            (( 10#$port >= 10#$hs && 10#$port <= 10#$he )); then
            oc_err "主端口 ${port} 落在端口跳跃区间 ${hop} 内，服务端 listen 与转发规则会冲突"
            oc_err "请把端口改到 ${hop} 之外，或重新安装以调整端口段"
            return 1
        fi
    fi
    if [[ -z "$crt_file" || -z "$key_file" || ! -f "$crt_file" || ! -f "$key_file" ]]; then
        oc_err "数据库记录的证书不存在（cert=${crt_file:-空} key=${key_file:-空}），请重新安装以重新签发"
        return 1
    fi
    [[ "$obfs" == "salamander" ]] || obfs="off"

    ocp_hy2_write_config "$port" "$pw" "$crt_file" "$key_file" "$obfs" "$obfs_pw" "$hop" || {
        oc_err "写入配置失败：$(ocp_hy2_cfg)"
        return 1
    }
    ocp_hy2_write_unit
    unit="$(oc_unit_name hysteria2)"
    if ! oc_service_cycle "$unit" restart; then
        oc_err "重启后服务未运行，最近日志："
        svc_logs "$unit" 30 >&2
        return 1
    fi

    oc_ok "配置已重生成并重启：$(ocp_hy2_cfg)"
}

proto_hysteria2_clash() {
    local pw port sni obfs obfs_pw hop ip
    pw="$(db_get hysteria2 password "")"
    port="$(db_get hysteria2 port "")"
    [[ -n "$pw" && -n "$port" ]] || return 1
    ocp_hy2_creds_ok "$pw" || return 1
    sni="$(db_get hysteria2 sni bing.com)"
    obfs="$(db_get hysteria2 obfs off)"
    obfs_pw="$(db_get hysteria2 obfs_password "")"
    hop="$(db_get hysteria2 hop "")"
    ip="$(ocp_hy2_ip)"
    # _ip 返回空串时退出码仍是 0，必须显式判空
    [[ -n "$ip" ]] || return 1

    printf '  - name: "%s"\n' "$(ocp_hy2_name)"
    printf '    type: hysteria2\n'
    printf '    server: "%s"\n' "$ip"
    printf '    port: %s\n' "$port"
    printf '    password: "%s"\n' "$pw"
    printf '    sni: "%s"\n' "$sni"
    if [[ "$(ocp_hy2_insecure)" == "1" ]]; then
        printf '    skip-cert-verify: true\n'
    fi
    if [[ "$obfs" == "salamander" && -n "$obfs_pw" ]]; then
        printf '    obfs: salamander\n'
        printf '    obfs-password: "%s"\n' "$obfs_pw"
    fi
    if [[ -n "$hop" ]]; then
        printf '    ports: %s\n' "$hop"
    fi
}

proto_hysteria2_surge() {
    local pw port sni hop line host obfs
    pw="$(db_get hysteria2 password "")"
    port="$(db_get hysteria2 port "")"
    [[ -n "$pw" && -n "$port" ]] || return 1
    ocp_hy2_creds_ok "$pw" || return 1
    # salamander 混淆在 Surge 侧是 salamander-password 参数，官方手册标注
    # 「Mac 6.4.3+」，iOS 未列出；旧版 / iOS 遇到未知参数会整行解析失败。
    # 服务端开了混淆而客户端不带，握手必然失败，所以宁可不给节点也不给坏节点。
    obfs="$(db_get hysteria2 obfs off)"
    if [[ "$obfs" == "salamander" ]]; then
        oc_err "Surge 的 salamander 混淆需要 Mac 6.4.3+（iOS 未列出），已跳过该节点"
        oc_err "  需要 Surge 节点可关闭服务端 salamander 混淆，或改用 Loon / sing-box / mihomo"
        return 1
    fi
    sni="$(db_get hysteria2 sni bing.com)"
    hop="$(db_get hysteria2 hop "")"
    host="$(ocp_hy2_ip)"
    [[ -n "$host" ]] || return 1
    line="$(ocp_hy2_name) = hysteria2, ${host}, ${port}, password=${pw}, sni=${sni}"
    # Surge 手册 policies/hysteria2.html：port-hopping 用分号分隔，设置后忽略主端口
    if [[ -n "$hop" ]]; then
        line+=", port-hopping=${hop}"
    fi
    if [[ "$(ocp_hy2_insecure)" == "1" ]]; then
        line+=", skip-cert-verify=true"
    fi
    printf '%s\n' "$line"
}

proto_hysteria2_singbox() {
    local pw port sni obfs obfs_pw hop hop_ports ins host name
    pw="$(db_get hysteria2 password "")"
    port="$(db_get hysteria2 port "")"
    [[ -n "$pw" && -n "$port" ]] || return 1
    ocp_hy2_creds_ok "$pw" || return 1
    sni="$(db_get hysteria2 sni bing.com)"
    obfs="$(db_get hysteria2 obfs off)"
    obfs_pw="$(db_get hysteria2 obfs_password "")"
    hop="$(db_get hysteria2 hop "")"
    ins="$(ocp_hy2_insecure)"
    host="$(ocp_hy2_ip)"
    [[ -n "$host" ]] || return 1
    # tag 与 Clash/Surge/Loon 侧节点名保持一致，selector 里更好认
    name="$(ocp_hy2_name)"
    hop_ports=""
    if [[ -n "$hop" ]]; then
        hop_ports="${hop/-/:}"
    fi

    # 密码与混淆密码走环境变量传给 jq，不进 argv（--arg 会让它出现在 ps -ef 里）
    OC_JQ_PW="$pw" OC_JQ_OBFS_PW="$obfs_pw" jq -n \
        --argjson port "$port" --arg server "$host" --arg tag "$name" \
        --arg sni "$sni" --argjson insecure "$ins" \
        --arg obfs "$obfs" --arg hop_ports "$hop_ports" '
        {
            type: "hysteria2",
            tag: $tag,
            server: $server,
            server_port: $port,
            password: env.OC_JQ_PW
        }
        + (if $obfs == "salamander" and env.OC_JQ_OBFS_PW != "" then
              {obfs: {type: "salamander", password: env.OC_JQ_OBFS_PW}}
           else {} end)
        + (if $hop_ports != "" then {server_ports: [$hop_ports]} else {} end)
        + {tls: ({enabled: true, server_name: $sni}
                 + (if $insecure == 1 then {insecure: true} else {} end))}
    '
}

# Loon 片段：Hysteria2 在 Loon 里类型名是大写 Hysteria2，SNI 参数叫 tls-name，
# 端口跳跃用 server-ports（Loon 的 hop 参数，见 Sub-Store 的 loon producer）。
proto_hysteria2_loon() {
    local pw port sni hop obfs obfs_pw line host
    pw="$(db_get hysteria2 password "")"
    port="$(db_get hysteria2 port "")"
    [[ -n "$pw" && -n "$port" ]] || return 1
    ocp_hy2_creds_ok "$pw" || return 1
    sni="$(db_get hysteria2 sni bing.com)"
    hop="$(db_get hysteria2 hop "")"
    obfs="$(db_get hysteria2 obfs off)"
    obfs_pw="$(db_get hysteria2 obfs_password "")"
    host="$(ocp_hy2_ip)"
    [[ -n "$host" ]] || return 1
    line="$(oc_loon_name hysteria2) = Hysteria2,${host},${port},\"${pw}\""
    [[ -n "$hop" ]] && line+=",server-ports=\"${hop}\""
    line+=",sni=${sni}"
    [[ "$(ocp_hy2_insecure)" == "1" ]] && line+=",skip-cert-verify=true"
    [[ "$obfs" == "salamander" && -n "$obfs_pw" ]] && line+=",salamander-password=${obfs_pw}"
    line+=",udp=true"
    printf '%s\n' "$line"
}

# ===== src/proto/snell.sh =====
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

ocp_snell_dir() {
    oc_proto_dir snell
}

ocp_snell_cfg() {
    printf '%s/snell-server.conf' "$(ocp_snell_dir)"
}

ocp_snell_bin() {
    printf '%s/snell-server' "$OC_BIN_DIR"
}

ocp_snell_unit() {
    oc_unit_name snell
}

# 渲染/重生成前统一校验 PSK（OC-05）：非法字符会破坏 Surge 逗号参数表、Loon 引号、URI 与 YAML
ocp_snell_creds_ok() {
    oc_cred_ok snell psk "$(db_get snell psk "")"
}

# 默认端口：状态库已有值就沿用（重装/改端口后再装都保持同一个入口）
ocp_snell_default_port() {
    local port
    port="$(db_get snell port "")"
    printf '%s' "${port:-$(net_port_random)}"
}

# 端口校验统一委托 lib/net.sh 的 _net_port_num（唯一权威实现，含去前导零）
ocp_snell_port_ok() {
    _net_port_num "${1:-}" >/dev/null
}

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
    chmod 600 "$tmp" 2>/dev/null || true
    if ! mv -f -- "$tmp" "$cfg"; then
        rm -f -- "$tmp"
        oc_err "替换配置失败：$cfg"
        return 1
    fi
    chmod 600 "$cfg" 2>/dev/null || true
}

# 从已有配置里读监听端口（重装/改端口时用来撤掉旧端口规则，避免规则越积越多）
ocp_snell_cfg_port() {
    local cfg="$1"
    [[ -f "$cfg" ]] || return 0
    # listen 可能是 "0.0.0.0:p" 或 "0.0.0.0:p,[::]:p"（双栈）：取第一个端点的端口。
    sed -n 's/^[[:space:]]*listen[[:space:]]*=[[:space:]]*[^,]*:\([0-9][0-9]*\).*/\1/p' "$cfg" | head -n1
}

ocp_snell_ip() {
    local ip
    # 双栈输出时由外层设置 OC_IP_OVERRIDE 指定本次渲染用的地址
    if [[ -n "${OC_IP_OVERRIDE:-}" ]]; then
        printf '%s' "$OC_IP_OVERRIDE"
        return 0
    fi
    # share 层已解析过地址列表且结果为空：这里不再各自重新探测（OC-07）
    [[ "${OC_IPS_RESOLVED:-0}" == "1" ]] && return 0
    ip="$(db_setting ip)"
    if [[ -z "$ip" ]]; then
        ip="$(net_primary_ip)"
    fi
    printf '%s' "$ip"
}

# 主机名片段：IPv6 必须加方括号才能拼进 URI/Surge 行
ocp_snell_host() {
    local ip
    ip="$(ocp_snell_ip)"
    [[ -z "$ip" ]] && return 1
    [[ "$ip" == *:* ]] && ip="[${ip}]"
    printf '%s' "$ip"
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
    local unit bin cfg port psk ver arch asset url tmp cur ip major release dns
    local prev_major=""
    local -a kv=()

    oc_require_root
    [[ -n "${OC_ARCH:-}" ]] || os_detect

    # 1. 判重：以 installed 登记为准，只有残留配置视为上次未完成
    if db_has snell; then
        if ! db_is_installed snell; then
            oc_warn "检测到上次未完成的 Snell 安装（配置残留），本次将覆盖"
        elif [[ "${OC_YES:-0}" == "1" ]]; then
            oc_die "Snell 已安装；非交互模式不覆盖，请先卸载（oneclick --uninstall snell --yes）"
        elif ! oc_confirm "Snell 已安装，是否重新安装（覆盖配置）？" n; then
            oc_info "已取消"
            return 0
        fi
    fi

    # 0. 选版本：--snell-version > 已装版本（重装沿用）> 交互 > 默认 v6
    prev_major="$(ocp_snell_installed_major)"
    major="$(ocp_snell_choose_major)" || return 1
    release="${OC_SNELL_RELEASE[$major]:-$OC_SNELL_VER}"
    if [[ -n "$prev_major" && "$prev_major" != "$major" ]]; then
        oc_warn "将从 v${prev_major} 切换到 v${major}（配置文件与客户端参数都会相应改变）"
    fi
    oc_title "安装 Snell v${major}"

    # 2. 残留清理与端口：先清上次中断留下的 unit（否则它自己的监听会被当成别人占用），
    #    再判端口，最后才下载，避免白下 10MB 才发现端口不可用。
    unit="$(ocp_snell_unit)"
    if ! db_has snell && [[ "$(svc_status "$unit")" != "not-found" ]]; then
        oc_warn "发现上次安装残留的 systemd 单元 $unit，先清理"
        svc_remove "$unit"
    fi
    port="$(ocp_snell_ask_port "$major")" || return 1

    # 3. 依赖：Snell 是 zip 包，base 里的 unzip 已够用（dl_unzip 还会兜底安装）
    os_dep_install base || oc_die "基础依赖安装失败，无法继续"

    arch="$(ocp_snell_dl_arch "${OC_ARCH:-}" "$major")" || return 1
    bin="$(ocp_snell_bin)"
    ver=""
    # 已装同主版本的二进制就复用，省一次 10MB 下载；主版本不是 6（比如上游脚本装的 v4）必须覆盖，
    # 否则配置里的 mode 会被老版本当成未知键，链接声称 v6 实际却是 v4。
    if [[ -x "$bin" ]]; then
        # snell-server 把版本打到 stderr（[server_main] <NOTIFY> ...），必须合流才能读到
        cur="$("$bin" --version 2>&1 | head -n1 || true)"
        # 输出形如 "2026-11-09 00:02:34.504121 ... snell-server v6.0.0"，直接抓数字会先命中
        # 时间戳里的小数（34.504121），所以只认 v 前缀的版本号。
        cur="$(printf '%s' "$cur" | grep -oE 'v[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1)"
        cur="${cur#v}"
        if [[ "${cur%%.*}" == "$major" ]]; then
            ver="$cur"
            oc_ok "复用已安装的 snell-server ${cur}：$bin"
        elif [[ -n "$cur" ]]; then
            oc_warn "已有 snell-server ${cur} 与所选大版本 v${major} 不符，将覆盖为 v${release}"
        fi
    fi
    if [[ -z "$ver" ]]; then
        asset="snell-server-v${release}-linux-${arch}.zip"
        url="https://dl.nssurge.com/snell/${asset}"
        tmp="$(mktemp -d "${TMPDIR:-/tmp}/oneclick-snell.XXXXXX")" || oc_die "创建临时目录失败"
        oc_info "下载 Snell v${release}（linux-${arch}）..."
        if ! dl_verify_fetch "$url" "$tmp/snell.zip" none "$asset" "${OC_SNELL_SHA256[$asset]:-}"; then
            rm -rf -- "$tmp"
            oc_die "Snell 下载失败（dl.nssurge.com 可能限流或不可达）；可稍后重试或手动放到 $bin"
        fi
        # 静态表兜底：dl.nssurge.com 不提供任何校验文件或 API，
        # 只能对代码内置的版本做哈希校验；其它版本仅结构校验。
        if ! dl_verify_sha "$tmp/snell.zip" "${OC_SNELL_SHA256[$asset]:-}"; then
            rm -rf -- "$tmp"
            oc_die "Snell 校验失败（版本 v${release} 的资产哈希与代码内记录不符）"
        fi
        if ! dl_unzip "$tmp/snell.zip" "$tmp/x"; then
            rm -rf -- "$tmp"
            oc_die "Snell 压缩包解压失败"
        fi
        if [[ ! -f "$tmp/x/snell-server" ]]; then
            rm -rf -- "$tmp"
            oc_die "压缩包内未找到 snell-server"
        fi
        if ! install -m 755 "$tmp/x/snell-server" "$bin"; then
            rm -rf -- "$tmp"
            oc_die "安装 snell-server 到 $bin 失败"
        fi
        rm -rf -- "$tmp"
        if ! "$bin" --version >/dev/null 2>&1; then
            # 这里不直接判死：静态 Go 二进制正常都能跑，真跑不起来时下面的启动校验
            # 会带着 journalctl 日志报错，比这里一句话更好排查。
            oc_warn "snell-server 版本自检失败（继续，启动阶段会暴露真实原因）"
        fi
        ver="$release"
        oc_ok "snell-server v${ver} 已安装：$bin"
    fi

    # 4. 凭据
    psk="$(ocp_snell_psk)" || oc_die "生成 PSK 失败（os_random_token / openssl 不可用？）"
    [[ -n "$psk" ]] || oc_die "PSK 为空，已中止"

    # 5. 配置（600）。先记下旧配置端口，成功后撤旧端口规则
    #    --snell-dns 优先；否则沿用已装值的，都没写就 default（Surge 官方默认）。
    if [[ -n "${OC_ARG_SNELL_DNS:-}" ]]; then
        ocp_snell_dns_valid "$OC_ARG_SNELL_DNS" || oc_die "--snell-dns 只能是 default / prefer-ipv4 / prefer-ipv6 / ipv4-only / ipv6-only（收到：$OC_ARG_SNELL_DNS）"
        dns="$OC_ARG_SNELL_DNS"
    else
        dns="$(ocp_snell_dns)"
    fi
    cfg="$(ocp_snell_cfg)"
    ocp_snell_write_config "$port" "$psk" "$major" \
        "$(db_get snell obfs "off")" "$(db_get snell obfs_host "")" "$dns" || oc_die "写入 Snell 配置失败"
    oc_ok "配置已写入：$cfg"

    # 6. systemd：重装时先 stop。svc_start 对已运行的服务是空操作，
    #    不先停就会"启动成功"但仍在跑旧配置。
    svc_create "$unit" "$bin -c $cfg" "OneClick Snell v${major} (snell-server)"
    if ! oc_service_cycle "$unit" start; then
        oc_err "Snell 启动失败，最近日志："
        svc_logs "$unit" 30 >&2
        oc_die "安装中止（配置保留在 $cfg，修正后可用 oneclick --regen snell 重试）"
    fi
    oc_ok "服务已启动：$unit"

    # 8. 状态库：一次批量写全（单次加锁 + 单次 jq），最后才 mark_installed
    kv=(port "$port" psk "$psk" major "$major")
    if [[ "$major" == "5" ]]; then
        kv+=(obfs "$(db_get snell obfs "off")")
    else
        kv+=(mode "default")
    fi
    kv+=(dns "$dns" version "$ver" created "$(os_now)")
    db_set_many snell "${kv[@]}"
    db_mark_installed snell
    ip="$(net_primary_ip)"
    [[ -n "$ip" ]] && db_setting ip "$ip"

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
# 不给版本时保持当前大版本并提示；给 --kernel-version 可升到指定发行版，
# 给 --snell-version 4|5|6 可整体切换大版本（配置键与客户端参数会随之改变）。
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
    major="$(ocp_snell_major_of "$target_ver")" || {
        oc_err "无法识别版本 ${target_ver} 的大版本（应为 5.x 或 6.x）"
        return 1
    }
    ocp_snell_version_supported "$major" || {
        oc_err "Snell v${major} 在 ${OC_ARCH} 上没有官方构建"
        return 1
    }
    if [[ -n "$cur" && "$cur" == "$target_ver" && "$major" == "$prev_major" ]]; then
        oc_ok "snell-server 已是 ${cur}"
        return 0
    fi
    oc_info "snell-server：${cur:-未知} → ${target_ver}（v${major}）"
    if [[ "$major" != "$prev_major" ]]; then
        oc_warn "大版本切换：配置键与客户端参数会相应改变（v5 用 obfs，v6 用 mode）"
    fi

    asset="snell-server-v${target_ver}-linux-$(ocp_snell_dl_arch "${OC_ARCH:-}" "$major")" || return 1
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/oneclick-snell-up.XXXXXX")" || return 1
    if ! dl_verify_fetch "https://dl.nssurge.com/snell/${asset}.zip" "$tmp/snell.zip" none "${asset}.zip" \
            "${OC_SNELL_SHA256[${asset}.zip]:-}"; then
        rm -rf "$tmp"; return 1
    fi
    dl_verify_sha "$tmp/snell.zip" "${OC_SNELL_SHA256[${asset}.zip]:-}" || { rm -rf "$tmp"; return 1; }
    if ! dl_unzip "$tmp/snell.zip" "$tmp/x" || [[ ! -f "$tmp/x/snell-server" ]]; then
        rm -rf "$tmp"; oc_err "压缩包内未找到 snell-server"; return 1
    fi
    if ! oc_bin_runnable "$tmp/x/snell-server"; then
        rm -rf "$tmp"; oc_err "下载的 snell-server 无法执行（版本不存在或架构不匹配）"; return 1
    fi

    bak="$(oc_upgrade_begin "$bin")" || { rm -rf "$tmp"; return 1; }
    if ! oc_upgrade_install "$tmp/x/snell-server" "$bin"; then
        rm -rf "$tmp"; oc_upgrade_rollback "$bak" "$bin"; return 1
    fi
    rm -rf "$tmp"

    # 换版本后配置必须按新版本重写，否则 v5 会拿到 mode 键、v6 会拿到 obfs 键
    local port psk
    port="$(db_get snell port "")"
    psk="$(db_get snell psk "")"
    ocp_snell_write_config "$port" "$psk" "$major" \
        "$(db_get snell obfs "off")" "$(db_get snell obfs_host "")" "$(ocp_snell_dns)" || {
        oc_upgrade_rollback "$bak" "$bin"
        oc_err "按新版本重写配置失败，已回滚"
        return 1
    }

    if ! oc_upgrade_service_restart "$unit" "$was_active"; then
        oc_err "新版本 snell-server 启动失败，正在回滚："
        svc_logs "$unit" 20 >&2
        oc_upgrade_rollback "$bak" "$bin"
        # 配置也要回滚到旧版本格式
        ocp_snell_write_config "$port" "$psk" "$prev_major" \
            "$(db_get snell obfs "off")" "$(db_get snell obfs_host "")" "$(ocp_snell_dns)" >/dev/null 2>&1
        oc_upgrade_service_restart "$unit" "$was_active"
        oc_err "已回滚到 ${cur:-旧版本}"
        return 1
    fi

    oc_upgrade_commit "$bak"
    kv=(version "$target_ver" major "$major")
    [[ "$major" == "6" ]] && kv+=(mode "default")
    db_set_many snell "${kv[@]}"
    now="$(oc_bin_version "$bin" || true)"
    _oc_upgrade_report "snell-server" "$cur" "$now"
    oc_ok "Snell 内核已升级并重启（v${major}）"
}

proto_snell_status() {
    proto_status_std snell
}

proto_snell_link() {
    local port psk host name major q
    if ! db_has snell; then
        oc_err "Snell 未安装"
        return 1
    fi
    ocp_snell_creds_ok || return 1
    port="$(db_get snell port "")"
    psk="$(db_get snell psk "")"
    [[ -n "$port" && -n "$psk" ]] || {
        oc_err "状态库缺少 port/psk，请重新安装"
        return 1
    }
    host="$(ocp_snell_host)" || {
        oc_err "取不到公网 IP，请检查网络或手动设置 settings.ip"
        return 1
    }
    name="$(ocp_snell_name)"
    major="$(ocp_snell_db_major)"
    # 官方没有标准化 URI。PSK 直接放 userinfo（不 base64）。
    # v6 带 mode；v5 带 obfs（若启用）。空格编码成 %20。
    if [[ "$major" == "4" || "$major" == "5" ]]; then
        q="version=${major}"
        local obfs; obfs="$(db_get snell obfs "off")"
        [[ "$obfs" == "http" || "$obfs" == "tls" ]] && q+="&obfs=${obfs}"
    else
        q="version=6&mode=default"
    fi
    printf 'snell://%s@%s:%s?%s#%s\n' "$psk" "$host" "$port" "$q" "${name// /%20}"
}

proto_snell_regen() {
    local unit bin cfg port psk major
    oc_require_root
    if ! db_has snell; then
        oc_err "Snell 未安装，无法重生成配置"
        return 1
    fi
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
    if ! oc_service_cycle "$unit" restart; then
        oc_err "重启后服务未运行，最近日志："
        svc_logs "$unit" 30 >&2
        return 1
    fi

    oc_ok "配置已重生成并重启：$cfg"
    proto_snell_status | head -n1
    return 0
}

proto_snell_clash() {
    local port psk host name major obfs
    if ! db_has snell; then
        oc_err "Snell 未安装"
        return 1
    fi
    ocp_snell_creds_ok || return 1
    port="$(db_get snell port "")"
    psk="$(db_get snell psk "")"
    host="$(ocp_snell_ip)"
    [[ -n "$host" ]] || {
        oc_err "取不到公网 IP，请检查网络或手动设置 settings.ip"
        return 1
    }
    name="$(ocp_snell_name)"
    major="$(ocp_snell_db_major)"
    printf '  - name: "%s"\n' "$name"
    printf '    type: snell\n'
    printf '    server: "%s"\n' "$host"
    printf '    port: %s\n' "$port"
    printf '    psk: "%s"\n' "$psk"
    printf '    version: %s\n' "$major"
    if [[ "$major" == "5" || "$major" == "4" ]]; then
        obfs="$(db_get snell obfs "off")"
        if [[ "$obfs" == "http" || "$obfs" == "tls" ]]; then
            printf '    obfs-opts:\n'
            printf '      mode: %s\n' "$obfs"
            [[ -n "$(db_get snell obfs_host "")" ]] && printf '      host: %s\n' "$(db_get snell obfs_host "")"
        fi
        # v4 只有 TCP，不声明 UDP；v5 才有
        # 注意写成 if 而不是 `[[ ... ]] && printf`：后者在 v4 上返回 1，
        # 会把整个函数（以及批量渲染）判成失败。
        if [[ "$major" == "5" ]]; then
            printf '    udp: true\n'
        fi
    else
        # mihomo 的 snell outbound 支持 version 1–6（v3/4/5/6 才支持 udp），v6 不会被内核拒绝；
        # mode 是 v6 专属的可选参数（default|unshaped|unsafe-raw），写在非 v6 上会直接报错。
        # 片段里省略 mode 是安全的：mihomo 省略时按 default 解析（transport/snell/v6.go 的
        # ParseV6Mode("") 返回 V6ModeDefault），而本项目服务端配置固定写 mode = default
        # （见 ocp_snell_write_config），两端一致。若把服务端 mode 改成 unshaped/unsafe-raw，
        # 这里必须同步补 mode，否则握手失败。
        printf '  # mihomo 支持 Snell v1-v6（v6 的 mode 可选，省略即 default，需与服务端一致）；v6 也可用 Surge 或 sing-box >= 1.14\n'
        printf '    udp: true\n'
    fi
}

proto_snell_surge() {
    local port psk host name major line obfs
    if ! db_has snell; then
        oc_err "Snell 未安装"
        return 1
    fi
    ocp_snell_creds_ok || return 1
    port="$(db_get snell port "")"
    psk="$(db_get snell psk "")"
    host="$(ocp_snell_ip)"
    [[ -n "$host" ]] || {
        oc_err "取不到公网 IP，请检查网络或手动设置 settings.ip"
        return 1
    }
    name="$(ocp_snell_name)"
    major="$(ocp_snell_db_major)"
    # v6 用 mode；v5 用 obfs。reuse/ecn 是 Surge 侧优化项，对端不支持会自动忽略。
    if [[ "$major" == "5" || "$major" == "4" ]]; then
        line="$name = snell, $host, $port, psk=$psk, version=$major"
        obfs="$(db_get snell obfs "off")"
        [[ "$obfs" == "http" || "$obfs" == "tls" ]] && line+=", obfs=$obfs"
        [[ -n "$(db_get snell obfs_host "")" && "$obfs" != "off" ]] && line+=", obfs-host=$(db_get snell obfs_host "")"
    else
        line="$name = snell, $host, $port, psk=$psk, version=6, mode=default"
    fi
    line+=", reuse=true, tfo=true, ecn=true"
    printf '%s\n' "$line"
}

proto_snell_singbox() {
    local port psk host name major
    if ! db_has snell; then
        oc_err "Snell 未安装"
        return 1
    fi
    ocp_snell_creds_ok || return 1
    port="$(db_get snell port "")"
    psk="$(db_get snell psk "")"
    host="$(ocp_snell_ip)"
    [[ -n "$host" ]] || {
        oc_err "取不到公网 IP，请检查网络或手动设置 settings.ip"
        return 1
    }
    name="$(ocp_snell_name)"
    # sing-box 自 1.14.0 起支持 Snell v6（outbound/snell：version + mode），
    # 所以这里给合法对象，不需要像 mihomo 那样退回失败。
    local major; major="$(ocp_snell_db_major)"
    # sing-box 的 snell outbound 只支持 v4/v6，不认 v5（实测 1.14.4：
    # version=5 直接 "unsupported version: 5"）。与其产出起不来的配置，不如报错。
    if [[ "$major" == "5" ]]; then
        oc_err "sing-box 不支持 Snell v5（仅支持 v4/v6）；请改用 Surge 或 Loon，或把节点切到 v4/v6"
        return 1
    fi
    # PSK 走环境变量传给 jq，不进 argv（同 OC-02 约定）
    OC_JQ_PSK="$psk" jq -c -n \
        --argjson port "$port" \
        --argjson ver "$major" \
        --arg server "$host" \
        --arg tag "$name" \
        '{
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
proto_snell_loon() {
    local port psk host name major line obfs
    if ! db_has snell; then
        oc_err "Snell 未安装"
        return 1
    fi
    ocp_snell_creds_ok || return 1
    port="$(db_get snell port "")"
    psk="$(db_get snell psk "")"
    host="$(ocp_snell_ip)"
    [[ -n "$host" ]] || {
        oc_err "取不到公网 IP，请检查网络或手动设置 settings.ip"
        return 1
    }
    major="$(ocp_snell_db_major)"
    if [[ "$major" != "4" && "$major" != "5" ]]; then
        oc_err "Loon 只支持 Snell v4/v5，不支持 v${major}；该节点请用 Surge"
        return 1
    fi
    name="$(oc_loon_name snell)"
    line="${name} = Snell,${host},${port},\"${psk}\",version=${major}"
    obfs="$(db_get snell obfs "off")"
    case "$obfs" in
        http)
            line+=",obfs=http"
            [[ -n "$(db_get snell obfs_host "")" ]] && line+=",obfs-host=$(db_get snell obfs_host "")"
            ;;
        tls)
            oc_err "Loon 只实现了 Snell 的 http 混淆，tls 混淆无法渲染；请改用 Surge 或关掉混淆"
            return 1
            ;;
    esac
    # v4 只有 TCP，不声明 UDP；v5 才有 UDP 转发
    [[ "$major" == "5" ]] && line+=",udp=true"
    printf '%s\n' "$line"
}

# ===== src/proto/ss_rust.sh =====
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

ocp_ssrust_name() {
    printf '%s' "${OC_PROTO_TITLE[ss_rust]:-SS-Rust}"
}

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

ocp_ssrust_dir() {
    oc_proto_dir ss_rust
}

ocp_ssrust_cfg() {
    printf '%s/config.json' "$(ocp_ssrust_dir)"
}

ocp_ssrust_stls_cfg() {
    printf '%s/shadowtls.json' "$(ocp_ssrust_dir)"
}

ocp_ssrust_bin() {
    printf '%s/ssserver' "$OC_BIN_DIR"
}

ocp_ssrust_stls_bin() {
    printf '%s/shadow-tls' "$OC_BIN_DIR"
}

ocp_ssrust_unit() {
    oc_unit_name ss_rust
}

ocp_ssrust_stls_unit() {
    printf '%s' "$(oc_unit_name ss_rust)-shadowtls"
}

ocp_ssrust_default_port() {
    local port
    port="$(db_get ss_rust port "")"
    printf '%s' "${port:-$(net_port_random)}"
}

# 端口校验统一委托 lib/net.sh 的 _net_port_num（唯一权威实现，含去前导零）
ocp_ssrust_port_ok() {
    _net_port_num "${1:-}" >/dev/null
}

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

# .tar.xz 解压需要 xz；os_dep_install 的 base 里没有它，这里按发行版补装。
# GNU tar 会自动识别 xz 压缩，但前提是系统里存在 xz 可执行文件。
ocp_ssrust_ensure_xz() {
    command -v xz >/dev/null 2>&1 && return 0
    oc_info "安装 xz（解开 .tar.xz 需要）..."
    case "$(os_family)" in
        debian) os_pkg_install xz-utils || return 1 ;;
        rhel)   os_pkg_install xz || return 1 ;;
        *)
            oc_err "系统缺少 xz，且未识别的发行版，请手动安装 xz 后重试"
            return 1
            ;;
    esac
    command -v xz >/dev/null 2>&1
}

# 端口协商（TCP 与 UDP 都要，协议本身 tcp_and_udp）：统一走 oc_port_negotiate（OC-11）
ocp_ssrust_ask_port() {
    oc_port_negotiate ss_rust tcp,udp --prompt "SS-Rust 监听端口（TCP+UDP）"
}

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
    chmod 600 "$tmp" 2>/dev/null || true
    if ! mv -f -- "$tmp" "$cfg"; then
        rm -f -- "$tmp"
        oc_err "替换配置失败：$cfg"
        return 1
    fi
    chmod 600 "$cfg" 2>/dev/null || true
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
    chmod 600 "$tmp" 2>/dev/null || true
    if ! mv -f -- "$tmp" "$cfg"; then
        rm -f -- "$tmp"
        oc_err "替换配置失败：$cfg"
        return 1
    fi
    chmod 600 "$cfg" 2>/dev/null || true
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

ocp_ssrust_ip() {
    local ip
    # 双栈输出时由外层设置 OC_IP_OVERRIDE 指定本次渲染用的地址
    if [[ -n "${OC_IP_OVERRIDE:-}" ]]; then
        printf '%s' "$OC_IP_OVERRIDE"
        return 0
    fi
    # share 层已解析过地址列表且结果为空：这里不再各自重新探测（OC-07）
    [[ "${OC_IPS_RESOLVED:-0}" == "1" ]] && return 0
    ip="$(db_setting ip)"
    if [[ -z "$ip" ]]; then
        ip="$(net_primary_ip)"
    fi
    printf '%s' "$ip"
}

# IPv6 必须加方括号才能拼进 URI/Surge 行
ocp_ssrust_host() {
    local ip
    ip="$(ocp_ssrust_ip)"
    [[ -z "$ip" ]] && return 1
    [[ "$ip" == *:* ]] && ip="[${ip}]"
    printf '%s' "$ip"
}

# SIP002 userinfo：base64url(method:password) 且去掉 padding。
# SS2022 密钥里会出现 + 和 /，URL-safe 编码才能安全放进 URI。
ocp_ssrust_b64url() {
    printf '%s' "$1" | base64 | tr -d '\r\n' | tr '+/' '-_' | tr -d '='
}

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
    local ver="$1" arch bin asset url tmp
    arch="$(ocp_ssrust_arch)" || return 1
    bin="$(ocp_ssrust_bin)"
    asset="shadowsocks-v${ver}.${arch}.tar.xz"
    url="https://github.com/shadowsocks/shadowsocks-rust/releases/download/v${ver}/${asset}"
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/oneclick-ssrust.XXXXXX")" || {
        oc_err "创建临时目录失败"
        return 1
    }
    oc_info "下载 Shadowsocks-Rust v${ver}（${arch}）..."
    # 每个资产都有同名 .sha256（内容 "<hex>  <asset>"）
    if ! dl_verify_fetch "$url" "$tmp/ss.tar.xz" plain "$asset"; then
        rm -rf -- "$tmp"
        oc_err "Shadowsocks-Rust 下载或校验失败（GitHub 可能不可达）"
        return 1
    fi
    if ! dl_untar "$tmp/ss.tar.xz" "$tmp/x"; then
        rm -rf -- "$tmp"
        oc_err "Shadowsocks-Rust 解压失败（xz 不可用？）"
        return 1
    fi
    if [[ ! -f "$tmp/x/ssserver" ]]; then
        rm -rf -- "$tmp"
        oc_err "压缩包内未找到 ssserver"
        return 1
    fi
    if ! install -m 755 "$tmp/x/ssserver" "$bin"; then
        rm -rf -- "$tmp"
        oc_err "安装 ssserver 到 $bin 失败"
        return 1
    fi
    rm -rf -- "$tmp"
    # 硬校验：能执行才算装好。-h 会把 "GLIBC_x.y not found" 打到 stderr，
    # 只看有无输出会误判，这里必须看退出码。
    if ! "$bin" -V >/dev/null 2>&1 && ! "$bin" -h >/dev/null 2>&1; then
        oc_err "ssserver 无法执行（架构不匹配或依赖缺失）：$bin"
        "$bin" -V 2>&1 | head -n3 >&2 || true
        return 1
    fi
}

# 下载并安装 shadow-tls（release 里是单个静态可执行文件，无压缩）
ocp_ssrust_fetch_stls() {
    local ver="$1" tar_arch bin asset url tmp
    tar_arch="$(ocp_ssrust_stls_arch)" || return 1
    bin="$(ocp_ssrust_stls_bin)"
    asset="shadow-tls-${tar_arch}"
    url="https://github.com/ihciah/shadow-tls/releases/download/v${ver}/${asset}"
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/oneclick-stls.XXXXXX")" || {
        oc_err "创建临时目录失败"
        return 1
    }
    oc_info "下载 ShadowTLS v${ver}（${tar_arch}）..."
    # shadow-tls 的 release 不提供校验文件，只能做结构校验（ELF 魔数）
    if ! dl_verify_fetch "$url" "$tmp/shadow-tls" none "$asset"; then
        rm -rf -- "$tmp"
        oc_err "ShadowTLS 下载失败（GitHub 可能不可达，或镜像返回了错误页）"
        return 1
    fi
    if ! install -m 755 "$tmp/shadow-tls" "$bin"; then
        rm -rf -- "$tmp"
        oc_err "安装 shadow-tls 到 $bin 失败"
        return 1
    fi
    rm -rf -- "$tmp"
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
    local ip
    local -a kv=()

    oc_require_root
    [[ -n "${OC_ARCH:-}" ]] || os_detect

    # 1. 判重：以 installed 登记为准，只有残留配置视为上次未完成
    if db_has ss_rust; then
        if ! db_is_installed ss_rust; then
            oc_warn "检测到上次未完成的 SS-Rust 安装（配置残留），本次将覆盖"
        elif [[ "${OC_YES:-0}" == "1" ]]; then
            oc_die "SS-Rust 已安装；非交互模式不覆盖，请先卸载（oneclick --uninstall ss_rust --yes）"
        elif ! oc_confirm "SS-Rust 已安装，是否重新安装（覆盖配置）？" n; then
            oc_info "已取消"
            return 0
        fi
    fi

    oc_title "安装 SS-Rust"

    unit="$(ocp_ssrust_unit)"
    stl_unit="$(ocp_ssrust_stls_unit)"

    # 2. 上次中断可能留下 unit 而状态库没记录：先清掉，
    #    否则下面端口占用检查会把自己上次的监听当成别人的端口
    if ! db_has ss_rust; then
        if [[ "$(svc_status "$stl_unit")" != "not-found" ]]; then
            oc_warn "发现残留的 systemd 单元 $stl_unit，先清理"
            svc_remove "$stl_unit"
        fi
        if [[ "$(svc_status "$unit")" != "not-found" ]]; then
            oc_warn "发现残留的 systemd 单元 $unit，先清理"
            svc_remove "$unit"
        fi
    fi

    # 3. 端口：先判占用（ss 的 tcp 与可选 udp），避免下载完才发现不可用
    port="$(ocp_ssrust_ask_port)" || return 1

    # 4. 依赖：.tar.xz 需要 xz，base 里没有，先补
    os_dep_install base || oc_die "基础依赖安装失败，无法继续"
    ocp_ssrust_ensure_xz || oc_die "缺少 xz，无法解开 .tar.xz；请手动安装 xz 后重试"
    # 架构先判（ss 与 shadow-tls 的支持面不同，早判早报错）
    ocp_ssrust_arch >/dev/null || return 1

    # 4. 二进制：GitHub 版本取不到就用已知版本兜底并提示；下载失败但本机已有
    #    可执行的 ssserver 才允许沿用（避免悄悄用上不支持的旧版本）
    bin="$(ocp_ssrust_bin)"
    ver="${OC_SSRUST_VER:-}"
    if [[ -z "$ver" ]]; then
        ver="$(dl_latest_tag shadowsocks/shadowsocks-rust)"
    fi
    ver="${ver#v}"   # dl_latest_tag 返回原始 tag（v1.25.0），拼 URL 由本函数补 v
    if [[ -z "$ver" ]]; then
        ver="$OC_SSRUST_FALLBACK_VER"
        oc_warn "取不到最新版本号（GitHub API 限流？），回退到已知版本 v${ver}"
    fi
    if ocp_ssrust_fetch_ss "$ver"; then
        oc_ok "ssserver 已安装：$bin（v${ver}）"
    elif [[ -x "$bin" ]]; then
        oc_warn "下载失败，沿用本机已有的 ssserver（版本按状态库记录）"
        ver="$(db_get ss_rust version "$ver")"
    else
        oc_die "Shadowsocks-Rust 下载失败，且本机没有可用的 $bin"
    fi

    # 5. 端口与凭据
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

    # 6. ShadowTLS（默认关）。重装时沿用上一次的选择，避免升级时把入口悄悄关掉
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
        if ! oc_cred_ok ss_rust stls_password "$stls_pw" 2>/dev/null; then
            stls_pw="$(os_random_token 16)"
        fi
        [[ -n "$stls_pw" ]] || oc_die "生成 ShadowTLS 密码失败"
        oc_cred_ok ss_rust stls_password "$stls_pw" || oc_die "生成的 ShadowTLS 密码不合法，请重试"
        stbin="$(ocp_ssrust_stls_bin)"
        if [[ -x "$stbin" ]]; then
            oc_ok "复用已安装的 shadow-tls：$stbin"
        else
            stver="${OC_SSRUST_STLS_VER:-}"
            [[ -z "$stver" ]] && stver="$(dl_latest_tag ihciah/shadow-tls)"
            stver="${stver#v}"   # 同上：统一去掉 tag 的 v 前缀
            if [[ -z "$stver" ]]; then
                stver="$OC_SSRUST_STLS_FALLBACK_VER"
                oc_warn "取不到 ShadowTLS 最新版本号，回退到已知版本 v${stver}"
            fi
            ocp_ssrust_fetch_stls "$stver" ||
                oc_die "ShadowTLS 下载失败；可先重装并选择不启用 ShadowTLS，或手动放到 $stbin"
            oc_ok "shadow-tls 已安装：$stbin（v${stver}）"
        fi
    fi

    # 7. 写配置（600）。先记下旧配置端口，成功后撤旧端口规则
    dir="$(ocp_ssrust_dir)"
    cfg="$(ocp_ssrust_cfg)"
    stcfg="$(ocp_ssrust_stls_cfg)"
    mkdir -p "$dir" || oc_die "创建目录失败：$dir"
    ocp_ssrust_write_config "$port" "$password" "$method" "$timeout" "$mode" ||
        oc_die "写入 SS-Rust 配置失败"
    oc_ok "配置已写入：$cfg"
    if [[ "$stls" == "yes" ]]; then
        ocp_ssrust_write_stls_config "$stls_port" "$port" "$stls_sni" "$stls_pw" ||
            oc_die "写入 ShadowTLS 配置失败"
        oc_ok "配置已写入：$stcfg"
    fi

    # 8. 服务：先后端 ssserver，再入口 shadow-tls（入口把流量转给 127.0.0.1:ss_port）。
    #    重装时先 stop：svc_start 对已运行的服务是空操作，不停就会继续跑旧配置。
    svc_create "$unit" "$bin -c $cfg" "OneClick SS-Rust (Shadowsocks-Rust)"
    if ! oc_service_cycle "$unit" start; then
        oc_err "SS-Rust 启动失败，最近日志："
        svc_logs "$unit" 30 >&2
        oc_die "安装中止（配置保留在 $cfg，修正后可用 oneclick --regen ss_rust 重试）"
    fi
    oc_ok "服务已启动：$unit"

    if [[ "$stls" == "yes" ]]; then
        svc_create "$stl_unit" "$stbin config --config $stcfg" "OneClick SS-Rust ShadowTLS" \
            "Environment=MONOIO_FORCE_LEGACY_DRIVER=1"
        if ! oc_service_cycle "$stl_unit" start; then
            oc_err "ShadowTLS 启动失败，最近日志："
            svc_logs "$stl_unit" 30 >&2
            # 回滚入口单元，否则它会被 Restart=on-failure 反复拉起刷日志；
            # SS 本体保留，直连链接仍然可用
            svc_remove "$stl_unit"
            oc_die "ShadowTLS 已回滚（SS-Rust 本体仍在运行）；可重装并在提问时选择不启用"
        fi
        oc_ok "服务已启动：$stl_unit"
    elif [[ "$(svc_status "$stl_unit")" != "not-found" ]]; then
        # 重装时选择关掉 ShadowTLS：清掉旧单元，别让它继续占端口
        svc_remove "$stl_unit"
        oc_ok "已移除旧的 ShadowTLS 服务：$stl_unit"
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
    ip="$(net_primary_ip)"
    [[ -n "$ip" ]] && db_setting ip "$ip"

    # 11. 收尾
    oc_hr
    oc_ok "SS-Rust 安装完成"
    if [[ "$stls" == "yes" ]]; then
        oc_kv "服务单元" "${unit}、${stl_unit}"
    else
        oc_kv "服务单元" "$unit"
    fi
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

# 升级 SS-Rust 内核。ssserver 与 shadow-tls 各自独立升级：
# ssserver 是本体，shadow-tls 只在启用伪装时存在。
# ssserver 没有配置自检命令，靠重启存活验证；备份留到确认之后。
proto_ss_rust_upgrade() {
    local bin stbin cfg stcfg unit stl_unit tar_arch tag digest tmp cur newver bak now
    local shadowtls
    oc_require_root
    [[ -n "${OC_ARCH:-}" ]] || os_detect
    if ! db_is_installed ss_rust; then
        oc_err "SS-Rust 未安装；请用 --install ss_rust"
        return 1
    fi
    bin="$(ocp_ssrust_bin)"
    stbin="$(ocp_ssrust_stls_bin)"
    cfg="$(ocp_ssrust_cfg)"
    stcfg="$(ocp_ssrust_stls_cfg)"
    unit="$(ocp_ssrust_unit)"
    local was_active=0
    svc_is_active "$unit" && was_active=1
    stl_unit="$(ocp_ssrust_stls_unit)"
    local stl_was_active=0
    shadowtls="$(db_get ss_rust shadowtls "no")"
    tar_arch="$(ocp_ssrust_arch)" || { oc_err "当前架构 ${OC_ARCH} 无 SS-Rust 构建"; return 1; }

    # ---- 1. ssserver ----
    cur="$(oc_bin_version "$bin" || true)"
    tag="$(dl_latest_tag shadowsocks/shadowsocks-rust)"
    [[ -n "$tag" ]] || { oc_err "取不到 shadowsocks-rust 最新版本号"; return 1; }
    newver="${tag#v}"
    if [[ -n "$cur" && "$cur" == "$newver" ]]; then
        oc_ok "ssserver 已是最新：$cur"
    else
        oc_info "ssserver：${cur:-未知} → ${newver}"
        local asset="shadowsocks-v${newver}.${tar_arch}.tar.xz"
        tmp="$(mktemp -d "${TMPDIR:-/tmp}/oneclick-ss-up.XXXXXX")" || return 1
        digest="$(dl_asset_digest shadowsocks/shadowsocks-rust "$tag" "$asset")"
        if [[ -n "$digest" ]]; then
            dl_verify_fetch "https://github.com/shadowsocks/shadowsocks-rust/releases/download/$tag/$asset" \
                "$tmp/ss.tar.xz" none "$asset" "" "$digest" || { rm -rf "$tmp"; return 1; }
        else
            dl_verify_fetch "https://github.com/shadowsocks/shadowsocks-rust/releases/download/$tag/$asset" \
                "$tmp/ss.tar.xz" plain "$asset" || { rm -rf "$tmp"; return 1; }
        fi
        ocp_ssrust_ensure_xz || { rm -rf "$tmp"; return 1; }
        if ! dl_untar "$tmp/ss.tar.xz" "$tmp/x" || [[ ! -f "$tmp/x/ssserver" ]]; then
            rm -rf "$tmp"; oc_err "压缩包内未找到 ssserver"; return 1
        fi
        bak="$(oc_upgrade_begin "$bin")" || { rm -rf "$tmp"; return 1; }
        if ! oc_upgrade_install "$tmp/x/ssserver" "$bin"; then
            rm -rf "$tmp"; oc_upgrade_rollback "$bak" "$bin"; return 1
        fi
        rm -rf "$tmp"
        if ! oc_upgrade_service_restart "$unit" "$was_active"; then
            oc_err "新版本 ssserver 启动失败，正在回滚："
            svc_logs "$unit" 20 >&2
            oc_upgrade_rollback "$bak" "$bin" && oc_upgrade_service_restart "$unit" "$was_active"
            oc_err "已回滚到 ${cur:-旧版本}"
            return 1
        fi
        oc_upgrade_commit "$bak"
        db_set ss_rust version "$newver"
        now="$(oc_bin_version "$bin" || true)"
        _oc_upgrade_report "ssserver" "$cur" "$now"
    fi

    # ---- 2. shadow-tls（仅启用时）----
    if [[ "$shadowtls" == "yes" && -x "$stbin" ]]; then
        svc_is_active "$stl_unit" && stl_was_active=1
        local stcur sttag stnew stasset sttmp stbak stnow
        stcur="$(oc_bin_version "$stbin" || true)"
        sttag="$(dl_latest_tag ihciah/shadow-tls)"
        if [[ -z "$sttag" ]]; then
            oc_warn "取不到 shadow-tls 最新版本号，跳过其升级"
        else
            stnew="${sttag#v}"
            if [[ -n "$stcur" && "$stcur" == "$stnew" ]]; then
                oc_ok "shadow-tls 已是最新：$stcur"
            else
                oc_info "shadow-tls：${stcur:-未知} → ${stnew}"
                local sarch; sarch="$(ocp_ssrust_stls_arch)" || return 1
                stasset="shadow-tls-${sarch}"
                sttmp="$(mktemp -d "${TMPDIR:-/tmp}/oneclick-stls-up.XXXXXX")" || return 1
                local stdigest; stdigest="$(dl_asset_digest ihciah/shadow-tls "$sttag" "$stasset")"
                dl_verify_fetch "https://github.com/ihciah/shadow-tls/releases/download/$sttag/$stasset" \
                    "$sttmp/shadow-tls" none "$stasset" "" "$stdigest" || { rm -rf "$sttmp"; return 1; }
                stbak="$(oc_upgrade_begin "$stbin")" || { rm -rf "$sttmp"; return 1; }
                if ! oc_upgrade_install "$sttmp/shadow-tls" "$stbin"; then
                    rm -rf "$sttmp"; oc_upgrade_rollback "$stbak" "$stbin"; return 1
                fi
                rm -rf "$sttmp"
                if ! oc_upgrade_service_restart "$stl_unit" "$stl_was_active"; then
                    oc_err "新版本 shadow-tls 启动失败，正在回滚："
                    svc_logs "$stl_unit" 20 >&2
                    oc_upgrade_rollback "$stbak" "$stbin" && oc_upgrade_service_restart "$stl_unit" "$stl_was_active"
                    oc_err "已回滚到 ${stcur:-旧版本}"
                    return 1
                fi
                oc_upgrade_commit "$stbak"
                stnow="$(oc_bin_version "$stbin" || true)"
                _oc_upgrade_report "shadow-tls" "$stcur" "$stnow"
            fi
        fi
    fi

    oc_ok "SS-Rust 内核升级流程完成"
}

proto_ss_rust_status() {
    proto_status_std ss_rust
}

proto_ss_rust_link() {
    local port method password host name userinfo stls stls_port stls_pw stls_sni
    if ! db_has ss_rust; then
        oc_err "SS-Rust 未安装"
        return 1
    fi
    ocp_ssrust_creds_ok || return 1
    port="$(db_get ss_rust port "")"
    method="$(db_get ss_rust method "$OC_SSRUST_METHOD")"
    password="$(db_get ss_rust password "")"
    [[ -n "$port" && -n "$password" ]] || {
        oc_err "状态库缺少 port/password，请重新安装"
        return 1
    }
    host="$(ocp_ssrust_host)" || {
        oc_err "取不到公网 IP，请检查网络或手动设置 settings.ip"
        return 1
    }
    name="$(ocp_ssrust_name)"
    userinfo="$(ocp_ssrust_userinfo "$method" "$password")"
    stls="$(db_get ss_rust shadowtls "no")"
    if [[ "$stls" == "yes" ]]; then
        stls_port="$(db_get ss_rust stls_port "")"
        stls_pw="$(db_get ss_rust stls_password "")"
        stls_sni="$(db_get ss_rust stls_sni "")"
        if [[ -n "$stls_port" && -n "$stls_pw" && -n "$stls_sni" ]]; then
            # SIP002 的 plugin 参数：分号原样写，客户端自己解析 shadow-tls 参数
            printf 'ss://%s@%s:%s?plugin=shadow-tls;host=%s;password=%s#%s\n' \
                "$userinfo" "$host" "$stls_port" "$stls_sni" "$stls_pw" "$name"
            # 公网 SS 端口本身也开着（UDP 中继要靠它），再给一条直连兜底
            printf 'ss://%s@%s:%s#%s-direct\n' \
                "$userinfo" "$host" "$port" "${name// /-}"
            return 0
        fi
    fi
    printf 'ss://%s@%s:%s#%s\n' "$userinfo" "$host" "$port" "${name// /-}"
}

proto_ss_rust_regen() {
    local unit stl_unit bin stbin dir cfg stcfg
    local port method password timeout mode shadowtls
    local stls_port stls_pw stls_sni
    oc_require_root
    if ! db_has ss_rust; then
        oc_err "SS-Rust 未安装，无法重生成配置"
        return 1
    fi

    port="$(db_get ss_rust port "")"
    method="$(db_get ss_rust method "$OC_SSRUST_METHOD")"
    password="$(db_get ss_rust password "")"
    timeout="$(db_get ss_rust timeout "300")"
    mode="$(db_get ss_rust mode "tcp_and_udp")"
    shadowtls="$(db_get ss_rust shadowtls "no")"
    stls_port="$(db_get ss_rust stls_port "")"
    stls_pw="$(db_get ss_rust stls_password "")"
    stls_sni="$(db_get ss_rust stls_sni "")"

    ocp_ssrust_port_ok "$port" || {
        oc_err "状态库里的端口不合法：${port:-空}（请重新安装）"
        return 1
    }
    [[ -n "$password" ]] || {
        oc_err "状态库里的密码为空，请重新安装或先换凭据"
        return 1
    }

    # 菜单「换凭据」对 SS-Rust 写的是 os_random_token 20 的普通串，而 SS2022 要求
    # base64 且解码后 16/32 字节。这里检测到不兼容就自动生成新密钥并写回状态库，
    # 否则 ssserver 会直接起不来（菜单那边只提示"请检查日志"）。
    if ! ocp_ssrust_pw_ok "$method" "$password"; then
        password="$(ocp_ssrust_pw_gen "$method")"
        if ! ocp_ssrust_pw_ok "$method" "$password"; then
            oc_err "method=${method} 的密码生成失败（openssl 不可用？）"
            return 1
        fi
        db_set ss_rust password "$password"
        oc_warn "原密码与 method=${method} 不兼容，已自动生成新密码：${password}（请同步更新客户端）"
    fi
    # AEAD/stream 的现用密码也要过安全字符集（OC-05）：含逗号/引号/空白会吐出坏节点
    oc_cred_ok ss_rust password "$password" "$method" || {
        oc_err "状态库里的密码不合法，请用「换凭据」重设"
        return 1
    }

    bin="$(ocp_ssrust_bin)"
    [[ -x "$bin" ]] || {
        oc_err "缺少 $bin，请重新安装"
        return 1
    }

    dir="$(ocp_ssrust_dir)"
    cfg="$(ocp_ssrust_cfg)"
    stcfg="$(ocp_ssrust_stls_cfg)"
    mkdir -p "$dir" || {
        oc_err "创建目录失败：$dir"
        return 1
    }
    ocp_ssrust_write_config "$port" "$password" "$method" "$timeout" "$mode" || {
        oc_err "写入 SS-Rust 配置失败"
        return 1
    }

    unit="$(ocp_ssrust_unit)"
    stl_unit="$(ocp_ssrust_stls_unit)"

    if [[ "$shadowtls" == "yes" ]]; then
        stbin="$(ocp_ssrust_stls_bin)"
        [[ -x "$stbin" ]] || {
            oc_err "ShadowTLS 已启用但缺少 $stbin，请重新安装"
            return 1
        }
        ocp_ssrust_port_ok "$stls_port" || {
            oc_err "状态库里的 ShadowTLS 端口不合法：${stls_port:-空}"
            return 1
        }
        [[ -n "$stls_pw" && -n "$stls_sni" ]] || {
            oc_err "状态库缺少 ShadowTLS 密码/SNI，请重新安装"
            return 1
        }
        oc_cred_ok ss_rust stls_password "$stls_pw" || {
            oc_err "状态库里的 ShadowTLS 密码不合法，请重新安装"
            return 1
        }
        ocp_ssrust_write_stls_config "$stls_port" "$port" "$stls_sni" "$stls_pw" || {
            oc_err "写入 ShadowTLS 配置失败"
            return 1
        }
    fi

    # 单元文件可能被删（恢复备份/手工清理）：regen 顺手重建，
    # 这样菜单里的"改端口/换凭据"在任何情况下都能生效。
    svc_create "$unit" "$bin -c $cfg" "OneClick SS-Rust (Shadowsocks-Rust)"
    if ! oc_service_cycle "$unit" restart; then
        oc_err "重启后 SS-Rust 未运行，最近日志："
        svc_logs "$unit" 30 >&2
        return 1
    fi

    if [[ "$shadowtls" == "yes" ]]; then
        svc_create "$stl_unit" "$stbin config --config $stcfg" "OneClick SS-Rust ShadowTLS" \
            "Environment=MONOIO_FORCE_LEGACY_DRIVER=1"
        if ! oc_service_cycle "$stl_unit" restart; then
            oc_err "重启后 ShadowTLS 未运行，最近日志："
            svc_logs "$stl_unit" 30 >&2
            return 1
        fi
    elif [[ "$(svc_status "$stl_unit")" != "not-found" ]]; then
        # 状态库里已关掉 ShadowTLS，但旧单元还在：清掉，别让它继续占端口
        svc_remove "$stl_unit"
        oc_ok "已移除旧的 ShadowTLS 服务：$stl_unit"
    fi

    oc_ok "配置已重生成并重启：$cfg"
    proto_ss_rust_status | head -n1
    return 0
}

proto_ss_rust_clash() {
    local port method password host name shadowtls stls_port stls_pw stls_sni
    if ! db_has ss_rust; then
        oc_err "SS-Rust 未安装"
        return 1
    fi
    ocp_ssrust_creds_ok || return 1
    port="$(db_get ss_rust port "")"
    method="$(db_get ss_rust method "$OC_SSRUST_METHOD")"
    password="$(db_get ss_rust password "")"
    host="$(ocp_ssrust_ip)"
    [[ -n "$host" ]] || {
        oc_err "取不到公网 IP，请检查网络或手动设置 settings.ip"
        return 1
    }
    name="$(ocp_ssrust_name)"
    shadowtls="$(db_get ss_rust shadowtls "no")"
    if [[ "$shadowtls" == "yes" ]]; then
        stls_port="$(db_get ss_rust stls_port "")"
        stls_pw="$(db_get ss_rust stls_password "")"
        stls_sni="$(db_get ss_rust stls_sni "")"
        if [[ -n "$stls_port" && -n "$stls_pw" && -n "$stls_sni" ]]; then
            printf '  - name: "%s"\n' "$name"
            printf '    type: ss\n'
            printf '    server: "%s"\n' "$host"
            printf '    port: %s\n' "$stls_port"
            printf '    cipher: %s\n' "$method"
            printf '    password: "%s"\n' "$password"
            printf '    udp: true\n'
            printf '    plugin: shadow-tls\n'
            printf '    plugin-opts:\n'
            printf '      host: %s\n' "$stls_sni"
            printf '      password: "%s"\n' "$stls_pw"
            printf '      version: 3\n'
            return 0
        fi
    fi
    printf '  - name: "%s"\n' "$name"
    printf '    type: ss\n'
    printf '    server: "%s"\n' "$host"
    printf '    port: %s\n' "$port"
    printf '    cipher: %s\n' "$method"
    printf '    password: "%s"\n' "$password"
    printf '    udp: true\n'
}

proto_ss_rust_surge() {
    local port method password host name shadowtls stls_port stls_pw stls_sni
    if ! db_has ss_rust; then
        oc_err "SS-Rust 未安装"
        return 1
    fi
    ocp_ssrust_creds_ok || return 1
    port="$(db_get ss_rust port "")"
    method="$(db_get ss_rust method "$OC_SSRUST_METHOD")"
    password="$(db_get ss_rust password "")"
    host="$(ocp_ssrust_ip)"
    [[ -n "$host" ]] || {
        oc_err "取不到公网 IP，请检查网络或手动设置 settings.ip"
        return 1
    }
    name="$(ocp_ssrust_name)"
    shadowtls="$(db_get ss_rust shadowtls "no")"
    if [[ "$shadowtls" == "yes" ]]; then
        stls_port="$(db_get ss_rust stls_port "")"
        stls_pw="$(db_get ss_rust stls_password "")"
        stls_sni="$(db_get ss_rust stls_sni "")"
        if [[ -n "$stls_port" && -n "$stls_pw" && -n "$stls_sni" ]]; then
            # Surge 侧顺序沿用上游 ss-rust.sh：入口端口 + shadow-tls-* 参数 + udp-port 指回 SS
            printf '%s = ss, %s, %s, encrypt-method=%s, password=%s, tfo=false, udp-relay=true, ecn=true, shadow-tls-password=%s, shadow-tls-sni=%s, shadow-tls-version=3, udp-port=%s\n' \
                "$name" "$host" "$stls_port" "$method" "$password" \
                "$stls_pw" "$stls_sni" "$port"
            return 0
        fi
    fi
    printf '%s = ss, %s, %s, encrypt-method=%s, password=%s, tfo=false, udp-relay=true, ecn=true\n' \
        "$name" "$host" "$port" "$method" "$password"
}

proto_ss_rust_singbox() {
    local port method password host name shadowtls
    if ! db_has ss_rust; then
        oc_err "SS-Rust 未安装"
        return 1
    fi
    ocp_ssrust_creds_ok || return 1
    port="$(db_get ss_rust port "")"
    method="$(db_get ss_rust method "$OC_SSRUST_METHOD")"
    password="$(db_get ss_rust password "")"
    host="$(ocp_ssrust_ip)"
    [[ -n "$host" ]] || {
        oc_err "取不到公网 IP，请检查网络或手动设置 settings.ip"
        return 1
    }
    name="$(ocp_ssrust_name)"
    shadowtls="$(db_get ss_rust shadowtls "no")"
    if [[ "$shadowtls" == "yes" ]]; then
        # sing-box 的 ShadowTLS 要 shadowtls + shadowsocks 两段 outbound（detour 串联），
        # 单个片段表达不了。这里给出直连 SS 出站（SS 端口本身 tcp+udp 都开放），
        # 并把需要手写的两段提示到 stderr——不影响片段本身是合法 JSON。
        oc_warn "sing-box 的 ShadowTLS 需 shadowtls + shadowsocks 两段 outbound（detour 串联），单片段无法表达；本片段为直连 SS 出站，要伪装请用 Clash/Surge 或手写两段"
    fi
    # 密码走环境变量传给 jq，不进 argv（--arg 会让它出现在 ps -ef 里）
    OC_JQ_PASSWORD="$password" jq -c -n \
        --argjson port "$port" \
        --arg server "$host" \
        --arg method "$method" \
        --arg tag "$name" \
        '{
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
proto_ss_rust_loon() {
    local port method password host name shadowtls stls_port stls_pw stls_sni
    if ! db_has ss_rust; then
        oc_err "SS-Rust 未安装"
        return 1
    fi
    ocp_ssrust_creds_ok || return 1
    port="$(db_get ss_rust port "")"
    method="$(db_get ss_rust method "$OC_SSRUST_METHOD")"
    password="$(db_get ss_rust password "")"
    host="$(ocp_ssrust_ip)"
    [[ -n "$host" ]] || {
        oc_err "取不到公网 IP，请检查网络或手动设置 settings.ip"
        return 1
    }
    [[ -n "$port" && -n "$password" ]] || return 1
    name="$(oc_loon_name ss_rust)"
    shadowtls="$(db_get ss_rust shadowtls "no")"
    if [[ "$shadowtls" == "yes" ]]; then
        stls_port="$(db_get ss_rust stls_port "")"
        stls_pw="$(db_get ss_rust stls_password "")"
        stls_sni="$(db_get ss_rust stls_sni "")"
        if [[ -n "$stls_port" && -n "$stls_pw" && -n "$stls_sni" ]]; then
            printf '%s = Shadowsocks,%s,%s,%s,"%s",shadow-tls-password=\"%s\",shadow-tls-sni=%s,shadow-tls-version=3,udp-port=%s,udp=true\n' \
                "$name" "$host" "$stls_port" "$method" "$password" "$stls_pw" "$stls_sni" "$port"
            return 0
        fi
    fi
    printf '%s = Shadowsocks,%s,%s,%s,"%s",udp=true\n' \
        "$name" "$host" "$port" "$method" "$password"
}

# ===== src/proto/anytls.sh =====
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
    # 校验顺序：GitHub release API 的 digest（任意版本都能取，先取一次传进去复用，
    # 避免 dl_verify_fetch 内部再打一次 API）
    #   → 代码内静态表（API 不可用时的离线兜底）
    #   → 结构校验（魔数，仅挡镜像错误页）
    local known_sha
    known_sha="$(dl_asset_digest SagerNet/sing-box "v${ver}" "$asset")"
    if ! dl_verify_fetch "https://github.com/SagerNet/sing-box/releases/download/v${ver}/${asset}" \
            "$tmpdir/sing-box.tar.gz" none "$asset" "${OC_SINGBOX_SHA256[$asset]:-}" "$known_sha"; then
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
    # share 层已解析过地址列表且结果为空：这里不再各自重新探测（OC-07）
    [[ "${OC_IPS_RESOLVED:-0}" == "1" ]] && return 0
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

# 渲染/重生成前统一校验凭据字符集（OC-05）：坏密码拒绝渲染而不是吐坏节点
ocp_anytls_creds_ok() {
    oc_cred_ok anytls password "$(db_get anytls password "")"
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
    local unit port mode sni_hint crt_file key_file sni pw have arch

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

    # 2. 端口（TCP，先判占用再下载）：统一走 oc_port_negotiate（OC-11）
    if ! port="$(oc_port_negotiate anytls tcp --prompt "AnyTLS 监听端口")"; then
        oc_die "AnyTLS 端口协商失败，安装已中止"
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

    # 7. 服务（enable → stop → start → 轮询判活）
    unit="$(oc_unit_name anytls)"
    ocp_anytls_write_unit
    if ! oc_service_cycle "$unit" start; then
        oc_err "AnyTLS 启动失败，最近日志："
        svc_logs "$unit" 30
        oc_die "服务未能启动；请检查证书路径、TCP ${port} 是否被占用后重试"
    fi
    oc_ok "服务已启动：${unit}"
    # 登记证书使用者：ACME 续期后据此自动重启本服务
    # 先摘掉旧登记（重装可能换了域名），再按当前域名登记
    cert_unregister_user "$unit" 2>/dev/null || true
    cert_register_user "$sni" "$unit" 2>/dev/null || true

    # 9. 落库（一次批量写；sing-box 二进制共享，卸载时保留）
    db_set_many anytls \
        port "$port" password "$pw" sni "$sni" tls_mode "$mode" \
        tls_cert "$crt_file" tls_key "$key_file" \
        singbox_ver "$OC_SINGBOX_VER" created "$(os_now)"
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
    # singleton 服务：公共卸载骨架 + 注销证书登记；sing-box 二进制与证书保留（其它协议可复用）
    proto_uninstall_std anytls AnyTLS \
        --cert-unregister \
        --done "AnyTLS 已卸载（sing-box 二进制与证书保留，其它协议可复用）"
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
    dl_verify_fetch "https://github.com/SagerNet/sing-box/releases/download/$tag/$asset" \
        "$tmp/sb.tar.gz" none "$asset" "${OC_SINGBOX_SHA256[$asset]:-}" "$digest" || { rm -rf "$tmp"; return 1; }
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
    proto_status_std anytls
}

proto_anytls_link() {
    local pw port sni host q
    pw="$(db_get anytls password "")"
    port="$(db_get anytls port "")"
    [[ -n "$pw" && -n "$port" ]] || return 1
    ocp_anytls_creds_ok || return 1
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
    ocp_anytls_creds_ok || { oc_err "数据库中的密码不合法，请重新安装或先换凭据"; return 1; }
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
    if ! oc_service_cycle "$unit" restart; then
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
    ocp_anytls_creds_ok || return 1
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
    ocp_anytls_creds_ok || return 1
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
    ocp_anytls_creds_ok || return 1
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
    ocp_anytls_creds_ok || return 1
    sni="$(db_get anytls sni bing.com)"
    host="$(ocp_anytls_ip)"
    [[ -n "$host" ]] || return 1
    line="$(oc_loon_name anytls) = AnyTLS,${host},${port},\"${pw}\""
    line+=",sni=${sni}"
    [[ "$(ocp_anytls_insecure)" == "1" ]] && line+=",skip-cert-verify=true"
    line+=",udp=true"
    printf '%s\n' "$line"
}

# ===== src/proto/mieru.sh =====
# ============================================================
# proto/mieru.sh —— Mieru（mita 服务端）
# 对外：proto_mieru_meta/install/uninstall/status/link/regen/clash/surge/singbox
#       /loon/upgrade
# 内部辅助函数：见下方定义（私有前缀 ocp）
# 说明：Mieru 是「全加密 + 可插拔流量混淆」的 TCP 代理，不开 TLS 也能抗主动探测，
#       服务端只有一个二进制 mita，配置是一份 JSON —— 没有证书、没有内核参数。
#       客户端只有 mieru 官方 App / mihomo / Loon 支持，Surge 与 sing-box 没有实现。
#       本文件是 build.sh 拼接的单文件片段，不写 shebang、不 source、不 set -e
# ============================================================

# mita 版本钉死（升级只改这一处；升级走 proto_mieru_upgrade）
OC_MIERU_VER="${OC_MIERU_VER:-3.41.0}"

# 钉死版本的资产 SHA256（release 只提供 .sha256.txt 旁注文件，故代码内固定一份
# 离线兜底；能取到 release API 的 digest 时以 API 为准）。
# 注意：mita 只发布 amd64 / arm64 两种 linux 资产（无 armv7、无 i386）。
declare -gA OC_MIERU_SHA256=(
    [mita_3.41.0_linux_amd64.tar.gz]=a6bc657c41135d576bb1d07cdfdcdf806c4185ee0256a0cff12c30adc384b2d5
    [mita_3.41.0_linux_arm64.tar.gz]=3bf1de725a6375a39fe63295cbda96a82d34312deb057658012fab1fa2639300
)

# ---------- 内部辅助 ----------

ocp_mieru_dir() {
    oc_proto_dir mieru
}

ocp_mieru_cfg() {
    printf '%s/server_config.json' "$(oc_proto_dir mieru)"
}

# 客户端配置模板：官方客户端「导入 JSON」用（mierus:// 链接不带 socks5Port，
# 全新设备直接导入会失败，所以额外落一份完整 template）
ocp_mieru_client_cfg() {
    printf '%s/client.json' "$(oc_proto_dir mieru)"
}

ocp_mieru_bin() {
    printf '%s/mita' "${OC_BIN_DIR}"
}

# 启动脚本：mita run 会读已保存的配置并把代理拉起来（有配置即 RUNNING，配置空/非法则
# 停在 IDLE），所以正常路径不需要额外动作；这段脚本作为「配置写坏时立刻暴露」的兜底，
# 由 ExecStartPost 调用：已 RUNNING 直接 exit 0，仍是 IDLE 就补一次 start，30 秒不到
# RUNNING 就 exit 1，好让 systemd 把服务标成 failed 而不是静默空转。
ocp_mieru_start_script() {
    printf '%s/start-proxy.sh' "$(oc_proto_dir mieru)"
}

ocp_mieru_default_port() {
    local port
    port="$(db_get mieru port "")"
    printf '%s' "${port:-$(net_port_random)}"
}

ocp_mieru_name() {
    printf '%s' "${OC_PROTO_TITLE[mieru]:-Mieru}"
}

# 端口校验统一委托 lib/net.sh 的 _net_port_num（唯一权威实现，含去前导零）
ocp_mieru_port_ok() {
    _net_port_num "${1:-}" >/dev/null
}

# 渲染/重生成前统一校验密码字符集（OC-05）：Clash/Loon 里裸插进双引号字段
ocp_mieru_creds_ok() {
    oc_cred_ok mieru password "$(db_get mieru password "")"
}

# mita 资产架构别名：只有 amd64 / arm64
ocp_mieru_arch() {
    case "${OC_ARCH:-}" in
        amd64|arm64) printf '%s' "$OC_ARCH" ;;
        *) return 1 ;;
    esac
}

# 读已装 mita 的版本号（mita version 输出里第一个 x.y.z）
ocp_mieru_bin_version() {
    local bin
    bin="$(ocp_mieru_bin)"
    [[ -x "$bin" ]] || return 1
    oc_bin_version "$bin"
}

# 下载钉死版本的 mita 官方 tar.gz 并装到 OC_BIN_DIR
ocp_mieru_fetch() {
    local ver="${OC_MIERU_VER}" arch asset tmpdir bin known_sha
    arch="$(ocp_mieru_arch)" || return 1
    asset="mita_${ver}_linux_${arch}.tar.gz"
    tmpdir="$(mktemp -d)" || return 1
    # 校验顺序：release API 的 digest（只取一次并传进去复用）→ 代码内静态表 →
    # 结构校验（仅挡镜像错误页）
    known_sha="$(dl_asset_digest enfein/mieru "v${ver}" "$asset")"
    if ! dl_verify_fetch "https://github.com/enfein/mieru/releases/download/v${ver}/${asset}" \
            "$tmpdir/mita.tar.gz" none "$asset" "${OC_MIERU_SHA256[$asset]:-}" "$known_sha"; then
        rm -rf -- "$tmpdir"
        return 1
    fi
    if ! dl_untar "$tmpdir/mita.tar.gz" "$tmpdir/x"; then
        rm -rf -- "$tmpdir"
        return 1
    fi
    bin="$(find "$tmpdir/x" -type f -name mita 2>/dev/null | head -1)"
    if [[ -z "$bin" || ! -f "$bin" ]]; then
        rm -rf -- "$tmpdir"
        return 1
    fi
    cp -f -- "$bin" "$(ocp_mieru_bin)" || { rm -rf -- "$tmpdir"; return 1; }
    chmod 755 "$(ocp_mieru_bin)"
    rm -rf -- "$tmpdir"
}

# 写服务端配置（/etc/oneclick/mieru/server_config.json，600）；内容无变化时不重写
ocp_mieru_write_config() {
    local port="$1" pw="$2" user="${3:-oneclick}"
    local dir cfg tmp
    dir="$(ocp_mieru_dir)"
    cfg="$(ocp_mieru_cfg)"
    mkdir -p "$dir" || return 1
    chmod 700 "$dir" 2>/dev/null || true
    tmp="${cfg}.tmp.$$"
    # 字段名以官方 server_config JSON 示例为准（mita 报错日志里能直接看到
    # portBindings / users / loggingLevel 这些键名）。
    # 密码走环境变量传给 jq，不进 argv（--arg 会让它出现在 ps -ef 里）
    if ! OC_JQ_PW="$pw" jq -n \
        --argjson port "$port" \
        --arg user "$user" \
        '{
            portBindings: [{port: $port, protocol: "TCP"}],
            users: [{name: $user, password: env.OC_JQ_PW}],
            loggingLevel: "WARN",
            mtu: 1400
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

# 写客户端配置模板（含 socks5Port，官方客户端能直接导入）
ocp_mieru_write_client_config() {
    local host="$1" port="$2" pw="$3" user="${4:-oneclick}" name="$5"
    local cfg tmp
    cfg="$(ocp_mieru_client_cfg)"
    [[ -n "$host" && -n "$port" && -n "$pw" ]] || return 1
    tmp="${cfg}.tmp.$$"
    # 密码走环境变量传给 jq，不进 argv（--arg 会让它出现在 ps -ef 里）
    if ! OC_JQ_PW="$pw" jq -n \
        --argjson port "$port" \
        --arg server "$host" \
        --arg user "$user" \
        --arg name "${name:-oneclick}" '
        {
            activeProfile: $name,
            socks5Port: 1080,
            rpcPort: 10501,
            loggingLevel: "INFO",
            profiles: [{
                profileName: $name,
                user: {name: $user, password: env.OC_JQ_PW},
                servers: [{ipAddress: $server, portBindings: [{port: $port, protocol: "TCP"}]}],
                mtu: 1400,
                multiplexing: {level: "MULTIPLEXING_LOW"}
            }]
        }
    ' > "$tmp" 2>/dev/null; then
        rm -f -- "$tmp"
        return 1
    fi
    chmod 600 "$tmp" 2>/dev/null || true
    mv -f -- "$tmp" "$cfg" || { rm -f -- "$tmp"; return 1; }
    chmod 600 "$cfg" 2>/dev/null || true
}

# 写启动脚本：等守护进程就绪 → start → 确认 RUNNING（最多 30 秒）
ocp_mieru_write_start_script() {
    local dir script bin cfg log
    dir="$(ocp_mieru_dir)"
    script="$(ocp_mieru_start_script)"
    bin="$(ocp_mieru_bin)"
    cfg="$(ocp_mieru_cfg)"
    log="${dir}/start.log"
    mkdir -p "$dir" || return 1
    # 路径用 printf 展开成常量、主体用引号 heredoc（不展开），
    # 这样脚本里该是变量的地方仍是变量，不会被写入时的值意外吃掉。
    {
        printf '#!/bin/sh\n'
        printf '# 由 systemd ExecStartPost 调用：保证代理真的到了 RUNNING，否则让服务失败。\n'
        printf '# MITA_CONFIG_JSON_FILE 同时导出给客户端，保证读写的是同一份配置。\n'
        printf 'BIN=%s\n' "'$bin'"
        printf 'CFG=%s\n' "'$cfg'"
        printf 'LOG=%s\n' "'$log'"
        cat <<'EOS'
MITA_CONFIG_JSON_FILE="$CFG"
export MITA_CONFIG_JSON_FILE
i=0
while [ "$i" -lt 30 ]; do
    if "$BIN" status 2>&1 | grep -q RUNNING; then
        exit 0
    fi
    # start 在守护进程没起来时会失败，忽略后重试
    "$BIN" start >> "$LOG" 2>&1 || true
    if "$BIN" status 2>&1 | grep -q RUNNING; then
        exit 0
    fi
    i=$((i + 1))
    sleep 1
done
echo "mita proxy did not reach RUNNING within 30s" >> "$LOG"
exit 1
EOS
    } > "$script"
    chmod 700 "$script" || return 1
}

ocp_mieru_write_unit() {
    local bin cfg script
    bin="$(ocp_mieru_bin)"
    cfg="$(ocp_mieru_cfg)"
    script="$(ocp_mieru_start_script)"
    # RuntimeDirectory=mita：mita 在 /var/run/mita 下建 UDS，目录不存在会直接退出。
    # MITA_INSECURE_UDS=1：跳过「把 socket chown 给 mita:mita 用户」的加固检查
    #   —— 本脚本不建系统用户，不跳过就会在启动时 fatal；改用 UMask=0077
    #   让 socket 只对 root 可读写，等价收紧权限。
    # UMask=0077 同时保证 socket 与日志文件不对其他本地用户开放。
    # StateDirectory=mita：mita 想在 /var/lib/mita 落流量统计（缺目录只打 INFO 警告，
    # 不影响服务），交给 systemd 建目录比手工 mkdir 干净。
    #
    # 重启循环兜底：ExecStartPost 30 秒没等到 RUNNING 就 exit 1，unit 会被判成 failed，而
    # svc_create 统一写了 Restart=on-failure —— systemd 的重启判定同样覆盖 ExecStartPost
    # 起的进程（RestartPreventExitStatus 只对主进程有效），于是变成
    # 「起 → 等 30 秒 → 失败 → 3 秒后重启」的无限循环；默认限流（10 秒 5 次）因为一次
    # 循环要 30 多秒而永远撞不到，必须显式限流：
    #   RestartSec=30      覆盖 svc_create 的 3 秒，失败后别立刻重试
    #   StartLimitInterval / StartLimitBurst：[Service] 里的兼容别名（[Service] 写
    #     StartLimitIntervalSec= 会被 systemd 当未知键忽略，老版本 systemd 又只认
    #     [Service] 里的短名），300 秒内最多起 3 次，撞上限后停在 failed，
    #     由 install / regen / upgrade 里的 ocp_mieru_reset_failed 复位。
    svc_create "$(oc_unit_name mieru)" \
        "$bin run" \
        "OneClick Mieru" \
        "Environment=MITA_CONFIG_JSON_FILE=$cfg" \
        "Environment=MITA_LOG_NO_TIMESTAMP=1" \
        "Environment=MITA_INSECURE_UDS=1" \
        "RuntimeDirectory=mita" \
        "RuntimeDirectoryMode=0700" \
        "StateDirectory=mita" \
        "UMask=0077" \
        "ExecStartPost=$script" \
        "RestartSec=30" \
        "StartLimitInterval=300" \
        "StartLimitBurst=3"
}

# 清 systemd 的启动限流计数：unit 撞过 StartLimitBurst 之后，systemctl start/restart 会被
# 直接拒（start request repeated too quickly），必须先 reset-failed 才允许再试一次。
ocp_mieru_reset_failed() { svc_reset_failed "$(oc_unit_name mieru)"; }

# systemd 是否在场：决定 unit 注入的环境能不能指望（测试里可覆盖这个判定）
ocp_mieru_have_systemd() { [[ -d /run/systemd/system ]]; }

# 守护进程是否在跑：mita status 在 daemon 没起时会打印
#   get mita server status failed: ... dial unix /var/run/mita/mita.sock: no such file
# 只有连上 daemon 才会有 server status 这一行。用它跟"代理是否 RUNNING"区分开：
# mita start 只是给已在跑的 daemon 下指令，daemon 不在时无从下起。
ocp_mieru_daemon_up() {
    # 变量别叫 bin：ocp_mieru_bin 被桩成"读调用方 $bin"时会自我遮蔽成空
    local mita_bin
    mita_bin="$(ocp_mieru_bin)"
    [[ -x "$mita_bin" ]] || return 1
    "$mita_bin" status 2>&1 | grep -q 'server status is'
}

# 代理是否 RUNNING（mita status 在 IDLE 时也返回 0，必须看输出文本）
ocp_mieru_running() {
    local mita_bin
    mita_bin="$(ocp_mieru_bin)"
    [[ -x "$mita_bin" ]] || return 1
    "$mita_bin" status 2>&1 | grep -q RUNNING
}

# 触发启动并等待 RUNNING（install / regen 用；失败由调用方处理）
ocp_mieru_wait_running() {
    local tries="${1:-30}"
    # 整段等待放进子 shell：非 systemd 分支要改 umask，不能污染调用方的 shell。
    (
        # 变量名别用 bin/log：ocp_mieru_bin 之类的桩函数可能读同名全局变量，
        # local 声明会把它遮蔽成未初始化的局部变量（set -u 下直接报 unbound）。
        local i=0 script mita_bin mita_log wait_i
        script="$(ocp_mieru_start_script)"
        if ! ocp_mieru_have_systemd; then
            # 非 systemd 场景（容器 / 调试时手动跑）：unit 不会注入 Environment=、UMask=、
            # RuntimeDirectory=，必须在这里补齐等价环境，否则：
            #   · 缺 MITA_CONFIG_JSON_FILE → mita 读默认配置路径，代理起不来
            #   · 缺 MITA_INSECURE_UDS → mita run 要把 UDS chown 给 mita:mita（本项目不建
            #     这个系统用户），getUid 失败直接 fatal
            #   · 缺 /var/run/mita（systemd 的 RuntimeDirectory=mita）→ mita run listen 失败
            #   · umask 不是 0077 → socket 比 systemd 下更宽松
            # systemd 托管时（/run/systemd/system 存在）保持现状，unit 已经提供了这些。
            umask 0077
            MITA_CONFIG_JSON_FILE="$(ocp_mieru_cfg)"; export MITA_CONFIG_JSON_FILE
            MITA_INSECURE_UDS=1; export MITA_INSECURE_UDS
            MITA_LOG_NO_TIMESTAMP=1; export MITA_LOG_NO_TIMESTAMP
            mkdir -p /var/run/mita 2>/dev/null && chmod 700 /var/run/mita 2>/dev/null || true
            # 环境补齐还不够：mita start 只是给"已经在跑的 daemon"下指令，容器里没人托管
            # mita run，不自己拉起来就会一直报
            #   dial unix /var/run/mita/mita.sock: no such file or directory
            # 已有 daemon 时（手工起过 / 上一轮留下的）不重复起第二个，避免抢同一个 UDS。
            if ! ocp_mieru_daemon_up; then
                mita_bin="$(ocp_mieru_bin)"
                mita_log="${OC_LOG_DIR}/mita-run.log"
                if [[ -x "$mita_bin" ]]; then
                    mkdir -p "$OC_LOG_DIR" 2>/dev/null || true
                    # setsid 有就彻底脱离会话（没有 setsid 的镜像里退回普通后台进程）
                    if command -v setsid >/dev/null 2>&1; then
                        setsid "$mita_bin" run >>"$mita_log" 2>&1 </dev/null &
                    else
                        "$mita_bin" run >>"$mita_log" 2>&1 </dev/null &
                    fi
                    # 等 daemon 建出 UDS 再让启动脚本下指令（最多 5 秒，脚本自己还会轮询 30 秒）
                    wait_i=0
                    while [[ "$wait_i" -lt 5 ]]; do
                        ocp_mieru_daemon_up && break
                        sleep 1
                        wait_i=$((wait_i + 1))
                    done
                fi
            fi
        fi
        if [[ -x "$script" ]]; then
            # 脚本自身带等待循环；失败后仍继续用下面的轮询确认一次
            "$script" >/dev/null 2>&1 || true
        fi
        while [[ "$i" -lt "$tries" ]]; do
            ocp_mieru_running && exit 0
            sleep 1
            i=$((i + 1))
        done
        exit 1
    )
}

# 对外 IP：优先 db 里缓存的 settings.ip，避免每次外联探测
ocp_mieru_ip() {
    local ip
    if [[ -n "${OC_IP_OVERRIDE:-}" ]]; then
        printf '%s' "$OC_IP_OVERRIDE"
        return 0
    fi
    # share 层已解析过地址列表且结果为空：这里不再各自重新探测（OC-07）
    [[ "${OC_IPS_RESOLVED:-0}" == "1" ]] && return 0
    ip="$(db_setting ip)"
    if [[ -z "$ip" ]]; then
        ip="$(net_primary_ip)"
    fi
    printf '%s' "$ip"
}

# 主机名片段：取不到 IP 返回 1（调用方据此报错，不产出坏节点）
ocp_mieru_host() {
    local ip
    ip="$(ocp_mieru_ip)"
    [[ -z "$ip" ]] && return 1
    printf '%s' "$ip"
}

# RFC3986 百分号编码（mierus:// 里账号密码是裸拼的，换过随机凭据可能有特殊字符）
ocp_mieru_pct() {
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

# ---------- SPEC §10 契约函数 ----------

proto_mieru_meta() {
    printf 'title=%s\n' "$(ocp_mieru_name)"
    printf 'desc=全加密可混淆 TCP 代理（mita 服务端），无需证书；Surge/sing-box 不支持\n'
    printf 'port=%s\n' "$(db_get mieru port "")"
    printf 'udp=no\n'
    printf 'cert=no\n'
}

proto_mieru_install() {
    local unit port pw user have arch dir ip host
    user="oneclick"

    oc_require_root
    [[ -n "${OC_ARCH:-}" ]] || os_detect

    if db_has mieru; then
        if ! db_is_installed mieru; then
            oc_warn "检测到上次未完成的 Mieru 安装（配置残留），本次将覆盖"
        elif [[ "${OC_YES:-0}" == "1" ]]; then
            oc_die "Mieru 已安装；非交互模式不覆盖，请先卸载后重装"
        elif ! oc_confirm "Mieru 已安装，是否重新安装（覆盖配置）？" n; then
            oc_info "已取消"
            return 0
        fi
    fi

    # 1. 端口（先判占用再下载）：统一走 oc_port_negotiate（OC-11）
    if ! port="$(oc_port_negotiate mieru tcp --prompt "Mieru 监听端口")"; then
        oc_die "Mieru 端口协商失败，安装已中止"
    fi

    # 2. 架构（mita 只有 amd64 / arm64 两套 linux 构建）
    case "${OC_ARCH:-}" in
        amd64|arm64) ;;
        *) oc_die "Mieru 不支持当前架构：${OC_ARCH:-未知}（mita 仅提供 linux amd64/arm64）" ;;
    esac
    arch="$(ocp_mieru_arch)"
    os_dep_install base || oc_die "基础依赖安装失败，无法继续"

    # 3. 二进制
    have="$(ocp_mieru_bin_version || true)"
    if [[ "$have" == "$OC_MIERU_VER" ]]; then
        oc_ok "复用已安装的 mita ${have}：$(ocp_mieru_bin)"
    else
        oc_info "下载 mita ${OC_MIERU_VER}（enfein/mieru，linux-${arch}）..."
        if ! ocp_mieru_fetch; then
            oc_die "mita 下载失败；请检查网络或设置 GitHub 镜像后重试（也可手动放二进制到 $(ocp_mieru_bin)）"
        fi
        have="$(ocp_mieru_bin_version || true)"
        [[ -n "$have" ]] || oc_die "mita 已落盘但无法执行（架构不匹配或缺少依赖），请检查 $(ocp_mieru_bin)"
        oc_ok "mita 已安装：$(ocp_mieru_bin)（${have}）"
    fi

    # 4. 凭据（密码上限 64 字节；hex 32 字符最稳，且不用再做 URL 编码）
    pw="$(os_random_hex 16)"
    [[ -n "$pw" ]] || oc_die "随机密码生成失败"

    # 5. 配置、启动脚本、unit
    dir="$(ocp_mieru_dir)"
    if ! ocp_mieru_write_config "$port" "$pw" "$user"; then
        oc_die "写入配置失败：$(ocp_mieru_cfg)"
    fi
    ocp_mieru_write_start_script || oc_die "写入启动脚本失败：$(ocp_mieru_start_script)"
    oc_ok "配置已写入：$(ocp_mieru_cfg)"

    unit="$(oc_unit_name mieru)"
    ocp_mieru_write_unit
    # 重装必须先 stop；上一次若撞过 StartLimitBurst，--reset-failed 先清计数再 start
    if ! oc_service_cycle "$unit" start --reset-failed; then
        oc_err "Mieru 守护进程未启动，最近日志："
        svc_logs "$unit" 30
        oc_die "服务未能启动；请检查端口 ${port} 是否被占用、$(ocp_mieru_cfg) 是否可读"
    fi
    if ! ocp_mieru_wait_running 30; then
        oc_err "mita 守护进程已起，但代理未进入 RUNNING，最近日志："
        svc_logs "$unit" 30
        oc_die "代理启动失败（配置：$(ocp_mieru_cfg)，启动日志：${dir}/start.log）"
    fi
    oc_ok "服务已启动：${unit}（代理 RUNNING）"

    # 6. 落库（一次批量写）
    db_set_many mieru port "$port" password "$pw" username "$user" \
        mtu 1400 ver "$OC_MIERU_VER" created "$(os_now)"
    db_mark_installed mieru
    ip="$(net_primary_ip)"
    [[ -n "$ip" ]] && db_setting ip "$ip"

    # 客户端模板（拿不到公网 IP 就不写，稍后 regen 会补）
    host="$(ocp_mieru_ip)"
    if [[ -n "$host" ]]; then
        ocp_mieru_write_client_config "$host" "$port" "$pw" "$user" "oneclick" >/dev/null 2>&1 || true
    fi

    # 7. 收尾
    oc_ok "Mieru 安装完成"
    if [[ "${OC_YES:-0}" == "1" ]]; then
        proto_mieru_link
        return 0
    fi
    oc_hr
    oc_kv "协议" "Mieru（mita ${OC_MIERU_VER}）"
    oc_kv "端口(TCP)" "${port}"
    oc_kv "用户名" "${user}"
    oc_kv "密码" "${pw}"
    oc_kv "客户端模板" "$(ocp_mieru_client_cfg)"
    oc_kv "服务状态" "$(proto_mieru_status | head -1)"
    oc_hr
    share_print_info mieru
    oc_warn "Mieru 只有官方客户端 / mihomo / Loon 支持；Surge 与 sing-box 没有该协议"
}

proto_mieru_uninstall() {
    # mita 只有本协议用，不留垃圾（无 --bin-prompt → 未被其它 unit 引用时直接删）
    proto_uninstall_std mieru Mieru \
        --bins "$(ocp_mieru_bin)" \
        --bin-warn "检测到其他 systemd 服务仍在引用 $(ocp_mieru_bin)，保留不删" \
        --done "Mieru 已卸载"
}

proto_mieru_status() {
    # 守护进程在但代理 IDLE 时输出"已停止（守护进程在但代理未启动）"
    proto_status_std mieru ocp_mieru_running
}

# 分享链接：官方 mierus:// 人类可读格式。
# 注意该格式不带 socks5Port，官方客户端在全新设备上直接导入会要求补本地端口；
# install 另写的 client.json 可直接导入。
proto_mieru_link() {
    local user pw port host name
    user="$(db_get mieru username oneclick)"
    pw="$(db_get mieru password "")"
    port="$(db_get mieru port "")"
    [[ -n "$pw" && -n "$port" ]] || return 1
    ocp_mieru_creds_ok || return 1
    host="$(ocp_mieru_host)" || return 1
    # URI 的 authority 里 IPv6 必须加方括号（Clash/Loon 字段里则保持裸地址）
    [[ "$host" == *:* ]] && host="[${host}]"
    name="$(ocp_mieru_name)"
    # 参数顺序与官方文档示例一致（handshake-mode/mtu/multiplexing/port/profile/protocol），
    # 并且不加 #fragment：官方解析器只按 query 取值，profile 就是节点名。
    printf 'mierus://%s:%s@%s?mtu=1400&multiplexing=MULTIPLEXING_LOW&port=%s&profile=%s&protocol=TCP\n' \
        "$(ocp_mieru_pct "$user")" "$(ocp_mieru_pct "$pw")" "$host" "$port" "$name"
}

proto_mieru_regen() {
    local unit port pw user host
    oc_require_root
    if ! db_is_installed mieru; then
        oc_err "Mieru 未安装，无法重生成配置"
        return 1
    fi
    port="$(db_get mieru port "")"
    pw="$(db_get mieru password "")"
    user="$(db_get mieru username oneclick)"

    # regen 是可恢复操作：预期失败一律 oc_err + return 1，让菜单/CLI 拿到退出码
    ocp_mieru_port_ok "$port" || { oc_err "数据库中的端口无效：${port:-空}"; return 1; }
    port=$((10#$port))
    ocp_mieru_creds_ok || { oc_err "数据库中的密码不合法，请重新安装或换凭据"; return 1; }
    [[ ${#pw} -le 64 ]] || { oc_err "密码超过 64 字节上限，请换一个更短的凭据"; return 1; }

    ocp_mieru_write_config "$port" "$pw" "$user" || {
        oc_err "写入配置失败：$(ocp_mieru_cfg)"
        return 1
    }
    unit="$(oc_unit_name mieru)"
    ocp_mieru_write_start_script || { oc_err "写入启动脚本失败"; return 1; }
    ocp_mieru_write_unit
    # 配置变了必须重启：mita 只在 start 时读配置，restart 会重新跑 ExecStartPost，
    # 由它把代理拉回 RUNNING；--reset-failed 先清启动限流计数。
    if ! oc_service_cycle "$unit" restart --reset-failed; then
        oc_err "重启后 mita 守护进程未运行，最近日志："
        svc_logs "$unit" 30
        return 1
    fi
    if ! ocp_mieru_wait_running 30; then
        oc_err "重启后代理未进入 RUNNING，最近日志："
        svc_logs "$unit" 30
        return 1
    fi
    # 客户端模板跟着刷新（端口/密码可能变了）
    host="$(ocp_mieru_ip)"
    if [[ -n "$host" ]]; then
        ocp_mieru_write_client_config "$host" "$port" "$pw" "$user" "oneclick" >/dev/null 2>&1 || true
    fi
    oc_ok "配置已重生成并重启：$(ocp_mieru_cfg)"
}

# mihomo 自 v1.19.0 起支持 mieru 出站（字段名以 mihomo 文档 Wiki 为准）
proto_mieru_clash() {
    local user pw port ip
    user="$(db_get mieru username oneclick)"
    pw="$(db_get mieru password "")"
    port="$(db_get mieru port "")"
    [[ -n "$pw" && -n "$port" ]] || return 1
    ocp_mieru_creds_ok || return 1
    ip="$(ocp_mieru_ip)"
    [[ -n "$ip" ]] || return 1

    printf '  - name: "%s"\n' "$(ocp_mieru_name)"
    printf '    type: mieru\n'
    printf '    server: "%s"\n' "$ip"
    printf '    port: %s\n' "$port"
    printf '    transport: TCP\n'
    printf '    username: "%s"\n' "$user"
    printf '    password: "%s"\n' "$pw"
    printf '    multiplexing: MULTIPLEXING_LOW\n'
}

# Surge 没有 Mieru 协议（手册 policies 清单里没有该项），聚合渲染侧静默跳过
proto_mieru_surge() {
    oc_err "Surge 不支持 Mieru 协议；该节点请用官方客户端 / mihomo"
    return 1
}

# sing-box 没有 Mieru 出站类型
proto_mieru_singbox() {
    oc_err "sing-box 不支持 Mieru 协议；该节点请用官方客户端 / mihomo"
    return 1
}

# Loon 3.5.4 起支持 Mieru（官方文档 docs/Node：「Loon 使用 Mieru 的 TCP 传输」）：
#   名称 = mieru,服务器,端口,"用户名","密码"
# 服务器填 mita 的 TCP 监听地址。udp=true 表示业务 UDP 数据报也走这条 TCP 转发，
# 与 mihomo 侧的 multiplexing 是同一个能力（mita 把 UDP 复用在 TCP 流里）。
proto_mieru_loon() {
    local user pw port host line
    user="$(db_get mieru username oneclick)"
    pw="$(db_get mieru password "")"
    port="$(db_get mieru port "")"
    [[ -n "$pw" && -n "$port" ]] || return 1
    ocp_mieru_creds_ok || return 1
    host="$(ocp_mieru_ip)"
    [[ -n "$host" ]] || return 1
    line="$(oc_loon_name mieru) = mieru,${host},${port},\"${user}\",\"${pw}\""
    line+=",udp=true"
    printf '%s\n' "$line"
}

# 升级 mita。两道关卡：新二进制能否执行 → 重启后代理是否回到 RUNNING。
proto_mieru_upgrade() {
    local bin cfg unit asset tag digest tmp cur newver bak now
    oc_require_root
    [[ -n "${OC_ARCH:-}" ]] || os_detect
    if ! db_is_installed mieru; then
        oc_err "Mieru 未安装；请用 --install mieru"
        return 1
    fi
    bin="$(ocp_mieru_bin)"
    cfg="$(ocp_mieru_cfg)"
    unit="$(oc_unit_name mieru)"
    local was_active=0
    svc_is_active "$unit" && was_active=1
    # 之前若撞过 StartLimitBurst，升级里的 restart 会被 systemd 直接拒，先清计数
    ocp_mieru_reset_failed
    local arch
    arch="$(ocp_mieru_arch)" || { oc_err "当前架构 ${OC_ARCH} 无 mita 构建"; return 1; }

    cur="$(ocp_mieru_bin_version || true)"
    tag="$(dl_latest_tag enfein/mieru)"
    [[ -n "$tag" ]] || { oc_err "取不到 mieru 最新版本号（网络或 API 限流）"; return 1; }
    newver="${tag#v}"
    if [[ -n "$cur" && "$cur" == "$newver" ]]; then
        oc_ok "mita 已是最新：$cur"
        return 0
    fi
    oc_info "mita：${cur:-未知} → ${newver}"

    asset="mita_${newver}_linux_${arch}.tar.gz"
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/oneclick-mita-up.XXXXXX")" || return 1
    digest="$(dl_asset_digest enfein/mieru "$tag" "$asset")"
    if ! dl_verify_fetch "https://github.com/enfein/mieru/releases/download/$tag/$asset" \
            "$tmp/mita.tar.gz" none "$asset" "${OC_MIERU_SHA256[$asset]:-}" "$digest"; then
        rm -rf "$tmp"; return 1
    fi
    if ! dl_untar "$tmp/mita.tar.gz" "$tmp/x"; then
        rm -rf "$tmp"; oc_err "mita 解压失败"; return 1
    fi
    local newbin
    newbin="$(find "$tmp/x" -type f -name mita 2>/dev/null | head -1)"
    if [[ -z "$newbin" || ! -f "$newbin" ]]; then
        rm -rf "$tmp"; oc_err "压缩包内未找到 mita 可执行文件"; return 1
    fi

    bak="$(oc_upgrade_begin "$bin")" || { rm -rf "$tmp"; return 1; }
    if ! oc_upgrade_install "$newbin" "$bin"; then
        rm -rf "$tmp"; oc_upgrade_rollback "$bak" "$bin"; return 1
    fi
    rm -rf "$tmp"

    # 关卡一：新二进制能跑起来（mita 没有离线配置校验子命令）
    if ! "$bin" version >/dev/null 2>&1; then
        oc_err "新版本 mita 无法执行，正在回滚"
        oc_upgrade_rollback "$bak" "$bin" && oc_upgrade_service_restart "$unit" "$was_active"
        return 1
    fi

    # 关卡二：重启后代理回到 RUNNING（配置格式随版本变化会在这里暴露）
    if ! oc_upgrade_service_restart "$unit" "$was_active"; then
        oc_err "新版本 mita 启动失败，正在回滚："
        svc_logs "$unit" 20 >&2
        oc_upgrade_rollback "$bak" "$bin" && oc_upgrade_service_restart "$unit" "$was_active"
        oc_err "已回滚到 ${cur:-旧版本}"
        return 1
    fi
    if [[ "$was_active" == "1" ]] && ! ocp_mieru_wait_running 20; then
        oc_err "新版本代理未进入 RUNNING，正在回滚："
        svc_logs "$unit" 20 >&2
        oc_upgrade_rollback "$bak" "$bin" && oc_upgrade_service_restart "$unit" "$was_active"
        oc_err "已回滚到 ${cur:-旧版本}"
        return 1
    fi

    oc_upgrade_commit "$bak"
    db_set mieru ver "$newver"
    now="$(ocp_mieru_bin_version || true)"
    _oc_upgrade_report "mita" "$cur" "$now"
    oc_ok "Mieru 内核已升级并重启"
}

# ===== src/99-menu.sh =====
# 99-menu.sh —— 菜单装配 + CLI 入口 + main

# ---------- 协议小工具 ----------

oc_key_valid() {
    local k
    for k in "${OC_PROTOS[@]}"; do [[ "$k" == "$1" ]] && return 0; done
    return 1
}

oc_title_of() { printf '%s' "${OC_PROTO_TITLE[$1]:-$1}"; }

# 动态调度 proto 函数
oc_call() {
    local k="$1" suf="$2"; shift 2
    "proto_${k}_${suf}" "$@"
}

# 从 meta 输出取字段
oc_meta_field() {
    local k="$1" f="$2"
    oc_call "$k" meta 2>/dev/null | awk -F= -v f="$f" '$1==f{sub(/^[^=]*=/, ""); print; exit}'
}

# oc_status_line <key> [already-installed]
# 第二个参数为 1 时跳过 db_is_installed：oc_banner 已经从快照里知道哪些协议装了。
oc_status_line() {
    local k="$1" st
    if [[ "${2:-}" != "1" ]] && ! db_is_installed "$k"; then
        printf '未安装'
        return 0
    fi
    st="$(oc_call "$k" status 2>/dev/null | head -1)"
    printf '%s' "${st:-未知}"
}

# ---------- 首屏 ----------

# 状态行用短名，保证 5 个节点能排在一行
_oc_short() {
    case "$1" in
        vless_reality) printf 'VLESS' ;;
        hysteria2)     printf 'HY2' ;;
        snell)         printf 'Snell' ;;
        ss_rust)       printf 'SS' ;;
        anytls)        printf 'AnyTLS' ;;
        mieru)         printf 'Mieru' ;;
        *)             printf '%s' "$1" ;;
    esac
}

oc_banner() {
    local ip k st kind a b
    local -a items=()
    local -A ports=()
    oc_clear
    ip=""
    # 一次 jq 快照（OC-10）：原来每个已装协议要 3 次 db_is_installed + 2 次 db_get port
    # （每次 2 个 jq），6 协议全装时单帧光读库就 30+ 次 jq；现在 1 次拿完 ip/已装/端口。
    while IFS=$'\t' read -r kind a b; do
        case "$kind" in
            IP) ip="$a" ;;
            P)  ports[$a]="$b" ;;
        esac
    done <<< "$(db_banner_snapshot 2>/dev/null || true)"
    oc_panel "OneClick  v$OC_VERSION" "$OC_OS_ID $OC_OS_VER  $OC_ARCH"
    oc_sysline "$ip"
    for k in "${OC_PROTOS[@]}"; do
        [[ -n "${ports[$k]+x}" ]] || continue
        st="$(oc_status_line "$k" 1 | grep -oE '运行中|已停止|failed|未知' || echo '未知')"
        items+=("$st|$(_oc_short "$k"):${ports[$k]:--}")
    done
    printf '\n'
    oc_dots "${items[@]}"
    printf '\n'
}

# ---------- 1. 安装 ----------

menu_install() {
    local -a items=() keys=()
    local k label port
    for k in "${OC_PROTOS[@]}"; do
        port="$(oc_meta_field "$k" port)"
        label="$(oc_title_of "$k")"
        [[ -n "$port" ]] && label+="  $port"
        db_is_installed "$k" && label+="  [已安装]"
        items+=("$label")
        keys+=("$k")
    done
    local sel
    sel="$(oc_menu "安装协议" "${items[@]}")" || return 0
    [[ "$sel" == "0" ]] && return 0
    k="${keys[$((sel - 1))]}"
    if db_is_installed "$k"; then
        oc_warn "$(oc_title_of "$k") 已安装"
        oc_confirm "重新安装（覆盖配置）？" n || return 0
    fi
    oc_call "$k" install
    oc_pause
}

# ---------- 2. 节点管理 ----------

menu_manage() {
    local -a items=() keys=()
    local k
    for k in "${OC_PROTOS[@]}"; do
        db_is_installed "$k" || continue
        items+=("$(oc_title_of "$k")  $(oc_status_line "$k")")
        keys+=("$k")
    done
    if [[ ${#keys[@]} -eq 0 ]]; then
        oc_warn "还没有安装任何协议，先去菜单 1 安装"
        oc_pause
    fi
    items+=("内核版本")
    local sel
    sel="$(oc_menu "节点管理" "${items[@]}")" || return 0
    [[ "$sel" == "0" ]] && return 0
    if [[ "$sel" == "${#items[@]}" ]]; then
        _up_kernels
        oc_pause
        return 0
    fi
    k="${keys[$((sel - 1))]}"
    local unit
    unit="$(oc_unit_name "$k")"

    while true; do
        local c
        local -a acts=("状态与日志" \
            "启动" "停止" "重启" \
            "改端口" "换凭据" "重生成" \
            "配置信息" "二维码")
        # Snell 服务端有 dns-ip-preference 开关（客户端没有），单独给一个入口
        [[ "$k" == "snell" ]] && acts+=("DNS 解析偏好")
        acts+=("删除")
        c="$(oc_menu "$(oc_title_of "$k") 管理" "${acts[@]}")" || return 0
        case "$c" in
            0) return 0 ;;
            1) oc_title "$(oc_title_of "$k") 状态"
               oc_call "$k" status
               echo
               svc_logs "$unit" 20
               oc_pause ;;
            2) if svc_start "$unit"; then oc_ok "已启动"; else oc_err "启动失败"; fi
               oc_wait_active "$unit" || true; oc_call "$k" status; oc_pause ;;
            3) if svc_stop "$unit"; then oc_ok "已停止"; fi; oc_pause ;;
            4) if svc_restart "$unit"; then oc_ok "已重启"; else oc_err "重启失败"; fi
               oc_wait_active "$unit" || true; oc_call "$k" status; oc_pause ;;
            5) _menu_change_port "$k"; oc_pause ;;
            6) _menu_change_pw "$k"; oc_pause ;;
            7) if oc_call "$k" regen; then oc_ok "配置已重生成并重启"; else oc_err "重生成失败"; fi; oc_pause ;;
            8) share_print_info "$k"; oc_pause ;;
            9) oc_call "$k" link | head -1 | while read -r l; do share_qr "$l"; done; oc_pause ;;
            10) if [[ "$k" == "snell" ]]; then
                    _menu_snell_dns
                else
                    _menu_delete "$k" && return 0
                fi ;;
            11) [[ "$k" == "snell" ]] && { _menu_delete "$k" && return 0; } ;;
        esac
    done
}

# Snell 服务端的 dns-ip-preference：解析目标域名时用哪种地址族。
# 服务器没有 IPv6 出口时，默认策略可能先试 AAAA 白等一个超时，选 ipv4-only 可省掉这一跳。
_menu_snell_dns() {
    local cur sel new
    cur="$(ocp_snell_dns)"
    oc_title "Snell DNS 解析偏好"
    printf '  当前：%s\n' "$cur"
    printf '  %b服务器 IPv6 出口不通时选 ipv4-only，可省掉一次 AAAA 连接超时%b\n\n' "$C_DIM" "$C_N"
    sel="$(oc_menu "选择 DNS 解析偏好" \
        "default（Surge 默认，跟随目标）" \
        "prefer-ipv4（优先 A 记录）" \
        "prefer-ipv6（优先 AAAA 记录）" \
        "ipv4-only（只解析 A）" \
        "ipv6-only（只解析 AAAA）")" || return 0
    case "$sel" in
        1) new="default" ;;
        2) new="prefer-ipv4" ;;
        3) new="prefer-ipv6" ;;
        4) new="ipv4-only" ;;
        5) new="ipv6-only" ;;
        *) return 0 ;;
    esac
    [[ "$new" == "$cur" ]] && { oc_info "取值未变（$cur）"; return 0; }
    db_set snell dns "$new"
    if oc_call snell regen; then
        oc_ok "已切换为 ${new}，配置已重写并重启"
    else
        db_set snell dns "$cur"
        oc_err "重生成失败，已退回 ${cur}"
    fi
}

_menu_change_port() {
    local k="$1" old new
    old="$(db_get "$k" port "")"
    new="$(oc_ask "新端口（当前 $old，回车不改）" "")"
    [[ -z "$new" || "$new" == "$old" ]] && return 0
    # 唯一权威校验器：非法值（0/65536/08080）在此拦截，入库的是去前导零的规范化值。
    # 之前只查"是数字"，0/70000 能一路走到 regen，写库后各协议才在各自的校验里失败
    new="$(_net_port_num "$new")" || { oc_err "端口需为 1-65535"; return 1; }
    # ss_rust / shadowtls 是 tcp+udp，meta 只能标一个；这类协议两侧都要查，
    # 否则改完端口 ssserver 会因 TCP 侧被占而起不来。
    local -a protos=("tcp")
    if [[ "$k" == "hysteria2" ]]; then
        # HY2 只监听 UDP/QUIC（安装时的端口协商也只查 udp）：跟着 meta 的 udp=yes
        # 去查 tcp 会把"只被 TCP 占着"的端口误判成冲突，白白拒绝一个本来可用的端口。
        protos=(udp)
    elif [[ "$(oc_meta_field "$k" udp)" == "yes" ]]; then
        protos=(tcp udp)
    fi
    local p
    for p in "${protos[@]}"; do
        net_port_in_use "$new" "$p" && { oc_err "端口 $new/$p 已被占用"; return 1; }
    done
    db_set "$k" port "$new"
    if oc_call "$k" regen; then
        oc_ok "端口已改为 $new"
        return 0
    fi
    # regen 失败时磁盘配置已是新端口、服务已停：只回滚 db 会留下 db/配置漂移，
    # 必须用旧端口再 regen 一次把配置和服务一起拉回去。
    oc_err "重生成失败，正在回滚到 $old ..."
    db_set "$k" port "$old"
    if oc_call "$k" regen >/dev/null 2>&1; then
        oc_warn "已回滚为 $old（服务恢复原状）"
    else
        oc_err "回滚也失败，配置可能与状态库不一致，请检查日志后用 --regen $k 重试"
    fi
    return 1
}

_menu_change_pw() {
    local k="$1" field old new m
    case "$k" in
        snell) field="psk" ;;
        vless_reality) field="uuid" ;;
        *) field="password" ;;
    esac
    old="$(db_get "$k" "$field" "")"
    new="$(oc_ask "新凭据（回车自动生成）" "")"
    if [[ -z "$new" ]]; then
        case "$k" in
            vless_reality) new="$(os_uuid)" ;;
            ss_rust)
                # SS2022 的密码是 base64 密钥，不能拿普通随机串凑数（否则 regen 要自动换掉）
                m="$(db_get ss_rust method "${OC_SSRUST_METHOD:-2022-blake3-aes-128-gcm}")"
                case "$m" in
                    2022-*) new="$(ocp_ssrust_pw_gen "$m")" ;;
                    *) new="$(os_random_token 20)" ;;
                esac
                ;;
            *) new="$(os_random_token 20)" ;;
        esac
    fi
    # 统一凭据校验（OC-05）：UUID 8-4-4-4-12；hysteria2/anytls/mieru 密码只放行
    # URI 非保留字符 A-Za-z0-9-._~；snell psk 16–255 且不含会破坏 Surge/Loon/URI/YAML
    # 的字符；ss_rust 走 ocp_ssrust_pw_ok（SS2022 密钥形状）+ AEAD 安全字符集。
    # 只拒绝、不静默改写用户输入：坏凭据写库后 regen 可能成功，但 --link/--sub 会吐坏节点。
    oc_cred_ok "$k" "$field" "$new" || return 1
    db_set "$k" "$field" "$new"
    if oc_call "$k" regen; then
        oc_ok "凭据已更新"
        # 打印的必须是最终生效值：SS2022 下 regen 会判定手输/随机的密码不合规
        # （SIP022 要求 base64 解码后恰好 16/32 字节），自动换成新密钥并写回 db，
        # 此时 $new 已经不是库里那个值了。
        new="$(db_get "$k" "$field" "$new")"
        oc_kv "新凭据" "$new"
        return 0
    fi
    # 失败必须回滚：坏凭据留在库里会让之后每次 regen 都失败
    oc_err "重生成失败，已回滚原凭据"
    db_set "$k" "$field" "$old"
    if oc_call "$k" regen >/dev/null 2>&1; then
        oc_warn "服务已用原凭据恢复"
    else
        oc_err "回滚后仍启动失败，请检查日志"
    fi
    return 1
}

_menu_delete() {
    local k="$1"
    oc_confirm "确认删除 $(oc_title_of "$k")（配置一并清理）？" n || return 1
    oc_call "$k" uninstall
    return 0
}

# ---------- 3. 证书 ----------

menu_cert() {
    while true; do
        local c
        c="$(oc_menu "证书管理" \
            "证书状态" \
            "ACME 申请（需域名）" \
            "生成自签证书" \
            "生成 REALITY 密钥对")" || return 0
        case "$c" in
            0) return 0 ;;
            1) cert_status; oc_pause ;;
            2) local d
               d="$(oc_ask "域名" "")"
               [[ -z "$d" ]] && { oc_err "域名不能为空"; oc_pause; continue; }
               os_dep_install base acme || { oc_pause; continue; }
               # 目录名必须走与 cert_ensure 相同的清洗规则（通配符 *.a.com -> a.com），
               # 否则菜单路径会建出带 * 的目录，与协议安装时的证书目录对不上。
               if cert_acme "$d" "$OC_CERT_DIR/$(_cert_dir_name "$d")"; then
                   oc_ok "证书就绪：$OC_CERT_DIR/$(_cert_dir_name "$d")"
               else
                   oc_err "ACME 失败（80 端口被占或验证不通过）"
               fi
               oc_pause ;;
            3) local s out
               s="$(oc_ask "SNI/域名（自签用，可填 bing.com）" "bing.com")"
               out="$OC_CERT_DIR/self-$s"
               if cert_self "$s" "$out"; then
                   oc_ok "自签证书：$out"
               else
                   oc_err "自签失败"
               fi
               oc_pause ;;
            4) local rc=0
               reality_keypair "$OC_CERT_DIR/reality.json" || rc=$?
               # reality_keypair 的返回码语义（见 lib/cert.sh）：0=公私钥都写好了；
               # 2=没有 xray，只用 openssl 写出了私钥（公钥导不出来）；1=真失败。
               # 之前用 `&& oc_ok || oc_err` 把 2 当成失败，私钥明明已经落盘却报"生成失败"。
               case "$rc" in
                   0) oc_ok "已写入 $OC_CERT_DIR/reality.json" ;;
                   2) oc_warn "已写入私钥，但当前没有 xray，公钥无法用 openssl 导出：$OC_CERT_DIR/reality.json"
                      oc_info "装好 xray 后可用 xray x25519 -i <私钥> 补出公钥" ;;
                   *) oc_err "生成失败" ;;
               esac
               oc_pause ;;
        esac
    done
}

# ---------- 4. 配置信息 ----------

# 只列已装协议；选中后直接给该协议的 Surge / Loon 客户端写法
menu_config() {
    local -a items=() keys=()
    local k sel
    for k in "${OC_PROTOS[@]}"; do
        db_is_installed "$k" || continue
        items+=("$(oc_title_of "$k")  $(oc_meta_field "$k" port)")
        keys+=("$k")
    done
    if [[ ${#keys[@]} -eq 0 ]]; then
        oc_warn "还没有安装任何协议，先去菜单 1 安装"
        oc_pause
        return 0
    fi

    sel="$(oc_menu "配置信息" "${items[@]}")" || return 0
    [[ "$sel" == "0" ]] && return 0
    k="${keys[$((sel - 1))]}"
    share_print_info "$k" surge loon || oc_warn "暂时取不到配置信息（可能还没获取到公网 IP）"
    oc_pause
}

# ---------- 5. 备份 / 恢复 / 卸载 ----------


menu_backup() {
    while true; do
        local c
        c="$(oc_menu "备份与恢复" \
            "备份" \
            "恢复" \
            "卸载单个协议" \
            "卸载全部协议" \
            "彻底卸载")" || return 0
        case "$c" in
            0) return 0 ;;
            1) _bk_backup; oc_pause ;;
            2) _bk_restore; oc_pause ;;
            3) menu_manage ;;
            4) _bk_uninstall_all; oc_pause ;;
            5) _bk_purge; oc_pause ;;
        esac
    done
}

_bk_backup() {
    local f
    # 备份目录默认 /root，但 OC_BACKUP_DIR 允许用环境变量改掉；目录不存在时 tar 会直接
    # 失败并只留下一句"备份失败"，看不出是目录问题。这里先补建，建不出来就明确报错。
    mkdir -p -- "$OC_BACKUP_DIR" 2>/dev/null || { oc_err "备份目录不可用：$OC_BACKUP_DIR"; return 1; }
    f="$OC_BACKUP_DIR/oneclick-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
    if tar -czf "$f" -C / etc/oneclick 2>/dev/null; then
        chmod 600 "$f"
        oc_ok "备份完成：$f"
        oc_kv "大小" "$(du -h "$f" | awk '{print $1}')"
    else
        oc_err "备份失败"
    fi
}

# 恢复后收紧权限：归档里的权限位一律不保留（解压用 --no-same-permissions），
# 按本脚本自己的口径重建：OC_ROOT 700、db 600、证书目录 700 / key 600 / cert 644。
_bk_restore_fix_perms() {
    local d
    chmod 700 "$OC_ROOT" 2>/dev/null || true
    [[ -f "$OC_DB" ]] && chmod 600 "$OC_DB" 2>/dev/null || true
    chmod 700 "$OC_CERT_DIR" "$OC_SUB_DIR" 2>/dev/null || true
    for d in "$OC_CERT_DIR"/*/; do
        [[ -d "$d" ]] || continue
        chmod 700 "$d" 2>/dev/null || true
        [[ -f "$d/key.pem" ]] && chmod 600 "$d/key.pem" 2>/dev/null || true
        [[ -f "$d/cert.pem" ]] && chmod 644 "$d/cert.pem" 2>/dev/null || true
        [[ -f "$d/reality.json" ]] && chmod 600 "$d/reality.json" 2>/dev/null || true
    done
    return 0
}

_bk_restore() {
    local f bad badtype badperm members types n_members n_types line
    f="$(oc_ask "备份文件路径" "")"
    [[ -f "$f" ]] || { oc_err "文件不存在"; return 1; }
    # 解压目标是 /，而 GNU tar 不会拦 ../ 之类的成员名：先列出成员逐个校验，
    # 只允许 etc/oneclick 下的内容，避免恶意/损坏的备份写到任意路径。
    # 注意先单独跑 tar：管道里 $? 是 awk 的，tar 损坏会被吞掉。
    members="$(mktemp)" || return 1
    types="$(mktemp)" || { rm -f "$members"; return 1; }
    # 两个列表命令任一失败都拒绝恢复：类型白名单依赖 -tv 的输出，读不出来就不能放行。
    if ! tar -tzf "$f" > "$members" 2>/dev/null || ! tar -tvzf "$f" > "$types" 2>/dev/null; then
        rm -f "$members" "$types"
        oc_err "备份包无法读取（不是有效 tar.gz？）"
        return 1
    fi
    # 类型白名单：tar -tv 每行首字符就是成员类型，只放行普通文件(-)与目录(d)。
    # 软链(l)/硬链(h) 成员名可以完全合法（etc/oneclick/evil -> /etc/passwd），名字检查
    # 拦不住，但解压后能把 /etc/oneclick 之外的内容写出去或把写操作落到别的 inode 上，
    # 所以必须按类型单独拒绝。空行同样按异常处理（拒绝），宁可误拒不可放行。
    # GNU tar（属主写 0/0、日期带时分）与 bsdtar（属主写 root、字段更宽）的 -tv 输出
    # 格式不同，这里只读每行第一个字符，两种实现下都稳定。
    badtype="$(awk 'substr($0, 1, 1) != "-" && substr($0, 1, 1) != "d" { print; next }' "$types" | head -5)"
    # 权限位：setuid/setgid（属主/组执行位上的 s/S）与 sticky（t/T）一律拒绝。
    # tar -tv 每行第 1 列是类型，第 2–10 列是 rwxrwxrwx（第 4/7/10 位可能写成 s/S/t/T）。
    # 恶意备份里塞一个 4755 的 etc/oneclick/x，以 root 解压就会落成 setuid 二进制 = 本机提权。
    badperm="$(awk '(substr($0, 1, 1) == "-" || substr($0, 1, 1) == "d") &&
        (substr($0, 4, 1) ~ /[sS]/ || substr($0, 7, 1) ~ /[sS]/ || substr($0, 10, 1) ~ /[tT]/) { print }' "$types" | head -5)"
    bad="$(awk '
        /^\// { print; next }                        # 绝对路径
        /(^|\/)\.\.(\/|$)/ { print; next }           # 路径穿越
        $0 !~ /^etc\/oneclick(\/|$)/ { print; next }  # 越界内容
    ' "$members" | head -5)"
    # 两次列表来自同一份归档，行数必须对齐；对不上说明 tar 对某个成员的呈现不一致
    # （名字含换行等），此时按"读不懂"处理，直接拒绝解压。
    n_members="$(wc -l < "$members" | tr -d ' ')"
    n_types="$(wc -l < "$types" | tr -d ' ')"
    rm -f "$members" "$types"
    if [[ -n "$badtype" ]]; then
        oc_err "备份包含有软链/硬链等非普通文件成员，已拒绝解压："
        while IFS= read -r line; do printf '  %s\n' "$line" >&2; done <<< "$badtype"
        return 1
    fi
    if [[ "$n_members" != "$n_types" ]]; then
        oc_err "备份成员列表无法对齐（$n_members/$n_types），已拒绝解压"
        return 1
    fi
    if [[ -n "$badperm" ]]; then
        oc_err "备份包含 setuid/setgid/sticky 权限位，已拒绝解压："
        while IFS= read -r line; do printf '  %s\n' "$line" >&2; done <<< "$badperm"
        return 1
    fi
    if [[ -n "$bad" ]]; then
        oc_err "备份包含有非法或越界的成员，已拒绝解压："
        while IFS= read -r line; do printf '  %s\n' "$line" >&2; done <<< "$bad"
        return 1
    fi
    oc_confirm "恢复会覆盖 /etc/oneclick，继续？" n || return 0
    # --no-same-owner/--no-same-permissions：不保留归档里的属主与权限位，避免 setuid/全局可读
    tar -xzf "$f" -C / --no-same-owner --no-same-permissions || { oc_err "解压失败"; return 1; }
    _bk_restore_fix_perms
    # 恢复后先校验状态库可解析：损坏的 db.json 会让后续每个 db_* 调用静默失败
    if ! jq -e . "$OC_DB" >/dev/null 2>&1; then
        oc_err "备份内的 db.json 损坏（不是合法 JSON），请检查备份来源"
        return 1
    fi
    db_init
    _bk_restore_fix_perms
    oc_ok "已恢复，建议到节点管理里逐个重生成并重启"
}

_bk_uninstall_all() {
    oc_confirm "确认卸载全部协议（不删除脚本本体）？" n || return 0
    local k
    for k in "${OC_PROTOS[@]}"; do
        db_is_installed "$k" || continue
        OC_YES=1 oc_call "$k" uninstall
    done
    oc_ok "全部协议已卸载"
}

# 彻底卸载要 rm -rf 的目录来自环境变量与 $HOME（OC_ROOT / OC_LOG_DIR / OC_BIN_ROOT /
# $HOME/.acme.sh）。这些变量被改错、写空或带 .. 时，原来的 rm -rf 只挡了 "/"，仍可能
# 把 /etc 之类的目录整个删掉，所以删除前统一过白名单：
#   1) 必须是绝对路径；
#   2) 规范化（消掉 //、.、..）后仍落在白名单前缀内；
#   3) 规范化后至少两级目录，/ /etc /root /opt 这类顶层目录即使被写进变量也拒绝；
#      白名单前缀本身也要求至少两级，OC_ROOT=/etc 这种坏值会让整条清理失效而不是放行。
# 规范化用纯 bash 实现：不依赖 readlink -m / realpath -m（BSD 与 busybox 上没有）。
_oc_norm_path() {
    local p="$1" part
    local -a parts=() stack=()
    [[ "$p" == /* ]] || return 1
    IFS=/ read -r -a parts <<< "$p"
    for part in "${parts[@]}"; do
        case "$part" in
            ''|.) continue ;;
            ..) if (( ${#stack[@]} > 0 )); then unset "stack[$(( ${#stack[@]} - 1 ))]"; fi ;;
            *) stack+=("$part") ;;
        esac
    done
    if (( ${#stack[@]} == 0 )); then
        printf '/'
    else
        printf '/%s' "${stack[@]}"
    fi
}

# $1 = 已规范化的绝对路径；命中白名单前缀（或其子路径）返回 0
_oc_purge_allowed() {
    local n="$1" w wn
    [[ "$n" == */*/* ]] || return 1
    for w in "$OC_ROOT" "$OC_CERT_DIR" "$OC_SUB_DIR" "$OC_LOG_DIR" \
             "$OC_BIN_ROOT" "$OC_BIN_DIR" "${HOME:-}/.acme.sh"; do
        [[ -n "$w" ]] || continue
        wn="$(_oc_norm_path "$w")" || continue
        [[ "$wn" == */*/* ]] || continue
        [[ "$n" == "$wn" || "$n" == "$wn"/* ]] && return 0
    done
    return 1
}

# 白名单内才真正删；被拒绝时只提示、不改写路径，调用方继续走后面的清理步骤
_oc_purge_rm() {
    local p="$1" n
    n="$(_oc_norm_path "$p")" || n=""
    if [[ -z "$n" ]] || ! _oc_purge_allowed "$n"; then
        oc_err "已跳过不在清理白名单内的路径：${p:-<空>}"
        return 1
    fi
    rm -rf -- "$n"
}

# 彻底卸载：协议、unit、私有内核、配置、脚本入口、acme 残留。
# 只删本脚本自己创建的东西；用户原有的服务与二进制（如 snell-server.service）不碰。
_bk_purge() {
    local ans
    oc_warn "彻底卸载会删除全部协议、/etc/oneclick、私有内核、脚本入口与 acme 续期任务。"
    ans="$(oc_ask "输入 PURGE 确认（其他任意输入取消）" "")"
    [[ "$ans" == "PURGE" ]] || { oc_info "已取消"; return 0; }
    local k line
    for k in "${OC_PROTOS[@]}"; do
        if db_has "$k" || db_is_installed "$k"; then
            OC_YES=1 oc_call "$k" uninstall >/dev/null 2>&1 || true
        fi
    done
    # 旧版本留下的 BBR/TFO 调优文件（新版本不再写 sysctl）
    rm -f -- /etc/sysctl.d/99-oneclick-bbr.conf
    # 端口跳跃的 nft 表兜底：上面按协议 uninstall 已清过一次，但若 db 记录缺失
    # 导致协议被跳过，规则就会残留（实测 systemctl stop 后 IPv6 表会留下）。
    command -v nft >/dev/null 2>&1 && ocp_hy2_clean_hop_rules
    # acme.sh：只有本脚本装过才清续期任务与目录
    if [[ "$(db_setting acme_installed 0)" == "1" && -d "$HOME/.acme.sh" ]]; then
        if crontab -l 2>/dev/null | grep -qF "$HOME/.acme.sh/acme.sh"; then
            crontab -l 2>/dev/null | grep -vF "$HOME/.acme.sh/acme.sh" | crontab - 2>/dev/null || true
            [[ -z "$(crontab -l 2>/dev/null)" ]] && crontab -r 2>/dev/null || true
        fi
        _oc_purge_rm "$HOME/.acme.sh" || true
        oc_info "已清理 acme.sh 与续期任务"
    fi
    # 目录删除一律走白名单（见 _oc_purge_rm），坏值只跳过并提示，不删任何东西
    _oc_purge_rm "$OC_ROOT" || true
    _oc_purge_rm "$OC_LOG_DIR" || true
    _oc_purge_rm "$OC_BIN_ROOT" || true
    rm -f -- "$OC_ENTRY" "$OC_ENTRY_DIR/oc"
    oc_ok "已彻底卸载（内核、配置、unit、脚本入口均已清理）"
}

# 节点管理里的维护入口（脚本自更新 / 内核版本）
# 首次从任意路径运行时，把自身装成 oneclick 命令，方便以后直接输入 oneclick
oc_self_install() {
    local src="${BASH_SOURCE[0]:-}"
    [[ -n "$src" && -f "$src" ]] || return 0
    [[ "$src" == "$OC_ENTRY" ]] && return 0
    command -v install >/dev/null 2>&1 || return 0
    mkdir -p "$(dirname "$OC_ENTRY")" 2>/dev/null || return 0
    if install -m 755 "$src" "$OC_ENTRY" 2>/dev/null; then
        ln -sf oneclick "$(dirname "$OC_ENTRY")/oc" 2>/dev/null || true
        oc_ok "已安装命令：$OC_ENTRY（简写 oc）"
    fi
}

# 版本比较：remote 比 local 新时返回 0
oc_version_gt() {
    local a="$1" b="$2" i x y
    local -a av bv
    IFS=. read -r -a av <<< "$a"
    IFS=. read -r -a bv <<< "$b"
    for i in 0 1 2; do
        x="${av[$i]:-0}"; y="${bv[$i]:-0}"
        [[ "$x" =~ ^[0-9]+$ ]] || x=0
        [[ "$y" =~ ^[0-9]+$ ]] || y=0
        ((10#$x > 10#$y)) && return 0
        ((10#$x < 10#$y)) && return 1
    done
    return 1
}

# 自更新检查的 TTL 缓存（OC-04）：只记上次检查时间（$OC_ROOT/.update_check，epoch 秒）。
# oc_update_check_due [now]：到期（或从未检查/强制）返回 0，TTL 内返回 1。
oc_update_check_due() {
    local now="${1:-$(date +%s 2>/dev/null || echo 0)}" last="" ttl="${OC_UPDATE_TTL:-86400}"
    local stamp="$OC_ROOT/.update_check"
    [[ "${OC_UPDATE_FORCE:-0}" == "1" ]] && return 0
    [[ "$now" =~ ^[0-9]+$ ]] || return 0
    [[ -r "$stamp" ]] || return 0
    read -r last < "$stamp" 2>/dev/null || last=""
    [[ "$last" =~ ^[0-9]+$ ]] || return 0
    (( now >= last && now - last < ttl )) && return 1
    return 0
}

# oc_update_stamp [now]：记录本次检查时间（探测失败也记：失败同样不该每帧重等超时）
oc_update_stamp() {
    local now="${1:-$(date +%s 2>/dev/null || echo 0)}"
    [[ "$now" =~ ^[0-9]+$ ]] || return 0
    [[ -d "$OC_ROOT" ]] || mkdir -p "$OC_ROOT" 2>/dev/null || return 0
    printf '%s\n' "$now" > "$OC_ROOT/.update_check" 2>/dev/null || true
    return 0
}

# 自动检查更新；任何失败都静默跳过，绝不阻塞主流程。
# OC-04：只在交互终端（菜单）里检查；--status/--sub 等 CLI 调用不再每次同步打一次外网
# （raw 不可达时每次白等最多 8s）。交互路径按 TTL（默认 24h，OC_UPDATE_TTL）限频。
# OC_UPDATE_FORCE=1 可强制立即检查（测试/排障用）。
oc_self_update() {
    [[ "${OC_JUST_UPDATED:-0}" == "1" ]] && return 0
    [[ "${OC_NO_UPDATE:-0}" == "1" ]] && return 0
    local now
    if [[ "${OC_UPDATE_FORCE:-0}" != "1" ]]; then
        [[ -t 0 && -t 1 ]] || return 0
        now="$(date +%s 2>/dev/null || echo 0)"
        oc_update_check_due "$now" || return 0
        oc_update_stamp "$now"
    fi
    local url="${OC_UPDATE_URL:-}" tmp ver src target dir newf
    local -a urls=()
    [[ -n "$url" ]] || return 0
    command -v curl >/dev/null 2>&1 || return 0
    tmp="$(mktemp 2>/dev/null)" || return 0
    urls=("$url")
    # 自更新下载的是要 exec 成 root 的 shell 脚本，默认只认官方直连。
    # 用户为装内核设的 gh_proxy 不应把 root 代码执行权交给第三方镜像——
    # 需要走镜像时显式设 OC_UPDATE_MIRROR=1。
    if [[ "${OC_UPDATE_MIRROR:-0}" == "1" ]]; then
        local m; m="$(dl_mirror_url "$url")"
        [[ -n "$m" && "$m" != "$url" ]] && urls+=("$m")
    fi
    local ok=0
    # OC-17：自更新下载默认只走 https，防重定向降级（OC_ALLOW_HTTP=1 才放开）
    local -a cproto=()
    _dl_curl_proto; cproto=("${OC_DL_CURL_PROTO[@]}")
    for src in "${urls[@]}"; do
        if curl -fsSL "${cproto[@]}" --connect-timeout 3 --max-time 8 -o "$tmp" "$src" 2>/dev/null; then
            ok=1; break
        fi
    done
    ((ok)) || { rm -f "$tmp"; return 0; }
    ver="$(sed -n 's/^OC_VERSION="\([0-9][0-9.]*\)"$/\1/p' "$tmp" | head -1)"
    if [[ -z "$ver" ]] || ! oc_version_gt "$ver" "$OC_VERSION"; then
        rm -f "$tmp"; return 0
    fi
    bash -n "$tmp" 2>/dev/null || { rm -f "$tmp"; return 0; }
    # 完整性校验：这个文件会被 chmod 755 后以 root exec，光靠 bash -n 只挡住语法
    # 错误，挡不住"内容被替换成另一个语法合法的脚本"。
    #   1) 仓库若发布了 <url>.sha256 就严格比对（发布流程加上后自动生效）
    #   2) 没有校验文件时做结构哨兵：必须是完整拼装产物且带自更新函数本体
    local want_sha="" got_sha="" sha_body=""
    sha_body="$(curl -fsSL "${cproto[@]}" --connect-timeout 3 --max-time 8 "$url.sha256" 2>/dev/null || true)"
    want_sha="$(printf '%s\n' "$sha_body" | awk 'NF {print $1; exit}')"
    if [[ -n "$want_sha" ]]; then
        if [[ ! "$want_sha" =~ ^[0-9a-fA-F]{64}$ ]]; then
            oc_warn "自更新校验文件格式异常，已放弃本次更新"
            rm -f "$tmp"; return 0
        fi
        got_sha="$( (sha256sum "$tmp" 2>/dev/null || shasum -a 256 "$tmp" 2>/dev/null) | awk '{print $1}')"
        if [[ "${got_sha,,}" != "${want_sha,,}" ]]; then
            oc_warn "自更新校验失败（哈希不符），已放弃本次更新"
            rm -f "$tmp"; return 0
        fi
    else
        # 哨兵：产物必须以 OC_VERSION 声明开头段落、含协议注册表、含 99-menu 的
        # main 调用；缺任何一项说明下载被截断或被换成了别的东西。
        if ! grep -q '^OC_PROTOS=(' "$tmp" 2>/dev/null \
            || ! grep -q '^main "\$@"$' "$tmp" 2>/dev/null \
            || ! grep -q '^oc_self_update()' "$tmp" 2>/dev/null; then
            oc_warn "自更新内容结构异常（缺少脚本标志段），已放弃本次更新"
            rm -f "$tmp"; return 0
        fi
    fi
    # 目标：优先当前脚本文件；bash <(curl) 这类管道运行退回命令入口
    target=""
    if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
        target="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)/$(basename "${BASH_SOURCE[0]}")"
    fi
    [[ -n "$target" ]] || target="$OC_ENTRY"
    dir="$(dirname "$target")"
    if [[ ! -w "$dir" && ! -w "$target" ]]; then
        target="$OC_ENTRY"; dir="$(dirname "$target")"
    fi
    mkdir -p "$dir" 2>/dev/null || true
    # 同目录临时文件 + mv 原子替换：正在运行的 bash 仍读旧 inode，不会被截断
    newf="$dir/.oneclick.new.$$"
    if cp "$tmp" "$newf" 2>/dev/null && chmod 755 "$newf" && mv -f "$newf" "$target" 2>/dev/null; then
        [[ "$target" == "$OC_ENTRY" ]] && ln -sf oneclick "$dir/oc" 2>/dev/null
        oc_ok "发现新版本 v$ver，已自动更新"
        rm -f "$newf" "$tmp"
        # 直接用新版本重启当前进程；OC_JUST_UPDATED 防止重复检查形成环路
        if [[ -x "$target" ]]; then
            OC_JUST_UPDATED=1
            export OC_JUST_UPDATED
            exec "$target" "${OC_ARGV[@]}"
        fi
        return 0
    fi
    rm -f "$newf" "$tmp"
}

# 内核版本一览 + 升级入口
_up_kernels() {
    local -a bins=(xray hysteria snell-server ssserver shadow-tls sing-box mita)
    local b v p
    oc_title "内核版本"
    for b in "${bins[@]}"; do
        p="$OC_BIN_DIR/$b"
        [[ -x "$p" ]] || p="$(command -v "$b" 2>/dev/null || true)"
        [[ -n "$p" ]] || continue
        v="$(oc_bin_version "$p" || true)"
        printf '  %-18s %s\n' "$b" "${v:-已安装（版本未知）}"
    done

    # 只列出已安装协议的升级项
    local -a keys=()
    local k
    for k in "${OC_PROTOS[@]}"; do
        db_is_installed "$k" && keys+=("$k")
    done
    if [[ ${#keys[@]} -eq 0 ]]; then
        oc_warn "还没有安装任何协议，无可升级项"
        return 0
    fi
    printf '\n'
    if ! oc_confirm "检查并升级已安装协议的内核？（会重启服务）" n; then
        return 0
    fi
    for k in "${keys[@]}"; do
        oc_title "升级内核：$(oc_title_of "$k")"
        oc_call "$k" upgrade || oc_warn "$(oc_title_of "$k") 升级未完成"
    done
}

# ---------- 主菜单 ----------

main_menu() {
    while true; do
        oc_banner
        local c
        # 「退出」只作用于主菜单这一次调用：写成独立赋值会让变量在 case 分支
        # 运行子菜单（menu_install/menu_manage/...）期间仍保持「退出」，
        # 所有子菜单的 0 项都显示成「退出」（实际是返回）。
        c="$(OC_MENU_ZERO_LABEL="退出" oc_menu "主菜单" \
            "安装协议" \
            "节点管理" \
            "证书管理" \
            "配置信息" \
            "备份与恢复")" || return 0
        case "$c" in
            0) printf '\n%b再见%b\n\n' "$C_DIM" "$C_N"; return 0 ;;
            1) menu_install ;;
            2) menu_manage ;;
            3) menu_cert ;;
            4) menu_config ;;
            5) menu_backup ;;
        esac
    done
}

# ---------- CLI ----------

# --check-ip：重新探测公网 v4/v6 并刷新缓存，供订阅渲染与节点链接使用。
cli_check_ip() {
    local v4 v6
    # net_ipv6 命中 settings.ip6 缓存就直接返回，不先清掉就永远刷不出新地址
    # （VPS 换 IPv6 后订阅会一直输出旧地址）。探测失败时 net_ipv6 输出空，
    # 下面不写空值，旧缓存仍然保留。
    db_del settings ip6
    # 同时清掉失败负缓存的时间戳，否则 24h 内 net_ipv6 会直接跳过探测（OC-07）
    db_del settings ip6_probed_at
    v4="$(net_primary_ip)"
    v6="$(net_ipv6)"
    [[ -n "$v4" ]] && db_setting ip "$v4"
    # net_ipv6 探测成功时已自行缓存；这里覆盖写一次（空则不写，避免清掉旧值）
    [[ -n "$v6" ]] && db_setting ip6 "$v6"
    oc_kv "公网 IPv4" "${v4:-未探测到}"
    oc_kv "公网 IPv6" "${v6:-未探测到（单栈属正常）}"
}

cli_list() {
    local k
    printf '%-16s %-8s %-7s %s\n' "KEY" "端口" "状态" "说明"
    for k in "${OC_PROTOS[@]}"; do
        printf '%-16s %-8s %-7s %s\n' "$k" "$(db_get "$k" port '-')" \
            "$(db_is_installed "$k" && oc_status_line "$k" || echo 未安装)" \
            "$(oc_meta_field "$k" desc)"
    done
}

cli_status() {
    local k
    if [[ "$OC_ARG_FORMAT" == "json" ]]; then
        # 用 jq 构造而不是字符串拼接：状态行/端口里可能出现引号或反斜杠，
        # 手工拼 JSON 会生成非法文档（--status --format json 直接崩）。
        # 每个协议先用 jq -n 生成一条独立对象（转义交给 jq），再汇总成一个数组。
        local -a parts=() inst=false
        for k in "${OC_PROTOS[@]}"; do
            inst=false
            db_is_installed "$k" && inst=true
            parts+=("$(jq -n --arg k "$k" --argjson inst "$inst" \
                --arg port "$(db_get "$k" port '')" \
                --arg status "$(oc_status_line "$k")" \
                --arg unit "$(oc_unit_name "$k")" \
                '{key: $k, installed: $inst, port: $port, status: $status, unit: $unit}')")
        done
        printf '%s\n' "${parts[@]}" | jq -s \
            --arg version "$OC_VERSION" --arg os "$OC_OS_ID" --arg arch "$OC_ARCH" \
            '{version: $version, os: $os, arch: $arch,
              protos: (reduce .[] as $p ({}; .[$p.key] = ($p | del(.key))))}'
        return 0
    fi
    printf '%-16s %-8s %s\n' "协议" "端口" "状态"
    for k in "${OC_PROTOS[@]}"; do
        printf '%-16s %-8s %s\n' "$(oc_title_of "$k")" "$(db_get "$k" port '-')" "$(oc_status_line "$k")"
    done
}

# --upgrade <key|all> [--version X.Y.Z]
# 只升已安装的协议；未安装的跳过并提示。
_cli_upgrade() {
    local k rc=0
    if [[ "$OC_CLI_KEY" == "all" ]]; then
        for k in "${OC_PROTOS[@]}"; do
            db_is_installed "$k" || continue
            oc_title "升级内核：$(oc_title_of "$k")"
            oc_call "$k" upgrade || rc=1
        done
        ((rc == 0)) && oc_ok "全部已安装协议的内核升级流程结束"
        return "$rc"
    fi
    db_is_installed "$OC_CLI_KEY" || oc_die "$(oc_title_of "$OC_CLI_KEY") 未安装（升级只对已装协议有效）"
    # --snell-version 优先于 --kernel-version：前者是"切大版本"，会解析成具体发行版
    local target="${OC_ARG_VERSION:-}"
    if [[ "$OC_CLI_KEY" == "snell" && -n "$OC_ARG_SNELL_MAJOR" ]]; then
        local m
        m="$(ocp_snell_major_of "$OC_ARG_SNELL_MAJOR")" || {
            oc_die "--snell-version 只能是 4 / 5 / 6（收到：$OC_ARG_SNELL_MAJOR）"
        }
        target="${OC_SNELL_RELEASE[$m]:-}"
        [[ -n "$target" ]] || oc_die "代码内没有 v${m} 的发行版记录"
    fi
    oc_call "$OC_CLI_KEY" upgrade ${target:+"$target"}
}

cli_link() {
    local k="$OC_CLI_KEY"
    [[ -z "$k" ]] && oc_die "--link 需要协议 key"
    db_is_installed "$k" || oc_die "$(oc_title_of "$k") 未安装"
    # 双栈服务器会输出两份（地址不同），单栈一份
    case "${OC_ARG_FORMAT:-uri}" in
        uri|"") share_dual "$k" link ;;
        clash)  share_dual "$k" clash ;;
        surge)  share_dual "$k" surge ;;
        loon)
            # Loon 3.5.4 起支持 Snell v4/v5；v6 或 tls 混淆仍由渲染函数自己报错
            share_dual "$k" loon ;;
        singbox|sing-box) share_dual "$k" singbox ;;
        qr) share_dual "$k" link | while read -r l; do share_qr "$l"; done ;;
        *) oc_die "未知格式：$OC_ARG_FORMAT（uri|clash|surge|loon|singbox|qr）" ;;
    esac
}

cli_run() {
    case "$OC_CLI_ACTION" in
        install)   db_is_installed "$OC_CLI_KEY" && oc_die "$(oc_title_of "$OC_CLI_KEY") 已安装"
                   oc_call "$OC_CLI_KEY" install ;;
        uninstall) db_is_installed "$OC_CLI_KEY" || oc_die "$(oc_title_of "$OC_CLI_KEY") 未安装"
                   oc_call "$OC_CLI_KEY" uninstall ;;
        regen)     oc_call "$OC_CLI_KEY" regen ;;
        upgrade)   _cli_upgrade ;;
        link)      cli_link ;;
        status)    cli_status ;;
        list)      cli_list ;;
        cert-status) cert_status ;;
        check-ip)  cli_check_ip ;;
        sub)       local f; local -a fs=(uri clash surge loon)
                   [[ -n "${OC_ARG_FORMAT:-}" ]] && fs=("$OC_ARG_FORMAT")
                   for f in "${fs[@]}"; do share_render_sub "$f" || exit 1; done ;;
        purge)     _bk_purge ;;
        help|"")   oc_usage ;;
        version)   printf 'oneclick %s\n' "$OC_VERSION" ;;
        *)         oc_die "未知动作：$OC_CLI_ACTION" ;;
    esac
}

oc_usage() {
    cat <<'EOF'
OneClick 一键多协议代理安装器

用法：
  oneclick                                    交互菜单
  oneclick --install <key> [--port N] [--domain D] [--sni S] [--cert-mode M] [--yes]
  oneclick --install ss_rust [--method chacha20-ietf-poly1305]   老客户端兼容加密方式
  oneclick --install vless_reality --transport tcp|xhttp     选择传输方式（默认 tcp=TCP+Vision）
  oneclick --uninstall <key> [--yes]
  oneclick --regen <key>
  oneclick --upgrade <key|all>                 升级已装协议的内核（备份/自检/失败回滚）
  oneclick --upgrade snell --kernel-version X.Y.Z  snell 无版本接口，需显式指定
  oneclick --install snell --snell-version 4|5|6  选择 Snell 大版本（v4=老版本仅 TCP；v5=QUIC 需 TCP+UDP；v6=纯 TCP）
  oneclick --upgrade snell --snell-version 4|5|6  切换 Snell 大版本
  oneclick --install snell --snell-dns PREF       Snell 的 DNS 解析偏好：
                                                 default | prefer-ipv4 | prefer-ipv6 |
                                                 ipv4-only | ipv6-only
  oneclick --link <key> [--format uri|clash|surge|loon|singbox|qr]
  oneclick --status [--format json]
  oneclick --list
  oneclick --sub [--format uri|clash|surge|loon|singbox]
                                               生成节点片段（默认不含 sing-box）
  oneclick --cert-status
  oneclick --check-ip                          重新探测并缓存公网 IPv4/IPv6
  oneclick --no-update                         本次不检查脚本自更新（仅交互菜单会检查）
  oneclick --purge                             彻底卸载（协议+内核+配置+残留）
  oneclick --version | --help

协议 key：vless_reality  hysteria2  snell  ss_rust  anytls  mieru
EOF
}

# shellcheck disable=SC2034  # OC_ARG_* / OC_YES 等全局参数由 proto 与 lib 模块读取
oc_parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --install|--uninstall|--regen|--link|--upgrade)
                [[ -n "${2:-}" ]] || oc_die "$1 需要协议 key（或 all）"
                OC_CLI_ACTION="${1#--}"
                OC_CLI_KEY="$2"; shift 2 ;;
            --status|--list|--cert-status|--check-ip|--sub|--purge|--version|--help)
                OC_CLI_ACTION="${1#--}"; shift ;;
            --port)   [[ -n "${2:-}" ]] || oc_die "--port 需要端口"; OC_ARG_PORT="$2"; shift 2 ;;
            --domain) [[ -n "${2:-}" ]] || oc_die "--domain 需要域名"; OC_ARG_DOMAIN="$2"; shift 2 ;;
            --sni)    [[ -n "${2:-}" ]] || oc_die "--sni 需要值"; OC_ARG_SNI="$2"; shift 2 ;;
            --method) [[ -n "${2:-}" ]] || oc_die "--method 需要值"; OC_ARG_METHOD="$2"; shift 2 ;;
            --cert-mode) [[ -n "${2:-}" ]] || oc_die "--cert-mode 需要值"; OC_ARG_CERT_MODE="$2"; shift 2 ;;
            --format) [[ -n "${2:-}" ]] || oc_die "--format 需要值"; OC_ARG_FORMAT="$2"; shift 2 ;;
            --kernel-version) [[ -n "${2:-}" ]] || oc_die "--kernel-version 需要版本号"; OC_ARG_VERSION="$2"; shift 2 ;;
            --snell-version) [[ -n "${2:-}" ]] || oc_die "--snell-version 需要 4 / 5 / 6"; OC_ARG_SNELL_MAJOR="$2"; shift 2 ;;
            --snell-dns) [[ -n "${2:-}" ]] || oc_die "--snell-dns 需要 dns-ip-preference 的取值"; OC_ARG_SNELL_DNS="$2"; shift 2 ;;
            --transport) [[ -n "${2:-}" ]] || oc_die "--transport 需要 tcp 或 xhttp"; OC_ARG_TRANSPORT="$2"; shift 2 ;;
            -y|--yes) OC_YES=1; shift ;;
            --no-update) OC_NO_UPDATE=1; shift ;;
            *) oc_die "未知参数：$1（--help 查看用法）" ;;
        esac
    done
    if [[ -n "$OC_CLI_KEY" ]]; then
        if [[ "$OC_CLI_KEY" == "all" ]]; then
            [[ "$OC_CLI_ACTION" == "upgrade" ]] || oc_die "只有 --upgrade 支持 all"
        else
            oc_key_valid "$OC_CLI_KEY" || oc_die "未知协议 key：$OC_CLI_KEY（可用：${OC_PROTOS[*]} 或 all）"
        fi
    fi
}

main() {
    OC_ARGV=("$@")
    # 先解析参数：--help/--version 不需要 root，也不该触发系统探测与依赖安装
    oc_parse_args "$@"
    case "$OC_CLI_ACTION" in
        help) oc_usage; return 0 ;;
        version) printf 'oneclick %s\n' "$OC_VERSION"; return 0 ;;
    esac
    oc_require_root
    # --purge 例外：没有 systemd 的机器也要能把以前的残留清掉
    [[ "$OC_CLI_ACTION" == "purge" ]] || oc_require_systemd
    oc_self_update
    os_detect
    export DEBIAN_FRONTEND=noninteractive
    # 基础依赖按需自动补齐（只装缺失项，已齐时是空操作）
    os_dep_install base || oc_die "基础依赖安装失败，无法继续"
    db_init
    if [[ -n "$OC_CLI_ACTION" ]]; then
        cli_run
        local rc=$?
        # CLI 首跑（如 curl ... --install x --yes）也要装命令入口，
        # 否则 README 承诺的 "first run installs itself" 在非交互路径不成立
        oc_self_install
        return $rc
    fi
    oc_self_install
    main_menu
}

main "$@"

