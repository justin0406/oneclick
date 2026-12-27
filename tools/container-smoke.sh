#!/usr/bin/env bash
# tools/container-smoke.sh —— 无 systemd 容器里的最小冒烟（OC-19）
#
# 在 Debian 12 / Debian 13 / Ubuntu 22.04 容器（root、无 systemd）里验证：
#   1) --version / --help 不依赖 root/systemd，输出与源码一致
#   2) --status --format json：用 PATH 上的假 systemctl 绕过「必须有运行中 systemd」的前置检查，
#      验证真实入口 main() 的参数解析 → db_init → cli_status → jq 的整条链输出合法 JSON
#   3) 纯函数库（从 dist 剥离 main 后 source）的关键断言
# 用法：docker run --rm -v "$PWD:/src:ro" -w /src debian:12 bash /src/tools/container-smoke.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist/oneclick.sh"
[[ -f "$DIST" ]] || { echo "[✗] 缺少 $DIST"; exit 1; }

# 1) --version / --help
want="$(sed -n 's/^OC_VERSION="\([0-9.]*\)"$/\1/p' "$ROOT/src/00-header.sh" | head -1)"
got="$(bash "$DIST" --version)"
[[ "$got" == "oneclick $want" ]] || { echo "[✗] --version 不符：$got（期望 oneclick $want）"; exit 1; }
bash "$DIST" --help >/dev/null || { echo "[✗] --help 失败"; exit 1; }
echo "[✓] --version / --help"

# 2) --status --format json（假 systemctl：容器里没有运行中的 systemd）
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/root"
cat > "$tmp/bin/systemctl" <<'EOS'
#!/bin/sh
case "$1" in
    list-units) exit 0 ;;
    is-active) echo inactive; exit 3 ;;
    show) exit 0 ;;
    *) exit 0 ;;
esac
EOS
chmod 755 "$tmp/bin/systemctl"
out="$tmp/status.json"
if ! PATH="$tmp/bin:$PATH" OC_ROOT="$tmp/root" OC_ENTRY_DIR="$tmp/entry" OC_NO_UPDATE=1 bash "$DIST" --status --format json > "$out" 2>"$tmp/err"; then
    echo "[✗] --status --format json 失败：$(cat "$tmp/err")"; exit 1
fi
jq -e --arg v "$want" '
    .version == $v and (.os | type == "string") and (.arch | type == "string")
    and (.protos | type == "object") and (.protos | keys | length == 6)
    and ([.protos[].installed] | all(. == false))
    and ([.protos[].unit] | all(startswith("oneclick-")))
' "$out" >/dev/null || { echo "[✗] --status json 结构不对：$(cat "$out")"; exit 1; }
echo "[✓] --status --format json"

# 3) 纯函数冒烟（与 bats 互补：不依赖 bats 也能跑）
lib="$tmp/lib.sh"
awk 'BEGIN{del=0} {lines[NR]=$0} END{
    for (i=NR; i>=1; i--) if (lines[i] ~ /^main "\$@"$/) { del=i; break }
    for (i=1; i<=NR; i++) { if (i != del) print lines[i] }
}' "$DIST" > "$lib"
export OC_ROOT="$tmp/fakeroot" OC_DB="$tmp/fakeroot/db.json" OC_CERT_DIR="$tmp/fakeroot/certs"
export OC_SUB_DIR="$tmp/fakeroot/sub" OC_BIN_DIR="$tmp/fakeroot/bin"
mkdir -p "$OC_ROOT"
# shellcheck disable=SC1090
source "$lib"
[[ "$(_net_port_num 08080)" == "8080" ]] || { echo "[✗] _net_port_num 前导零规范化失败"; exit 1; }
oc_cred_ok hysteria2 password 'abc-123._~' || { echo "[✗] oc_cred_ok 拒了合法密码"; exit 1; }
oc_cred_ok hysteria2 password 'bad,pass' 2>/dev/null && { echo "[✗] oc_cred_ok 放过了非法密码"; exit 1; }
oc_version_gt 1.2.4 1.2.3 || { echo "[✗] oc_version_gt 失败"; exit 1; }
oc_version_gt 1.2.3 1.2.3 && { echo "[✗] oc_version_gt 相等应为假"; exit 1; }
[[ "$(oc_unit_name vless_reality)" == "oneclick-vless-reality" ]] || { echo "[✗] oc_unit_name 失败"; exit 1; }
[[ "$(oc_loon_name vless_reality)" == "VLESS-Reality" ]] || { echo "[✗] oc_loon_name 失败"; exit 1; }
echo "[✓] pure functions"
