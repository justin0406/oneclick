#!/usr/bin/env bash
# build.sh —— 把 src/ 拼成单文件 dist/oneclick.sh，并做静态校验
#
# 产物写入策略：先拼到同目录临时文件，四项检查全部通过后才 mv 覆盖
# dist/oneclick.sh。任何一步失败都保留上一版产物，不会留下半截脚本。
# 同时生成 dist/oneclick.sh.sha256（`<sha256>  oneclick.sh`，sha256sum -c 兼容），
# 让自更新能从 <OC_UPDATE_URL>.sha256 取到严格的 SHA256 比对值（OC-04）。
#
# 选项：
#   --strict    未安装 shellcheck 时视为失败（CI 用；本地缺工具时默认跳过）
set -uo pipefail
cd "$(dirname "$0")" || exit 1

STRICT=0
for a in "$@"; do
    case "$a" in
        --strict) STRICT=1 ;;
        *) echo "✗ 未知参数：$a（可用：--strict）"; exit 1 ;;
    esac
done

SRC="src"
OUT="dist/oneclick.sh"
OUT_SHA="dist/oneclick.sh.sha256"
TMP_OUT=""

# 未定义函数扫描的函数名前缀白名单（OC-21）
# 扫描器只识别「前缀_名字」形式的调用；新增库文件若使用新前缀，必须登记到这里，
# 否则构建第 3 步会直接报「未登记的函数前缀」失败（防新前缀函数绕过扫描变假绿）。
# 约定：函数名 = <前缀>_<名字>；私有函数以下划线开头，去掉下划线后按同一前缀表匹配。
SCAN_PREFIXES=(oc ocp proto db dl os net cert svc share menu bk cli up reality main)
# 入口函数特例：裸 main（无前缀，末尾 main "$@" 调用）
SCAN_EXEMPT_NAMES=(main)

FILES=(
    00-header.sh
    lib/os.sh
    lib/ui.sh
    lib/store.sh
    lib/dl.sh
    lib/net.sh
    lib/cert.sh
    lib/svc.sh
    lib/share.sh
    lib/upgrade.sh
    lib/proto_common.sh
    proto/vless_reality.sh
    proto/hysteria2.sh
    proto/snell.sh
    proto/ss_rust.sh
    proto/anytls.sh
    proto/mieru.sh
    99-menu.sh
)

fail=0
for f in "${FILES[@]}"; do
    if [[ ! -f "$SRC/$f" ]]; then
        echo "✗ 缺少源文件：$SRC/$f"
        fail=1
    fi
done
(( fail )) && exit 1

mkdir -p dist
# 拼到临时文件，检查全过再原子替换；中途 exit 不会破坏 dist/oneclick.sh
TMP_OUT="$(mktemp "dist/.oneclick.build.XXXXXX")" || { echo "✗ 无法创建临时文件"; exit 1; }
TMP_SHA=""
cleanup_tmp() {
    [[ -n "$TMP_OUT" && -f "$TMP_OUT" ]] && rm -f -- "$TMP_OUT"
    [[ -n "$TMP_SHA" && -f "$TMP_SHA" ]] && rm -f -- "$TMP_SHA"
}
trap cleanup_tmp EXIT INT TERM

for f in "${FILES[@]}"; do
    # 首文件保留 shebang 必须在第 1 行，不能在前面插标记注释
    if [[ "$f" != "00-header.sh" ]]; then
        printf '# ===== %s =====\n' "$SRC/$f" >> "$TMP_OUT"
    fi
    if [[ "$f" == "00-header.sh" ]]; then
        cat "$SRC/$f" >> "$TMP_OUT"
    else
        sed '1{/^#!/d;}' "$SRC/$f" >> "$TMP_OUT"
    fi
    printf '\n' >> "$TMP_OUT"
done

chmod 755 "$TMP_OUT"

echo "== 1/4 语法检查 =="
if ! bash -n "$TMP_OUT"; then
    echo "✗ bash -n 失败"
    exit 1
fi
echo "✓ bash -n 通过"

echo "== 2/4 shellcheck =="
if command -v shellcheck >/dev/null 2>&1; then
    if shellcheck -S warning -e SC1091,SC2034,SC2155 "$TMP_OUT"; then
        echo "✓ shellcheck 通过"
    else
        echo "✗ shellcheck 有问题"
        exit 1
    fi
elif (( STRICT )); then
    echo "✗ 未安装 shellcheck（--strict 要求必须执行）"
    exit 1
else
    echo "- 未安装 shellcheck，跳过（CI 用 --strict）"
fi

echo "== 3/4 未定义函数扫描 =="
# perl 缺失时这项检查会静默失效（旧版本只打印 perl: not found 然后照样 ✓），
# 直接当成构建失败，避免"假绿"。
if ! command -v perl >/dev/null 2>&1; then
    echo "✗ 未安装 perl：未定义函数扫描无法执行（apt install perl）"
    exit 1
fi
defined="$(grep -oE '^[[:space:]]*[a-zA-Z_][a-zA-Z0-9_]*[[:space:]]*\(\)' "$TMP_OUT" \
    | grep -oE '[a-zA-Z_][a-zA-Z0-9_]*' | sort -u)"
# 前缀白名单守卫（OC-21）：任何已定义函数（除 SCAN_EXEMPT_NAMES）都必须以登记前缀开头。
# 用 awk 做精确匹配，避免 grep -E 拼接表被特殊字符破坏。
prefix_re="$(IFS='|'; printf '%s' "${SCAN_PREFIXES[*]}")"
exempt_re="$(IFS='|'; printf '%s' "${SCAN_EXEMPT_NAMES[*]}")"
unk_prefix="$(printf '%s\n' "$defined" | awk -v pre="^(${prefix_re})_" -v ex="^(${exempt_re})\$" '{
    bare = $0; sub(/^_/, "", bare)
    if (bare !~ ex && bare !~ pre) print
}')"
if [[ -n "$unk_prefix" ]]; then
    echo "✗ 发现未登记前缀的函数（请在 build.sh 的 SCAN_PREFIXES 登记）："
    # shellcheck disable=SC2086  # 故意按换行分词输出名称
    printf '  %s\n' $unk_prefix
    exit 1
fi
# 只扫描"命令位"（行首/管道/&&/||/子shell/控制关键字之后）的 token，
# 避免把 jq 字段字面量（cert_mode、cert_path 之类）误判成函数名。
# 前缀清单来自 build.sh 顶部的 SCAN_PREFIXES（OC-21 显式化），通过环境变量传给 perl。
called="$(OC_SCAN_PREFIX_RE="^(${prefix_re})_" perl -ne '
    # (?:_)? 让 _net_port_num 这类下划线私有函数也参与扫描（去掉前导下划线后
    # 按同一前缀表匹配）；它们之间有真实互调，漏扫会让未定义函数检查出现假绿。
    my $pre = $ENV{OC_SCAN_PREFIX_RE};
    while (/(?:^|[;&|(]|(?<!\$)\{|\$\(|&&|\|\|)\s*(?:(?:if|then|elif|else|do|while|until|!)\s+)?((?:_)?(?:[A-Za-z0-9_]+)_[A-Za-z0-9_]+)(?![A-Za-z0-9_]*\+?=)(?!\[)/g) {
        my $name = $1;
        (my $bare = $name) =~ s/^_//;
        if ($bare =~ /$pre/) { print "$name\n"; }
    }
' "$TMP_OUT" | sort -u)"
# 不再用 <(...) 进程替换：没有 /dev/fd 的环境（busybox、部分容器）会静默拿到空集合并通过
scan_tmp="$(mktemp -d)" || exit 1
trap 'rm -rf "$scan_tmp"; cleanup_tmp' EXIT INT TERM
# shellcheck disable=SC2086  # 故意按换行分词写入列表文件
printf '%s\n' $called > "$scan_tmp/called"
# shellcheck disable=SC2086  # 故意按换行分词写入列表文件
printf '%s\n' $defined > "$scan_tmp/defined"
undefined="$(comm -23 "$scan_tmp/called" "$scan_tmp/defined")"
rm -rf "$scan_tmp"
if [[ -n "$undefined" ]]; then
    echo "✗ 发现未定义函数："
    # shellcheck disable=SC2086  # 故意按换行分词输出名称
    printf '  %s\n' $undefined
    exit 1
fi
echo "✓ 未定义函数：0"

# 重复定义
dups="$(grep -oE '^[[:space:]]*[a-zA-Z_][a-zA-Z0-9_]*[[:space:]]*\(\)' "$TMP_OUT" \
    | grep -oE '[a-zA-Z_][a-zA-Z0-9_]*' | sort | uniq -d)"
if [[ -n "$dups" ]]; then
    echo "✗ 函数重复定义："
    # shellcheck disable=SC2086  # 故意按换行分词输出名称
    printf '  %s\n' $dups
    exit 1
fi
echo "✓ 重复定义：0"

echo "== 4/4 产物 =="
lines=$(wc -l < "$TMP_OUT" | tr -d ' ')
size=$(wc -c < "$TMP_OUT" | tr -d ' ')
sha=$( (sha256sum "$TMP_OUT" 2>/dev/null || shasum -a 256 "$TMP_OUT") | awk "{print \$1}" )
# 模块哨兵：dist 必须包含每个源文件的拼接标记，缺一个说明整段模块丢了。
# 行数下限拦不住"丢一整个中等模块"（阈值永远追不上代码量），哨兵是精确校验；
# 00-header.sh 无拼接标记，用它的协议注册表代替。
missing=""
for f in "${FILES[@]}"; do
    if [[ "$f" == "00-header.sh" ]]; then
        grep -q '^OC_PROTOS=(' "$TMP_OUT" || missing+=" $f"
    else
        grep -q "# ===== $SRC/$f =====" "$TMP_OUT" || missing+=" $f"
    fi
done
if [[ -n "$missing" ]]; then
    echo "✗ 缺少模块哨兵：$missing"
    exit 1
fi
echo "✓ 模块哨兵：${#FILES[@]}/${#FILES[@]}"

# 全部检查通过，此刻才原子替换正式产物
if ! mv -f -- "$TMP_OUT" "$OUT"; then
    echo "✗ 替换 $OUT 失败"
    exit 1
fi
TMP_OUT=""
chmod 755 "$OUT"
echo "✓ $OUT"
echo "  行数: $lines  字节: $size"
echo "  sha256: $sha"
# 校验文件与产物一起原子替换：sha 就是刚写进 $OUT 的内容哈希，文件名相对 dist/ 目录
TMP_SHA="$(mktemp "dist/.oneclick.sha.XXXXXX")" || { echo "✗ 无法创建校验文件临时文件"; exit 1; }
if ! printf '%s  oneclick.sh\n' "$sha" > "$TMP_SHA" || ! mv -f -- "$TMP_SHA" "$OUT_SHA"; then
    echo "✗ 写入 $OUT_SHA 失败"
    exit 1
fi
TMP_SHA=""
chmod 644 "$OUT_SHA"
echo "✓ $OUT_SHA"
