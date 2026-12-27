#!/usr/bin/env bats
# 纯函数回归测试：不联网、不碰系统，秒级跑完。
# 每个测试都对应一处曾经出过问题（或极易出问题）的逻辑。

load helpers

setup() { setup_lib; }

# ---------- 版本比较 ----------

# oc_version_gt: 分段比较，0.2.10 > 0.2.9（不是字符串比较）
@test "version_gt_numeric_segments" {
    run oc_version_gt "0.2.10" "0.2.9"
    [ "$status" -eq 0 ]
}

# oc_version_gt: 相等返回假
@test "version_gt_equal_is_false" {
    run oc_version_gt "0.2.9" "0.2.9"
    [ "$status" -ne 0 ]
}

# oc_version_gt: 旧版本返回假
@test "version_gt_older_is_false" {
    run oc_version_gt "0.2.8" "0.2.9"
    [ "$status" -ne 0 ]
}

# oc_version_gt: 缺段按 0 处理
@test "version_gt_missing_segment_as_zero" {
    run oc_version_gt "0.3" "0.2.9"
    [ "$status" -eq 0 ]
}

# ---------- 状态库锁 ----------

# _db_unlock 里的 `exec {fd}>&- 2>/dev/null` 会把当前 shell 的 stderr 永久换成
# /dev/null（exec 的重定向是永久的）。回归：删节点后回主菜单只见 banner、菜单项
# 全丢（菜单项走 stderr），看起来像卡死。
@test "db_write_keeps_stderr_alive" {
    db_set settings probe 1 || true
    run oc_warn "看得见"
    [[ "$output" == *"看得见"* ]] || { echo "stderr 被吞了：$output"; return 1; }
}

@test "db_unlock_does_not_swap_fd2" {
    [[ -e /proc/self/fd/2 ]] || skip "没有 /proc，跳过 fd 身份断言"
    local before after
    before="$(readlink /proc/self/fd/2)"
    db_set settings probe 2 || true
    after="$(readlink /proc/self/fd/2)"
    [ "$before" = "$after" ] || { echo "stderr 被换成 $after（原为 $before）"; return 1; }
}

# ---------- 公网 IP 校验 ----------

# _net_is_ipv4: 合法地址
@test "ipv4_accepts_valid" {
    run _net_is_ipv4 "203.0.113.9"
    [ "$status" -eq 0 ]
}

# _net_is_ipv4: 越界八位组被拒
@test "ipv4_rejects_octet_over_255" {
    run _net_is_ipv4 "256.1.1.1"
    [ "$status" -ne 0 ]
}

# _net_is_ipv4: 非 IP 被拒
@test "ipv4_rejects_non_ip" {
    run _net_is_ipv4 "not.an.ip.addr"
    [ "$status" -ne 0 ]
}

# _net_is_ipv4: 前导零按十进制解释，不判越界
@test "ipv4_leading_zeros_decimal" {
    run _net_is_ipv4 "010.001.001.001"
    [ "$status" -eq 0 ]
}

# ---------- 端口校验 ----------

# _net_port_num: 规范化前导零
@test "port_num_normalizes_leading_zeros" {
    run _net_port_num "08080"
    [ "$status" -eq 0 ]
    [ "$output" = "8080" ]
}

# _net_port_num: 0 与 65536 越界
@test "port_num_rejects_zero_and_65536" {
    run _net_port_num "0"
    [ "$status" -ne 0 ]
    run _net_port_num "65536"
    [ "$status" -ne 0 ]
}

# _net_port_num: 非数字被拒
@test "port_num_rejects_nondigit" {
    run _net_port_num "80a"
    [ "$status" -ne 0 ]
}

# ---------- SS2022 密码形状 ----------

# ocp_ssrust_pw_ok: aes-128 要求解码后 16 字节
@test "ss2022_aes128_needs_16_bytes" {
    local k16 k32
    k16="$(printf '%016d' 0 | base64)"
    k32="$(printf '%032d' 0 | base64)"
    run ocp_ssrust_pw_ok "2022-blake3-aes-128-gcm" "$k16"
    [ "$status" -eq 0 ]
    # 32 字节密钥不能用于 aes-128
    run ocp_ssrust_pw_ok "2022-blake3-aes-128-gcm" "$k32"
    [ "$status" -ne 0 ]
}

# ocp_ssrust_pw_ok: aes-256 要求 32 字节
@test "ss2022_aes256_needs_32_bytes" {
    local k32
    k32="$(printf '%032d' 0 | base64)"
    run ocp_ssrust_pw_ok "2022-blake3-aes-256-gcm" "$k32"
    [ "$status" -eq 0 ]
}

# ocp_ssrust_pw_ok: 菜单换来的普通随机串对 SS2022 不合法（触发 regen 自动重生）
@test "ss2022_rejects_plain_token" {
    run ocp_ssrust_pw_ok "2022-blake3-aes-128-gcm" "AbCdEfGh12345678"
    [ "$status" -ne 0 ]
}

# ocp_ssrust_pw_ok: 传统 AEAD 方法只要求非空
@test "legacy_cipher_any_nonempty" {
    run ocp_ssrust_pw_ok "chacha20-ietf-poly1305" "anypassword"
    [ "$status" -eq 0 ]
    run ocp_ssrust_pw_ok "chacha20-ietf-poly1305" ""
    [ "$status" -ne 0 ]
}

# ---------- SIP002 userinfo 编码 ----------

# ocp_ssrust_b64url: 去掉 padding 且 +/ 转成 -_
@test "b64url_strips_padding_and_swaps_chars" {
    # base64("...?") 里容易出现 + 和 /
    local out
    out="$(ocp_ssrust_b64url "$(printf '\xff\xfe\xfd\xfc')")"
    [[ "$out" != *"="* ]]
    [[ "$out" != *"+"* ]]
    [[ "$out" != *"/"* ]]
}

# ocp_ssrust_b64url: 可逆
@test "b64url_roundtrip" {
    local raw="2022-blake3-aes-128-gcm:abc+def/ghi="
    local enc dec
    enc="$(ocp_ssrust_b64url "$raw")"
    # 补回 padding 后解码
    while (( ${#enc} % 4 != 0 )); do enc+="="; done
    dec="$(printf '%s' "${enc//-/+}" | tr '_' '/' | base64 -d 2>/dev/null)"
    [ "$dec" = "$raw" ]
}

# ---------- 证书目录名 ----------

# _cert_dir_name: 通配符 *.example.com 归到 example.com
@test "cert_dir_name_strips_wildcard" {
    run _cert_dir_name "*.example.com"
    [ "$output" = "example.com" ]
}

# _cert_dir_name: 非法字符替换为下划线
@test "cert_dir_name_sanitizes" {
    run _cert_dir_name "a b/c*d.com"
    [[ "$output" != *" "* ]]
    [[ "$output" != *"/"* ]]
    [[ "$output" != *"*"* ]]
}

# _cert_dir_name: 空值退回 default
@test "cert_dir_name_empty_default" {
    run _cert_dir_name ""
    [ "$output" = "default" ]
}

# ---------- 证书域名覆盖 ----------

# _cert_covers: 精确匹配
@test "cert_covers_exact" {
    # 用真实生成的证书测（openssl 本地签，不联网）
    local dir="${BATS_TEST_TMPDIR}/c"
    cert_self "example.com" "$dir" >/dev/null 2>&1 || skip "openssl 不可用"
    run _cert_covers "$dir/cert.pem" "example.com"
    [ "$status" -eq 0 ]
}

# _cert_covers: 其它域名不匹配
@test "cert_covers_rejects_other_domain" {
    local dir="${BATS_TEST_TMPDIR}/c2"
    cert_self "example.com" "$dir" >/dev/null 2>&1 || skip "openssl 不可用"
    run _cert_covers "$dir/cert.pem" "evil.com"
    [ "$status" -ne 0 ]
}

# ---------- 下载校验层 ----------

# _dl_sha_from_dgst: 解析 Xray .dgst 的 SHA2-256 行
@test "dgst_parses_sha2_256" {
    local f="${BATS_TEST_TMPDIR}/x.dgst"
    cat > "$f" <<'EOF'
MD5= 17349769d85d6d0c5043b25c30da9673
SHA1= 4b9d50003e0ba1b67b375bfd0a51019c50a26f57
SHA2-256= b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82
SHA2-512= 9eb4e818
EOF
    run _dl_sha_from_dgst "$f"
    [ "$output" = "b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82" ]
}

# _dl_sha_from_hashlist: 按 basename 匹配（清单带 build/ 前缀）
@test "hashlist_matches_basename" {
    local f="${BATS_TEST_TMPDIR}/h.txt"
    cat > "$f" <<'EOF'
afaa6367db3a4fb718b85a9c6366be9ea3e1c4ef1dbb82402624b9215640d98f  build/hysteria-android-386
907ba8c9693edb104b20582681fb7dc15639d5b64a9cbb616a7b539190a86691  build/hysteria-linux-amd64
EOF
    run _dl_sha_from_hashlist "$f" "hysteria-linux-amd64"
    [ "$output" = "907ba8c9693edb104b20582681fb7dc15639d5b64a9cbb616a7b539190a86691" ]
}

# _dl_sha_from_hashlist: 找不到该资产返回非零
@test "hashlist_missing_asset_fails" {
    local f="${BATS_TEST_TMPDIR}/h2.txt"
    printf '%s  build/other\n' "$(printf '%064d' 0)" > "$f"
    run _dl_sha_from_hashlist "$f" "not-there"
    [ "$status" -ne 0 ]
}

# dl_verify_sha: 哈希不符返回非零并给出期望/实际
@test "verify_sha_mismatch_fails" {
    local f="${BATS_TEST_TMPDIR}/blob"
    printf 'hello' > "$f"
    run dl_verify_sha "$f" "$(printf '%064d' 0)"
    [ "$status" -ne 0 ]
    [[ "$output" == *"校验失败"* ]]
}

# dl_verify_sha: 空期望值直接通过（该上游无校验文件时的降级）
@test "verify_sha_empty_expectation_passes" {
    local f="${BATS_TEST_TMPDIR}/blob2"
    printf 'hello' > "$f"
    run dl_verify_sha "$f" ""
    [ "$status" -eq 0 ]
}

# dl_verify_sha: 哈希正确时通过
@test "verify_sha_correct_passes" {
    local f="${BATS_TEST_TMPDIR}/blob3" h
    printf 'hello' > "$f"
    h="$( (sha256sum "$f" 2>/dev/null || shasum -a 256 "$f") | awk '{print $1}')"
    run dl_verify_sha "$f" "$h"
    [ "$status" -eq 0 ]
}

# _dl_check_archive: 接受 zip/gzip/xz/ELF 魔数
@test "check_archive_accepts_known_magics" {
    local d="${BATS_TEST_TMPDIR}/magic"
    mkdir -p "$d"
    printf 'PK\x03\x04rest' > "$d/zip"
    printf '\x1f\x8brest' > "$d/gz"
    printf '\xfd7zXZ\x00rest' > "$d/xz"
    printf '\x7fELFrest' > "$d/elf"
    for f in zip gz xz elf; do
        run _dl_check_archive "$d/$f"
        [ "$status" -eq 0 ]
    done
}

# _dl_check_archive: 拒绝 HTML 错误页（镜像常见返回）
@test "check_archive_rejects_html" {
    local f="${BATS_TEST_TMPDIR}/html"
    printf '<!DOCTYPE html><html><body>404</body></html>' > "$f"
    run _dl_check_archive "$f"
    [ "$status" -ne 0 ]
}

# ---------- 静态哈希表完整性 ----------

# sing-box 静态哈希表覆盖所有支持的架构
@test "singbox_sha_table_complete" {
    # 表里缺项会静默降级成结构校验，这里确保 amd64/arm64/armv7 都在。
    # 键里含 "."，用 printf 拼出键名后以字面量下标查询（避免算术求值）。
    local key
    for key in \
        "sing-box-${OC_SINGBOX_VER}-linux-amd64.tar.gz" \
        "sing-box-${OC_SINGBOX_VER}-linux-arm64.tar.gz" \
        "sing-box-${OC_SINGBOX_VER}-linux-armv7.tar.gz"; do
        [[ -n "${OC_SINGBOX_SHA256["$key"]:-}" ]] || { echo "缺 $key"; return 1; }
    done
}

# snell 静态哈希表覆盖所有支持的架构
@test "snell_sha_table_complete" {
    local key
    for key in \
        "snell-server-v${OC_SNELL_VER}-linux-amd64.zip" \
        "snell-server-v${OC_SNELL_VER}-linux-aarch64.zip" \
        "snell-server-v${OC_SNELL_VER}-linux-i386.zip"; do
        [[ -n "${OC_SNELL_SHA256["$key"]:-}" ]] || { echo "缺 $key"; return 1; }
    done
}

# ---------- 节点渲染：IP 取不到时绝不能产出坏节点 ----------

# IP 探测失败时 hy2/anytls 所有渲染函数返回非零且无输出
@test "ip_failure_renders_no_bad_nodes" {
    write_db '{"installed":["hysteria2","anytls"],"settings":{},
      "hysteria2":{"password":"p","port":"23456","sni":"bing.com","tls_mode":"self","obfs":"off"},
      "anytls":{"password":"p","port":"23457","sni":"bing.com","tls_mode":"self"}}'
    # 显式屏蔽两种地址探测，确保"取不到 IP"的前提成立
    net_primary_ip() { return 0; }
    net_ipv6() { printf ''; }
    unset OC_IP_OVERRIDE
    local fn
    for fn in proto_hysteria2_link proto_hysteria2_clash proto_hysteria2_surge \
              proto_hysteria2_loon proto_hysteria2_singbox \
              proto_anytls_link proto_anytls_clash proto_anytls_surge \
              proto_anytls_loon proto_anytls_singbox; do
        run "$fn"
        [ "$status" -ne 0 ] || { echo "$fn 应当失败"; return 1; }
        [ -z "$output" ] || { echo "$fn 不应输出：$output"; return 1; }
    done
}

# IPv6 地址在 link/surge/loon 中加方括号
@test "ipv6_bracketed_in_links" {
    write_db '{"installed":["hysteria2"],"settings":{},
      "hysteria2":{"password":"p","port":"23456","sni":"bing.com","tls_mode":"self","obfs":"off"}}'
    net_primary_ip() { printf '2001:db8::1'; }
    run proto_hysteria2_link
    [ "$status" -eq 0 ]
    [[ "$output" == *"[2001:db8::1]:23456"* ]]
}

# singbox tag 与其它客户端节点名一致
@test "singbox_tag_matches_node_name" {
    write_db '{"installed":["hysteria2"],"settings":{},
      "hysteria2":{"password":"p","port":"23456","sni":"bing.com","tls_mode":"self","obfs":"off"}}'
    net_primary_ip() { printf '1.2.3.4'; }
    run proto_hysteria2_singbox
    [ "$status" -eq 0 ]
    [ "$(printf '%s' "$output" | jq -r .tag)" = "Hysteria2" ]
}

# Surge 的 salamander 混淆：官方手册标注 salamander-password 需 Mac 6.4.3+、iOS 未列出，
# 旧版 / iOS 遇到未知参数会整行解析失败，而服务端开了混淆客户端不带必然握手失败，
# 所以宁可不输出节点。
@test "hysteria2_surge_skips_when_salamander_enabled" {
    write_db '{"installed":["hysteria2"],"settings":{"ip":"1.2.3.4"},
      "hysteria2":{"password":"p","port":"23456","sni":"bing.com","tls_mode":"self",
      "obfs":"salamander","obfs_password":"obfspw"}}'
    run proto_hysteria2_surge
    [ "$status" -ne 0 ] || { echo "Surge 侧应报不支持：$output"; return 1; }
    # bats 的 run 会把 stderr 一起收进 $output，所以这里断言"没有节点行"而不是"无输出"
    [[ "$output" != *"= hysteria2,"* ]] || { echo "不该输出坏节点行：$output"; return 1; }
    [[ "$output" == *"Mac 6.4.3+"* ]] || { echo "错误信息没说明版本要求：$output"; return 1; }
    # Loon 侧支持 salamander-password，仍要正常输出
    run proto_hysteria2_loon
    [ "$status" -eq 0 ] || { echo "Loon 应支持 salamander：$output"; return 1; }
    [[ "$output" == *"salamander-password=obfspw"* ]] || { echo "Loon 缺 salamander-password：$output"; return 1; }
    # 关掉混淆后 Surge 恢复正常
    write_db '{"installed":["hysteria2"],"settings":{"ip":"1.2.3.4"},
      "hysteria2":{"password":"p","port":"23456","sni":"bing.com","tls_mode":"self","obfs":"off"}}'
    run proto_hysteria2_surge
    [ "$status" -eq 0 ] || { echo "obfs=off 时 Surge 应正常：$output"; return 1; }
    [[ "$output" == *"hysteria2"* ]] || { echo "Surge 行不对：$output"; return 1; }
}

# ---------- REALITY 密钥：函数 stdout 必须只有两行纯密钥 ----------
# 曾经 reality_keypair 成功时把 "[✓] ...已写入" 打到 stdout，
# 调用方 $() 捕获后把这行日志当成了私钥写进 config.json（xray 报 invalid privateKey）。

@test "reality_keypair_stdout_is_not_polluted" {
    local dir="${BATS_TEST_TMPDIR}/rk"
    mkdir -p "$dir"
    local out
    out="$(reality_keypair "$dir/k.json" 2>/dev/null)" || skip "无法生成 REALITY 密钥"
    # stdout 必须为空：所有提示都走 stderr
    [ -z "$out" ] || { echo "stdout 被污染：[$out]"; return 1; }
}

@test "reality_keypair_writes_parseable_json" {
    local dir="${BATS_TEST_TMPDIR}/rk2"
    mkdir -p "$dir"
    reality_keypair "$dir/k.json" >/dev/null 2>&1 || skip "无法生成 REALITY 密钥"
    [ -f "$dir/k.json" ] || { echo "未写出文件"; return 1; }
    local priv pub
    priv="$(jq -r '.privateKey // empty' "$dir/k.json")"
    pub="$(jq -r '.publicKey // empty' "$dir/k.json")"
    # 密钥是 base64url，不含空格/冒号/中文；日志文本会包含这些
    [[ "$priv" =~ ^[A-Za-z0-9_-]{40,}$ ]] || { echo "privateKey 形状异常：[$priv]"; return 1; }
    [[ "$pub"  =~ ^[A-Za-z0-9_-]{40,}$ ]] || { echo "publicKey 形状异常：[$pub]"; return 1; }
}

@test "vless_keys_output_has_exactly_two_lines" {
    # 没有 xray 时 reality_keypair 只回退到"只有私钥"分支，公钥拿不到，
    # ocp_vless_reality_keys 必然失败——本机无 xray 就跳过。
    command -v xray >/dev/null 2>&1 || [[ -x "${OC_BIN_DIR}/xray" ]] || skip "本机无 xray，跳过"
    local kp rc
    kp="$(ocp_vless_reality_keys 2>/dev/null)" && rc=0 || rc=$?
    if [[ $rc -ne 0 ]]; then skip "REALITY 密钥生成失败（rc=$rc）"; fi
    [ "$(printf '%s\n' "$kp" | wc -l | tr -d ' ')" -eq 2 ] || {
        echo "应为两行，实际：[$kp]"; return 1; }
    # 两行都必须是纯密钥，不能含提示文本
    [[ "$kp" != *"✓"* ]] || { echo "混入了日志文本：[$kp]"; return 1; }
}

# ---------- regen staging 文件名：xray 按扩展名判格式 ----------
# 曾经用 config.json.new，xray 报 "Failed to get format"，导致 --regen 永远失败。

@test "vless_regen_staging_keeps_json_extension" {
    # 直接断言源码里的 staging 命名约定：必须以 .json 结尾
    local src="${BATS_TEST_DIRNAME}/../src/proto/vless_reality.sh"
    grep -q 'staging="$dir/config.staging.json"' "$src" || {
        echo "staging 文件名不是 .json 结尾，xray 会拒绝自检"; return 1; }
    # 反向断言：不应再出现 .new 结尾
    if grep -q 'staging="\${cfg}.new"' "$src"; then
        echo "仍在用 config.json.new"; return 1
    fi
}

# ---------- hysteria 端口跳跃的 nft 表清理 ----------
# systemctl stop 后 hysteria 自清不完整，IPv6 表会残留。

@test "hy2_clean_hop_rules_exists_and_is_scoped" {
    declare -F ocp_hy2_clean_hop_rules >/dev/null || {
        echo "缺少 ocp_hy2_clean_hop_rules"; return 1; }
    # 必须只在表名以 hysteria_ 开头时删除，不能碰用户自己的规则
    local body
    body="$(declare -f ocp_hy2_clean_hop_rules)"
    [[ "$body" == *'hysteria_'* ]] || { echo "未按 hysteria_ 前缀过滤"; return 1; }
    [[ "$body" == *'nft delete table'* ]] || { echo "未调用 nft delete"; return 1; }
}

@test "uninstall_paths_clean_hop_rules" {
    local src="${BATS_TEST_DIRNAME}/../src"
    grep -q 'ocp_hy2_clean_hop_rules' "$src/proto/hysteria2.sh" || {
        echo "卸载路径未清理 nft 规则"; return 1; }
    grep -q 'ocp_hy2_clean_hop_rules' "$src/99-menu.sh" || {
        echo "purge 路径未兜底清理 nft 规则"; return 1; }
}

# ---------- Loon VLESS 行必须用合法的 tls-profile ----------
# 合法值以 Loon 官方示例注释为准：global/default/safari-ios18/safari-ios-26/
# chrome/chrome147。我们输出 chrome147（带版本号的具体指纹）。
# 注意：曾误判"chrome 非法"并把 Loon 连不上归因于此，实际根因是重装未重启服务。

@test "loon_vless_uses_valid_tls_profile" {
    write_db '{"installed":["vless_reality"],"settings":{"ip":"1.2.3.4"},
      "vless_reality":{"port":"443","uuid":"11111111-2222-3333-4444-555555555555",
      "server_name":"www.microsoft.com","short_id":"5ae06551",
      "public_key":"qxnmPvI1Ku9BIZhNhZZS14F-jfrdz_URYf80AoruNEA"}}'
    run proto_vless_reality_loon
    [ "$status" -eq 0 ] || { echo "生成失败"; return 1; }
    local tp
    tp="$(printf '%s' "$output" | grep -oE 'tls-profile=[^,]+')"
    # 合法值以 Loon 官方示例注释为准：
    # global / default / safari-ios18 / safari-ios-26 / chrome / chrome147
    case "$tp" in
        tls-profile=global|tls-profile=default|tls-profile=safari-ios18|\
        tls-profile=safari-ios-26|tls-profile=chrome|tls-profile=chrome147) ;;
        *) echo "tls-profile 非法：[$tp]"; return 1 ;;
    esac
}

@test "loon_vless_has_reality_required_params" {
    write_db '{"installed":["vless_reality"],"settings":{"ip":"1.2.3.4"},
      "vless_reality":{"port":"443","uuid":"11111111-2222-3333-4444-555555555555",
      "server_name":"www.microsoft.com","short_id":"5ae06551",
      "public_key":"qxnmPvI1Ku9BIZhNhZZS14F-jfrdz_URYf80AoruNEA"}}'
    run proto_vless_reality_loon
    [ "$status" -eq 0 ]
    # REALITY over TCP 的必需项，缺任何一个都连不上
    [[ "$output" == *"transport=tcp"* ]]        || { echo "缺 transport=tcp"; return 1; }
    [[ "$output" == *"over-tls=true"* ]]        || { echo "缺 over-tls=true"; return 1; }
    [[ "$output" == *"flow=xtls-rprx-vision"* ]] || { echo "缺 flow"; return 1; }
    [[ "$output" == *"public-key="* ]]          || { echo "缺 public-key"; return 1; }
    [[ "$output" == *"short-id="* ]]            || { echo "缺 short-id"; return 1; }
    [[ "$output" == *"sni="* ]]                 || { echo "缺 sni"; return 1; }
}

# ---------- SS2022 的 userinfo 必须明文百分号编码（SIP022） ----------
# SIP002 允许 base64url，但 SIP022 对 AEAD-2022 明确规定 MUST NOT 编码。

@test "ss2022_userinfo_is_percent_encoded_not_base64" {
    write_db '{"installed":["ss_rust"],"settings":{"ip":"1.2.3.4"},
      "ss_rust":{"port":"8388","method":"2022-blake3-aes-128-gcm","password":"9510kK0JBiy5gDiiCLy7eg=="}}'
    run proto_ss_rust_link
    [ "$status" -eq 0 ] || { echo "生成失败"; return 1; }
    # 明文 method 前缀，不是 base64 串
    [[ "$output" == ss://2022-blake3-aes-128-gcm:* ]] || {
        echo "SS2022 被 base64 编码了：$output"; return 1; }
    # == 必须转义为 %3D%3D
    [[ "$output" == *"%3D%3D"* ]] || { echo "= 未转义"; return 1; }
}

@test "legacy_ss_cipher_still_base64url" {
    write_db '{"installed":["ss_rust"],"settings":{"ip":"1.2.3.4"},
      "ss_rust":{"port":"8388","method":"chacha20-ietf-poly1305","password":"mypass"}}'
    run proto_ss_rust_link
    [ "$status" -eq 0 ]
    # 传统 AEAD 沿用 base64url：不应出现明文 method
    [[ "$output" != *"chacha20-ietf-poly1305:"* ]] || {
        echo "传统加密方式不该用明文 userinfo"; return 1; }
}

@test "ss_pct_escapes_reserved_chars" {
    run ocp_ssrust_pct "a=b+c/d"
    [ "$output" = "a%3Db%2Bc%2Fd" ]
}

# ---------- Hysteria2 端口跳跃按官方 URI 规范写进端口组件 ----------
# 官方 URI-Scheme 文档：不是 mport 查询参数，而是 :port,start-end

@test "hy2_uri_puts_port_hopping_in_port_component" {
    write_db '{"installed":["hysteria2"],"settings":{"ip":"1.2.3.4"},
      "hysteria2":{"port":"41856","password":"pw","sni":"bing.com",
      "tls_mode":"self","obfs":"off","hop":"20000-30000"}}'
    run proto_hysteria2_link
    [ "$status" -eq 0 ] || { echo "生成失败"; return 1; }
    [[ "$output" == *":41856,20000-30000/"* ]] || {
        echo "端口跳跃未写进端口组件：$output"; return 1; }
    [[ "$output" != *mport* ]] || { echo "仍在用 mport"; return 1; }
}

# ---------- Surge 现已支持 VLESS（iOS 6.0.0+ / Mac 6.12.0+） ----------
# 官方手册 policies/vless.html：username / reality-public-key / reality-short-id

@test "surge_vless_uses_official_param_names" {
    write_db '{"installed":["vless_reality"],"settings":{"ip":"1.2.3.4"},
      "vless_reality":{"port":"443","uuid":"11111111-2222-3333-4444-555555555555",
      "server_name":"www.microsoft.com","short_id":"5ae06551",
      "public_key":"qxnmPvI1Ku9BIZhNhZZS14F-jfrdz_URYf80AoruNEA"}}'
    run proto_vless_reality_surge
    [ "$status" -eq 0 ] || { echo "生成失败"; return 1; }
    [[ "$output" == *"username=11111111-2222-3333-4444-555555555555"* ]] || { echo "缺 username"; return 1; }
    [[ "$output" == *"reality-public-key="* ]] || { echo "缺 reality-public-key"; return 1; }
    [[ "$output" == *"reality-short-id="* ]] || { echo "缺 reality-short-id"; return 1; }
    # 手册说明 reality-public-key 隐含 TLS，不应再写 tls=true
    [[ "$output" != *"tls=true"* ]] || { echo "REALITY 不该加 tls=true"; return 1; }
}

# ---------- 内核升级：版本解析与备份回滚 ----------

@test "oc_bin_version_parses_varied_outputs" {
    local d="${BATS_TEST_TMPDIR}/vbins"
    mkdir -p "$d"
    # 模拟各内核的版本输出格式
    printf '#!/bin/sh\n[ "$1" = version ] && echo "Xray 26.11.9 (Xray, Penetrates Everything.)"\n' > "$d/a"
    printf '#!/bin/sh\necho "Version:\tv2.13.0"\n' > "$d/b"
    printf '#!/bin/sh\necho "shadowsocks 1.25.0"\n' > "$d/c"
    # 带时间戳小数（snell 的真实格式），不能误抓 04.311250
    printf '#!/bin/sh\necho "2026-11-13 02:16:04.311250 [server_main] <NOTIFY> snell-server v6.0.0"\n' > "$d/e"
    chmod +x "$d"/*
    [ "$(oc_bin_version "$d/a")" = "26.11.9" ] || { echo "a: $(oc_bin_version "$d/a")"; return 1; }
    [ "$(oc_bin_version "$d/b")" = "2.13.0" ]  || { echo "b: $(oc_bin_version "$d/b")"; return 1; }
    [ "$(oc_bin_version "$d/c")" = "1.25.0" ]  || { echo "c: $(oc_bin_version "$d/c")"; return 1; }
    [ "$(oc_bin_version "$d/e")" = "6.0.0" ]   || { echo "e: $(oc_bin_version "$d/e")"; return 1; }
}

@test "oc_bin_version_ignores_error_text_from_unsupported_flag" {
    # ssserver version 会报 "unexpected argument"，不能因此停止尝试 -V
    local d="${BATS_TEST_TMPDIR}/vbin2"
    mkdir -p "$d"
    cat > "$d/x" <<'EOS'
#!/bin/sh
case "$1" in
  version) echo "error: unexpected argument 'version' found" >&2; exit 2 ;;
  -V)      echo "shadowsocks 1.25.0" ;;
esac
EOS
    chmod +x "$d/x"
    [ "$(oc_bin_version "$d/x")" = "1.25.0" ] || { echo "got: $(oc_bin_version "$d/x")"; return 1; }
}

@test "upgrade_begin_backup_and_rollback" {
    local d="${BATS_TEST_TMPDIR}/up"
    mkdir -p "$d"
    printf 'OLD' > "$d/bin"; chmod 755 "$d/bin"
    local bak
    bak="$(oc_upgrade_begin "$d/bin")" || { echo "备份失败"; return 1; }
    [ -f "$bak" ] || { echo "备份文件不存在"; return 1; }
    # 覆盖为新内容
    printf 'NEW' > "$d/bin"
    # 回滚
    oc_upgrade_rollback "$bak" "$d/bin" || { echo "回滚失败"; return 1; }
    [ "$(cat "$d/bin")" = "OLD" ] || { echo "回滚后内容不对：$(cat "$d/bin")"; return 1; }
    [ ! -f "$bak" ] || { echo "回滚后备份未清理"; return 1; }
}

@test "upgrade_commit_removes_backup" {
    local d="${BATS_TEST_TMPDIR}/up2"
    mkdir -p "$d"
    printf 'OLD' > "$d/bin"; chmod 755 "$d/bin"
    local bak
    bak="$(oc_upgrade_begin "$d/bin")"
    oc_upgrade_commit "$bak"
    [ ! -f "$bak" ] || { echo "commit 后备份未删"; return 1; }
}

@test "upgrade_begin_fails_on_missing_target" {
    run oc_upgrade_begin "/nonexistent/bin"
    [ "$status" -ne 0 ]
}

# ---------- 协议契约：oc_call / _share_fn 全靠函数名动态派发 ----------
#
# oc_call 走 "proto_${k}_${suf}"、_share_fn 走 "proto_${k}_${format}"，
# 都是运行时拼名字，build.sh 的未定义函数扫描（只扫字面量命令位）扫不到。
# 少写一个 proto_X_loon 不会让构建失败，只会在用户生成 Loon 订阅时炸，
# 所以这里对注册表里每个协议把 12 个动作逐一断言。

@test "every_protocol_implements_full_contract" {
    local k a
    local -a actions=(meta install uninstall upgrade status link regen
                      clash surge singbox loon)
    for k in "${OC_PROTOS[@]}"; do
        for a in "${actions[@]}"; do
            declare -F "proto_${k}_${a}" >/dev/null || {
                echo "缺少 proto_${k}_${a}"; return 1; }
        done
        # 注册表三件套必须同步：新协议只加 OC_PROTOS 会让菜单显示空标题、
        # cli_list 排序错乱
        [[ -n "${OC_PROTO_TITLE[$k]:-}" ]] || { echo "OC_PROTO_TITLE 缺 $k"; return 1; }
        [[ -n "${OC_PROTO_ORDER[$k]:-}" ]] || { echo "OC_PROTO_ORDER 缺 $k"; return 1; }
    done
}

@test "protocol_registry_has_no_stray_entries" {
    # 反向检查：注册表里的 key 必须都有对应的 proto 文件段，否则菜单会调到一个
    # 不存在的函数（oc_call 不做存在性检查）
    local k
    for k in "${!OC_PROTO_TITLE[@]}"; do
        [[ " ${OC_PROTOS[*]} " == *" $k "* ]] || { echo "OC_PROTO_TITLE 有未注册项 $k"; return 1; }
        declare -F "proto_${k}_meta" >/dev/null || { echo "$k 没有 proto_${k}_meta"; return 1; }
    done
    for k in "${!OC_PROTO_ORDER[@]}"; do
        [[ " ${OC_PROTOS[*]} " == *" $k "* ]] || { echo "OC_PROTO_ORDER 有未注册项 $k"; return 1; }
    done
}

# ---------- GitHub API digest 取代静态哈希表 ----------

@test "dl_asset_digest_exists" {
    declare -F dl_asset_digest >/dev/null || { echo "缺少 dl_asset_digest"; return 1; }
    # 必须只取 sha256: 前缀后的十六进制，且按资产名精确匹配
    local body; body="$(declare -f dl_asset_digest)"
    [[ "$body" == *'sha256:'* ]] || { echo "未处理 sha256: 前缀"; return 1; }
    [[ "$body" == *'select(.name == $a)'* ]] || { echo "未按资产名精确匹配"; return 1; }
}

# ---------- Snell 大版本选择（v5 / v6） ----------

@test "snell_major_of_normalizes_input" {
    [ "$(ocp_snell_major_of 5)" = "5" ]      || { echo "5 失败"; return 1; }
    [ "$(ocp_snell_major_of v5)" = "5" ]     || { echo "v5 失败"; return 1; }
    [ "$(ocp_snell_major_of 5.0.1)" = "5" ]  || { echo "5.0.1 失败"; return 1; }
    [ "$(ocp_snell_major_of v6.0.0)" = "6" ] || { echo "v6.0.0 失败"; return 1; }
    run ocp_snell_major_of 7
    [ "$status" -ne 0 ] || { echo "7 应被拒"; return 1; }
    run ocp_snell_major_of abc
    [ "$status" -ne 0 ] || { echo "abc 应被拒"; return 1; }
}

@test "snell_v5_has_armv7l_but_v6_does_not" {
    # v5 有 armv7l 构建，v6 没有——这是选 v5 的主要理由
    [ "$(ocp_snell_dl_arch armv7l 5)" = "armv7l" ] || { echo "v5 应支持 armv7l"; return 1; }
    run ocp_snell_dl_arch armv7l 6
    [ "$status" -ne 0 ] || { echo "v6 不该声称支持 armv7l"; return 1; }
}

@test "snell_version_supported_filters_by_arch" {
    OC_ARCH=armv7l
    run ocp_snell_version_supported 6
    [ "$status" -ne 0 ] || { echo "armv7l 上 v6 应不可用"; return 1; }
    run ocp_snell_version_supported 5
    [ "$status" -eq 0 ] || { echo "armv7l 上 v5 应可用"; return 1; }
    OC_ARCH=amd64
    run ocp_snell_version_supported 6
    [ "$status" -eq 0 ] || { echo "amd64 上 v6 应可用"; return 1; }
}

@test "snell_v5_config_uses_obfs_not_mode" {
    local dir="${BATS_TEST_TMPDIR}/sn5"
    mkdir -p "$dir"
    OC_ROOT="$dir"
    ocp_snell_write_config 12345 testpsk1234567890 5 http www.bing.com
    local cfg="$dir/snell/snell-server.conf"
    [ -f "$cfg" ] || { echo "配置未生成"; return 1; }
    grep -q '^obfs = http' "$cfg" || { echo "v5 缺 obfs"; return 1; }
    grep -q '^obfs-host = www.bing.com' "$cfg" || { echo "v5 缺 obfs-host"; return 1; }
    if grep -q '^mode =' "$cfg"; then echo "v5 不该写 mode"; return 1; fi
}

@test "snell_v6_config_uses_mode_not_obfs" {
    local dir="${BATS_TEST_TMPDIR}/sn6"
    mkdir -p "$dir"
    OC_ROOT="$dir"
    ocp_snell_write_config 12345 testpsk1234567890 6 http www.bing.com
    local cfg="$dir/snell/snell-server.conf"
    [ -f "$cfg" ] || { echo "配置未生成"; return 1; }
    grep -q '^mode = default' "$cfg" || { echo "v6 缺 mode"; return 1; }
    if grep -q '^obfs' "$cfg"; then echo "v6 不该写 obfs"; return 1; fi
}

@test "snell_listen_is_dual_stack_only_when_ipv6_ready" {
    # 订阅会按双栈渲染 Snell 节点；服务端只听 0.0.0.0 的话 IPv6 节点是坏的。
    local dir="${BATS_TEST_TMPDIR}/sn6ds"
    mkdir -p "$dir"
    OC_ROOT="$dir"
    oc_ipv6_ready() { return 0; }
    ocp_snell_write_config 23456 testpsk1234567890 6 || { echo "写配置失败"; return 1; }
    local cfg="$dir/snell/snell-server.conf"
    grep -qxF 'listen = 0.0.0.0:23456,[::]:23456' "$cfg" ||
        { echo "双栈 listen 未写入：$(grep '^listen' "$cfg")"; return 1; }
    [ "$(ocp_snell_cfg_port "$cfg")" = "23456" ] ||
        { echo "双栈配置端口解析错误：$(ocp_snell_cfg_port "$cfg")"; return 1; }
}

@test "snell_listen_is_ipv4_only_without_ipv6_stack" {
    local dir="${BATS_TEST_TMPDIR}/sn4"
    mkdir -p "$dir"
    OC_ROOT="$dir"
    oc_ipv6_ready() { return 1; }
    ocp_snell_write_config 23457 testpsk1234567890 6
    local cfg="$dir/snell/snell-server.conf"
    grep -qxF 'listen = 0.0.0.0:23457' "$cfg" ||
        { echo "无 IPv6 栈时不该写 [::]：$(grep '^listen' "$cfg")"; return 1; }
    if grep -q '\[::\]' "$cfg"; then echo "不该出现 [::]"; return 1; fi
}

@test "net_port_random_skips_ephemeral_range" {
    # 内核临时端口段内的端口不能当监听端口用（出站连接随时会占）
    _net_ephemeral_range() { printf '30000 30001'; }
    net_port_in_use() { return 1; }
    OC_PORT_MIN=30000 OC_PORT_MAX=30002
    run net_port_random
    [ "$status" -eq 0 ] && [ "$output" = "30002" ] ||
        { echo "应跳过临时端口段只剩 30002，实际：$output"; return 1; }
}

@test "net_port_in_use_counts_tcp_time_wait" {
    # 真实 ss -tan 的列：State Recv-Q Send-Q Local Peer（$4 就是本地地址）
    ss() {
        printf 'State Recv-Q Send-Q Local Address:Port Peer Address:Port\n'
        printf 'TIME-WAIT 0 0 127.0.0.1:41234 1.1.1.1:80\n'
    }
    run net_port_in_use 41234 tcp
    [ "$status" -eq 0 ] || { echo "TIME_WAIT 端口应判为占用（bind 会失败）"; return 1; }
    run net_port_in_use 41235 tcp
    [ "$status" -ne 0 ] || { echo "空闲端口不该判占用"; return 1; }
}

@test "snell_singbox_rejects_v5" {
    # sing-box 的 snell outbound 只支持 v4/v6，v5 必须明确报错
    write_db '{"installed":["snell"],"settings":{"ip":"1.2.3.4"},
      "snell":{"port":"8388","psk":"testpsk1234567890","version":"5.0.1","major":"5"}}'
    run proto_snell_singbox
    [ "$status" -ne 0 ] || { echo "v5 不该产出 sing-box 配置"; return 1; }
    [[ "$output" == *"不支持"* ]] || { echo "未给出说明"; return 1; }
}

@test "snell_surge_version_follows_db" {
    write_db '{"installed":["snell"],"settings":{"ip":"1.2.3.4"},
      "snell":{"port":"8388","psk":"testpsk1234567890","version":"5.0.1","major":"5"}}'
    run proto_snell_surge
    [ "$status" -eq 0 ]
    [[ "$output" == *"version=5"* ]] || { echo "v5 未写 version=5：$output"; return 1; }
    [[ "$output" != *"mode="* ]] || { echo "v5 不该带 mode"; return 1; }
}

@test "snell_node_name_reflects_installed_major" {
    write_db '{"installed":["snell"],"settings":{"ip":"1.2.3.4"},
      "snell":{"port":"8388","psk":"testpsk1234567890","version":"5.0.1","major":"5"}}'
    [ "$(ocp_snell_name)" = "Snell v5" ] || { echo "得到：$(ocp_snell_name)"; return 1; }
}

@test "snell_sha_table_covers_both_majors" {
    local v
    for v in 6.0.0 5.0.1; do
        [[ -n "${OC_SNELL_SHA256[snell-server-v${v}-linux-amd64.zip]:-}" ]] || {
            echo "缺 v$v amd64 哈希"; return 1; }
    done
    # v5 必须有 armv7l
    [[ -n "${OC_SNELL_SHA256[snell-server-v5.0.1-linux-armv7l.zip]:-}" ]] || {
        echo "缺 v5 armv7l 哈希"; return 1; }
}

# ---------- 双栈输出：IPv4 / IPv6 各一份，单栈只一份 ----------

@test "net_ipv6_validation" {
    run _net_is_ipv6 "2a0e:97c0:3f6::1ab"
    [ "$status" -eq 0 ] || { echo "合法 IPv6 被拒"; return 1; }
    run _net_is_ipv6 "78.31.249.46"
    [ "$status" -ne 0 ] || { echo "IPv4 不该被当 IPv6"; return 1; }
    run _net_is_ipv6 "::ffff:1.2.3.4"
    [ "$status" -ne 0 ] || { echo "IPv4-mapped 应被拒"; return 1; }
    run _net_is_ipv6 ""
    [ "$status" -ne 0 ] || { echo "空串应被拒"; return 1; }
}

@test "share_ip_list_dual_stack_returns_two" {
    # 双栈：settings.ip 有 v4，net_ipv6 返回 v6
    write_db '{"installed":[],"settings":{"ip":"1.2.3.4","ip6":"2a0e:97c0:3f6::1ab"}}'
    run share_ip_list
    [ "$status" -eq 0 ]
    [ "$(printf '%s\n' "$output" | grep -c .)" -eq 2 ] || { echo "应输出两个地址：$output"; return 1; }
    # IPv4 在前
    [ "$(printf '%s\n' "$output" | head -1)" = "1.2.3.4" ] || { echo "IPv4 应在前"; return 1; }
}

@test "share_ip_list_single_stack_returns_one" {
    # 单栈：只有 v4，且探测不到 v6
    write_db '{"installed":[],"settings":{"ip":"1.2.3.4"}}'
    net_ipv6() { printf ''; }
    run share_ip_list
    [ "$status" -eq 0 ]
    [ "$(printf '%s\n' "$output" | grep -c .)" -eq 1 ] || { echo "单栈应只输出一个：$output"; return 1; }
}

@test "ip_override_wins_over_db" {
    # OC_IP_OVERRIDE 必须优先于 db 里的 settings.ip
    write_db '{"installed":[],"settings":{"ip":"1.2.3.4"}}'
    OC_IP_OVERRIDE="9.9.9.9"
    [ "$(oc_server_ip)" = "9.9.9.9" ] || { echo "override 未生效：$(oc_server_ip)"; return 1; }
    unset OC_IP_OVERRIDE
    [ "$(oc_server_ip)" = "1.2.3.4" ] || { echo "恢复后应读 db：$(oc_server_ip)"; return 1; }
}

@test "share_dual_emits_one_fragment_per_address" {
    write_db '{"installed":["anytls"],"settings":{"ip":"1.2.3.4","ip6":"2a0e:97c0:3f6::1ab"},
      "anytls":{"port":"58316","password":"pw123456789012","sni":"bing.com","tls_mode":"self"}}'
    run share_dual anytls link
    [ "$status" -eq 0 ] || { echo "生成失败"; return 1; }
    [ "$(printf '%s\n' "$output" | grep -c '^anytls://')" -eq 2 ] || {
        echo "应输出两条 URI：$output"; return 1; }
    # IPv6 必须加方括号
    [[ "$output" == *"@[2a0e:97c0:3f6::1ab]:"* ]] || { echo "IPv6 未加方括号"; return 1; }
}

@test "share_dual_singbox_tags_are_unique" {
    # sing-box 的 tag 是唯一键：双栈两份必须改名
    write_db '{"installed":["anytls"],"settings":{"ip":"1.2.3.4","ip6":"2a0e:97c0:3f6::1ab"},
      "anytls":{"port":"58316","password":"pw123456789012","sni":"bing.com","tls_mode":"self"}}'
    run share_dual anytls singbox
    [ "$status" -eq 0 ] || { echo "生成失败"; return 1; }
    local tags
    tags="$(printf '%s\n' "$output" | jq -r .tag 2>/dev/null)"
    [ "$(printf '%s\n' "$tags" | sort -u | wc -l | tr -d ' ')" -eq 2 ] || {
        echo "tag 未去重：$tags"; return 1; }
}

@test "share_dual_clash_names_are_unique" {
    # mihomo 要求 proxies 的 name 全局唯一，重名不是覆盖而是整份配置加载失败
    # （MetaCubeX/mihomo config/config.go:910 `proxy %s is the duplicate name`）
    write_db '{"installed":["anytls"],"settings":{"ip":"1.2.3.4","ip6":"2a0e:97c0:3f6::1ab"},
      "anytls":{"port":"58316","password":"pw123456789012","sni":"bing.com","tls_mode":"self"}}'
    run share_dual anytls clash
    [ "$status" -eq 0 ] || { echo "生成失败：$output"; return 1; }
    local names
    names="$(printf '%s\n' "$output" | sed -n 's/^[[:space:]]*-[[:space:]]*name:[[:space:]]*"\(.*\)"$/\1/p')"
    [ "$(printf '%s\n' "$names" | grep -c .)" -eq 2 ] || { echo "应有两份节点：$output"; return 1; }
    [ "$(printf '%s\n' "$names" | sort -u | wc -l | tr -d ' ')" -eq 2 ] || {
        echo "节点名未去重：$names"; return 1; }
}

@test "share_dual_surge_and_loon_names_are_unique" {
    # Surge / Loon 的节点名在行首（后面跟 " = "），双栈第二份加 -v4/-v6 后缀
    write_db '{"installed":["anytls"],"settings":{"ip":"1.2.3.4","ip6":"2a0e:97c0:3f6::1ab"},
      "anytls":{"port":"58316","password":"pw123456789012","sni":"bing.com","tls_mode":"self"}}'
    local fmt names
    for fmt in surge loon; do
        run share_dual anytls "$fmt"
        [ "$status" -eq 0 ] || { echo "$fmt 生成失败：$output"; return 1; }
        names="$(printf '%s\n' "$output" | sed -n 's/^\(.*\) = .*/\1/p')"
        [ "$(printf '%s\n' "$names" | grep -c .)" -eq 2 ] || { echo "$fmt 应有两行：$output"; return 1; }
        [ "$(printf '%s\n' "$names" | sort -u | wc -l | tr -d ' ')" -eq 2 ] || {
            echo "$fmt 节点名未去重：$names"; return 1; }
    done
}

@test "share_dual_single_stack_keeps_original_names" {
    # 单栈只有一份，名字必须保持原样（改名会打断用户已有的策略组引用）
    write_db '{"installed":["anytls"],"settings":{"ip":"1.2.3.4"},
      "anytls":{"port":"58316","password":"pw123456789012","sni":"bing.com","tls_mode":"self"}}'
    net_ipv6() { printf ''; }
    local fmt
    for fmt in clash surge loon; do
        run share_dual anytls "$fmt"
        [ "$status" -eq 0 ] || { echo "$fmt 生成失败：$output"; return 1; }
        [[ "$output" != *"-v4"* && "$output" != *"-v6"* ]] || {
            echo "$fmt 单栈不该加后缀：$output"; return 1; }
    done
}

@test "share_dual_singbox_is_single_line_json" {
    # 有些协议用 jq -n 输出多行缩进 JSON，必须压成单行才能被订阅拼接
    write_db '{"installed":["anytls"],"settings":{"ip":"1.2.3.4"},
      "anytls":{"port":"58316","password":"pw123456789012","sni":"bing.com","tls_mode":"self"}}'
    # 单栈：屏蔽真实 IPv6 探测（测试机可能有 IPv6 出口）
    net_ipv6() { printf ''; }
    run share_dual anytls singbox
    [ "$status" -eq 0 ]
    [ "$(printf '%s\n' "$output" | grep -c .)" -eq 1 ] || { echo "应为单行 JSON"; return 1; }
    printf '%s' "$output" | jq -e 'type=="object"' >/dev/null || { echo "不是合法对象"; return 1; }
}

@test "clash_server_is_bare_ip_without_brackets" {
    # Clash 的 server 是独立字段，不该带方括号（那是 URI/host 行的写法）
    write_db '{"installed":["anytls"],"settings":{"ip":"2a0e:97c0:3f6::1ab"},
      "anytls":{"port":"58316","password":"pw123456789012","sni":"bing.com","tls_mode":"self"}}'
    run proto_anytls_clash
    [ "$status" -eq 0 ]
    [[ "$output" == *'server: "2a0e:97c0:3f6::1ab"'* ]] || {
        echo "Clash server 不该带方括号：$output"; return 1; }
}

# ---------- 证书共用与续期重载 ----------

@test "cert_shares_by_domain_across_protocols" {
    # 同一域名已有可用证书时，第二次调用应直接复用，不再走方式选择
    local dir="${BATS_TEST_TMPDIR}/shared"
    mkdir -p "$dir"
    cert_self "shared.test.com" "$dir/shared.test.com" >/dev/null 2>&1 || skip "openssl 不可用"
    OC_CERT_DIR="$dir"
    OC_YES=1
    cert_ensure "shared.test.com" "" >/dev/null 2>&1 || { echo "复用失败"; return 1; }
    # 复用的是自签证书，必须仍标记 self：hy2/anytls 据此给客户端链接加 insecure=1。
    # 误标 existing 会让客户端去校验一张自签证书，必然连接失败。
    [ "$CERT_MODE" = "self" ] || { echo "复用的自签证书应标记为 self：$CERT_MODE"; return 1; }
    [ "$CERT_PATH" = "$dir/shared.test.com/cert.pem" ] || { echo "路径不对：$CERT_PATH"; return 1; }
}

@test "reused_selfsigned_cert_keeps_insecure_in_hy2_link" {
    # 端到端回归：自签证书被复用后，hy2 链接仍带 insecure=1
    local dir="${BATS_TEST_TMPDIR}/reuse-hy2"
    mkdir -p "$dir"
    cert_self "reuse.test.com" "$dir/reuse.test.com" >/dev/null 2>&1 || skip "openssl 不可用"
    OC_CERT_DIR="$dir"
    OC_YES=1
    cert_ensure "reuse.test.com" "" >/dev/null 2>&1 || { echo "复用失败"; return 1; }
    [ "$CERT_MODE" = "self" ] || { echo "复用模式应为 self：$CERT_MODE"; return 1; }
    # 模拟安装落库
    db_set hysteria2 tls_mode "$CERT_MODE"
    db_set hysteria2 port "9000"
    db_set hysteria2 password "pw123456789012"
    db_set hysteria2 sni "reuse.test.com"
    db_set hysteria2 obfs "off"
    net_primary_ip() { printf '1.2.3.4'; }
    run proto_hysteria2_link
    [ "$status" -eq 0 ] || { echo "生成链接失败：$output"; return 1; }
    [[ "$output" == *"insecure=1"* ]] || { echo "复用自签证书的链接缺 insecure=1：$output"; return 1; }
}

@test "acme_mode_does_not_reuse_selfsigned" {
    # ACME 只认 CA 签发的证书，自签的不能被当成可复用
    local dir="${BATS_TEST_TMPDIR}/ca"
    mkdir -p "$dir"
    cert_self "ca.test.com" "$dir/ca.test.com" >/dev/null 2>&1 || skip "openssl 不可用"
    run cert_reuse "ca.test.com" "$dir/ca.test.com" 1
    [ "$output" = "1" ] || { echo "自签不该被 ACME 复用：$output"; return 1; }
    # 非 ACME 场景（require_ca=0）可以复用
    run cert_reuse "ca.test.com" "$dir/ca.test.com" 0
    [ "$output" = "0" ] || { echo "自签应可被普通模式复用：$output"; return 1; }
}

@test "cert_is_selfsigned_detects_self_signed" {
    local dir="${BATS_TEST_TMPDIR}/ss"
    mkdir -p "$dir"
    cert_self "ss.test.com" "$dir" >/dev/null 2>&1 || skip "openssl 不可用"
    run _cert_is_selfsigned "$dir/cert.pem"
    [ "$status" -eq 0 ] || { echo "未识别出自签"; return 1; }
}

@test "cert_reload_cmd_restarts_all_registered_units" {
    write_db '{"installed":[],"settings":{"cert_users_x.test.com":"oneclick-a,oneclick-b"}}'
    run cert_reload_cmd "x.test.com"
    [ "$status" -eq 0 ]
    [[ "$output" == *"systemctl restart 'oneclick-a'"* ]] || { echo "缺 a：$output"; return 1; }
    [[ "$output" == *"systemctl restart 'oneclick-b'"* ]] || { echo "缺 b：$output"; return 1; }
}

@test "cert_reload_cmd_rejects_injected_unit_names" {
    # db.json 可被手工编辑，unit 名会被拼进以 root 执行的 crontab 命令串。
    # 非白名单名字必须丢弃，不能出现在输出里。
    write_db '{"installed":[],"settings":{"cert_users_evil.test.com":"good-oneclick;rm -rf /tmp/x"}}'
    run cert_reload_cmd "evil.test.com"
    [ "$status" -eq 0 ]
    [[ "$output" != *"rm -rf"* ]] || { echo "命令注入未被拦截：$output"; return 1; }
    # 退化为无害命令：最后一行必须是 true（前面可能有 oc_warn 的提示行）
    [ "$(printf '%s\n' "$output" | tail -1)" = "true" ] || { echo "无合法使用者应回退 true：$output"; return 1; }
}

@test "cert_reload_cmd_accepts_unit_with_service_suffix" {
    write_db '{"installed":[],"settings":{"cert_users_y.test.com":"oneclick-hysteria2.service"}}'
    run cert_reload_cmd "y.test.com"
    [[ "$output" == *"oneclick-hysteria2.service"* ]] || { echo "带 .service 后缀应被接受：$output"; return 1; }
}

@test "cert_reload_cmd_empty_users_is_harmless" {
    write_db '{"installed":[],"settings":{}}'
    run cert_reload_cmd "nobody.test.com"
    [ "$status" -eq 0 ]
    [ "$output" = "true" ] || { echo "无使用者应输出 true：$output"; return 1; }
}

@test "cert_register_user_dedups" {
    write_db '{"installed":[],"settings":{}}'
    cert_register_user "d.test.com" "oneclick-a" >/dev/null 2>&1
    cert_register_user "d.test.com" "oneclick-a" >/dev/null 2>&1
    local v
    v="$(db_get settings "cert_users_d.test.com" "")"
    [ "$v" = "oneclick-a" ] || { echo "重复登记未去重：$v"; return 1; }
    cert_register_user "d.test.com" "oneclick-b" >/dev/null 2>&1
    v="$(db_get settings "cert_users_d.test.com" "")"
    [ "$v" = "oneclick-a,oneclick-b" ] || { echo "追加失败：$v"; return 1; }
}

@test "cert_unregister_clears_stale_domain_entries" {
    # 换域名后旧域名的登记必须能清掉（即使证书目录已删）
    write_db '{"installed":[],"settings":{
      "cert_users_old.test.com":"oneclick-x",
      "cert_users_new.test.com":"oneclick-x,oneclick-y"}}'
    cert_unregister_user "oneclick-x" >/dev/null 2>&1
    [ -z "$(db_get settings "cert_users_old.test.com" "")" ] || {
        echo "旧域名残留未清"; return 1; }
    [ "$(db_get settings "cert_users_new.test.com" "")" = "oneclick-y" ] || {
        echo "新域名未正确摘除：$(db_get settings "cert_users_new.test.com" "")"; return 1; }
}

@test "cert_acme_requires_explicit_domain" {
    # ACME 不能拿占位默认值（bing.com 之类）去申请
    OC_YES=1
    run _cert_ensure_acme "" "${BATS_TEST_TMPDIR}/nodom"
    [ "$status" -ne 0 ] || { echo "空域名应被拒"; return 1; }
    [[ "$output" == *"--domain"* ]] || { echo "未提示用 --domain：$output"; return 1; }
}

# ---------- 借鉴 get.hy2.sh 的改进 ----------

@test "upgrade_restart_skips_inactive_services" {
    # 官方 restart_running_services 语义：只重启原本运行中的服务，
    # 用户手动停掉的服务升级后不该被拉起
    [ "$(oc_upgrade_service_restart dummy.service 0)" = "" ] || { echo "inactive 应 no-op"; return 1; }
    # was_active=1 时走 restart 路径：重启成功才返回 0（stub 掉 systemd，
    # macOS 上没有 systemctl，直接测会撞 127）
    svc_restart() { return 0; }
    svc_is_active() { return 0; }
    run oc_upgrade_service_restart "fake-unit" 1
    [ "$status" -eq 0 ] || { echo "重启成功应返回 0"; return 1; }
    svc_is_active() { return 1; }
    run oc_upgrade_service_restart "fake-unit" 1
    [ "$status" -ne 0 ] || { echo "重启后未存活应返回非零"; return 1; }
}

@test "hy2_unit_has_official_sandbox_directives" {
    # hy2 专属能力由本函数给，通用加固项（NoNewPrivileges 等）由 svc_create 统一写入
    local body
    body="$(declare -f ocp_hy2_write_unit)"
    [[ "$body" == *"CAP_NET_ADMIN"* ]] || { echo "缺 NET_ADMIN（端口跳跃需要）"; return 1; }
    [[ "$body" == *"AmbientCapabilities"* ]] || { echo "缺 AmbientCapabilities"; return 1; }
    svc_body="$(declare -f svc_create)"
    [[ "$svc_body" == *"NoNewPrivileges=true"* ]] || { echo "svc_create 缺 NoNewPrivileges"; return 1; }
}

@test "svc_create_adds_common_hardening" {
    local body; body="$(declare -f svc_create)"
    local d
    for d in NoNewPrivileges=true PrivateTmp=true ProtectHome=true ProtectKernelTunables=true ProtectKernelModules=true RestrictSUIDSGID=true              PrivateDevices=true ProtectClock=true ProtectControlGroups=true ProtectKernelLogs=true ProtectHostname=true RestrictRealtime=true; do
        [[ "$body" == *"$d"* ]] || { echo "svc_create 缺加固项：$d"; return 1; }
    done
    # 深度加固项未在真机逐协议验证前不得盲目启用（验证清单见 svc.sh 末尾注释）
    ! grep -qE '^[[:space:]]*ProtectSystem=strict' <<< "$body" || { echo "ProtectSystem=strict 不应盲目全局启用"; return 1; }
    ! grep -qE '^[[:space:]]*RestrictAddressFamilies=' <<< "$body" || { echo "RestrictAddressFamilies 不应盲目全局启用"; return 1; }
    grep -q '深度加固逐协议验证清单' "${BATS_TEST_DIRNAME}/../src/lib/svc.sh" || { echo "缺逐协议验证清单"; return 1; }
}

@test "rhel_package_names_are_mapped" {
    # RHEL 系包名与 Debian 不同，映射必须存在，否则 README 的 RHEL 支持承诺不成立
    local body; body="$(declare -f _os_pkg_name)"
    # declare -f 会重排缩进，只匹配语句本身
    [[ "$body" == *'iproute2)'* && "$body" == *'p="iproute"'* ]] || { echo "缺 iproute2→iproute 映射"; return 1; }
    [[ "$body" == *'cron)'* && "$body" == *'p="cronie"'* ]] || { echo "缺 cron→cronie 映射"; return 1; }
}

@test "snell_meta_v5_reports_udp" {
    write_db '{"installed":["snell"],"settings":{},"snell":{"port":"9002","psk":"testpsk1234567890","version":"5.0.1","major":"5"}}'
    run proto_snell_meta
    [ "$status" -eq 0 ]
    grep -qx 'udp=yes' <<< "$output" || { echo "v5 meta 应报 udp=yes：$output"; return 1; }
}

@test "status_json_is_valid_escaped_json" {
    # 状态行含引号/反斜杠时，--status --format json 仍须输出合法 JSON
    write_db '{"installed":[],"settings":{}}'
    oc_status_line() { printf '已停止 "quoted" \\ path'; }
    OC_ARG_FORMAT=json
    run cli_status
    [ "$status" -eq 0 ] || { echo "cli_status 失败：$output"; return 1; }
    printf '%s' "$output" | jq -e . >/dev/null || { echo "输出不是合法 JSON：$output"; return 1; }
}

@test "net_ipv6_caches_probe_result" {
    # 探测成功后必须写回 settings.ip6，避免订阅渲染反复外联
    local body; body="$(declare -f net_ipv6)"
    [[ "$body" == *'db_setting ip6 "$ip"'* ]] || { echo "net_ipv6 未缓存结果"; return 1; }
}

@test "dl_fetch_mirror_first_when_configured" {
    # 配了 gh_proxy 时镜像优先，直连兜底
    local body; body="$(declare -f dl_fetch)"
    [[ "$body" == *'urls=("$m" "$url")'* ]] || { echo "镜像未排到首位"; return 1; }
}

@test "hy2_version_falls_back_to_official_api" {
    # GitHub API 限流时退 api.hy2.io（官方 update API，无限流）
    local body; body="$(declare -f dl_hy2_latest_tag)"
    [[ "$body" == *"api.hy2.io/v1/update"* ]] || { echo "缺官方 API"; return 1; }
    local up; up="$(declare -f ocp_hy2_fetch_bin)"
    [[ "$up" == *"dl_hy2_latest_tag"* ]] || { echo "安装路径未接入 fallback"; return 1; }
    local ug; ug="$(declare -f proto_hysteria2_upgrade)"
    [[ "$ug" == *"dl_hy2_latest_tag"* ]] || { echo "升级路径未接入 fallback"; return 1; }
}

@test "dl_fetch_sends_no_cache_header" {
    local body; body="$(declare -f dl_fetch)"
    [[ "$body" == *"Cache-Control: no-cache"* ]] || { echo "下载未带 no-cache"; return 1; }
}

@test "svc_create_runs_restorecon_when_available" {
    local body; body="$(declare -f svc_create)"
    [[ "$body" == *"restorecon"* ]] || { echo "缺 SELinux 上下文恢复"; return 1; }
}

# ---------- IPv6 方括号规则：只有 URI 需要，独立字段一律裸地址 ----------
# Surge/Loon/Clash/sing-box 的服务器地址是逗号分隔的独立字段，带 [] 是 URI 语法误用。

@test "ipv6_brackets_only_in_uri_never_in_field_syntax" {
    # settings 里不填 ip：让探测走 stub，拿到 IPv6
    write_db '{"installed":["ss_rust","hysteria2","anytls","snell"],"settings":{},
      "ss_rust":{"port":"8388","method":"2022-blake3-aes-128-gcm","password":"AAAAAAAAAAAAAAAAAAAAAA==","shadowtls":"no"},
      "hysteria2":{"port":"9000","password":"pw","sni":"b.com","tls_mode":"self","obfs":"off"},
      "anytls":{"port":"9001","password":"pw","sni":"b.com","tls_mode":"self"},
      "snell":{"port":"9002","psk":"testpsk1234567890","version":"6.0.0","major":"6"}}'
    net_primary_ip() { printf '2a0e:97c0:3f7:1::56'; }
    net_ipv6() { printf '2a0e:97c0:3f7:1::56'; }
    local k fmt out
    for k in ss_rust hysteria2 anytls snell; do
        for fmt in clash surge loon singbox; do
            oc_call() { "proto_${1}_${2}"; }
            out="$("proto_${k}_${fmt}" 2>/dev/null)" || continue
            [[ -n "$out" ]] || continue
            if grep -q '\[2a0e' <<< "$out"; then
                echo "$k/$fmt 的独立字段带了方括号：$(grep -m1 '\[2a0e' <<< "$out")"
                return 1
            fi
        done
        # URI 必须带方括号
        if out="$("proto_${k}_link" 2>/dev/null)" && [[ -n "$out" ]]; then
            [[ "$out" == *"[2a0e"* ]] || { echo "$k/link 的 URI 缺方括号"; return 1; }
        fi
    done
}

# ---------- 菜单改端口 ----------

# _menu_change_port: 0 / 65536 / 非数字在入口被拦，不写库、不触发 regen
@test "menu_change_port_rejects_invalid_values" {
    local dbset="${BATS_TEST_TMPDIR}/dbset.log"
    : > "$dbset"
    db_get() { [[ "$2" == "port" ]] && { printf '%s' "${OLD_PORT:-8080}"; return; }; printf '%s' "$3"; }
    db_set() { printf '%s|%s|%s\n' "$@" >> "$dbset"; }
    oc_ask() { printf '%s' "$MENU_INPUT"; }
    oc_meta_field() { [[ "$2" == "udp" ]] && printf '%s' "${UDP_FIELD:-}"; return 0; }
    net_port_in_use() { return 1; }
    OC_CALL_N=0
    oc_call() { OC_CALL_N=$((OC_CALL_N + 1)); return "${REGEN_RC:-0}"; }

    for bad in 0 65536 70000 abc; do
        MENU_INPUT="$bad" run _menu_change_port snell
        [ "$status" -ne 0 ] || { echo "输入 $bad 未被拒绝"; return 1; }
    done
    [ ! -s "$dbset" ]
    [ "$OC_CALL_N" -eq 0 ]
}

# _menu_change_port: 回车不改 → 直接返回，不碰库
@test "menu_change_port_empty_input_noop" {
    local dbset="${BATS_TEST_TMPDIR}/dbset.log"
    : > "$dbset"
    db_get() { [[ "$2" == "port" ]] && { printf '%s' "8080"; return; }; printf '%s' "$3"; }
    db_set() { printf '%s|%s|%s\n' "$@" >> "$dbset"; }
    oc_ask() { printf '%s' "$MENU_INPUT"; }
    oc_meta_field() { return 0; }
    net_port_in_use() { return 1; }
    OC_CALL_N=0
    oc_call() { OC_CALL_N=$((OC_CALL_N + 1)); return 0; }

    MENU_INPUT="" run _menu_change_port snell
    [ "$status" -eq 0 ]
    [ ! -s "$dbset" ]
    [ "$OC_CALL_N" -eq 0 ]
}

# _menu_change_port: 08080 规范化为 8080 再入库（旧代码会把 "08080" 原样写库）
@test "menu_change_port_normalizes_leading_zeros" {
    local dbset="${BATS_TEST_TMPDIR}/dbset.log"
    : > "$dbset"
    db_get() { [[ "$2" == "port" ]] && { printf '%s' "8080"; return; }; printf '%s' "$3"; }
    db_set() { printf '%s|%s|%s\n' "$@" >> "$dbset"; }
    oc_ask() { printf '%s' "08080"; }
    oc_meta_field() { return 0; }
    net_port_in_use() { return 1; }
    OC_CALL_N=0
    oc_call() { OC_CALL_N=$((OC_CALL_N + 1)); return 0; }

    run _menu_change_port snell
    [ "$status" -eq 0 ]
    grep -q '^snell|port|8080$' "$dbset"
}

# _menu_change_port: tcp+udp 协议两侧都要查占用（udp 被占 → 拒绝）
@test "menu_change_port_checks_udp_when_meta_says_udp" {
    db_get() { [[ "$2" == "port" ]] && { printf '%s' "8080"; return; }; printf '%s' "$3"; }
    db_set() { return 0; }
    oc_ask() { printf '%s' "9090"; }
    oc_meta_field() { [[ "$2" == "udp" ]] && printf 'yes'; return 0; }
    net_port_in_use() { [[ "$2" == "udp" ]]; }

    run _menu_change_port hysteria2
    [ "$status" -ne 0 ]
    grep -q "9090/udp 已被占用" <<< "$output"
}

# _menu_change_port: 首次 regen 失败 → 用旧端口回滚 db 并再 regen（不再被 oc_die 踢出菜单）
@test "menu_change_port_rollback_on_regen_failure" {
    local dbset="${BATS_TEST_TMPDIR}/dbset.log"
    : > "$dbset"
    db_get() { [[ "$2" == "port" ]] && { printf '%s' "8080"; return; }; printf '%s' "$3"; }
    db_set() { printf '%s|%s|%s\n' "$@" >> "$dbset"; }
    oc_ask() { printf '%s' "9090"; }
    oc_meta_field() { return 0; }
    net_port_in_use() { return 1; }
    OC_CALL_N=0
    oc_call() { OC_CALL_N=$((OC_CALL_N + 1)); if [ "$OC_CALL_N" -eq 1 ]; then return 1; fi; return 0; }

    REGEN_RC=1 run _menu_change_port snell
    [ "$status" -ne 0 ]
    grep -q "已回滚" <<< "$output"
    # 两次 db_set：先写新端口，失败后回写旧端口
    grep -q '^snell|port|9090$' "$dbset"
    grep -q '^snell|port|8080$' "$dbset"
}

# ---------- 下载校验：不再 fail-open ----------

@test "dl_verify_fetch_falls_back_to_release_digest" {
    # sidecar 取不到时必须回退 GitHub release API digest，而不是直接放行
    local body; body="$(declare -f dl_verify_fetch)"
    [[ "$body" == *"dl_asset_digest"* ]] || { echo "未回退 digest"; return 1; }
}

@test "dl_verify_fetch_blocks_unverified_when_mirrored" {
    # 走了镜像又拿不到任何哈希时必须阻断，并提示放行开关
    local body; body="$(declare -f dl_verify_fetch)"
    [[ "$body" == *"_dl_unverified_blocked"* ]] || { echo "缺镜像阻断分支"; return 1; }
    local blk; blk="$(declare -f _dl_unverified_blocked)"
    [[ "$blk" == *"OC_ALLOW_UNVERIFIED"* ]] || { echo "缺显式放行开关"; return 1; }
}

@test "dl_unverified_blocked_only_for_mirrored_urls" {
    OC_ALLOW_UNVERIFIED=1
    run _dl_unverified_blocked "https://github.com/a/b/releases/download/v1/x"
    [ "$status" -ne 0 ] || { echo "显式放行后不该阻断"; return 1; }
    # 未配置镜像时直连 URL 不阻断
    unset OC_ALLOW_UNVERIFIED
    db_get() { printf ''; }
    run _dl_unverified_blocked "https://github.com/a/b/releases/download/v1/x"
    [ "$status" -ne 0 ] || { echo "直连不该阻断"; return 1; }
    # 配了镜像则阻断
    OC_GH_PROXY="https://mirror.example"
    run _dl_unverified_blocked "https://github.com/a/b/releases/download/v1/x"
    [ "$status" -eq 0 ] || { echo "镜像场景应阻断"; return 1; }
    OC_GH_PROXY=""
}

@test "dl_gh_repo_tag_parses_github_release_url" {
    run _dl_gh_repo_tag "https://github.com/SagerNet/sing-box/releases/download/v1.14.4/sing-box-1.14.4-linux-amd64.tar.gz"
    [ "$status" -eq 0 ]
    [ "$output" = $'SagerNet/sing-box\tv1.14.4' ] || { echo "解析错误：$output"; return 1; }
    run _dl_gh_repo_tag "https://dl.nssurge.com/snell/x.zip"
    [ "$status" -ne 0 ] || { echo "非 GitHub 地址不该匹配"; return 1; }
}

@test "dl_sidecar_uses_mktemp_not_pid_suffix" {
    local body; body="$(declare -f dl_sidecar_sha)"
    [[ "$body" == *'mktemp "$dir/.sidecar.XXXXXX"'* ]] || { echo "未用 mktemp"; return 1; }
    [[ "$body" != *'.sidecar.$$'* ]] || { echo "仍在用 PID 拼名"; return 1; }
}

# ---------- 自更新完整性 ----------

@test "self_update_has_integrity_gate" {
    local body; body="$(declare -f oc_self_update)"
    # 用 grep -F 断言：函数体里的 '(' / '\$' 会让 [[ == *...* ]] 的模式匹配失真
    grep -qF '.sha256' <<< "$body"     || { echo "缺 sha256 校验分支"; return 1; }
    grep -qF '.sig' <<< "$body"        || { echo "缺签名校验分支"; return 1; }
    grep -qF 'oc_self_update_sig_verify' <<< "$body" || { echo "未调用 Ed25519 验签"; return 1; }
    grep -qF 'OC_PROTOS=(' <<< "$body" || { echo "缺结构哨兵"; return 1; }
    grep -qF 'main "\$@"' <<< "$body"  || { echo "缺 main 哨兵"; return 1; }
    # 不能有跳过验签的开关或回退到仅结构哨兵的路径
    ! grep -qE 'OC_SKIP_SIG|OC_ALLOW_UNSIGNED|SKIP_VERIFY' <<< "$body" || { echo "存在跳过验签的后门"; return 1; }
    # 验签函数本身 fail-closed：缺文件/缺 openssl/验签失败都返回非零
    local verify; verify="$(declare -f oc_self_update_sig_verify)"
    grep -qF 'command -v openssl' <<< "$verify" || { echo "验签未检查 openssl 可用性"; return 1; }
    grep -qF 'pkeyutl -verify' <<< "$verify" || { echo "验签未调用 openssl pkeyutl -verify"; return 1; }
}

# ---------- acme.sh 安装不再 curl | sh ----------

@test "acme_install_does_not_pipe_to_sh" {
    local body; body="$(declare -f cert_acme)"
    [[ "$body" != *'| sh -s'* ]] || { echo "仍在用 curl | sh"; return 1; }
    # OC-01：下载/校验/语法检查/安装都收敛到 _cert_install_acme，cert_acme 不再直接跑动态脚本
    [[ "$body" == *'_cert_install_acme'* ]] || { echo "cert_acme 未走固定版本安装器"; return 1; }
    [[ "$body" != *'get.acme.sh'* ]] || { echo "cert_acme 仍引用 get.acme.sh：$body"; return 1; }
    local ins; ins="$(declare -f _cert_install_acme)"
    [[ "$ins" == *'bash -n "$script"'* ]] || { echo "缺下载后语法校验"; return 1; }
    [[ "$ins" == *'dl_verify_sha'* ]] || { echo "缺 SHA256 闸门"; return 1; }
    [[ "$ins" != *'| sh -s'* ]] || { echo "仍在用 curl | sh"; return 1; }
}

# ---------- REALITY ML-KEM：Xray >= 26.9.9 服务端强制要求 ----------
# XTLS/REALITY 8cdf7bf：没有 X25519MLKEM768 key share 的 ClientHello 一律拒绝。
# mihomo 默认剥掉 ML-KEM，必须显式开 support-x25519mlkem768。

@test "clash_vless_reality_enables_mlkem" {
    write_db '{"installed":["vless_reality"],"settings":{"ip":"1.2.3.4"},
      "vless_reality":{"port":"443","uuid":"11111111-2222-3333-4444-555555555555",
      "server_name":"www.microsoft.com","short_id":"5ae06551",
      "public_key":"qxnmPvI1Ku9BIZhNhZZS14F-jfrdz_URYf80AoruNEA"}}'
    run proto_vless_reality_clash
    [ "$status" -eq 0 ] || { echo "生成失败"; return 1; }
    grep -qx '      support-x25519mlkem768: true' <<< "$output" || {
        echo "缺 ML-KEM 开关或缩进不在 reality-opts 下：$output"; return 1; }
    # 开关必须紧跟在 reality-opts 段内（在 client-fingerprint 之前）
    local mlk cfp
    mlk=$(grep -n 'support-x25519mlkem768' <<< "$output" | cut -d: -f1)
    cfp=$(grep -n 'client-fingerprint' <<< "$output" | cut -d: -f1)
    [ "$mlk" -lt "$cfp" ] || { echo "开关位置在 client-fingerprint 之后"; return 1; }
}

@test "vless_share_link_carries_mlkem_param" {
    write_db '{"installed":["vless_reality"],"settings":{"ip":"1.2.3.4"},
      "vless_reality":{"port":"443","uuid":"11111111-2222-3333-4444-555555555555",
      "server_name":"www.microsoft.com","short_id":"5ae06551",
      "public_key":"qxnmPvI1Ku9BIZhNhZZS14F-jfrdz_URYf80AoruNEA"}}'
    run proto_vless_reality_link
    [ "$status" -eq 0 ] || { echo "生成失败"; return 1; }
    [[ "$output" == *"support-x25519mlkem768=true"* ]] || {
        echo "分享链接缺 ML-KEM 参数：$output"; return 1; }
    # 参数必须落在 query 段，不是 fragment
    local query="${output#*\?}"; query="${query%%#*}"
    [[ "&$query&" == *"&support-x25519mlkem768=true&"* ]] || {
        echo "参数不在 query 段：$query"; return 1; }
}

# ---------- VLESS XHTTP 传输 ----------
# Xray >= v24.10.31 才有 xhttp；XHTTP 下 flow 必须为空（Vision 只对 RAW/TCP 生效），
# 服务端字段名是 xhttpSettings。老状态库没有 transport 字段时必须继续按 tcp 渲染。

write_db_vless() {
    local extra="${1:-}"
    write_db "{\"installed\":[\"vless_reality\"],\"settings\":{\"ip\":\"1.2.3.4\"},
      \"vless_reality\":{\"port\":\"443\",\"uuid\":\"11111111-2222-3333-4444-555555555555\",
      \"server_name\":\"www.microsoft.com\",\"short_id\":\"5ae06551\",
      \"public_key\":\"qxnmPvI1Ku9BIZhNhZZS14F-jfrdz_URYf80AoruNEA\"${extra}}}"
}

@test "vless_cfg_tcp_default_keeps_vision" {
    local out="${BATS_TEST_TMPDIR}/config.json"
    run ocp_vless_reality_cfg_write 443 uuuu priv www.microsoft.com 5ae06551 www.microsoft.com:443 tcp "" "$out"
    [ "$status" -eq 0 ] || { echo "写配置失败：$output"; return 1; }
    jq -e '.inbounds[0].streamSettings.network == "tcp"' "$out" >/dev/null || { echo "network 不是 tcp"; return 1; }
    jq -e '.inbounds[0].settings.clients[0].flow == "xtls-rprx-vision"' "$out" >/dev/null || {
        echo "TCP 下缺 Vision flow"; return 1; }
    jq -e '.inbounds[0].streamSettings.xhttpSettings == null' "$out" >/dev/null || {
        echo "TCP 配置里混进了 xhttpSettings"; return 1; }
}

@test "vless_cfg_xhttp_uses_xhttp_settings_without_flow" {
    local out="${BATS_TEST_TMPDIR}/config.json"
    run ocp_vless_reality_cfg_write 443 uuuu priv www.microsoft.com 5ae06551 www.microsoft.com:443 xhttp /abcd1234 "$out"
    [ "$status" -eq 0 ] || { echo "写配置失败：$output"; return 1; }
    jq -e '.inbounds[0].streamSettings.network == "xhttp"' "$out" >/dev/null || { echo "network 不是 xhttp"; return 1; }
    jq -e '.inbounds[0].streamSettings.xhttpSettings.path == "/abcd1234"' "$out" >/dev/null || {
        echo "xhttpSettings.path 不对"; return 1; }
    jq -e '.inbounds[0].streamSettings.xhttpSettings.mode == "auto"' "$out" >/dev/null || {
        echo "xhttpSettings.mode 不是 auto"; return 1; }
    # REALITY 与 xhttp 必须共存
    jq -e '.inbounds[0].streamSettings.security == "reality"' "$out" >/dev/null || { echo "丢了 REALITY"; return 1; }
    jq -e '.inbounds[0].settings.clients[0].flow == ""' "$out" >/dev/null || {
        echo "XHTTP 下 flow 必须为空串"; return 1; }
}

@test "vless_xhttp_link_carries_type_path_mode" {
    write_db_vless ',"transport":"xhttp","xhttp_path":"/abcd1234"'
    run proto_vless_reality_link
    [ "$status" -eq 0 ] || { echo "生成失败"; return 1; }
    [[ "$output" == *"type=xhttp"* ]] || { echo "缺 type=xhttp：$output"; return 1; }
    [[ "$output" == *"path=%2Fabcd1234"* ]] || { echo "path 未按百分号编码：$output"; return 1; }
    [[ "$output" == *"mode=auto"* ]] || { echo "缺 mode=auto：$output"; return 1; }
    [[ "$output" != *"flow="* ]] || { echo "XHTTP 链接不该带 flow：$output"; return 1; }
}

@test "vless_legacy_db_without_transport_stays_tcp" {
    write_db_vless ''
    run proto_vless_reality_link
    [ "$status" -eq 0 ] || { echo "生成失败"; return 1; }
    [[ "$output" == *"type=tcp"* ]] || { echo "老库应回落 tcp：$output"; return 1; }
    [[ "$output" == *"flow=xtls-rprx-vision"* ]] || { echo "老库缺 Vision flow：$output"; return 1; }
}

@test "vless_xhttp_clash_uses_network_and_xhttp_opts" {
    write_db_vless ',"transport":"xhttp","xhttp_path":"/abcd1234"'
    run proto_vless_reality_clash
    [ "$status" -eq 0 ] || { echo "生成失败"; return 1; }
    grep -qx '    network: xhttp' <<< "$output" || { echo "缺 network: xhttp"; return 1; }
    grep -qx '    xhttp-opts:' <<< "$output" || { echo "缺 xhttp-opts 段"; return 1; }
    grep -qx '      path: /abcd1234' <<< "$output" || { echo "xhttp-opts.path 不对"; return 1; }
    grep -qx '      mode: auto' <<< "$output" || { echo "xhttp-opts.mode 不对"; return 1; }
    [[ "$output" != *"flow: xtls-rprx-vision"* ]] || { echo "XHTTP 节点不该带 flow"; return 1; }
}

@test "vless_xhttp_surge_uses_xhttp_params_without_flow" {
    write_db_vless ',"transport":"xhttp","xhttp_path":"/abcd1234"'
    run proto_vless_reality_surge
    [ "$status" -eq 0 ] || { echo "生成失败"; return 1; }
    [[ "$output" == *"xhttp=true"* ]] || { echo "缺 xhttp=true：$output"; return 1; }
    [[ "$output" == *"xhttp-path=/abcd1234"* ]] || { echo "缺 xhttp-path：$output"; return 1; }
    [[ "$output" == *"reality-public-key="* ]] || { echo "缺 REALITY 公钥"; return 1; }
    [[ "$output" != *"flow="* ]] || { echo "XHTTP 行不该带 flow"; return 1; }
}

@test "vless_xhttp_loon_uses_documented_params" {
    # Loon 3.5.4 起支持 XHTTP；参数按官方 docs/Node 的 XHTTP 一节：
    # transport=xhttp + path/host/alpn=h2 + over-tls=true + REALITY 的
    # public-key/short-id/sni，xhttp-mode 默认 auto（REALITY 下取 stream-one）。
    write_db_vless ',"transport":"xhttp","xhttp_path":"/abcd1234"'
    run proto_vless_reality_loon
    [ "$status" -eq 0 ] || { echo "xhttp 应能渲染：$output"; return 1; }
    [[ "$output" == *"transport=xhttp"* ]] || { echo "缺 transport=xhttp：$output"; return 1; }
    [[ "$output" == *"path=/abcd1234"* ]] || { echo "缺 path：$output"; return 1; }
    [[ "$output" == *"alpn=h2"* ]] || { echo "REALITY 固定 HTTP/2：$output"; return 1; }
    [[ "$output" == *"over-tls=true"* ]] || { echo "VLESS+REALITY XHTTP 必须带 over-tls=true：$output"; return 1; }
    [[ "$output" == *"public-key="* && "$output" == *"short-id="* && "$output" == *"sni="* ]] || {
        echo "缺 REALITY 参数：$output"; return 1; }
    [[ "$output" != *"flow="* ]] || { echo "XHTTP 行不该带 flow：$output"; return 1; }

    # tcp 传输仍然要正常出节点
    write_db_vless ',"transport":"tcp"'
    run proto_vless_reality_loon
    [ "$status" -eq 0 ] || { echo "tcp 传输应正常生成：$output"; return 1; }
    [[ "$output" == *"transport=tcp"* ]] || { echo "缺 transport=tcp：$output"; return 1; }
    [[ "$output" == *"over-tls=true"* ]] || { echo "REALITY 行必须带 over-tls=true：$output"; return 1; }
}

@test "vless_xhttp_singbox_reports_unsupported" {
    write_db_vless ',"transport":"xhttp","xhttp_path":"/abcd1234"'
    run proto_vless_reality_singbox
    [ "$status" -ne 0 ] || { echo "sing-box 没有 xhttp，应该报不支持"; return 1; }
    [[ "$output" == *"不支持 XHTTP"* ]] || { echo "错误信息没说明原因：$output"; return 1; }
}

# ---------- Mieru（mita） ----------
# 契约：单 TCP 端口、无证书；服务端配置是 JSON，必须带 portBindings/users；
# Surge 与 sing-box 没有该协议，渲染函数要明确报不支持而不是产出坏节点。

@test "mieru_meta_reports_tcp_only_and_no_cert" {
    run proto_mieru_meta
    [ "$status" -eq 0 ]
    [[ "$output" == *"udp=no"* ]] || { echo "meta 未标注 udp=no：$output"; return 1; }
    [[ "$output" == *"cert=no"* ]] || { echo "meta 未标注 cert=no：$output"; return 1; }
    [[ "$output" == *"title=Mieru"* ]] || { echo "title 不对：$output"; return 1; }
}

@test "mieru_config_schema_matches_mita" {
    run ocp_mieru_write_config 2090 deadbeef oneclick
    [ "$status" -eq 0 ] || { echo "写配置失败"; return 1; }
    local f="${OC_ROOT}/mieru/server_config.json"
    [ -f "$f" ] || { echo "配置文件不存在：$f"; return 1; }
    jq -e '.portBindings[0].port == 2090' "$f" >/dev/null || { echo "portBindings.port 不对"; return 1; }
    jq -e '.portBindings[0].protocol == "TCP"' "$f" >/dev/null || { echo "protocol 必须是 TCP"; return 1; }
    jq -e '.users[0].name == "oneclick" and .users[0].password == "deadbeef"' "$f" >/dev/null || {
        echo "users 字段不对"; return 1; }
    jq -e '.mtu == 1400' "$f" >/dev/null || { echo "缺 mtu 默认值"; return 1; }
    # 权限必须是 600，密码明文在文件里（GNU/BSD stat 双兼容，不依赖 perl，Rocky 最小镜像无 perl）
    local mode; mode="$(stat -c '%a' "$f" 2>/dev/null || stat -f '%Lp' "$f")"
    [ "$mode" = "600" ] || { echo "配置文件权限是 $mode，应为 600"; return 1; }
}

@test "mieru_sha_table_covers_pinned_version" {
    declare -A want=([amd64]="mita_${OC_MIERU_VER}_linux_amd64.tar.gz"
                     [arm64]="mita_${OC_MIERU_VER}_linux_arm64.tar.gz")
    local arch key
    for arch in "${!want[@]}"; do
        key="${want[$arch]}"
        [ -n "${OC_MIERU_SHA256[$key]:-}" ] || { echo "缺 $key 的 SHA256"; return 1; }
    done
}

@test "mieru_arch_rejects_unsupported_platforms" {
    OC_ARCH=armv7l; run ocp_mieru_arch
    [ "$status" -ne 0 ] || { echo "armv7l 不该被接受"; return 1; }
    OC_ARCH=amd64; run ocp_mieru_arch
    [ "$output" = "amd64" ] || { echo "amd64 映射错误：$output"; return 1; }
}

@test "mieru_link_is_official_mierus_scheme" {
    write_db '{"installed":["mieru"],"settings":{"ip":"1.2.3.4"},
      "mieru":{"port":"2090","password":"deadbeef","username":"oneclick"}}'
    run proto_mieru_link
    [ "$status" -eq 0 ] || { echo "生成失败"; return 1; }
    [[ "$output" == mierus://oneclick:deadbeef@1.2.3.4* ]] || { echo "链接格式不对：$output"; return 1; }
    [[ "$output" == *"port=2090"* ]] || { echo "缺 port 参数"; return 1; }
    [[ "$output" == *"protocol=TCP"* ]] || { echo "缺 protocol 参数"; return 1; }
    [[ "$output" == *"profile=Mieru"* ]] || { echo "缺 profile 参数"; return 1; }
    [[ "$output" != *"#"* ]] || { echo "不该带 fragment（官方解析器只读 query）"; return 1; }
}

@test "mieru_clash_node_uses_mihomo_fields" {
    write_db '{"installed":["mieru"],"settings":{"ip":"1.2.3.4"},
      "mieru":{"port":"2090","password":"deadbeef","username":"oneclick"}}'
    run proto_mieru_clash
    [ "$status" -eq 0 ] || { echo "生成失败"; return 1; }
    grep -qx '    type: mieru' <<< "$output" || { echo "缺 type: mieru"; return 1; }
    grep -qx '    transport: TCP' <<< "$output" || { echo "缺 transport"; return 1; }
    grep -qx '    username: "oneclick"' <<< "$output" || { echo "缺 username"; return 1; }
    grep -qx '    password: "deadbeef"' <<< "$output" || { echo "缺 password"; return 1; }
}

@test "mieru_loon_renders_documented_form" {
    # Loon 3.5.4 起支持 Mieru，官方语法：名称 = mieru,服务器,端口,"用户名","密码"
    write_db '{"installed":["mieru"],"settings":{"ip":"1.2.3.4"},
      "mieru":{"port":"2090","password":"deadbeef","username":"oneclick"}}'
    run proto_mieru_loon
    [ "$status" -eq 0 ] || { echo "Loon 侧渲染失败：$output"; return 1; }
    [[ "$output" == 'Mieru = mieru,1.2.3.4,2090,"oneclick","deadbeef",udp=true' ]] || {
        echo "Loon 节点行不符合官方语法：$output"; return 1; }
}

@test "snell_loon_renders_v5_and_rejects_v6" {
    # Loon 自 3.5.4(1017) 起支持 Snell v4/v5；本脚本只装 v5/v6
    write_db '{"installed":["snell"],"settings":{"ip":"1.2.3.4"},
      "snell":{"port":"6160","psk":"testpsk1234567890","version":"5.0.1","major":"5","obfs":"off"}}'
    run proto_snell_loon
    [ "$status" -eq 0 ] || { echo "v5 应能渲染：$output"; return 1; }
    [[ "$output" == 'Snell = Snell,1.2.3.4,6160,"testpsk1234567890",version=5,udp=true' ]] || {
        echo "v5 节点行不符合官方语法：$output"; return 1; }

    # obfs=http 要带上 obfs-host
    write_db '{"installed":["snell"],"settings":{"ip":"1.2.3.4"},
      "snell":{"port":"6160","psk":"testpsk1234567890","version":"5.0.1","major":"5","obfs":"http","obfs_host":"www.example.com"}}'
    run proto_snell_loon
    [ "$status" -eq 0 ] || { echo "v5+http 混淆应能渲染：$output"; return 1; }
    [[ "$output" == *',obfs=http,obfs-host=www.example.com'* ]] || {
        echo "缺 obfs/http 参数：$output"; return 1; }

    # tls 混淆 Loon 没实现
    write_db '{"installed":["snell"],"settings":{"ip":"1.2.3.4"},
      "snell":{"port":"6160","psk":"testpsk1234567890","version":"5.0.1","major":"5","obfs":"tls"}}'
    run proto_snell_loon
    [ "$status" -ne 0 ] || { echo "tls 混淆应报不支持"; return 1; }

    # v6 不能渲染
    write_db '{"installed":["snell"],"settings":{"ip":"1.2.3.4"},
      "snell":{"port":"6160","psk":"testpsk1234567890","version":"6.0.1","major":"6","obfs":"off"}}'
    run proto_snell_loon
    [ "$status" -ne 0 ] || { echo "v6 应报不支持（Loon 只到 v5）"; return 1; }
    [[ "$output" == *"v6"* ]] || { echo "报错没点明版本：$output"; return 1; }
}

@test "mieru_surge_and_singbox_report_unsupported" {
    write_db '{"installed":["mieru"],"settings":{"ip":"1.2.3.4"},
      "mieru":{"port":"2090","password":"deadbeef","username":"oneclick"}}'
    run proto_mieru_surge
    [ "$status" -ne 0 ] || { echo "Surge 侧应报不支持"; return 1; }
    run proto_mieru_singbox
    [ "$status" -ne 0 ] || { echo "sing-box 侧应报不支持"; return 1; }
}

@test "share_skips_formats_the_client_lacks" {
    # OC-12：不支持矩阵只在 renderer 维护（返回码 2 = 客户端不支持，聚合静默跳过，
    # 直接调用仍向 stderr 说明原因）；不再有 share 层 _share_unsupported 第二份表。
    run bash -c 'declare -F _share_unsupported'
    [ "$status" -ne 0 ] || { echo "share 层兼容矩阵 _share_unsupported 应已删除"; return 1; }

    write_db '{"installed":["mieru"],"settings":{"ip":"1.2.3.4"},
      "mieru":{"port":"2090","password":"deadbeef","username":"oneclick"}}'
    run proto_mieru_surge
    [ "$status" -eq 2 ] || { echo "mieru/surge 应返回 2（不支持），实际 $status"; return 1; }
    run proto_mieru_singbox
    [ "$status" -eq 2 ] || { echo "mieru/singbox 应返回 2，实际 $status"; return 1; }
    run proto_mieru_loon
    [ "$status" -eq 0 ] || { echo "mieru/loon 应支持（Loon 3.5.4 起）：$output"; return 1; }

    write_db '{"installed":["snell"],"settings":{"ip":"1.2.3.4"},
      "snell":{"port":"6160","psk":"testpsk1234567890","version":"6.0.1","major":"6","obfs":"off"}}'
    run proto_snell_loon
    [ "$status" -eq 2 ] || { echo "snell v6/loon 应返回 2，实际 $status"; return 1; }
    write_db '{"installed":["snell"],"settings":{"ip":"1.2.3.4"},
      "snell":{"port":"6160","psk":"testpsk1234567890","version":"5.0.1","major":"5","obfs":"off"}}'
    run proto_snell_loon
    [ "$status" -eq 0 ] || { echo "snell v5/loon 应支持：$output"; return 1; }
    run proto_snell_singbox
    [ "$status" -eq 2 ] || { echo "snell v5/singbox 应返回 2（仅 v4/v6）"; return 1; }
    write_db '{"installed":["snell"],"settings":{"ip":"1.2.3.4"},
      "snell":{"port":"6160","psk":"testpsk1234567890","version":"5.0.1","major":"5","obfs":"tls"}}'
    run proto_snell_loon
    [ "$status" -eq 2 ] || { echo "snell v5 tls 混淆/loon 应返回 2，实际 $status"; return 1; }

    write_db '{"installed":["vless_reality"],"settings":{"ip":"1.2.3.4"},
      "vless_reality":{"port":"443","uuid":"11111111-2222-3333-4444-555555555555","server_name":"www.debian.org",
      "short_id":"abcd1234","public_key":"abc","dest":"www.debian.org:443","transport":"xhttp","xhttp_path":"/abcd1234"}}'
    run proto_vless_reality_singbox
    [ "$status" -eq 2 ] || { echo "xhttp/singbox 应返回 2，实际 $status"; return 1; }
    run proto_vless_reality_loon
    [ "$status" -eq 0 ] || { echo "xhttp/loon 应支持（Loon 3.5.4 起）：$output"; return 1; }
    write_db '{"installed":["vless_reality"],"settings":{"ip":"1.2.3.4"},
      "vless_reality":{"port":"443","uuid":"11111111-2222-3333-4444-555555555555","server_name":"www.debian.org",
      "short_id":"abcd1234","public_key":"abc","dest":"www.debian.org:443","transport":"tcp"}}'
    run proto_vless_reality_singbox
    [ "$status" -eq 0 ] || { echo "tcp/singbox 应支持：$output"; return 1; }
    run proto_vless_reality_loon
    [ "$status" -eq 0 ] || { echo "tcp/loon 应支持：$output"; return 1; }

    write_db '{"installed":["hysteria2"],"settings":{"ip":"1.2.3.4"},
      "hysteria2":{"password":"p","port":"23456","sni":"bing.com","tls_mode":"self","obfs":"salamander","obfs_password":"obfspw"}}'
    run proto_hysteria2_surge
    [ "$status" -eq 2 ] || { echo "salamander/surge 应返回 2（需 Mac 6.4.3+），实际 $status"; return 1; }
    run proto_hysteria2_loon
    [ "$status" -eq 0 ] || { echo "salamander/loon 应支持：$output"; return 1; }
    write_db '{"installed":["hysteria2"],"settings":{"ip":"1.2.3.4"},
      "hysteria2":{"password":"p","port":"23456","sni":"bing.com","tls_mode":"self","obfs":"off"}}'
    run proto_hysteria2_surge
    [ "$status" -eq 0 ] || { echo "obfs=off 的 surge 应支持：$output"; return 1; }
}

@test "share_collect_unifies_render_loop_and_skips_unsupported_silently" {
    local src="${BATS_TEST_DIRNAME}/../src/lib/share.sh"
    # 5 个聚合渲染函数统一走 _share_collect，不再各自复制 for 循环
    local n; n="$(grep -c '_share_collect ' "$src")"
    [ "$n" -ge 6 ] || { echo "_share_collect 调用次数不足（$n）：聚合循环未统一"; return 1; }
    local body; body="$(declare -f share_render_clash share_render_surge share_render_loon share_render_singbox share_render_uri_list)"
    [[ "$body" != *'for key in "${OC_PROTOS[@]}"'* ]] || { echo "聚合渲染仍有各自复制的协议循环"; return 1; }

    # 混合安装：不支持的节点被静默跳过（不刷"不支持"），支持的正常输出
    net_ipv6() { return 0; }
    write_db '{"installed":["mieru","snell","anytls"],"settings":{"ip":"1.2.3.4"},
      "mieru":{"port":"2090","password":"deadbeef","username":"oneclick"},
      "snell":{"port":"6160","psk":"testpsk1234567890","version":"6.0.1","major":"6","obfs":"off"},
      "anytls":{"port":"8443","password":"pw123456789012","sni":"bing.com","tls_mode":"self"}}'
    run share_render_surge stdout
    [ "$status" -eq 0 ] || { echo "surge 聚合失败：$output"; return 1; }
    [[ "$output" == *"= anytls,"* ]] || { echo "缺 anytls 节点：$output"; return 1; }
    [[ "$output" == *"= snell,"* ]] || { echo "snell v6 应进 Surge：$output"; return 1; }
    [[ "$output" != *"Mieru"* ]] || { echo "mieru 不支持 Surge，不应输出：$output"; return 1; }
    [[ "$output" != *"不支持"* ]] || { echo "聚合时不应打印不支持提示：$output"; return 1; }

    write_db '{"installed":["mieru","anytls"],"settings":{"ip":"1.2.3.4"},
      "mieru":{"port":"2090","password":"deadbeef","username":"oneclick"},
      "anytls":{"port":"8443","password":"pw123456789012","sni":"bing.com","tls_mode":"self"}}'
    run share_render_singbox stdout
    [ "$status" -eq 0 ] || { echo "singbox 聚合失败：$output"; return 1; }
    [[ "$output" != *"Mieru"* ]] || { echo "singbox 不应含 mieru：$output"; return 1; }
    [ "$(printf '%s' "$output" | jq -r '.outbounds | length')" -eq 2 ] || { echo "singbox outbound 数量不对"; return 1; }

    # 全部不支持：整体返回 1 并给出「没有可用协议」
    write_db '{"installed":["mieru"],"settings":{"ip":"1.2.3.4"},
      "mieru":{"port":"2090","password":"deadbeef","username":"oneclick"}}'
    run share_render_surge stdout
    [ "$status" -ne 0 ] || { echo "只有 mieru 时 Surge 应失败"; return 1; }
    [[ "$output" == *"没有可用的已安装协议"* ]] || { echo "缺空结果提示：$output"; return 1; }
    [[ "$output" != *"不支持"* ]] || { echo "空结果路径也不应打印不支持提示：$output"; return 1; }
}

@test "mieru_unit_starts_proxy_and_skips_uds_hardening" {
    local captured="${BATS_TEST_TMPDIR}/unit_args"
    svc_create() { printf '%s\n' "$@" > "$captured"; }
    run ocp_mieru_write_unit
    [ "$status" -eq 0 ] || { echo "写 unit 失败"; return 1; }
    grep -qF 'Environment=MITA_CONFIG_JSON_FILE=' "$captured" || { echo "缺配置文件环境变量"; return 1; }
    grep -qF 'Environment=MITA_INSECURE_UDS=1' "$captured" || {
        echo "缺 MITA_INSECURE_UDS=1（否则无 mita 用户时启动即 fatal）"; return 1; }
    grep -qF 'StateDirectory=mita' "$captured" || {
        echo "缺 StateDirectory=mita（流量统计落盘目录）"; return 1; }
    grep -qF 'RuntimeDirectoryMode=0700' "$captured" || {
        echo "缺 RuntimeDirectoryMode=0700"; return 1; }
    grep -qF 'RuntimeDirectory=mita' "$captured" || { echo "缺 RuntimeDirectory（UDS 目录）"; return 1; }
    grep -qF 'UMask=0077' "$captured" || { echo "缺 UMask=0077（收紧 socket 权限）"; return 1; }
    grep -qF 'ExecStartPost=' "$captured" || { echo "缺 ExecStartPost（mita run 不会自启代理）"; return 1; }
}

@test "mieru_start_script_starts_proxy_and_waits_running" {
    run ocp_mieru_write_start_script
    [ "$status" -eq 0 ] || { echo "写脚本失败"; return 1; }
    local f="${OC_ROOT}/mieru/start-proxy.sh"
    [ -x "$f" ] || { echo "启动脚本不存在或不可执行：$f"; return 1; }
    grep -qF 'MITA_CONFIG_JSON_FILE=' "$f" || { echo "脚本未导出配置路径"; return 1; }
    grep -qF '"$BIN" status 2>&1 | grep -q RUNNING' "$f" || { echo "脚本未检查 RUNNING"; return 1; }
    grep -qF '"$BIN" start' "$f" || { echo "脚本未调用 start"; return 1; }
    grep -qF "BIN='" "$f" || { echo "脚本未固化二进制路径"; return 1; }
}

@test "vless_xhttp_requires_recent_xray" {
    # 安装分支必须挡一次：Xray < 24.10.31 没有 xhttp 传输
    local body; body="$(declare -f proto_vless_reality_install)"
    grep -qF 'oc_version_gt 24.10.31' <<< "$body" || { echo "安装流程缺 Xray 版本门槛"; return 1; }
    local rbody; rbody="$(declare -f proto_vless_reality_regen)"
    grep -qF 'oc_version_gt 24.10.31' <<< "$rbody" || { echo "regen 缺 Xray 版本门槛"; return 1; }
}

@test "surge_and_loon_keep_ipv6_bare_while_uris_bracket_it" {
    # Surge 官方校验服务（services.nssurge.com/v1/config/validate）实测：
    # 节点行的服务器列必须裸写 IPv6，写成 [2001:db8::1] 会被拒
    # （Error: The value of `hostname` is invalid），而 URI 的 authority
    # 按 RFC 3986 必须加方括号。这条用例就是防止有人把两边"统一"掉。
    write_db '{"installed":["ss_rust"],"settings":{"ip":"1.2.3.4"},
      "ss_rust":{"port":"8388","method":"aes-128-gcm","password":"pw"}}'
    OC_IP_OVERRIDE="2a0e:97c0:3f0:1::9b2"
    run proto_ss_rust_surge
    [ "$status" -eq 0 ] || { echo "Surge 行生成失败"; return 1; }
    [[ "$output" == *"ss, 2a0e:97c0:3f0:1::9b2, 8388"* ]] || { echo "Surge 服务器列应为裸 IPv6：$output"; return 1; }
    [[ "$output" != *"["* ]] || { echo "Surge 行不该出现方括号：$output"; return 1; }
    run proto_ss_rust_loon
    [ "$status" -eq 0 ] || { echo "Loon 行生成失败"; return 1; }
    [[ "$output" != *"["* ]] || { echo "Loon 行不该出现方括号：$output"; return 1; }
    run proto_ss_rust_link
    [ "$status" -eq 0 ] || { echo "链接生成失败"; return 1; }
    [[ "$output" == *"@[2a0e:97c0:3f0:1::9b2]:8388"* ]] || { echo "URI 里 IPv6 必须加方括号：$output"; return 1; }
}

@test "snell_dns_preference_is_written_and_validated" {
    # dns-ip-preference 是 Surge 手册给出的 Snell 服务端开关，可选值固定五个
    ocp_snell_dns_valid default
    ocp_snell_dns_valid ipv4-only
    ! ocp_snell_dns_valid bogus || { echo "非法取值不该通过校验"; return 1; }
    ocp_snell_write_config 23456 abc123 6 off "" ipv4-only
    grep -qF 'dns-ip-preference = ipv4-only' "$(ocp_snell_cfg)" || {
        echo "配置里没写入取值："; cat "$(ocp_snell_cfg)"; return 1; }
    ocp_snell_write_config 23456 abc123 6 off ""
    grep -qF 'dns-ip-preference = default' "$(ocp_snell_cfg)" || {
        echo "缺省时该写 default："; cat "$(ocp_snell_cfg)"; return 1; }
    db_set snell dns "prefer-ipv6"
    [ "$(ocp_snell_dns)" = "prefer-ipv6" ] || { echo "ocp_snell_dns 没读到状态库"; return 1; }
    db_set snell dns "乱写的值"
    [ "$(ocp_snell_dns)" = "default" ] || { echo "坏值应回退 default"; return 1; }
}

@test "mieru_uri_brackets_ipv6_but_fields_stay_raw" {
    write_db '{"installed":["mieru"],"settings":{"ip":"1.2.3.4"},
      "mieru":{"port":"2090","password":"deadbeef","username":"oneclick"}}'
    OC_IP_OVERRIDE="2a0e:97c0:3f0:1::9b2"
    run proto_mieru_link
    [ "$status" -eq 0 ] || { echo "生成失败"; return 1; }
    [[ "$output" == *"@[2a0e:97c0:3f0:1::9b2]?"* ]] || { echo "URI 里 IPv6 未加方括号：$output"; return 1; }
    run proto_mieru_clash
    [[ "$output" == *'server: "2a0e:97c0:3f0:1::9b2"'* ]] || {
        echo "Clash 字段里 IPv6 不该带方括号：$output"; return 1; }
}

@test "svc_create_keeps_one_definition_per_key" {
    local dir="${BATS_TEST_TMPDIR}/units"
    mkdir -p "$dir"
    export OC_UNIT_DIR="$dir"
    os_service_reload() { :; }
    # mieru 传了自己的 RestartSec=30，模板里不能再写一遍 RestartSec=3
    run svc_create demo "/bin/true" "Demo" "RestartSec=30" "Environment=A=1"
    [ "$status" -eq 0 ] || { echo "svc_create 失败"; return 1; }
    local f="$dir/demo.service"
    [ -f "$f" ] || { echo "unit 未生成：$f"; return 1; }
    local n; n="$(grep -c '^RestartSec=' "$f")"
    [ "$n" -eq 1 ] || { echo "RestartSec 出现 $n 次，应为 1 次"; return 1; }
    grep -qx 'RestartSec=30' "$f" || { echo "生效值不是调用方给的 30"; return 1; }
    grep -qx 'Restart=on-failure' "$f" || { echo "模板默认 Restart 丢了"; return 1; }
    grep -qx 'Environment=A=1' "$f" || { echo "额外行丢失"; return 1; }
    # 不传覆盖时模板默认仍在
    run svc_create demo2 "/bin/true" "Demo2"
    [ "$status" -eq 0 ] || return 1
    grep -qx 'RestartSec=3' "$dir/demo2.service" || { echo "默认 RestartSec=3 丢了"; return 1; }
}

@test "mieru_non_systemd_launches_daemon" {
    local bin="${BATS_TEST_TMPDIR}/mita" state="${BATS_TEST_TMPDIR}/state" log="${BATS_TEST_TMPDIR}/calls"
    cat > "$bin" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$FAKE_MITA_CALLS"
case "$1" in
    run) : > "$FAKE_MITA_STATE" ;;
    status)
        if [[ -f "$FAKE_MITA_STATE" ]]; then
            printf 'mita server status is "RUNNING"\n'
            exit 0
        fi
        printf 'get mita server status failed: dial unix /var/run/mita/mita.sock: no such file or directory\n' >&2
        exit 2
        ;;
    start) exit 0 ;;
esac
EOF
    chmod +x "$bin"
    export FAKE_MITA_CALLS="$log" FAKE_MITA_STATE="$state"
    export OC_LOG_DIR="${BATS_TEST_TMPDIR}/log"
    ocp_mieru_have_systemd() { return 1; }
    ocp_mieru_bin() { printf '%s' "$bin"; }
    ocp_mieru_start_script() { printf '%s/nonexistent.sh' "$BATS_TEST_TMPDIR"; }
    ocp_mieru_cfg() { printf '%s/mieru.json' "$BATS_TEST_TMPDIR"; }

    # 非 systemd：daemon 不在时必须自己拉起，否则 start 无从下起
    run ocp_mieru_wait_running 6
    [ "$status" -eq 0 ] || { echo "非 systemd 分支没能拉起 mita run"; return 1; }
    grep -qx 'run' "$log" || { echo "没有调用 mita run（calls: $(tr '\n' ' ' < "$log")）"; return 1; }
    [ "$(grep -c '^run$' "$log")" -eq 1 ] || { echo "mita run 被起了多次"; return 1; }

    # daemon 已在跑：不该再起第二个（会抢同一个 UDS）
    run ocp_mieru_wait_running 3
    [ "$status" -eq 0 ] || { echo "已有 daemon 时仍应判定 RUNNING"; return 1; }
    [ "$(grep -c '^run$' "$log")" -eq 1 ] || { echo "重复拉起了第二个 mita run"; return 1; }

    # systemd 场景：不碰 daemon（unit 负责）
    rm -f "$state" "$log"
    ocp_mieru_have_systemd() { return 0; }
    run ocp_mieru_wait_running 2
    [ "$status" -ne 0 ] || { echo "systemd 场景不该由脚本兜底起 daemon"; return 1; }
    # status 轮询仍会发生（要判断 RUNNING），关键是绝不能起 daemon
    ! grep -qx 'run' "$log" 2>/dev/null || { echo "systemd 场景不该调用 mita run"; return 1; }
}

@test "snell_choose_major_returns_single_value" {
    # 回归：ocp_snell_major_of 是取值函数，写成 `ocp_snell_major_of "$x" || {...}` 会把
    # 版本号漏进 stdout，$(ocp_snell_choose_major) 拿到 "55"，release 表查不到 → 回落 v6。
    # 线上表现就是「选了 5 却装了 v6」。
    write_db '{"installed":[],"settings":{}}'
    export OC_ARCH=amd64 OC_YES=0
    oc_ask() { printf '%s' "5"; }
    run ocp_snell_choose_major
    [ "$status" -eq 0 ] || { echo "选 5 失败"; return 1; }
    [ "$output" = "5" ] || { echo "choose_major 输出被污染：<$output>（应为 5）"; return 1; }

    oc_ask() { printf '%s' "4"; }
    run ocp_snell_choose_major
    [ "$output" = "4" ] || { echo "选 4 时输出：<$output>"; return 1; }

    # --snell-version 4 / v4 / 4.1.1 都要认
    for v in 4 v4 4.1.1; do
        OC_ARG_SNELL_MAJOR="$v"
        run ocp_snell_choose_major
        [ "$output" = "4" ] || { echo "--snell-version $v 应解析为 4，实际 <$output>"; return 1; }
    done
}

@test "snell_v4_config_and_units_use_legacy_keys" {
    export OC_ARCH=amd64
    run ocp_snell_write_config 6160 psk123 4 http www.example.com default
    [ "$status" -eq 0 ] || { echo "写 v4 配置失败：$output"; return 1; }
    local cfg="${OC_ROOT}/snell/snell-server.conf"
    [ -f "$cfg" ] || { echo "配置不存在：$cfg"; return 1; }
    # v4 的 listen 只接受单个地址，写双栈形式会 "Invalid listen address"
    grep -qx 'listen = 0.0.0.0:6160' "$cfg" || { echo "v4 的 listen 不该是双栈形式：$(grep '^listen' "$cfg")"; return 1; }
    grep -qx 'obfs = http' "$cfg" || { echo "v4 缺 obfs 键"; return 1; }
    grep -qx 'obfs-host = www.example.com' "$cfg" || { echo "v4 缺 obfs-host"; return 1; }
    ! grep -q '^mode = ' "$cfg" || { echo "v4 不该写 mode"; return 1; }
    ! grep -q '^dns-ip-preference = ' "$cfg" || { echo "v4 不该写 dns-ip-preference"; return 1; }
    # v5 仍然写 dns-ip-preference，且 listen 也不能是多地址写法（v5.0.1 会拒绝启动）
    run ocp_snell_write_config 6160 psk123 5 off "" prefer-ipv4
    [ "$status" -eq 0 ] || return 1
    grep -qx 'dns-ip-preference = prefer-ipv4' "$cfg" || { echo "v5 应写 dns-ip-preference"; return 1; }
    grep -qx 'listen = 0.0.0.0:6160' "$cfg" || { echo "v5 的 listen 只能是单地址：$(grep '^listen' "$cfg")"; return 1; }
}

@test "snell_v4_renders_across_clients" {
    write_db '{"installed":["snell"],"settings":{"ip":"1.2.3.4"},
      "snell":{"port":"6160","psk":"testpsk1234567890","version":"4.1.1","major":"4","obfs":"off"}}'
    export OC_ARCH=amd64

    run proto_snell_loon
    [ "$status" -eq 0 ] || { echo "Loon v4 应能渲染：$output"; return 1; }
    [ "$output" = 'Snell = Snell,1.2.3.4,6160,"testpsk1234567890",version=4' ] || {
        echo "Loon v4 行不对（v4 不该带 udp）：$output"; return 1; }

    run proto_snell_surge
    [ "$status" -eq 0 ] || { echo "Surge v4 应能渲染：$output"; return 1; }
    [[ "$output" == *"version=4"* && "$output" != *"mode="* ]] || {
        echo "Surge v4 行不对：$output"; return 1; }

    run proto_snell_singbox
    [ "$status" -eq 0 ] || { echo "sing-box 支持 v4，不该报错：$output"; return 1; }
    [[ "$output" == *'"version":4'* && "$output" != *'"mode"'* ]] || {
        echo "sing-box v4 对象不对：$output"; return 1; }

    run proto_snell_clash
    [ "$status" -eq 0 ] || { echo "mihomo v4 应能渲染：$output"; return 1; }
    [[ "$output" == *"version: 4"* && "$output" != *"udp: true"* ]] || {
        echo "mihomo v4 不该声明 udp：$output"; return 1; }

    run proto_snell_loon
    [ "$status" -eq 0 ] || { echo "snell v4/loon 应支持：$output"; return 1; }

    # URI 也要按实际大版本输出（曾经硬编码 version=6&mode=default）
    run proto_snell_link
    [ "$status" -eq 0 ] || { echo "URI 渲染失败：$output"; return 1; }
    [[ "$output" == *"version=4"* && "$output" != *"version=6"* ]] || {
        echo "v4 的 URI 版本不对：$output"; return 1; }
    [[ "$output" != *"mode="* ]] || { echo "v4 的 URI 不该带 mode：$output"; return 1; }
}

@test "snell_v4_does_not_render_ipv6_node" {
    # v4 只监听 0.0.0.0，双栈渲染会给一个连不上的 v6 地址
    write_db '{"installed":["snell"],"settings":{"ip":"1.2.3.4","ip6":"2a0e:1::9b2"},
      "snell":{"port":"6160","psk":"testpsk1234567890","version":"4.1.1","major":"4","obfs":"off"}}'
    export OC_ARCH=amd64
    net_ipv6() { printf '%s' "2a0e:1::9b2"; }
    run proto_snell_loon
    [ "$status" -eq 0 ] || return 1
    [[ "$output" != *"2a0e"* ]] || { echo "v4 不该出现 IPv6 地址：$output"; return 1; }

    # v5 同样只绑 0.0.0.0
    write_db '{"installed":["snell"],"settings":{"ip":"1.2.3.4","ip6":"2a0e:1::9b2"},
      "snell":{"port":"6160","psk":"testpsk1234567890","version":"5.0.1","major":"5","obfs":"off"}}'
    run share_dual snell clash
    [ "$status" -eq 0 ] || return 1
    [[ "$output" != *"2a0e"* ]] || { echo "v5 不该出现 IPv6 地址：$output"; return 1; }

    # v6 仍然双栈
    write_db '{"installed":["snell"],"settings":{"ip":"1.2.3.4","ip6":"2a0e:1::9b2"},
      "snell":{"port":"6160","psk":"testpsk1234567890","version":"6.0.1","major":"6","obfs":"off"}}'
    run share_dual snell clash
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"2a0e:1::9b2"* ]] || { echo "v6 应保留 IPv6 节点：$output"; return 1; }
}

# ===========================================================================
# 2026-12-27 审查修复回归
# ===========================================================================

# ---------- 菜单 0 项标签作用域（OC-13） ----------

@test "main_menu_zero_label_does_not_leak_to_submenus" {
    local body; body="$(declare -f main_menu)"
    [[ "$body" == *'OC_MENU_ZERO_LABEL="退出" oc_menu "主菜单"'* ]] || {
        echo "0 项标签未限定在这一次 oc_menu 调用上"; return 1; }
    [[ "$body" != *'unset OC_MENU_ZERO_LABEL'* ]] || { echo "仍有外部 unset（应改为调用级作用域）"; return 1; }
    # 运行时语义：调用级赋值之后变量不残留；子菜单的 0 项回到默认「返回」
    unset OC_MENU_ZERO_LABEL
    local c out
    c="$(OC_MENU_ZERO_LABEL="退出" oc_menu "主菜单" "a" 2>/dev/null <<< "0")"
    [ "$c" = "0" ] || { echo "主菜单返回值异常：$c"; return 1; }
    [ -z "${OC_MENU_ZERO_LABEL:-}" ] || { echo "标签泄漏到后续调用：$OC_MENU_ZERO_LABEL"; return 1; }
    out="$(oc_menu "子菜单" "a" 2>&1 >/dev/null <<< "0")"
    [[ "$out" == *"返回"* && "$out" != *"退出"* ]] || { echo "子菜单 0 项标签不是「返回」：$out"; return 1; }
}

# ---------- 凭据不进 jq argv（OC-02） ----------

@test "db_set_and_setting_values_do_not_enter_jq_argv" {
    local log="${BATS_TEST_TMPDIR}/jq-db-argv.log"
    : > "$log"
    jq() { printf '%s ' "$@" >> "$log"; printf '\n' >> "$log"; command jq "$@"; }
    write_db '{"installed":[],"settings":{}}'
    local secret='S3cr3t-P@ssw0rd'
    db_set hysteria2 password "$secret" || { echo "db_set 失败"; return 1; }
    db_setting gh_proxy "http://mirror.test/$secret" || { echo "db_setting 写失败"; return 1; }
    ! grep -qF -- "$secret" "$log" || { echo "凭据出现在 jq argv：$(cat "$log")"; return 1; }
    ! grep -q -- '--arg v' "$log" || { echo "仍在用 --arg v 传值：$(cat "$log")"; return 1; }
    [ "$(db_get hysteria2 password "")" = "$secret" ] || { echo "db_set 值未正确落库"; return 1; }
    [ "$(db_setting gh_proxy)" = "http://mirror.test/$secret" ] || { echo "db_setting 值未正确落库"; return 1; }
}

@test "cert_json_writers_keep_keys_out_of_jq_argv" {
    local log="${BATS_TEST_TMPDIR}/jq-cert-argv.log"
    : > "$log"
    jq() { printf '%s ' "$@" >> "$log"; printf '\n' >> "$log"; command jq "$@"; }
    local priv='PRIVATE-KEY-SECRET' pub='PUBLIC-KEY-VALUE'
    _cert_write_json "$BATS_TEST_TMPDIR/a.json" "$priv" "$pub" || { echo "写 json 失败"; return 1; }
    _cert_write_priv_json "$BATS_TEST_TMPDIR/b.json" "$priv" || { echo "写 priv json 失败"; return 1; }
    ! grep -qF -- "$priv" "$log" || { echo "私钥出现在 jq argv：$(cat "$log")"; return 1; }
    ! grep -qF -- "$pub" "$log" || { echo "公钥出现在 jq argv：$(cat "$log")"; return 1; }
    ! grep -q -- '--arg' "$log" || { echo "仍在用 --arg 传密钥：$(cat "$log")"; return 1; }
    [ "$(jq -r '.privateKey' "$BATS_TEST_TMPDIR/a.json")" = "$priv" ] || { echo "a.json 私钥错误"; return 1; }
    [ "$(jq -r '.publicKey' "$BATS_TEST_TMPDIR/a.json")" = "$pub" ] || { echo "a.json 公钥错误"; return 1; }
    [ "$(jq -r '.privateKey' "$BATS_TEST_TMPDIR/b.json")" = "$priv" ] || { echo "b.json 私钥错误"; return 1; }
}

# ---------- 端口规范化（OC-14） ----------

@test "install_port_normalizes_leading_zeros_before_db" {
    local inuse="${BATS_TEST_TMPDIR}/inuse.log"
    : > "$inuse"
    db_get() {
        [[ "$2" == "port" ]] && printf '8080'
        return 0
    }
    net_port_in_use() { printf '%s\n' "$1" >> "$inuse"; return 1; }

    OC_ARG_PORT=08080 run ocp_vless_reality_port
    [ "$status" -eq 0 ] || { echo "vless 端口协商失败：$output"; return 1; }
    [ "$output" = "8080" ] || { echo "vless 端口未规范化：$output"; return 1; }

    OC_ARG_PORT=08080 run ocp_snell_ask_port 6
    [ "$status" -eq 0 ] || { echo "snell 端口协商失败：$output"; return 1; }
    [ "$output" = "8080" ] || { echo "snell 端口未规范化：$output"; return 1; }

    OC_ARG_PORT=08080 run ocp_ssrust_ask_port
    [ "$status" -eq 0 ] || { echo "ss_rust 端口协商失败：$output"; return 1; }
    [ "$output" = "8080" ] || { echo "ss_rust 端口未规范化：$output"; return 1; }

    # 规范化后与旧端口 8080 相等，不该再查占用（否则重装会把自己误判成占用）
    [ ! -s "$inuse" ] || { echo "规范化后仍查了占用：$(cat "$inuse")"; return 1; }

    # ShadowTLS 入口端口同样走规范化
    oc_ask() { printf '%s' "08080"; }
    run ocp_ssrust_ask_stls_port 18080
    [ "$status" -eq 0 ] || { echo "stls 端口协商失败：$output"; return 1; }
    [ "$output" = "8080" ] || { echo "stls 端口未规范化：$output"; return 1; }
}

# ---------- dl_latest_tag 镜像优先（OC-09） ----------

@test "dl_latest_tag_prefers_mirror_then_falls_back_to_direct" {
    local log="${BATS_TEST_TMPDIR}/curl.log"
    : > "$log"
    OC_GH_PROXY="https://mirror.test/"
    curl() {
        local last="${!#}"
        printf '%s\n' "$last" >> "$log"
        if [[ "$last" == https://mirror.test/* ]]; then
            [[ -n "${MIRROR_FAIL:-}" ]] && return 22
            printf '{"tag_name":"%s"}\n' "${MIRROR_TAG:-v9.9.9}"
        else
            printf '{"tag_name":"%s"}\n' "${DIRECT_TAG:-v8.8.8}"
        fi
        return 0
    }
    local out mirror_url="https://mirror.test/https://api.github.com/repos/owner/repo/releases/latest"
    local direct_url="https://api.github.com/repos/owner/repo/releases/latest"

    out="$(dl_latest_tag owner/repo 2>/dev/null)"
    [ "$out" = "v9.9.9" ] || { echo "镜像 tag 未生效：$out"; return 1; }
    [ "$(wc -l < "$log" | tr -d ' ')" -eq 1 ] || { echo "镜像成功后仍请求了直连：$(cat "$log")"; return 1; }
    [ "$(cat "$log")" = "$mirror_url" ] || { echo "未先走镜像：$(cat "$log")"; return 1; }

    : > "$log"
    out="$(MIRROR_FAIL=1 dl_latest_tag owner/repo 2>/dev/null)"
    [ "$out" = "v8.8.8" ] || { echo "镜像失败未回退直连：$out"; return 1; }
    [ "$(sed -n '1p' "$log")" = "$mirror_url" ] || { echo "回退顺序不是镜像→直连：$(cat "$log")"; return 1; }
    [ "$(sed -n '2p' "$log")" = "$direct_url" ] || { echo "回退顺序不是镜像→直连：$(cat "$log")"; return 1; }
}

# ---------- _cert_choose_mode 数字解析（OC-15） ----------

@test "cert_choose_mode_decimal_parsing_and_length_cap" {
    local out err
    out="$(printf '02\n' | _cert_choose_mode self 2>/dev/null)"
    [ "$out" = "acme" ] || { echo "02 应选第 2 项（acme）：$out"; return 1; }
    # 010 不是八进制 8，也不是有效的第 2 项
    out="$(printf '010\n' | _cert_choose_mode self 2>/dev/null; echo "rc=$?")"
    [[ "$out" == *"rc=1"* ]] || { echo "010 应被拒（收到：$out）"; return 1; }
    # 08 不能再触发 bash 八进制报错，且要给「输入无效」提示
    err="$(printf '08\n' | _cert_choose_mode self 2>&1 >/dev/null || true)"
    [[ "$err" != *"value too great"* ]] || { echo "08 触发八进制报错：$err"; return 1; }
    [[ "$err" == *"输入无效"* ]] || { echo "08 未提示输入无效：$err"; return 1; }
}

# ---------- ACME 安装后校验证书（OC-06） ----------

@test "cert_acme_issue_failure_does_not_install_repo_cert" {
    local root="$BATS_TEST_TMPDIR/acme-issue"
    local outdir="$root/certs/issue.test" log="$root/acme.log" fake="$root/acme.sh"
    mkdir -p "$outdir"
    : > "$log"
    cat > "$fake" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log"
if [[ "\$1" == "--issue" ]]; then
    echo "simulated issue failure" >&2
    exit 1
fi
exit 0
EOF
    chmod +x "$fake"
    _cert_acme_bin() { printf '%s' "$fake"; }
    _cert_acme_precheck() { return 0; }
    net_port_in_use() { return 1; }

    run cert_acme "issue.test" "$outdir"
    [ "$status" -ne 0 ] || { echo "issue 失败却返回成功：$output"; return 1; }
    [[ "$output" == *"ACME 申请失败"* ]] || { echo "未输出申请失败原因：$output"; return 1; }
    ! grep -q -- '--install-cert' "$log" || { echo "issue 失败后仍调用 install-cert：$(cat "$log")"; return 1; }
    [ ! -e "$outdir/cert.pem" ] && [ ! -e "$outdir/key.pem" ] || { echo "issue 失败仍落盘了仓库旧证书"; return 1; }
}

@test "cert_acme_rejects_installed_cert_with_wrong_domain" {
    local root="$BATS_TEST_TMPDIR/acme-domain"
    local outdir="$root/certs/example.test" log="$root/acme.log" fake="$root/acme.sh"
    mkdir -p "$root"
    : > "$log"
    # 现有可恢复的旧证书对（old.test），以及 acme.sh 即将装出的不匹配证书（other.test）
    cert_self "old.test" "$outdir" >/dev/null 2>&1 || skip "openssl 不可用"
    cert_self "other.test" "$root/new" >/dev/null 2>&1 || skip "openssl 不可用"
    cp -f "$outdir/cert.pem" "$root/old.crt"
    cp -f "$outdir/key.pem" "$root/old.key"
    cat > "$fake" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log"
if [[ "\$1" == "--install-cert" ]]; then
    key=""; crt=""
    while [[ \$# -gt 0 ]]; do
        case "\$1" in
            --key-file) key="\$2"; shift 2 ;;
            --fullchain-file) crt="\$2"; shift 2 ;;
            *) shift ;;
        esac
    done
    cp -f "$root/new/key.pem" "\$key" && cp -f "$root/new/cert.pem" "\$crt"
fi
exit 0
EOF
    chmod +x "$fake"
    _cert_acme_bin() { printf '%s' "$fake"; }
    _cert_acme_precheck() { return 0; }
    net_port_in_use() { return 1; }

    run cert_acme "example.test" "$outdir"
    [ "$status" -ne 0 ] || { echo "域名不覆盖的证书被当成成功：$output"; return 1; }
    [[ "$output" == *"不覆盖域名"* ]] || { echo "未说明域名不覆盖：$output"; return 1; }
    cmp -s "$outdir/cert.pem" "$root/old.crt" || { echo "失败后未还原旧证书"; return 1; }
    cmp -s "$outdir/key.pem" "$root/old.key" || { echo "失败后未还原旧私钥"; return 1; }
}

@test "cert_acme_rejects_expired_installed_cert" {
    local root="$BATS_TEST_TMPDIR/acme-expired"
    local outdir="$root/certs/example.test" log="$root/acme.log" fake="$root/acme.sh"
    mkdir -p "$root"
    : > "$log"
    cert_self "example.test" "$root/new" >/dev/null 2>&1 || skip "openssl 不可用"
    cat > "$fake" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log"
if [[ "\$1" == "--install-cert" ]]; then
    key=""; crt=""
    while [[ \$# -gt 0 ]]; do
        case "\$1" in
            --key-file) key="\$2"; shift 2 ;;
            --fullchain-file) crt="\$2"; shift 2 ;;
            *) shift ;;
        esac
    done
    cp -f "$root/new/key.pem" "\$key" && cp -f "$root/new/cert.pem" "\$crt"
fi
exit 0
EOF
    chmod +x "$fake"
    _cert_acme_bin() { printf '%s' "$fake"; }
    _cert_acme_precheck() { return 0; }
    net_port_in_use() { return 1; }
    # 模拟安装出的证书已过期：仅让 checkend 0 失败，其余 openssl 调用照常
    openssl() {
        if [[ "$*" == *"-checkend 0"* ]]; then return 1; fi
        command openssl "$@"
    }

    run cert_acme "example.test" "$outdir"
    [ "$status" -ne 0 ] || { echo "已过期证书被当成成功：$output"; return 1; }
    [[ "$output" == *"已过期"* ]] || { echo "未说明证书过期：$output"; return 1; }
    [ ! -e "$outdir/cert.pem" ] && [ ! -e "$outdir/key.pem" ] || { echo "失败后未清理半成品证书"; return 1; }
}

# ---------- 过时文案修正（OC-16） ----------

@test "hints_reference_real_options_and_snell_major" {
    local src="${BATS_TEST_DIRNAME}/../src"
    ! grep -q -- '--no-shadowtls' "$src/proto/ss_rust.sh" || { echo "仍提示不存在的 --no-shadowtls"; return 1; }
    ! grep -q '系统工具' "$src/proto/hysteria2.sh" || { echo "仍提示不存在的系统工具菜单"; return 1; }
    ! grep -q '先在设置里配 gh_proxy' "$src/proto/vless_reality.sh" || { echo "仍提示不存在的设置入口"; return 1; }
    grep -qF 'OC_GH_PROXY' "$src/proto/vless_reality.sh" || { echo "Xray 失败提示未给出真实镜像设置方式"; return 1; }
    local body; body="$(declare -f proto_snell_install)"
    [[ "$body" == *'Snell v${major} 安装完成'* ]] || { echo "Snell 安装完成文案仍硬编码 v6"; return 1; }
}

# ===========================================================================
# 2026-12-27 一周修复回归（OC-01/03/04/05/07/08/10/11/18/22）
# ===========================================================================

# ---------- OC-05 统一凭据字符集 ----------

@test "cred_ok_enforces_per_protocol_charsets" {
    for good in "Abc-123._~" "token_XYZ-9"; do
        run oc_cred_ok hysteria2 password "$good"
        [ "$status" -eq 0 ] || { echo "合法 hy2 密码被拒：$good"; return 1; }
        run oc_cred_ok anytls password "$good"
        [ "$status" -eq 0 ] || { echo "合法 anytls 密码被拒：$good"; return 1; }
        run oc_cred_ok mieru password "$good"
        [ "$status" -eq 0 ] || { echo "合法 mieru 密码被拒：$good"; return 1; }
    done
    local bad
    for bad in 'a,b' 'a"b' "a'b" 'a b' 'a@b' 'a#b' 'a?b' 'a#b' 'a/b'; do
        run oc_cred_ok hysteria2 password "$bad"
        [ "$status" -ne 0 ] || { echo "hy2 接受了坏字符：$bad"; return 1; }
        run oc_cred_ok anytls password "$bad"
        [ "$status" -ne 0 ] || { echo "anytls 接受了坏字符：$bad"; return 1; }
        run oc_cred_ok mieru password "$bad"
        [ "$status" -ne 0 ] || { echo "mieru 接受了坏字符：$bad"; return 1; }
    done
    run oc_cred_ok vless_reality uuid "11111111-2222-3333-4444-555555555555"
    [ "$status" -eq 0 ]
    run oc_cred_ok vless_reality uuid "not-a-uuid"
    [ "$status" -ne 0 ]
    run oc_cred_ok snell psk "abcdefghijklmnop"
    [ "$status" -eq 0 ] || { echo "合法 snell psk 被拒"; return 1; }
    run oc_cred_ok snell psk "base64+Style=PSK!-ok_1"
    [ "$status" -eq 0 ] || { echo "base64 风格 psk 被拒"; return 1; }
    for bad in "short" "has space in it 12345" 'abcdefghijklmn"op' "abcdefghijklmn'op" \
               'abcdefghijkl,mnop' 'abcdefghijkl#mnop' 'abcdefghijkl@mnop' 'abcdefghijkl/mnop'; do
        run oc_cred_ok snell psk "$bad"
        [ "$status" -ne 0 ] || { echo "snell 接受了坏 PSK：$bad"; return 1; }
    done
}

@test "cred_ok_ss_rust_follows_method_shape_and_charset" {
    write_db '{"installed":[],"settings":{},"ss_rust":{"method":"2022-blake3-aes-128-gcm"}}'
    local k16; k16="$(printf '%016d' 0 | base64)"
    run oc_cred_ok ss_rust password "$k16"
    [ "$status" -eq 0 ] || { echo "合法 SS2022 密钥被拒"; return 1; }
    run oc_cred_ok ss_rust password "plainToken1234567890"
    [ "$status" -ne 0 ] || { echo "SS2022 接受了普通随机串（渲染会吐坏节点）"; return 1; }
    # 安装路径在写库前用第 4 参指定新方法
    run oc_cred_ok ss_rust password "plainToken1234567890" chacha20-ietf-poly1305
    [ "$status" -eq 0 ] || { echo "AEAD 合法密码被拒"; return 1; }
    write_db '{"installed":[],"settings":{},"ss_rust":{"method":"chacha20-ietf-poly1305"}}'
    run oc_cred_ok ss_rust password 'ok-pass_123+/='
    [ "$status" -eq 0 ] || { echo "AEAD base64 字符被拒"; return 1; }
    run oc_cred_ok ss_rust password 'bad,pass'
    [ "$status" -ne 0 ] || { echo "AEAD 接受了逗号"; return 1; }
    run oc_cred_ok ss_rust password 'bad"pass'
    [ "$status" -ne 0 ] || { echo "AEAD 接受了引号"; return 1; }
    run oc_cred_ok ss_rust stls_password "abcdefgh12345678"
    [ "$status" -eq 0 ]
    run oc_cred_ok ss_rust stls_password "short"
    [ "$status" -ne 0 ]
    run oc_cred_ok ss_rust stls_password 'abc,defgh12345'
    [ "$status" -ne 0 ]
}

@test "renderers_refuse_bad_credentials_instead_of_emitting_broken_nodes" {
    local fn
    # anytls：坏密码 → 五种渲染全部拒绝
    write_db '{"installed":["anytls"],"settings":{"ip":"1.2.3.4"},
      "anytls":{"port":"8443","password":"bad,pw","sni":"bing.com","tls_mode":"self"}}'
    for fn in proto_anytls_link proto_anytls_clash proto_anytls_surge proto_anytls_loon proto_anytls_singbox; do
        run "$fn"
        [ "$status" -ne 0 ] || { echo "$fn 接受了坏密码并输出节点：$output"; return 1; }
        [[ "$output" != *"bad,pw"* ]] || { echo "$fn 把坏密码写进了输出"; return 1; }
    done
    # mieru
    write_db '{"installed":["mieru"],"settings":{"ip":"1.2.3.4"},
      "mieru":{"port":"2090","password":"bad\"pw","username":"oneclick"}}'
    for fn in proto_mieru_link proto_mieru_clash proto_mieru_loon; do
        run "$fn"
        [ "$status" -ne 0 ] || { echo "$fn 接受了坏 mieru 密码"; return 1; }
    done
    # snell v5：坏 PSK → link/clash/surge/singbox/loon 全部拒绝
    write_db '{"installed":["snell"],"settings":{"ip":"1.2.3.4"},
      "snell":{"port":"6160","psk":"bad,psk\"with#chars!!","version":"5.0.1","major":"5","obfs":"off"}}'
    for fn in proto_snell_link proto_snell_clash proto_snell_surge proto_snell_singbox proto_snell_loon; do
        run "$fn"
        [ "$status" -ne 0 ] || { echo "$fn 接受了坏 PSK"; return 1; }
        [[ "$output" != *"bad,psk"* ]] || { echo "$fn 把坏 PSK 写进了输出"; return 1; }
    done
    # ss_rust AEAD 逗号密码
    write_db '{"installed":["ss_rust"],"settings":{"ip":"1.2.3.4"},
      "ss_rust":{"port":"8388","method":"chacha20-ietf-poly1305","password":"bad,pw","shadowtls":"no"}}'
    for fn in proto_ss_rust_link proto_ss_rust_clash proto_ss_rust_surge proto_ss_rust_singbox proto_ss_rust_loon; do
        run "$fn"
        [ "$status" -ne 0 ] || { echo "$fn 接受了坏 SS 密码"; return 1; }
    done
    # vless 坏 UUID
    write_db '{"installed":["vless_reality"],"settings":{"ip":"1.2.3.4"},
      "vless_reality":{"port":"443","uuid":"not-a-uuid","server_name":"www.debian.org","short_id":"5ae06551",
      "public_key":"qxnmPvI1Ku9BIZhNhZZS14F-jfrdz_URYf80AoruNEA"}}'
    for fn in proto_vless_reality_link proto_vless_reality_clash proto_vless_reality_surge proto_vless_reality_singbox proto_vless_reality_loon; do
        run "$fn"
        [ "$status" -ne 0 ] || { echo "$fn 接受了坏 UUID"; return 1; }
    done
    # 合法凭据仍能正常渲染（没有误杀）
    write_db '{"installed":["anytls"],"settings":{"ip":"1.2.3.4"},
      "anytls":{"port":"8443","password":"Good-pw_1.~","sni":"bing.com","tls_mode":"self"}}'
    run proto_anytls_link
    [ "$status" -eq 0 ] || { echo "合法 anytls 凭据被误杀：$output"; return 1; }
}

@test "menu_change_pw_validates_with_oc_cred_ok_before_db_write" {
    write_db '{"installed":["anytls","vless_reality","snell","ss_rust","hysteria2"],"settings":{},
      "anytls":{"port":"8443","password":"old-safe","sni":"b.com","tls_mode":"self"},
      "vless_reality":{"port":"443","uuid":"11111111-2222-3333-4444-555555555555"},
      "snell":{"port":"6160","psk":"oldpsk1234567890","major":"6"},
      "ss_rust":{"port":"8388","method":"2022-blake3-aes-128-gcm","password":"AAAAAAAAAAAAAAAAAAAAAA=="},
      "hysteria2":{"port":"24443","password":"oldpw"}}'
    local clog="$BATS_TEST_TMPDIR/regen.log"; : > "$clog"
    export CALL_LOG="$clog"
    oc_call() { printf '%s %s\n' "$1" "$2" >> "$CALL_LOG"; return 0; }
    oc_ask() { printf '%s' "$MENU_NEW"; }

    # 非法输入：拒绝、不写库、不触发 regen
    MENU_NEW='bad,pw' run _menu_change_pw anytls
    [ "$status" -ne 0 ] || { echo "anytls 坏密码未拒绝"; return 1; }
    [ "$(db_get anytls password "")" = "old-safe" ] || { echo "坏密码被写进库"; return 1; }
    [ ! -s "$clog" ] || { echo "坏密码仍触发了 regen：$(cat "$clog")"; return 1; }
    MENU_NEW='has space' run _menu_change_pw hysteria2
    [ "$status" -ne 0 ] || { echo "hy2 坏密码未拒绝"; return 1; }
    MENU_NEW='short' run _menu_change_pw snell
    [ "$status" -ne 0 ] || { echo "snell 短 PSK 未拒绝"; return 1; }
    MENU_NEW='abcdefghij,klmno' run _menu_change_pw snell
    [ "$status" -ne 0 ] || { echo "snell 带逗号 PSK 未拒绝"; return 1; }
    MENU_NEW='plainToken1234567890' run _menu_change_pw ss_rust
    [ "$status" -ne 0 ] || { echo "SS2022 普通随机串未拒绝"; return 1; }
    MENU_NEW='not-a-uuid' run _menu_change_pw vless_reality
    [ "$status" -ne 0 ] || { echo "vless 坏 UUID 未拒绝"; return 1; }
    [ ! -s "$clog" ] || { echo "被拒输入触发了 regen"; return 1; }
    [ "$(db_get vless_reality uuid)" = "11111111-2222-3333-4444-555555555555" ] || { echo "坏 UUID 写库了"; return 1; }

    # 合法输入：写库 + regen
    MENU_NEW='Good-pw_1.~' run _menu_change_pw anytls
    [ "$status" -eq 0 ] || { echo "合法 anytls 凭据被拒：$output"; return 1; }
    [ "$(db_get anytls password "")" = "Good-pw_1.~" ] || { echo "合法凭据未写库"; return 1; }
    grep -q '^anytls regen$' "$clog" || { echo "合法凭据未触发 regen：$(cat "$clog")"; return 1; }

    # 回车自动生成：vless 生成合法 UUID、SS2022 生成合法 base64 密钥
    : > "$clog"
    MENU_NEW='' run _menu_change_pw vless_reality
    [ "$status" -eq 0 ] || { echo "vless 回车自动生成失败：$output"; return 1; }
    [[ "$(db_get vless_reality uuid "")" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] || {
        echo "自动生成的 UUID 不合法：$(db_get vless_reality uuid "")"; return 1; }
    command -v openssl >/dev/null 2>&1 || skip "无 openssl，跳过 SS2022 自动生成断言"
    MENU_NEW='' run _menu_change_pw ss_rust
    [ "$status" -eq 0 ] || { echo "ss_rust 回车自动生成失败：$output"; return 1; }
    run ocp_ssrust_pw_ok "2022-blake3-aes-128-gcm" "$(db_get ss_rust password "")"
    [ "$status" -eq 0 ] || { echo "自动生成的 SS2022 密钥不合法"; return 1; }
}

# ---------- OC-08 dl_verify_fetch 复用已知 digest ----------

@test "dl_verify_fetch_reuses_known_digest_without_api_call" {
    local dir="$BATS_TEST_TMPDIR/dl08"
    local payload="$dir/payload.bin"
    mkdir -p "$dir"
    local secret='payload-for-digest'; printf '%s' "$secret" > "$payload"
    local hex
    hex="$( (sha256sum "$payload" 2>/dev/null || shasum -a 256 "$payload") | awk '{print $1}')"
    local apilog="$dir/api.log"; : > "$apilog"
    dl_fetch() { cp -f "$payload" "$2"; }
    dl_asset_digest() { printf 'API\n' >> "$apilog"; printf '%s' "${FAKE_DIGEST:-}"; }
    local url="https://github.com/o/r/releases/download/v1/x.bin"

    # 已带 known digest：直接用它校验，不再调 dl_asset_digest
    FAKE_DIGEST="deadbeef" run dl_verify_fetch "$url" "$dir/out1.bin" none x.bin "" "$hex"
    [ "$status" -eq 0 ] || { echo "known digest 校验失败：$output"; return 1; }
    [ ! -s "$apilog" ] || { echo "复用 known digest 时仍打了 API：$(cat "$apilog")"; return 1; }
    [ -f "$dir/out1.bin" ] || { echo "校验通过的文件未落盘"; return 1; }

    # known digest 不符：拒绝并删除文件，同样不打 API 兜底
    FAKE_DIGEST="$hex" run dl_verify_fetch "$url" "$dir/out2.bin" none x.bin "" "$(printf '%064d' 0)"
    [ "$status" -ne 0 ] || { echo "错误 digest 却通过"; return 1; }
    [ ! -e "$dir/out2.bin" ] || { echo "校验失败仍留下文件"; return 1; }
    [ ! -s "$apilog" ] || { echo "错误 digest 触发了 API 二次查询"; return 1; }

    # 未带 known digest：保持原行为，查一次 API 并用它的值校验
    FAKE_DIGEST="$hex" run dl_verify_fetch "$url" "$dir/out3.bin" none x.bin ""
    [ "$status" -eq 0 ] || { echo "无 known digest 时回退 API 失败：$output"; return 1; }
    [ "$(wc -l < "$apilog" | tr -d ' ')" -eq 1 ] || { echo "API 调用次数异常：$(cat "$apilog")"; return 1; }
}

@test "proto_upgrade_paths_do_not_verify_digest_twice" {
    local src="${BATS_TEST_DIRNAME}/../src"
    # 升级/安装路径已把 digest 作为第 6 参传进 dl_verify_fetch / oc_dl_fetch_extract，
    # 不再下载后 dl_verify_sha 二次校验（OC-08）；OC-11 二期后统一骨架在 proto_common.sh。
    local f
    for f in vless_reality hysteria2 ss_rust anytls mieru snell; do
        ! grep -q 'dl_verify_sha "\$tmp' "$src/proto/$f.sh" || { echo "$f.sh 仍有重复的 dl_verify_sha"; return 1; }
        grep -qE 'oc_dl_fetch_extract|oc_upgrade_flow' "$src/proto/$f.sh" || { echo "$f.sh 未走统一下载/升级骨架"; return 1; }
    done
    for f in vless_reality hysteria2 anytls mieru; do
        grep -q 'oc_upgrade_flow' "$src/proto/$f.sh" || { echo "$f.sh 升级未走 oc_upgrade_flow 模板"; return 1; }
    done
    local body; body="$(declare -f dl_verify_fetch)"
    [[ "$body" == *'known_digest'* ]] || { echo "dl_verify_fetch 缺 known-digest 参数"; return 1; }
    local dl; dl="$(declare -f oc_dl_fetch_extract)"
    [[ "$dl" == *'dl_verify_fetch'* ]] || { echo "oc_dl_fetch_extract 未复用 dl_verify_fetch"; return 1; }
    local flow; flow="$(declare -f oc_upgrade_flow)"
    [[ "$flow" == *'dl_asset_digest'* && "$flow" == *'oc_dl_fetch_extract'* ]] || { echo "oc_upgrade_flow 未复用 digest/统一解包"; return 1; }
}

# ---------- OC-07 IP 解析一次注入 + ip6 负缓存 ----------

@test "share_layer_resolves_ips_once_across_all_renderers" {
    write_db '{"installed":["anytls"],"settings":{},
      "anytls":{"port":"58316","password":"pw123456789012","sni":"bing.com","tls_mode":"self"}}'
    local v4log="$BATS_TEST_TMPDIR/v4.log" v6log="$BATS_TEST_TMPDIR/v6.log"
    : > "$v4log"; : > "$v6log"
    net_primary_ip() { printf 'x\n' >> "$v4log"; printf '1.2.3.4'; }
    net_ipv6() { printf 'x\n' >> "$v6log"; printf '2a0e:97c0:3f6::1ab'; }
    local fmt
    for fmt in clash surge loon singbox uri; do
        case "$fmt" in
            clash)   share_render_clash stdout >/dev/null || { echo "clash 渲染失败"; return 1; } ;;
            surge)   share_render_surge stdout >/dev/null || { echo "surge 渲染失败"; return 1; } ;;
            loon)    share_render_loon stdout >/dev/null || { echo "loon 渲染失败"; return 1; } ;;
            singbox) share_render_singbox stdout >/dev/null || { echo "singbox 渲染失败"; return 1; } ;;
            uri)     share_render_uri_list stdout >/dev/null || { echo "uri 渲染失败"; return 1; } ;;
        esac
    done
    share_print_info anytls "uri" >/dev/null || { echo "share_print_info 失败"; return 1; }
    [ "$(wc -l < "$v4log" | tr -d ' ')" -eq 1 ] || { echo "IPv4 探测跑了 $(wc -l < "$v4log") 次（应 1 次）"; return 1; }
    [ "$(wc -l < "$v6log" | tr -d ' ')" -eq 1 ] || { echo "IPv6 探测跑了 $(wc -l < "$v6log") 次（应 1 次）"; return 1; }
    # 共享缓存使后续 share_ip_list 直接命中，不再探测
    local out; out="$(share_ip_list)"
    [ "$out" = $'1.2.3.4\n2a0e:97c0:3f6::1ab' ] || { echo "缓存地址列表不对：$out"; return 1; }
    [ "$(wc -l < "$v4log" | tr -d ' ')" -eq 1 ] && [ "$(wc -l < "$v6log" | tr -d ' ')" -eq 1 ] || { echo "缓存命中后仍探测"; return 1; }
}

@test "share_layer_does_not_reprobe_per_protocol_when_resolution_empty" {
    write_db '{"installed":["anytls","hysteria2"],"settings":{},
      "anytls":{"port":"8443","password":"pw123456789012","sni":"bing.com","tls_mode":"self"},
      "hysteria2":{"port":"8444","password":"pw123456789012","sni":"bing.com","tls_mode":"self","obfs":"off"}}'
    local v4log="$BATS_TEST_TMPDIR/v4e.log" v6log="$BATS_TEST_TMPDIR/v6e.log"
    : > "$v4log"; : > "$v6log"
    net_primary_ip() { printf 'x\n' >> "$v4log"; return 0; }
    net_ipv6() { printf 'x\n' >> "$v6log"; return 0; }
    # 没有任何地址：渲染整体失败，但探测各只跑一次（不能每个协议/格式再各自探测）
    run share_render_clash stdout
    [ "$status" -ne 0 ] || { echo "无地址时不该产出订阅"; return 1; }
    [ "$(wc -l < "$v4log" | tr -d ' ')" -eq 1 ] || { echo "IPv4 探测跑了 $(wc -l < "$v4log") 次（应 1 次）"; return 1; }
    [ "$(wc -l < "$v6log" | tr -d ' ')" -eq 1 ] || { echo "IPv6 探测跑了 $(wc -l < "$v6log") 次（应 1 次）"; return 1; }
}

@test "net_ipv6_negative_cache_skips_probe_within_ttl" {
    write_db '{"installed":[],"settings":{}}'
    local clog="$BATS_TEST_TMPDIR/curl6.log"; : > "$clog"
    curl() { printf '%s\n' "$*" >> "$clog"; return 7; }
    local now; now="$(date +%s)"
    # 首次失败：探测 3 个源，并记录探测时间
    run net_ipv6
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(wc -l < "$clog" | tr -d ' ')" -eq 3 ] || { echo "首次应探测 3 个源：$(wc -l < "$clog")"; return 1; }
    local stamp; stamp="$(db_get settings ip6_probed_at "")"
    [[ "$stamp" =~ ^[0-9]+$ ]] || { echo "失败未记录 ip6_probed_at：[$stamp]"; return 1; }
    (( stamp >= now && stamp <= now + 5 )) || { echo "探测时间异常：$stamp"; return 1; }

    # TTL 内再次调用：不探测
    : > "$clog"
    run net_ipv6
    [ "$status" -eq 0 ]
    [ ! -s "$clog" ] || { echo "负缓存 TTL 内仍发起了探测：$(cat "$clog")"; return 1; }

    # 过期时间戳：重新探测
    write_db "{\"installed\":[],\"settings\":{\"ip6_probed_at\":\"$((now - 90000))\"}}"
    : > "$clog"
    run net_ipv6
    [ "$(wc -l < "$clog" | tr -d ' ')" -eq 3 ] || { echo "TTL 过期后应重新探测：$(wc -l < "$clog")"; return 1; }

    # OC_IP6_FORCE=1：即使刚探测过也强制重探
    write_db "{\"installed\":[],\"settings\":{\"ip6_probed_at\":\"$now\"}}"
    : > "$clog"
    OC_IP6_FORCE=1 run net_ipv6
    [ "$(wc -l < "$clog" | tr -d ' ')" -eq 3 ] || { echo "OC_IP6_FORCE 未强制重探"; return 1; }

    # 已有合法缓存地址：直接返回，不探测
    write_db '{"installed":[],"settings":{"ip6":"2a0e:97c0:3f6::1ab"}}'
    : > "$clog"
    run net_ipv6
    [ "$output" = "2a0e:97c0:3f6::1ab" ]
    [ ! -s "$clog" ] || { echo "已有缓存仍探测"; return 1; }

    # --check-ip 必须同时清掉负缓存时间戳
    local body; body="$(declare -f cli_check_ip)"
    [[ "$body" == *'db_del settings ip6_probed_at'* ]] || { echo "cli_check_ip 未清 ip6_probed_at 负缓存"; return 1; }
}

# ---------- OC-10 db 读放大收敛 + 批量写 + banner 快照 ----------

@test "db_reads_use_one_jq_per_call" {
    local log="$BATS_TEST_TMPDIR/jq-count.log"; : > "$log"
    jq() { printf 'jq\n' >> "$log"; command jq "$@"; }
    write_db '{"installed":["snell"],"settings":{"ip":"1.2.3.4"},"snell":{"port":"6160"}}'
    [ "$(db_get snell port '-')" = "6160" ] || { echo "db_get 值错"; return 1; }
    [ "$(wc -l < "$log" | tr -d ' ')" -eq 1 ] || { echo "db_get 起了 $(wc -l < "$log") 个 jq"; return 1; }
    : > "$log"; db_has snell port; [ "$(wc -l < "$log" | tr -d ' ')" -eq 1 ] || { echo "db_has(sec,key) 起了 $(wc -l < "$log") 个 jq"; return 1; }
    : > "$log"; db_has snell; [ "$(wc -l < "$log" | tr -d ' ')" -eq 1 ] || { echo "db_has(sec) 起了 $(wc -l < "$log") 个 jq"; return 1; }
    : > "$log"; db_is_installed snell; [ "$(wc -l < "$log" | tr -d ' ')" -eq 1 ] || { echo "db_is_installed 起了 $(wc -l < "$log") 个 jq"; return 1; }
}

@test "db_reads_preserve_missing_and_corrupt_semantics" {
    rm -f "$OC_DB"
    run db_get settings ip "fallback"
    [ "$status" -eq 0 ] && [ "$output" = "fallback" ] || { echo "无库时 db_get 应给默认值：$output"; return 1; }
    run db_has settings
    [ "$status" -eq 1 ] || { echo "无库时 db_has 应返回 1"; return 1; }
    run db_is_installed snell
    [ "$status" -eq 1 ] || { echo "无库时 db_is_installed 应返回 1"; return 1; }

    : > "$OC_DB"
    run db_get settings ip "fallback"
    [ "$status" -ne 0 ] || { echo "空库 db_get 应失败"; return 1; }
    [[ "$output" == *"空文件"* ]] || { echo "空库 db_get 未报空文件：$output"; return 1; }
    run db_has settings
    [ "$status" -ne 0 ] || { echo "空库 db_has 应失败"; return 1; }
    run db_is_installed snell
    [ "$status" -ne 0 ] || { echo "空库 db_is_installed 应失败"; return 1; }

    printf '{broken' > "$OC_DB"
    run db_get settings ip "fallback"
    [ "$status" -ne 0 ] || { echo "坏 JSON db_get 应失败"; return 1; }
    [[ "$output" == *"状态库损坏"* ]] || { echo "坏 JSON db_get 未报损坏：$output"; return 1; }
    run db_has settings
    [ "$status" -ne 0 ] || { echo "坏 JSON db_has 应失败"; return 1; }
    [[ "$output" == *"状态库损坏"* ]] || { echo "坏 JSON db_has 未报损坏：$output"; return 1; }
    run db_is_installed snell
    [ "$status" -ne 0 ] || { echo "坏 JSON db_is_installed 应失败"; return 1; }
    [[ "$output" == *"状态库损坏"* ]] || { echo "坏 JSON db_is_installed 未报损坏：$output"; return 1; }

    printf '[]' > "$OC_DB"
    for fn in "db_get settings ip def" "db_has settings" "db_is_installed snell"; do
        # shellcheck disable=SC2086
        run $fn
        [ "$status" -ne 0 ] || { echo "非对象库 $fn 应失败"; return 1; }
        [[ "$output" == *"状态库损坏"* ]] || { echo "非对象库 $fn 未报损坏：$output"; return 1; }
    done

    write_db '{"installed":["snell"],"settings":{},"snell":{"port":6160,"empty":""}}'
    [ "$(db_get snell port '-')" = "6160" ] || { echo "数字值未 tostring"; return 1; }
    [ "$(db_get snell empty 'defval')" = "defval" ] || { echo "空串应回落默认值"; return 1; }
    [ "$(db_get snell missing 'defval')" = "defval" ] || { echo "缺键应回落默认值"; return 1; }
    db_has snell port && db_has snell || { echo "db_has 误判"; return 1; }
    ! db_has snell nope || { echo "db_has 不存在的键应为假"; return 1; }
}

@test "db_set_many_writes_in_one_jq_and_keeps_values_out_of_argv" {
    local log="$BATS_TEST_TMPDIR/jq-many.log"; : > "$log"
    jq() { printf '%s ' "$@" >> "$log"; printf '\n' >> "$log"; command jq "$@"; }
    write_db '{"installed":[],"settings":{}}'
    local secret='S3cr3t-V@lue,With"Chars'
    db_set_many hysteria2 port 24443 password "$secret" obfs "" created "2026-01-01T00:00:00Z" || { echo "db_set_many 失败"; return 1; }
    [ "$(wc -l < "$log" | tr -d ' ')" -eq 1 ] || { echo "批量写起了 $(wc -l < "$log") 个 jq"; return 1; }
    ! grep -qF -- "$secret" "$log" || { echo "凭据出现在 jq argv：$(cat "$log")"; return 1; }
    ! grep -q -- '--arg v' "$log" || { echo "仍在用 --arg v 传值"; return 1; }
    [ "$(db_get hysteria2 port)" = "24443" ] || { echo "port 未写入"; return 1; }
    [ "$(db_get hysteria2 password)" = "$secret" ] || { echo "secret 未正确落库"; return 1; }
    [ "$(command jq -r '.hysteria2.obfs | type' "$OC_DB")" = "string" ] || { echo "空串被写成非字符串"; return 1; }
    [ "$(command jq -r '.hysteria2.obfs' "$OC_DB")" = "" ] || { echo "空串值不对"; return 1; }
    # 后续批量写只改指定键，不清掉其它键/其它 section
    db_set other k v || true
    db_set_many hysteria2 password newpw || { echo "第二次批量写失败"; return 1; }
    [ "$(db_get hysteria2 port)" = "24443" ] || { echo "第二次批量写丢了 port"; return 1; }
    [ "$(db_get hysteria2 password)" = "newpw" ] || { echo "第二次批量写未更新 password"; return 1; }
    [ "$(db_get other k)" = "v" ] || { echo "其它 section 被破坏"; return 1; }
    run db_set_many hysteria2 onlykey
    [ "$status" -ne 0 ] || { echo "奇数参数应报错"; return 1; }
}

@test "oc_banner_uses_single_snapshot" {
    local log="$BATS_TEST_TMPDIR/jq-banner.log"; : > "$log"
    jq() { printf 'jq\n' >> "$log"; command jq "$@"; }
    write_db '{"installed":["snell","anytls"],"settings":{"ip":"1.2.3.4"},"snell":{"port":"6160"},"anytls":{}}'
    oc_clear() { :; }
    oc_panel() { :; }
    oc_sysline() { printf 'SYS:%s\n' "$1"; }
    oc_dots() { printf 'DOTS:%s\n' "$*"; }
    oc_call() { printf '运行中 pid=1 port=1\n'; }
    run oc_banner
    [ "$status" -eq 0 ] || { echo "oc_banner 失败：$output"; return 1; }
    [[ "$output" == *"SYS:1.2.3.4"* ]] || { echo "banner 未取到 IP：$output"; return 1; }
    [[ "$output" == *"Snell:6160"* ]] || { echo "banner 缺 Snell 端口：$output"; return 1; }
    [[ "$output" == *"AnyTLS:-"* ]] || { echo "banner 缺 AnyTLS 占位：$output"; return 1; }
    [ "$(wc -l < "$log" | tr -d ' ')" -eq 1 ] || { echo "banner 起了 $(wc -l < "$log") 个 jq（应 1 次快照）"; return 1; }
}

# ---------- OC-04 自更新 TTL + 仅交互检查 + sha256 发布 ----------

@test "self_update_ttl_cache_gates_frequency" {
    rm -f "$OC_ROOT/.update_check"
    run oc_update_check_due "$(date +%s)"
    [ "$status" -eq 0 ] || { echo "无时间戳时应到期检查"; return 1; }
    local now; now=2000000000
    oc_update_stamp "$now"
    [ "$(cat "$OC_ROOT/.update_check")" = "$now" ] || { echo "时间戳未写入"; return 1; }
    run oc_update_check_due "$now"
    [ "$status" -eq 1 ] || { echo "刚检查过应为 TTL 内跳过"; return 1; }
    run oc_update_check_due "$((now + 86399))"
    [ "$status" -eq 1 ] || { echo "TTL 内应跳过"; return 1; }
    run oc_update_check_due "$((now + 86400))"
    [ "$status" -eq 0 ] || { echo "满 TTL 应再次检查"; return 1; }
    OC_UPDATE_TTL=60 run oc_update_check_due "$((now + 61))"
    [ "$status" -eq 0 ] || { echo "自定义 TTL 未生效"; return 1; }
    OC_UPDATE_TTL=60 run oc_update_check_due "$((now + 30))"
    [ "$status" -eq 1 ] || { echo "自定义 TTL 内应跳过"; return 1; }
    OC_UPDATE_FORCE=1 run oc_update_check_due "$now"
    [ "$status" -eq 0 ] || { echo "OC_UPDATE_FORCE 应绕过 TTL"; return 1; }
    # 时钟回拨（时间戳在未来）：按到期处理，不能把检查永久卡死
    oc_update_stamp "$((now + 99999))"
    run oc_update_check_due "$now"
    [ "$status" -eq 0 ] || { echo "时间戳在未来时应视为到期"; return 1; }
}

@test "self_update_only_checks_interactively_and_respects_no_update" {
    local marker="$BATS_TEST_TMPDIR/curl.called"
    rm -f "$marker" "$OC_ROOT/.update_check"
    # 容器冒烟会带 OC_NO_UPDATE=1 启动（防真实自更新）；本用例要自己验证该开关，先清掉继承值
    unset OC_NO_UPDATE OC_JUST_UPDATED
    # 用 PATH 上的假 curl 而不是 shell 函数：`oc_self_update` 先 `command -v curl`
    # 才调用；精简容器（如 debian:13 冒烟镜像）没有真 curl，函数桩会永远走不到。
    local fakebin="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$fakebin"
    cat > "$fakebin/curl" <<'SH'
#!/usr/bin/env bash
: > "$CURL_MARKER"
exit 7
SH
    chmod +x "$fakebin/curl"
    export CURL_MARKER="$marker"
    local saved_path="$PATH"
    export PATH="$fakebin:$PATH"
    # bats 的 stdin/stdout 不是 TTY：默认跳过，不发请求、不写时间戳
    run oc_self_update
    [ "$status" -eq 0 ]
    [ ! -e "$marker" ] || { echo "非交互调用仍打外网自更新"; return 1; }
    [ ! -e "$OC_ROOT/.update_check" ] || { echo "跳过时不该写检查时间戳"; return 1; }
    # 强制模式才会真正检查（同时绕过交互门与 TTL）
    OC_UPDATE_FORCE=1 run oc_self_update
    [ "$status" -eq 0 ]
    [ -e "$marker" ] || { echo "OC_UPDATE_FORCE 未触发检查"; return 1; }
    export PATH="$saved_path"
    # --no-update 优先于强制
    rm -f "$marker"
    OC_NO_UPDATE=1 OC_UPDATE_FORCE=1 run oc_self_update
    [ "$status" -eq 0 ]
    [ ! -e "$marker" ] || { echo "--no-update 仍检查了自更新"; return 1; }
    # 参数解析
    OC_NO_UPDATE=0
    oc_parse_args --no-update --status
    [ "$OC_NO_UPDATE" = "1" ] || { echo "--no-update 未设置 OC_NO_UPDATE"; return 1; }
    local body; body="$(declare -f oc_self_update)"
    [[ "$body" == *'-t 0'* && "$body" == *'-t 1'* ]] || { echo "缺交互终端门"; return 1; }
    [[ "$body" == *'oc_update_check_due'* ]] || { echo "缺 TTL 门"; return 1; }
    grep -qF '[0-9a-fA-F]{64}' <<< "$body" || { echo "缺校验文件格式校验"; return 1; }
}

@test "dist_sha256_sidecar_matches_built_script" {
    local dist="${BATS_TEST_DIRNAME}/../dist"
    [ -s "$dist/oneclick.sh.sha256" ] || { echo "缺少 dist/oneclick.sh.sha256（build.sh 应生成）"; return 1; }
    local want got fname
    want="$(awk 'NF {print $1; exit}' "$dist/oneclick.sh.sha256")"
    fname="$(awk 'NF {print $2; exit}' "$dist/oneclick.sh.sha256")"
    got="$( (sha256sum "$dist/oneclick.sh" 2>/dev/null || shasum -a 256 "$dist/oneclick.sh") | awk '{print $1}')"
    [[ "$want" =~ ^[0-9a-f]{64}$ ]] || { echo "校验文件第一列不是 sha256：$want"; return 1; }
    [ "$want" = "$got" ] || { echo "sidecar 哈希与 dist/oneclick.sh 不符：$want vs $got"; return 1; }
    [ "$fname" = "oneclick.sh" ] || { echo "校验文件名应为 oneclick.sh：$fname"; return 1; }
    grep -q 'oneclick.sh.sha256' "${BATS_TEST_DIRNAME}/../build.sh" || { echo "build.sh 未生成 sidecar"; return 1; }
}

# ---------- OC-01 acme.sh 固定版本 + SHA256 ----------

@test "acme_pins_version_and_sha256_constants" {
    [[ "$OC_ACME_VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "OC_ACME_VER 未固定：$OC_ACME_VER"; return 1; }
    [[ "$OC_ACME_TARBALL_SHA256" =~ ^[0-9a-f]{64}$ ]] || { echo "OC_ACME_TARBALL_SHA256 不是 64 位十六进制：$OC_ACME_TARBALL_SHA256"; return 1; }
    local src="${BATS_TEST_DIRNAME}/../src/lib/cert.sh"
    ! grep -q 'https://get\.acme\.sh' "$src" || { echo "cert.sh 仍引用 get.acme.sh"; return 1; }
    ! grep -q 'sh "\$ascript"' "$src" || { echo "cert.sh 仍执行下载的引导脚本"; return 1; }
    grep -qF 'archive/refs/tags/${OC_ACME_VER}.tar.gz' "$src" || { echo "源码包地址未钉版本 tag"; return 1; }
}

@test "cert_install_acme_rejects_checksum_mismatch_without_executing" {
    local root="$BATS_TEST_TMPDIR/acme01-bad"
    mkdir -p "$root/src/acme.sh-${OC_ACME_VER}" "$root/home"
    cat > "$root/src/acme.sh-${OC_ACME_VER}/acme.sh" <<'EOS'
#!/bin/sh
echo pwned > "$HOME/pwned"
EOS
    tar -czf "$root/fake.tar.gz" -C "$root/src" "acme.sh-${OC_ACME_VER}"
    export ACME_FAKE_TGZ="$root/fake.tar.gz"
    dl_fetch() { cp -f "$ACME_FAKE_TGZ" "$2"; }
    local saved_home="$HOME"
    export HOME="$root/home"
    OC_ACME_TARBALL_SHA256="$(printf '%064d' 0)" run _cert_install_acme "admin@example.com"
    local rc="$status" out="$output"
    export HOME="$saved_home"
    [ "$rc" -ne 0 ] || { echo "哈希不符却安装成功：$out"; return 1; }
    [[ "$out" == *"SHA256"* && "$out" == *"拒绝安装"* ]] || { echo "未明确报哈希拒绝：$out"; return 1; }
    [ ! -e "$root/home/pwned" ] || { echo "哈希不符仍执行了包内脚本"; return 1; }
}

@test "cert_install_acme_accepts_matching_checksum_and_installs_tarball" {
    local root="$BATS_TEST_TMPDIR/acme01-ok"
    mkdir -p "$root/src/acme.sh-${OC_ACME_VER}" "$root/home"
    cat > "$root/src/acme.sh-${OC_ACME_VER}/acme.sh" <<'EOS'
#!/bin/sh
# 假 acme.sh：只记录安装参数与落盘标记
echo "$*" > "$HOME/install-args"
mkdir -p "$HOME/.acme.sh"
cp "$0" "$HOME/.acme.sh/acme.sh"
chmod +x "$HOME/.acme.sh/acme.sh"
printf 'ok\n' > "$HOME/installed-marker"
EOS
    tar -czf "$root/fake.tar.gz" -C "$root/src" "acme.sh-${OC_ACME_VER}"
    local hex
    hex="$( (sha256sum "$root/fake.tar.gz" 2>/dev/null || shasum -a 256 "$root/fake.tar.gz") | awk '{print $1}')"
    export ACME_FAKE_TGZ="$root/fake.tar.gz"
    dl_fetch() { cp -f "$ACME_FAKE_TGZ" "$2"; }
    local saved_home="$HOME" saved_sha="$OC_ACME_TARBALL_SHA256"
    export HOME="$root/home"
    OC_ACME_TARBALL_SHA256="$hex" run _cert_install_acme "admin@example.com"
    local rc="$status" out="$output"
    export HOME="$saved_home"
    OC_ACME_TARBALL_SHA256="$saved_sha"
    [ "$rc" -eq 0 ] || { echo "哈希正确却安装失败：$out"; return 1; }
    [ -f "$root/home/installed-marker" ] || { echo "未执行校验通过的 acme.sh --install"; return 1; }
    [ -x "$root/home/.acme.sh/acme.sh" ] || { echo "acme.sh 未安装到 ~/.acme.sh"; return 1; }
    grep -q -- '--install' "$root/home/install-args" || { echo "--install 参数缺失：$(cat "$root/home/install-args")"; return 1; }
    grep -qF -- "--home $root/home/.acme.sh" "$root/home/install-args" || { echo "--home 未指向 ~/.acme.sh"; return 1; }
    grep -qF -- '--accountemail admin@example.com' "$root/home/install-args" || { echo "email 未传给 --install"; return 1; }
}

# ---------- OC-03 备份恢复权限位 ----------

@test "backup_restore_rejects_setuid_and_sticky_members" {
    local base="$BATS_TEST_TMPDIR/bk-setuid" evil="$BATS_TEST_TMPDIR/evil-setuid.tar.gz"
    mkdir -p "$base/etc/oneclick"
    printf 'x' > "$base/etc/oneclick/x"
    chmod 4755 "$base/etc/oneclick/x" 2>/dev/null || skip "无法设置 setuid 位"
    tar -czf "$evil" -C "$base" etc/oneclick
    tar -tvzf "$evil" 2>/dev/null | awk '{ if (substr($0,1,1)=="-" && substr($0,4,1) ~ /[sS]/) f=1 } END { exit !f }' \
        || skip "当前 tar 未保留 setuid 位（无法构造用例）"
    export EVIL_TGZ="$evil" CONFIRM_FLAG="$BATS_TEST_TMPDIR/confirm-setuid.flag"
    rm -f "$CONFIRM_FLAG"
    oc_ask() { printf '%s' "$EVIL_TGZ"; }
    oc_confirm() { : > "$CONFIRM_FLAG"; return 1; }
    run _bk_restore
    [ "$status" -ne 0 ] || { echo "setuid 备份被放行：$output"; return 1; }
    [[ "$output" == *"setuid/setgid"* ]] || { echo "未明确报权限位拒绝：$output"; return 1; }
    [ ! -e "$CONFIRM_FLAG" ] || { echo "校验失败前不应进入确认/解压"; return 1; }

    # sticky 目录（drwxrwxrwt）
    local base2="$BATS_TEST_TMPDIR/bk-sticky" evil2="$BATS_TEST_TMPDIR/evil-sticky.tar.gz"
    mkdir -p "$base2/etc/oneclick/cache"
    printf 'x' > "$base2/etc/oneclick/cache/f"
    chmod 1777 "$base2/etc/oneclick/cache"
    tar -czf "$evil2" -C "$base2" etc/oneclick
    tar -tvzf "$evil2" 2>/dev/null | awk '{ if (substr($0,1,1)=="d" && substr($0,10,1) ~ /[tT]/) f=1 } END { exit !f }' \
        || skip "当前 tar 未保留 sticky 位（无法构造用例）"
    export EVIL_TGZ="$evil2"
    rm -f "$CONFIRM_FLAG"
    run _bk_restore
    [ "$status" -ne 0 ] || { echo "sticky 目录备份被放行：$output"; return 1; }
    [[ "$output" == *"setuid/setgid/sticky"* ]] || { echo "未明确报 sticky 拒绝：$output"; return 1; }
    [ ! -e "$CONFIRM_FLAG" ] || { echo "sticky 校验失败前仍进入确认"; return 1; }
}

@test "backup_restore_accepts_normal_members_and_uses_safe_extract_flags" {
    local base="$BATS_TEST_TMPDIR/bk-ok" good="$BATS_TEST_TMPDIR/good.tar.gz"
    mkdir -p "$base/etc/oneclick"
    printf '{"installed":[],"settings":{}}\n' > "$base/etc/oneclick/db.json"
    chmod 600 "$base/etc/oneclick/db.json"
    tar -czf "$good" -C "$base" etc/oneclick
    export EVIL_TGZ="$good" CONFIRM_FLAG="$BATS_TEST_TMPDIR/confirm-good.flag"
    rm -f "$CONFIRM_FLAG"
    oc_ask() { printf '%s' "$EVIL_TGZ"; }
    oc_confirm() { : > "$CONFIRM_FLAG"; return 1; }
    run _bk_restore
    [ "$status" -eq 0 ] || { echo "正常备份在校验阶段失败：$output"; return 1; }
    [ -e "$CONFIRM_FLAG" ] || { echo "正常备份未进入确认（误拒）"; return 1; }
    [[ "$output" != *"拒绝"* ]] || { echo "正常备份被误报拒绝：$output"; return 1; }
    local body; body="$(declare -f _bk_restore)"
    grep -qF -- '--no-same-owner --no-same-permissions' <<< "$body" || { echo "解压缺安全参数"; return 1; }
    grep -qF -- '_bk_restore_fix_perms' <<< "$body" || { echo "恢复后未收紧权限"; return 1; }
}

@test "backup_restore_fix_perms_restores_strict_modes" {
    local mode_of
    mode_of() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }
    mkdir -p "$OC_ROOT/certs/example.com" "$OC_SUB_DIR"
    printf '{}\n' > "$OC_DB"
    printf 'KEY\n' > "$OC_ROOT/certs/example.com/key.pem"
    printf 'CRT\n' > "$OC_ROOT/certs/example.com/cert.pem"
    printf 'SECRET\n' > "$OC_ROOT/certs/example.com/reality.json"
    chmod 755 "$OC_ROOT" "$OC_ROOT/certs" "$OC_ROOT/certs/example.com" "$OC_SUB_DIR"
    chmod 644 "$OC_DB" "$OC_ROOT/certs/example.com/key.pem" "$OC_ROOT/certs/example.com/reality.json"
    chmod 600 "$OC_ROOT/certs/example.com/cert.pem"
    _bk_restore_fix_perms
    [ "$(mode_of "$OC_ROOT")" = "700" ] || { echo "OC_ROOT 权限：$(mode_of "$OC_ROOT")"; return 1; }
    [ "$(mode_of "$OC_DB")" = "600" ] || { echo "db.json 权限：$(mode_of "$OC_DB")"; return 1; }
    [ "$(mode_of "$OC_ROOT/certs")" = "700" ] || { echo "certs 权限：$(mode_of "$OC_ROOT/certs")"; return 1; }
    [ "$(mode_of "$OC_ROOT/certs/example.com")" = "700" ] || { echo "证书目录权限：$(mode_of "$OC_ROOT/certs/example.com")"; return 1; }
    [ "$(mode_of "$OC_ROOT/certs/example.com/key.pem")" = "600" ] || { echo "key.pem 权限：$(mode_of "$OC_ROOT/certs/example.com/key.pem")"; return 1; }
    [ "$(mode_of "$OC_ROOT/certs/example.com/cert.pem")" = "644" ] || { echo "cert.pem 权限：$(mode_of "$OC_ROOT/certs/example.com/cert.pem")"; return 1; }
    [ "$(mode_of "$OC_ROOT/certs/example.com/reality.json")" = "600" ] || { echo "reality.json 权限：$(mode_of "$OC_ROOT/certs/example.com/reality.json")"; return 1; }
}

# ---------- OC-22 oc_wait_active / LimitNOFILE ----------

@test "oc_wait_active_polls_instead_of_fixed_sleep" {
    local slog="$BATS_TEST_TMPDIR/sleep.log" n=0
    : > "$slog"
    sleep() { printf '%s\n' "$*" >> "$slog"; }
    svc_is_active() { n=$((n + 1)); (( n >= 3 )); }
    oc_wait_active demo
    [ $? -eq 0 ] || { echo "第 3 次轮询已 active，应返回 0"; return 1; }
    [ "$n" -eq 3 ] || { echo "轮询次数 $n（应 3）"; return 1; }
    [ "$(wc -l < "$slog" | tr -d ' ')" -eq 2 ] || { echo "等待次数不对：$(cat "$slog")"; return 1; }
    [ "$(sort -u "$slog")" = "0.1" ] || { echo "轮询间隔应为 0.1s：$(sort -u "$slog")"; return 1; }

    # 已经 active：立即返回，不 sleep
    : > "$slog"; n=0
    svc_is_active() { n=$((n + 1)); return 0; }
    oc_wait_active demo
    [ "$n" -eq 1 ] && [ ! -s "$slog" ] || { echo "已 active 仍 sleep"; return 1; }

    # 始终不 active：tries 次后失败
    : > "$slog"
    svc_is_active() { return 1; }
    run oc_wait_active demo 4
    [ "$status" -ne 0 ] || { echo "始终不 active 却返回成功"; return 1; }
    [ "$(wc -l < "$slog" | tr -d ' ')" -eq 4 ] || { echo "默认重试次数未用满：$(wc -l < "$slog")"; return 1; }

    # sleep 不认小数时退回 1 秒
    : > "$slog"
    sleep() { printf '%s\n' "$*" >> "$slog"; [[ "$1" != "0.1" ]]; }
    run oc_wait_active demo 2
    [ "$status" -ne 0 ]
    [ "$(grep -c '^1$' "$slog")" -eq 2 ] || { echo "小数 sleep 失败未退回 1s：$(cat "$slog")"; return 1; }
}

@test "svc_create_limit_nofile_raised_and_overridable" {
    local body; body="$(declare -f svc_create)"
    [[ "$body" == *'LimitNOFILE=1048576'* ]] || { echo "默认 LimitNOFILE 未提到 1048576"; return 1; }
    [[ "$body" != *'LimitNOFILE=32767'* ]] || { echo "仍是旧的 32767"; return 1; }
    local dir="$BATS_TEST_TMPDIR/units-nofile"
    mkdir -p "$dir"
    export OC_UNIT_DIR="$dir"
    os_service_reload() { :; }
    run svc_create demo "/bin/true" "Demo"
    grep -qx 'LimitNOFILE=1048576' "$dir/demo.service" || { echo "unit 缺新默认值"; return 1; }
    run svc_create demo2 "/bin/true" "Demo2" "LimitNOFILE=65535"
    [ "$(grep -c '^LimitNOFILE=' "$dir/demo2.service")" -eq 1 ] || { echo "覆盖时出现多行 LimitNOFILE"; return 1; }
    grep -qx 'LimitNOFILE=65535' "$dir/demo2.service" || { echo "调用方覆盖值未生效"; return 1; }
}

# ---------- OC-11 proto_common 第一阶段 ----------

@test "proto_common_migrated_across_all_six_protocols" {
    local src="${BATS_TEST_DIRNAME}/../src/proto" k
    for k in anytls hysteria2 snell ss_rust vless_reality mieru; do
        grep -q 'proto_uninstall_std' "$src/$k.sh" || { echo "$k 未迁移 uninstall"; return 1; }
        grep -q 'proto_status_std' "$src/$k.sh" || { echo "$k 未迁移 status"; return 1; }
        grep -qE 'oc_service_cycle|oc_install_start_unit|oc_regen_restart' "$src/$k.sh" || { echo "$k 未迁移服务周期"; return 1; }
        grep -q 'oc_port_negotiate' "$src/$k.sh" || { echo "$k 未迁移端口协商"; return 1; }
    done
    # 安装/重生成路径不再有固定 sleep 1（mieru 启动脚本 heredoc 里的运行期轮询除外）
    for k in anytls hysteria2 snell ss_rust vless_reality; do
        ! grep -q 'sleep 1' "$src/$k.sh" || { echo "$k.sh 仍有固定 sleep 1"; return 1; }
    done
    [ "$(grep -c 'sleep 1' "$src/mieru.sh")" -eq 3 ] || { echo "mieru.sh 的 sleep 1 应只剩启动脚本/等待循环里的 3 处"; return 1; }
}

@test "proto_status_std_covers_four_states_and_running_hook" {
    write_db '{"installed":["snell"],"settings":{},"snell":{"port":"6160"}}'
    svc_status() { printf '%s' "$ST"; }
    systemctl() { printf '4242\n'; }
    ST=active run proto_status_std snell
    [ "$output" = "运行中 pid=4242 port=6160" ] || { echo "active 输出不对：$output"; return 1; }
    ST=failed run proto_status_std snell
    [ "$output" = "已停止（failed）" ] || { echo "failed 输出不对：$output"; return 1; }
    ST=not-found run proto_status_std snell
    [ "$output" = "已停止（unit 缺失）" ] || { echo "not-found 输出不对：$output"; return 1; }
    ST=inactive run proto_status_std snell
    [ "$output" = "已停止" ] || { echo "inactive 输出不对：$output"; return 1; }

    # 库里没记录但 unit 还在：给出真实状态而不是"未安装"
    write_db '{"installed":[],"settings":{}}'
    ST=active run proto_status_std snell
    [ "$output" = "运行中 pid=4242 port=-" ] || { echo "残留服务状态不对：$output"; return 1; }
    ST=not-found run proto_status_std snell
    [ "$output" = "未安装" ] || { echo "未安装状态不对：$output"; return 1; }

    # mieru 的 running 钩子：守护进程在但代理 IDLE
    write_db '{"installed":["mieru"],"settings":{},"mieru":{"port":"2090"}}'
    ST=active
    proxy_idle() { return 1; }
    proxy_up() { return 0; }
    run proto_status_std mieru proxy_idle
    [ "$output" = "已停止（守护进程在但代理未启动）pid=4242 port=2090" ] || { echo "mieru IDLE 输出不对：$output"; return 1; }
    run proto_status_std mieru proxy_up
    [ "$output" = "运行中 pid=4242 port=2090" ] || { echo "mieru RUNNING 输出不对：$output"; return 1; }
}

@test "proto_uninstall_std_removes_units_dir_bin_and_db" {
    write_db '{"installed":["snell"],"settings":{},"snell":{"port":"6160","psk":"x"}}'
    local log="$BATS_TEST_TMPDIR/uninstall.log"; : > "$log"
    export UNLOG="$log"
    oc_require_root() { return 0; }
    oc_confirm() { echo "confirm $1" >> "$UNLOG"; return 0; }
    svc_remove() { echo "remove $1" >> "$UNLOG"; }
    svc_bin_referenced() { return 1; }
    cert_unregister_user() { echo "cert-unreg $1" >> "$UNLOG"; }
    pre_hook() { echo "pre" >> "$UNLOG"; }
    mkdir -p "$OC_ROOT/snell"
    printf x > "$OC_ROOT/snell/conf"
    local bin="$OC_ROOT/snell-server"; printf bin > "$bin"
    run proto_uninstall_std snell "Snell v6" \
        --extra-unit oneclick-snell-extra --pre-rm pre_hook \
        --bins "$bin" --bin-prompt "del bin?" --cert-unregister --done "Snell v6 已卸载"
    [ "$status" -eq 0 ] || { echo "卸载失败：$output"; return 1; }
    [ "$(cat "$log")" = $'confirm 确认卸载 Snell v6（停止服务并删除配置）？\nremove oneclick-snell-extra\nremove oneclick-snell\npre\nconfirm del bin?\ncert-unreg oneclick-snell' ] || {
        echo "执行顺序/钩子不对：$(cat "$log")"; return 1; }
    [ ! -e "$OC_ROOT/snell" ] || { echo "配置目录未删"; return 1; }
    [ ! -e "$bin" ] || { echo "二进制未删"; return 1; }
    db_has snell && { echo "db 未清理"; return 1; }
    db_is_installed snell && { echo "installed 未清理"; return 1; }
    [[ "$output" == *"Snell v6 已卸载"* ]] || { echo "缺完成提示：$output"; return 1; }
}

@test "proto_uninstall_std_keeps_bin_when_referenced_and_honors_cancel" {
    write_db '{"installed":["mieru"],"settings":{},"mieru":{"port":"2090","password":"x"}}'
    local log="$BATS_TEST_TMPDIR/uninstall2.log"; : > "$log"
    export UNLOG="$log"
    oc_require_root() { return 0; }
    svc_remove() { echo "remove $1" >> "$UNLOG"; }
    svc_bin_referenced() { return 0; }
    mkdir -p "$OC_ROOT/mieru"
    local bin="$OC_ROOT/mita"; printf bin > "$bin"
    # 无 --bin-prompt：默认自动删，但被其它 unit 引用时保留
    OC_YES=1 run proto_uninstall_std mieru Mieru --bins "$bin" --bin-warn "被引用，保留"
    [ "$status" -eq 0 ] || { echo "卸载失败：$output"; return 1; }
    [ -f "$bin" ] || { echo "被引用的二进制仍被删"; return 1; }
    [[ "$output" == *"被引用，保留"* ]] || { echo "缺保留提示：$output"; return 1; }
    db_has mieru && { echo "db 未清理"; return 1; }

    # 取消（oc_confirm 默认 n 返回 1）：什么都不动
    write_db '{"installed":["mieru"],"settings":{},"mieru":{"port":"2090","password":"x"}}'
    mkdir -p "$OC_ROOT/mieru"
    oc_confirm() { return 1; }
    : > "$log"
    run proto_uninstall_std mieru Mieru --bins "$bin"
    [ "$status" -eq 0 ] || { echo "取消应正常返回"; return 1; }
    [ ! -s "$log" ] || { echo "取消后仍执行了动作：$(cat "$log")"; return 1; }
    [ -d "$OC_ROOT/mieru" ] && db_has mieru || { echo "取消后状态被改动"; return 1; }

    # 库/unit 都不存在：提示未安装并返回 0
    write_db '{"installed":[],"settings":{}}'
    svc_status() { printf 'not-found'; }
    run proto_uninstall_std mieru Mieru
    [ "$status" -eq 0 ] && [[ "$output" == *"未安装"* ]] || { echo "未安装提示不对：$output"; return 1; }
}

@test "oc_port_negotiate_normalizes_validates_and_checks_occupancy" {
    write_db '{"installed":[],"settings":{}}'
    net_port_random() { printf '34567'; }
    oc_ask() { printf '%s' "$ASK_REPLY"; }
    net_port_in_use() { return 1; }
    ASK_REPLY=08080 run oc_port_negotiate demo tcp --prompt "port"
    [ "$status" -eq 0 ] && [ "$output" = "8080" ] || { echo "前导零未规范化：$output"; return 1; }
    ASK_REPLY=0 run oc_port_negotiate demo tcp --prompt "port"
    [ "$status" -ne 0 ] || { echo "0 端口被接受"; return 1; }
    ASK_REPLY=abc run oc_port_negotiate demo tcp --prompt "port"
    [ "$status" -ne 0 ] || { echo "非数字端口被接受"; return 1; }
    # 双协议：tcp 空闲、udp 占用 → 拒绝并说明 udp
    net_port_in_use() { [[ "$2" == "udp" ]]; }
    ASK_REPLY=8080 run oc_port_negotiate demo tcp,udp --prompt "port"
    [ "$status" -ne 0 ] || { echo "udp 占用未拒绝"; return 1; }
    [[ "$output" == *"8080/udp"* ]] || { echo "未指明 udp 占用：$output"; return 1; }
    # --prefer：--yes 时新装直接用推荐端口；有旧端口时沿用旧端口
    net_port_in_use() { return 1; }
    OC_YES=1 run oc_port_negotiate demo2 tcp --prefer 443 --prompt "443?"
    [ "$status" -eq 0 ] && [ "$output" = "443" ] || { echo "prefer/--yes 未生效：$output"; return 1; }
    write_db '{"installed":[],"settings":{},"snell":{"port":"8080"}}'
    local ilog="$BATS_TEST_TMPDIR/inuse.log"; : > "$ilog"
    net_port_in_use() { printf 'hit\n' >> "$ilog"; return 0; }
    ASK_REPLY=8080 run oc_port_negotiate snell tcp --prompt "port"
    [ "$status" -eq 0 ] && [ "$output" = "8080" ] || { echo "沿用旧端口失败：$output"; return 1; }
    [ ! -s "$ilog" ] || { echo "端口等于旧端口时仍查了占用"; return 1; }
    # --port 指定且被占用：报错（含候选）并返回非零
    net_port_pick() { printf '9091'; }
    OC_ARG_PORT=9090 run oc_port_negotiate snell tcp --prompt "port"
    [ "$status" -ne 0 ] || { echo "--port 占用未拒绝"; return 1; }
    [[ "$output" == *"9091"* ]] || { echo "未给候选端口：$output"; return 1; }
}

@test "oc_service_cycle_orders_start_and_restart_variants" {
    local log="$BATS_TEST_TMPDIR/cycle.log"; : > "$log"
    export CYCLE_LOG="$log"
    svc_enable() { echo "enable $1" >> "$CYCLE_LOG"; }
    svc_stop() { echo "stop $1" >> "$CYCLE_LOG"; }
    svc_start() { echo "start $1" >> "$CYCLE_LOG"; }
    svc_restart() { echo "restart $1" >> "$CYCLE_LOG"; }
    svc_reset_failed() { echo "reset $1" >> "$CYCLE_LOG"; }
    svc_is_active() { echo "active $1" >> "$CYCLE_LOG"; return 0; }
    oc_service_cycle demo start
    [ "$(cat "$log")" = $'enable demo\nstop demo\nstart demo\nactive demo' ] || { echo "install 顺序不对：$(cat "$log")"; return 1; }
    : > "$log"
    oc_service_cycle demo start --reset-failed
    [ "$(cat "$log")" = $'enable demo\nstop demo\nreset demo\nstart demo\nactive demo' ] || { echo "install+reset 顺序不对：$(cat "$log")"; return 1; }
    : > "$log"
    oc_service_cycle demo restart --reset-failed
    [ "$(cat "$log")" = $'enable demo\nreset demo\nrestart demo\nactive demo' ] || { echo "regen 顺序不对：$(cat "$log")"; return 1; }
    # 判活失败时返回非零（调用方据此报错/回滚）
    : > "$log"
    svc_is_active() { return 1; }
    sleep() { :; }
    run oc_service_cycle demo restart
    [ "$status" -ne 0 ] || { echo "判活失败却返回成功"; return 1; }
}

# ===========================================================================
# 2026-12-27 一个月修复回归（OC-17 / OC-21）
# ===========================================================================

# ---------- OC-17 下载 curl 协议限制 + 非 https 镜像告警 ----------

@test "dl_curl_restricts_protocols_and_warns_on_insecure_mirror" {
    local d="$BATS_TEST_TMPDIR/dl17" log="$BATS_TEST_TMPDIR/curl17.log"
    mkdir -p "$d"; : > "$log"
    export CURL_LOG="$log"
    curl() {
        printf '%s\n' "$*" >> "$CURL_LOG"
        local out="" prev=""
        for a in "$@"; do [[ "$prev" == "-o" ]] && out="$a"; prev="$a"; done
        [[ -n "$out" ]] && printf 'payload' > "$out"
        return 0
    }
    write_db '{"installed":[],"settings":{}}'
    run dl_fetch "https://github.com/o/r/releases/download/v1/x.bin" "$d/a.bin"
    [ "$status" -eq 0 ] || { echo "直连下载失败：$output"; return 1; }
    grep -qF -- '--proto =https' "$log" || { echo "缺 --proto '=https'：$(cat "$log")"; return 1; }
    grep -qF -- '--proto-redir =https' "$log" || { echo "缺 --proto-redir '=https'：$(cat "$log")"; return 1; }

    # OC_ALLOW_HTTP=1：显式放开 http/https
    : > "$log"
    OC_ALLOW_HTTP=1 run dl_fetch "http://mirror.example/x.bin" "$d/b.bin"
    [ "$status" -eq 0 ] || { echo "OC_ALLOW_HTTP 放行失败：$output"; return 1; }
    grep -qF -- '--proto =http,https' "$log" || { echo "OC_ALLOW_HTTP 未放开 http：$(cat "$log")"; return 1; }

    # 非 https 镜像前缀：告警 + 仍带协议限制
    : > "$log"
    OC_GH_PROXY="http://mirror.example" run dl_fetch "https://github.com/o/r/releases/download/v1/y.bin" "$d/c.bin"
    [ "$status" -eq 0 ] || { echo "镜像下载流程失败：$output"; return 1; }
    [[ "$output" == *"不是 https://"* ]] || { echo "非 https 镜像未告警：$output"; return 1; }
    grep -qF 'http://mirror.example/https://github.com' "$log" || { echo "镜像前缀未优先请求：$(cat "$log")"; return 1; }
    grep -qF -- '--proto =https' "$log" || { echo "镜像请求缺协议限制：$(cat "$log")"; return 1; }

    # https 镜像不告警
    : > "$log"
    OC_GH_PROXY="https://mirror.example" run dl_fetch "https://github.com/o/r/releases/download/v1/z.bin" "$d/d.bin"
    [ "$status" -eq 0 ] || { echo "https 镜像下载失败：$output"; return 1; }
    [[ "$output" != *"不是 https://"* ]] || { echo "https 镜像被误告警：$output"; return 1; }

    # dl_latest_tag 的镜像/直连 curl 同样受限
    : > "$log"
    OC_GH_PROXY="http://mirror.example" run dl_latest_tag o/r
    [ "$(grep -cF -- '--proto =https' "$log")" -ge 2 ] || { echo "dl_latest_tag 未限制协议：$(cat "$log")"; return 1; }
}

# ---------- OC-21 build.sh 前缀白名单显式化 + .shellcheckrc 分层抑制 ----------

@test "build_prefix_whitelist_and_shellcheckrc_are_explicit" {
    local root="${BATS_TEST_DIRNAME}/.." line
    line="$(grep '^SCAN_PREFIXES=(' "$root/build.sh" || true)"
    [ -n "$line" ] || { echo "build.sh 缺显式前缀白名单 SCAN_PREFIXES"; return 1; }
    local p
    line="${line//[()]/ }"
    for p in oc ocp proto db dl os net cert svc share menu bk cli up reality main; do
        [[ " $line " == *" $p "* ]] || { echo "SCAN_PREFIXES 缺前缀：$p"; return 1; }
    done
    grep -q 'OC_SCAN_PREFIX_RE' "$root/build.sh" || { echo "扫描未使用显式前缀表"; return 1; }
    grep -q '发现未登记前缀的函数' "$root/build.sh" || { echo "缺未登记前缀守卫"; return 1; }
    [ -f "$root/.shellcheckrc" ] || { echo "缺 .shellcheckrc"; return 1; }
    grep -qx 'disable=SC2148' "$root/.shellcheckrc" || { echo "缺 SC2148 分层抑制"; return 1; }
    grep -qx 'disable=SC2016' "$root/.shellcheckrc" || { echo "缺 SC2016 分层抑制"; return 1; }
    ! grep -qE '^[[:space:]]*disable=.*SC2034' "$root/.shellcheckrc" || { echo "SC2034 不该全局抑制（应文件/函数级标注）"; return 1; }
}

# ===========================================================================
# 2026-12-27 一个月修复回归（OC-11 二期：upgrade 模板方法 + install 骨架）
# ===========================================================================

@test "upgrade_flow_rejects_uninstalled_and_reports_latest" {
    oc_require_root() { return 0; }
    os_detect() { OC_ARCH=amd64; }
    write_db '{"installed":[],"settings":{}}'
    run oc_upgrade_flow "demo" --key mieru --title "Mieru" --repo o/r --asset-tpl 'x'
    [ "$status" -ne 0 ] || { echo "未安装应失败"; return 1; }
    [[ "$output" == *"Mieru 未安装"* ]] || { echo "缺未安装提示：$output"; return 1; }

    write_db '{"installed":["mieru"],"settings":{},"mieru":{"port":"2090"}}'
    OC_ARCH=amd64
    svc_is_active() { return 1; }
    oc_bin_version() { printf '1.2.3'; }
    dl_latest_tag() { printf 'v1.2.3'; }
    oc_dl_fetch_extract() { echo SHOULD_NOT_DOWNLOAD >&2; return 1; }
    run oc_upgrade_flow "mita" --key mieru --title "Mieru" --repo enfein/mieru --asset-tpl 'x'
    [ "$status" -eq 0 ] || { echo "已最新应返回 0：$output"; return 1; }
    [[ "$output" == *"已是最新：1.2.3"* ]] || { echo "缺已最新提示：$output"; return 1; }
    [[ "$output" != *"SHOULD_NOT_DOWNLOAD"* ]] || { echo "已最新仍触发下载"; return 1; }
}

@test "upgrade_flow_rolls_back_on_check_failure_and_restores_old_bin" {
    write_db '{"installed":["demo"],"settings":{}}'
    local dir="$BATS_TEST_TMPDIR/updemo"
    local tbin="$dir/tool" log="$BATS_TEST_TMPDIR/updemo.log"
    mkdir -p "$dir"; printf 'OLD' > "$tbin"; chmod 755 "$tbin"; : > "$log"
    export UP_LOG="$log"
    OC_ARCH=amd64
    oc_require_root() { return 0; }
    os_detect() { OC_ARCH=amd64; }
    svc_is_active() { return 0; }
    svc_logs() { echo "logs $1" >> "$UP_LOG"; }
    svc_restart() { echo "restart $1" >> "$UP_LOG"; return 0; }
    sleep() { :; }
    dl_latest_tag() { printf 'v9.9.9'; }
    dl_asset_digest() { printf ''; }
    dl_verify_fetch() { printf 'NEW' > "$2"; return 0; }
    oc_bin_version() {
        case "$(cat "$1" 2>/dev/null)" in OLD) printf '1.0.0' ;; NEW) printf '9.9.9' ;; *) return 1 ;; esac
    }
    db_set() { echo "dbset $*" >> "$UP_LOG"; }
    fake_check() {
        echo "check $1 $2" >> "$UP_LOG"
        echo "simulated check error"
        return 1
    }
    run oc_upgrade_flow "demo" --key demo --title "Demo" --bin "$tbin" --cfg "/tmp/demo.cfg" \
        --repo o/r --asset-tpl 'demo-{ver}.bin' --extract raw --member "" \
        --tmp-prefix oneclick-test-up --check-fn fake_check --db-field ver \
        --ok-msg "Demo 已升级"
    [ "$status" -ne 0 ] || { echo "自检失败应返回非零"; return 1; }
    [ "$(cat "$tbin")" = "OLD" ] || { echo "未回滚旧二进制：$(cat "$tbin")"; return 1; }
    [ -z "$(find "$dir" -name '*.bak.*' -o -name '*.new.*' 2>/dev/null)" ] || { echo "遗留备份/临时文件：$(find "$dir")"; return 1; }
    [[ "$output" == *"已回滚到 1.0.0"* ]] || { echo "缺回滚提示：$output"; return 1; }
    [[ "$output" == *"simulated check error"* ]] || { echo "缺自检诊断输出：$output"; return 1; }
    ! grep -q '^dbset ' "$log" || { echo "自检失败后仍写库：$(cat "$log")"; return 1; }
    grep -q '^restart oneclick-demo$' "$log" || { echo "回滚后未重启旧服务：$(cat "$log")"; return 1; }
    grep -q '^check .* /tmp/demo.cfg$' "$log" || { echo "check-fn 未收到 bin/cfg：$(cat "$log")"; return 1; }
}

@test "upgrade_flow_rolls_back_on_restart_failure" {
    write_db '{"installed":["demo"],"settings":{}}'
    local dir="$BATS_TEST_TMPDIR/updemo2"
    local tbin="$dir/tool" log="$BATS_TEST_TMPDIR/updemo2.log"
    mkdir -p "$dir"; printf 'OLD' > "$tbin"; chmod 755 "$tbin"; : > "$log"
    export UP_LOG="$log"
    OC_ARCH=amd64
    oc_require_root() { return 0; }
    os_detect() { OC_ARCH=amd64; }
    svc_is_active() { return 0; }
    svc_logs() { echo "logs $1" >> "$UP_LOG"; }
    dl_latest_tag() { printf 'v9.9.9'; }
    dl_asset_digest() { printf ''; }
    dl_verify_fetch() { printf 'NEW' > "$2"; return 0; }
    oc_bin_version() {
        case "$(cat "$1" 2>/dev/null)" in OLD) printf '1.0.0' ;; NEW) printf '9.9.9' ;; *) return 1 ;; esac
    }
    # 新版本重启失败；回滚后旧版本重启成功
    oc_upgrade_service_restart() {
        echo "restart $1 $(cat "$tbin" 2>/dev/null)" >> "$UP_LOG"
        [[ "$(cat "$tbin" 2>/dev/null)" == "OLD" ]]
    }
    run oc_upgrade_flow "demo" --key demo --title "Demo" --bin "$tbin" \
        --repo o/r --asset-tpl 'demo-{ver}.bin' --extract raw --member "" \
        --tmp-prefix oneclick-test-up2 --ok-msg "Demo 已升级"
    [ "$status" -ne 0 ] || { echo "重启失败应返回非零"; return 1; }
    [ "$(cat "$tbin")" = "OLD" ] || { echo "重启失败未回滚旧二进制"; return 1; }
    [[ "$output" == *"启动失败，正在回滚"* && "$output" == *"已回滚到 1.0.0"* ]] || { echo "回滚文案不对：$output"; return 1; }
    [ "$(grep -c '^restart ' "$log")" -eq 2 ] || { echo "应先试新版本再回滚重启旧版本：$(cat "$log")"; return 1; }
    [ "$(grep '^restart ' "$log" | sed -n '1p')" = "restart oneclick-demo NEW" ] || { echo "首次重启的不是新版本：$(cat "$log")"; return 1; }
    [ "$(grep '^restart ' "$log" | sed -n '2p')" = "restart oneclick-demo OLD" ] || { echo "回滚后重启的不是旧版本：$(cat "$log")"; return 1; }
}

@test "upgrade_flow_success_commits_sets_db_and_extra_gate_is_active_only" {
    write_db '{"installed":["demo"],"settings":{}}'
    local dir="$BATS_TEST_TMPDIR/updemo3"
    local tbin="$dir/tool" log="$BATS_TEST_TMPDIR/updemo3.log"
    mkdir -p "$dir"; printf 'OLD' > "$tbin"; chmod 755 "$tbin"; : > "$log"
    export UP_LOG="$log"
    OC_ARCH=amd64
    oc_require_root() { return 0; }
    os_detect() { OC_ARCH=amd64; }
    svc_is_active() { return 1; }        # was_active=0
    svc_logs() { echo "logs $1" >> "$UP_LOG"; }
    oc_upgrade_service_restart() { echo "restart $1 $2" >> "$UP_LOG"; return 0; }
    dl_latest_tag() { printf 'v9.9.9'; }
    dl_asset_digest() { printf ''; }
    dl_verify_fetch() { printf 'NEW' > "$2"; return 0; }
    oc_bin_version() {
        case "$(cat "$1" 2>/dev/null)" in OLD) printf '1.0.0' ;; NEW) printf '9.9.9' ;; *) return 1 ;; esac
    }
    db_set() { echo "dbset $*" >> "$UP_LOG"; }
    gate() { echo "gate" >> "$UP_LOG"; return 1; }
    run oc_upgrade_flow "demo" --key demo --title "Demo" --bin "$tbin" \
        --repo o/r --asset-tpl 'demo-{ver}.bin' --extract raw --member "" \
        --tmp-prefix oneclick-test-up3 --db-field ver \
        --extra-gate-fn gate --extra-gate-active-only --ok-msg "Demo 已升级"
    [ "$status" -eq 0 ] || { echo "升级应成功：$output"; return 1; }
    [ "$(cat "$tbin")" = "NEW" ] || { echo "新二进制未落位"; return 1; }
    [ -z "$(find "$dir" -name '*.bak.*' -o -name '*.new.*' 2>/dev/null)" ] || { echo "commit 后遗留备份"; return 1; }
    grep -q '^dbset demo ver 9.9.9$' "$log" || { echo "未写回 db 字段：$(cat "$log")"; return 1; }
    ! grep -q '^gate$' "$log" || { echo "was_active=0 时不该跑 active-only 附加检查"; return 1; }
    [[ "$output" == *"Demo 已升级"* ]] || { echo "缺成功文案：$output"; return 1; }

    # was_active=1 且附加检查失败 → 回滚
    printf 'OLD' > "$tbin"; chmod 755 "$tbin"; : > "$log"
    svc_is_active() { return 0; }
    run oc_upgrade_flow "demo" --key demo --title "Demo" --bin "$tbin" \
        --repo o/r --asset-tpl 'demo-{ver}.bin' --extract raw --member "" \
        --tmp-prefix oneclick-test-up3b --db-field ver \
        --extra-gate-fn gate --extra-gate-active-only --ok-msg "Demo 已升级"
    [ "$status" -ne 0 ] || { echo "附加检查失败应回滚"; return 1; }
    [ "$(cat "$tbin")" = "OLD" ] || { echo "附加检查失败未还原旧版"; return 1; }
    ! grep -q '^dbset ' "$log" || { echo "回滚后仍写库"; return 1; }
    [[ "$output" == *"已回滚到 1.0.0"* ]] || { echo "缺回滚提示：$output"; return 1; }
}

@test "dl_fetch_extract_handles_raw_zip_and_missing_member" {
    local d="$BATS_TEST_TMPDIR/dle" src="$BATS_TEST_TMPDIR/dle_src"
    mkdir -p "$d" "$src"; printf 'BIN' > "$src/payload"
    dl_verify_fetch() { cp -f "$DL_SRC" "$2"; }
    DL_SRC="$src/payload" run oc_dl_fetch_extract "$d/rawbin" "https://x/y" "y" none "" "" raw ""
    [ "$status" -eq 0 ] && [ "$(cat "$d/rawbin")" = "BIN" ] && [ -x "$d/rawbin" ] || { echo "raw 落盘不对：$output"; return 1; }

    dl_unzip() { mkdir -p "$2"; printf 'Z' > "$2/tool"; }
    DL_SRC="$src/payload" run oc_dl_fetch_extract "$d/zipbin" "https://x/y.zip" "y.zip" none "" "" zip tool
    [ "$status" -eq 0 ] && [ "$(cat "$d/zipbin")" = "Z" ] || { echo "zip 提取不对：$output"; return 1; }
    DL_SRC="$src/payload" run oc_dl_fetch_extract "$d/miss" "https://x/y.zip" "y.zip" none "" "" zip no-such-tool
    [ "$status" -ne 0 ] || { echo "缺 member 应失败"; return 1; }
    [[ "$output" == *"未找到 no-such-tool"* ]] || { echo "缺缺失提示：$output"; return 1; }
    [ ! -e "$d/miss" ] || { echo "失败仍落盘"; return 1; }
}

@test "install_guard_dedup_semantics_equivalent_to_old_inline_blocks" {
    # 未装：直接继续
    write_db '{"installed":[],"settings":{}}'
    run oc_install_guard demo Demo
    [ "$status" -eq 0 ] || { echo "未安装应继续"; return 1; }
    # 残留配置（未登记 installed）：警告并覆盖
    write_db '{"installed":[],"settings":{},"demo":{"port":"1"}}'
    run oc_install_guard demo Demo
    [ "$status" -eq 0 ] && [[ "$output" == *"上次未完成的 Demo 安装"* && "$output" == *"本次将覆盖"* ]] || { echo "残留覆盖提示不对：$output"; return 1; }
    # 已安装 + --yes：拒绝（oc_die），自定义文案透传
    write_db '{"installed":["demo"],"settings":{},"demo":{"port":"1"}}'
    oc_die() { echo "DIE: $1"; return 1; }
    OC_YES=1 run oc_install_guard demo Demo --yes-msg "Demo 已安装（--yes 模式不覆盖；请先 --uninstall）"
    [ "$status" -ne 0 ] || { echo "--yes 应拒绝覆盖"; return 1; }
    [[ "$output" == *"--yes 模式不覆盖"* ]] || { echo "--yes 文案未透传：$output"; return 1; }
    # 已安装 + 交互默认 n：取消返回 1；确认返回 0
    OC_YES=0
    oc_confirm() { return 1; }
    run oc_install_guard demo Demo
    [ "$status" -eq 1 ] && [[ "$output" == *"已取消"* ]] || { echo "取消语义不对：$output"; return 1; }
    oc_confirm() { return 0; }
    run oc_install_guard demo Demo
    [ "$status" -eq 0 ] || { echo "确认重装应继续"; return 1; }
}

@test "proto_install_and_upgrade_share_skeletons" {
    local src="${BATS_TEST_DIRNAME}/../src"
    local k common="$src/lib/proto_common.sh"
    for k in anytls hysteria2 mieru snell ss_rust vless_reality; do
        grep -q 'oc_install_guard' "$src/proto/$k.sh" || { echo "$k 未用统一判重骨架"; return 1; }
        grep -q 'db_set_many' "$src/proto/$k.sh" || { echo "$k 未批量落库"; return 1; }
        grep -q 'db_mark_installed' "$src/proto/$k.sh" || { echo "$k 未 mark_installed"; return 1; }
        grep -q 'oc_save_public_ip' "$src/proto/$k.sh" || { echo "$k 未用统一公网 IP 落库"; return 1; }
        grep -q 'oc_dl_fetch_extract' "$src/proto/$k.sh" || { echo "$k 未用统一下载解包入口"; return 1; }
    done
    for fn in oc_install_guard oc_install_cert_ensure oc_install_start_unit oc_dl_fetch_extract \
              oc_upgrade_flow oc_arch_require oc_regen_begin oc_regen_restart oc_commit_secret \
              oc_server_ip oc_server_host oc_tls_insecure oc_save_public_ip oc_check_singbox_config \
              oc_check_xray_config oc_check_bin_version; do
        grep -q "^${fn}()" "$common" || { echo "proto_common 缺 $fn"; return 1; }
    done
    # 各协议私有 *_ip/_host/_insecure 重复实现已收敛到 proto_common
    ! grep -q 'ocp_.*_ip()' "$src"/proto/*.sh || { echo "proto 仍有重复的 *_ip 实现"; return 1; }
    ! grep -q 'ocp_.*_insecure()' "$src"/proto/*.sh || { echo "proto 仍有重复的 *_insecure 实现"; return 1; }
    # 6 协议目录净减目标（周修复基线 4767 行 → 目标 ≤3500，本次实际 3267）
    local lines; lines="$(cat "$src"/proto/*.sh | wc -l | tr -d ' ')"
    [ "$lines" -le 3500 ] || { echo "proto 目录仍有 ${lines} 行（目标 ≤3500）"; return 1; }
}

@test "ci_pins_toolchain_and_runs_container_smoke" {
    local root="${BATS_TEST_DIRNAME}/.."
    local wf="$root/.github/workflows/build.yml"
    grep -q 'SHELLCHECK_VERSION: "v0.12.0"' "$wf" || { echo "workflow 未钉 shellcheck 版本"; return 1; }
    grep -q 'SHELLCHECK_SHA256: "' "$wf" || { echo "workflow 缺 shellcheck 校验和"; return 1; }
    grep -q 'BATS_VERSION: "1.14.0"' "$wf" || { echo "workflow 未钉 bats 版本"; return 1; }
    grep -q 'BATS_SHA256: "' "$wf" || { echo "workflow 缺 bats 校验和"; return 1; }
    # action 必须钉 commit SHA（40 位十六进制），不能用可移动 tag
    grep -qE 'uses: actions/checkout@[0-9a-f]{40}' "$wf" || { echo "actions/checkout 未钉 SHA"; return 1; }
    ! grep -qE 'uses: actions/[a-z-]+@v[0-9]' "$wf" || { echo "仍有 action 按 tag 引用"; return 1; }
    # 容器冒烟矩阵：Debian 12/13 + Ubuntu 22.04 + Rocky Linux 9（RHEL 系），跑 --version/--help/--status json + bats
    grep -q 'debian:12' "$wf" && grep -q 'debian:13' "$wf" && grep -q 'ubuntu:22.04' "$wf" && grep -q 'rockylinux:9' "$wf" || { echo "缺容器冒烟镜像矩阵"; return 1; }
    # 构建任务必须校验已提交 dist 的 Ed25519 签名
    grep -q 'Verify dist signature' "$wf" || { echo "build.yml 缺 dist 签名校验步骤"; return 1; }
    grep -q 'pkeyutl -verify' "$wf" || { echo "build.yml 未调用 openssl 验签"; return 1; }
    grep -q 'container-smoke.sh' "$wf" || { echo "workflow 未调用 container-smoke.sh"; return 1; }
    [ -f "$root/tools/container-smoke.sh" ] || { echo "缺 tools/container-smoke.sh"; return 1; }
    grep -q 'status --format json' "$root/tools/container-smoke.sh" || { echo "容器冒烟缺 --status --format json"; return 1; }
    # oc_self_install 的提示走 stderr，避免污染 --status --format json 的 stdout
    local body; body="$(declare -f oc_self_install)"
    grep -q '已安装命令.*>&2' <<< "$body" || { echo "oc_self_install 提示未走 stderr"; return 1; }
}

# ---------- OC-04 自更新 Ed25519 签名（fail-closed） ----------

_oc_update_openssl3() {
    command -v openssl >/dev/null 2>&1 || return 1
    openssl genpkey -algorithm ED25519 -out "$BATS_TEST_TMPDIR/.oc-probe.key" >/dev/null 2>&1
}

_oc_update_sha256() {
    (sha256sum "$1" 2>/dev/null || shasum -a 256 "$1") | awk '{print $1}'
}

_oc_update_sign_fixture() {
    local base="$1" key="$2" hex
    hex="$(_oc_update_sha256 "$base/feed/oneclick.sh")"
    printf '%s  oneclick.sh\n' "$hex" > "$base/feed/oneclick.sh.sha256"
    openssl pkeyutl -sign -rawin -inkey "$key" -in "$base/feed/oneclick.sh" -out "$base/feed/oneclick.sh.sig"
}

_oc_update_fixture() {
    local base="$BATS_TEST_TMPDIR/$1"
    mkdir -p "$base/feed" "$base/bin" "$base/root"
    openssl genpkey -algorithm ED25519 -out "$base/key.pem" >/dev/null 2>&1
    openssl pkey -in "$base/key.pem" -pubout -out "$base/pub.pem" >/dev/null 2>&1
    cat > "$base/feed/oneclick.sh" <<'EOS'
#!/usr/bin/env bash
OC_VERSION="99.0.0"
OC_PROTOS=()
oc_self_update() { :; }
printf 'UPDATED\n'
main() { :; }
main "$@"
EOS
    _oc_update_sign_fixture "$base" "$base/key.pem"
    cat > "$base/bin/curl" <<'EOC'
#!/usr/bin/env bash
out=""; url=""
while (( $# )); do
    case "$1" in
        -o) out="$2"; shift 2 ;;
        --proto|--proto-redir|--connect-timeout|--max-time) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
case "$url" in
    "$FAKE_BASE") src="$FAKE_FEED/oneclick.sh" ;;
    "$FAKE_BASE.sha256") src="$FAKE_FEED/oneclick.sh.sha256" ;;
    "$FAKE_BASE.sig") src="$FAKE_FEED/oneclick.sh.sig" ;;
    *) exit 22 ;;
esac
[[ -f "$src" ]] || exit 22
cp "$src" "$out"
EOC
    chmod +x "$base/bin/curl"
    # 从 dist 剥掉 main 与版本守卫，作为可被自更新原子替换的临时脚本（BASH_SOURCE[0]）
    awk 'BEGIN{del=0} {lines[NR]=$0} END{
        for (i=NR; i>=1; i--) if (lines[i] ~ /^main "\$@"$/) { del=i; break }
        for (i=1; i<=NR; i++) if (i != del) print lines[i]
    }' "${BATS_TEST_DIRNAME}/../dist/oneclick.sh" > "$base/lib.sh"
}

_oc_run_self_update() {
    local base="$1"
    run env PATH="$base/bin:$PATH" FAKE_FEED="$base/feed" FAKE_BASE="https://example.test/dist/oneclick.sh" \
        OC_TESTING=1 OC_TEST_ONLY_UPDATE_PUBKEY_FILE="$base/pub.pem" OC_UPDATE_FORCE=1 \
        OC_UPDATE_URL="https://example.test/dist/oneclick.sh" OC_ROOT="$base/root" \
        OC_NO_UPDATE=0 OC_JUST_UPDATED=0 OC_ENTRY="$base/root/bin/oneclick" \
        bash -c 'source "$1"; oc_self_update' _ "$base/lib.sh"
}

@test "self_update_applies_signed_update_with_test_pubkey" {
    _oc_update_openssl3 || skip "openssl 不支持 Ed25519"
    _oc_update_fixture ok
    local base="$BATS_TEST_TMPDIR/ok"
    _oc_run_self_update "$base"
    [ "$status" -eq 0 ] || { echo "自更新失败：$output"; return 1; }
    [[ "$output" == *"UPDATED"* ]] || { echo "未执行新版本：$output"; return 1; }
    grep -q '^OC_VERSION="99.0.0"$' "$base/lib.sh" || { echo "脚本未替换为已签名版本"; return 1; }
}

@test "self_update_rejects_hash_mismatch_without_executing" {
    _oc_update_openssl3 || skip "openssl 不支持 Ed25519"
    _oc_update_fixture badhash
    local base="$BATS_TEST_TMPDIR/badhash"
    printf '\n# tampered\n' >> "$base/feed/oneclick.sh"
    local before; before="$(sha256sum "$base/lib.sh" 2>/dev/null || shasum -a 256 "$base/lib.sh")"
    _oc_run_self_update "$base"
    [ "$status" -eq 0 ]
    [[ "$output" == *"SHA256 校验失败"* ]] || { echo "未报哈希校验失败：$output"; return 1; }
    [ "$before" = "$(sha256sum "$base/lib.sh" 2>/dev/null || shasum -a 256 "$base/lib.sh")" ] || { echo "哈希不符仍替换了脚本"; return 1; }
    [[ "$output" != *"UPDATED"* ]] || { echo "哈希不符却执行了新脚本"; return 1; }
}

@test "self_update_rejects_bad_signature_even_when_sha_matches" {
    _oc_update_openssl3 || skip "openssl 不支持 Ed25519"
    _oc_update_fixture badsig
    local base="$BATS_TEST_TMPDIR/badsig"
    printf '\n# tampered after signing\n' >> "$base/feed/oneclick.sh"
    local hex; hex="$(_oc_update_sha256 "$base/feed/oneclick.sh")"
    printf '%s  oneclick.sh\n' "$hex" > "$base/feed/oneclick.sh.sha256"
    _oc_run_self_update "$base"
    [ "$status" -eq 0 ]
    [[ "$output" == *"签名校验失败"* ]] || { echo "未报签名校验失败：$output"; return 1; }
    grep -q '^OC_VERSION="1\.' "$base/lib.sh" || { echo "签名无效仍替换了脚本"; return 1; }
    [[ "$output" != *"UPDATED"* ]] || { echo "签名无效却执行了新脚本"; return 1; }
}

@test "self_update_rejects_missing_sig_or_sha256" {
    _oc_update_openssl3 || skip "openssl 不支持 Ed25519"
    _oc_update_fixture missing
    local base="$BATS_TEST_TMPDIR/missing"
    rm -f "$base/feed/oneclick.sh.sig"
    _oc_run_self_update "$base"
    [ "$status" -eq 0 ]
    [[ "$output" == *"缺少签名文件"* ]] || { echo "缺签名未拒绝：$output"; return 1; }
    # 重新生成签名，再删 sha256
    _oc_update_sign_fixture "$base" "$base/key.pem"
    rm -f "$base/feed/oneclick.sh.sha256"
    _oc_run_self_update "$base"
    [ "$status" -eq 0 ]
    [[ "$output" == *"缺少校验文件"* ]] || { echo "缺 sha256 未拒绝：$output"; return 1; }
    [[ "$output" != *"UPDATED"* ]] || { echo "缺校验文件却执行了新脚本"; return 1; }
}

@test "self_update_refuses_when_openssl_missing" {
    _oc_update_openssl3 || skip "openssl 不支持 Ed25519"
    _oc_update_fixture noossl
    local base="$BATS_TEST_TMPDIR/noossl" bash_bin c
    bash_bin="$(command -v bash)"
    mkdir -p "$base/restr"
    # 受限 PATH：只放自更新前几步需要的命令，故意不放 openssl
    for c in env mktemp sed head bash rm cp; do
        ln -s "$(command -v "$c")" "$base/restr/$c"
    done
    cp "$base/bin/curl" "$base/restr/curl"
    [ ! -e "$base/restr/openssl" ] || { echo "测试环境错误：受限 PATH 含 openssl"; return 1; }
    run env PATH="$base/restr" FAKE_FEED="$base/feed" FAKE_BASE="https://example.test/dist/oneclick.sh" \
        OC_TESTING=1 OC_TEST_ONLY_UPDATE_PUBKEY_FILE="$base/pub.pem" OC_UPDATE_FORCE=1 \
        OC_UPDATE_URL="https://example.test/dist/oneclick.sh" OC_ROOT="$base/root" \
        OC_NO_UPDATE=0 OC_JUST_UPDATED=0 OC_ENTRY="$base/root/bin/oneclick" \
        "$bash_bin" -c 'source "$1"; oc_self_update' _ "$base/lib.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"openssl"* ]] || { echo "缺 openssl 未给出告警：$output"; return 1; }
    [[ "$output" != *"UPDATED"* ]] || { echo "缺 openssl 却执行了新脚本"; return 1; }
}

@test "dist_sig_sidecar_verifies_with_embedded_pubkey" {
    local dist="${BATS_TEST_DIRNAME}/../dist"
    [ "$(wc -c < "$dist/oneclick.sh.sig" | tr -d ' ')" = "64" ] || { echo "缺少 64 字节 dist/oneclick.sh.sig"; return 1; }
    _oc_update_openssl3 || skip "openssl 不支持 Ed25519"
    local pub="$BATS_TEST_TMPDIR/embedded-pub.pem"
    awk '/^-----BEGIN PUBLIC KEY-----$/{on=1} on{print} /^-----END PUBLIC KEY-----$/{exit}' \
        "${BATS_TEST_DIRNAME}/../src/00-header.sh" > "$pub"
    [ -s "$pub" ] || { echo "src/00-header.sh 缺内嵌公钥"; return 1; }
    run openssl pkeyutl -verify -pubin -inkey "$pub" -rawin -in "$dist/oneclick.sh" -sigfile "$dist/oneclick.sh.sig"
    [ "$status" -eq 0 ] || { echo "dist 签名与内嵌公钥不匹配：$output"; return 1; }
    # 篡改一个字节后验签必须失败
    cp "$dist/oneclick.sh" "$BATS_TEST_TMPDIR/tampered.sh"
    printf '\n# x\n' >> "$BATS_TEST_TMPDIR/tampered.sh"
    run openssl pkeyutl -verify -pubin -inkey "$pub" -rawin -in "$BATS_TEST_TMPDIR/tampered.sh" -sigfile "$dist/oneclick.sh.sig"
    [ "$status" -ne 0 ] || { echo "篡改后的脚本仍验签通过"; return 1; }
}

@test "release_workflow_pins_actions_and_requires_signing_secret" {
    local wf="${BATS_TEST_DIRNAME}/../.github/workflows/release.yml"
    [ -f "$wf" ] || { echo "缺 release.yml"; return 1; }
    grep -qE 'uses: actions/checkout@[0-9a-f]{40}' "$wf" || { echo "release.yml 未钉 actions/checkout SHA"; return 1; }
    ! grep -qE 'uses: actions/[a-z-]+@v[0-9]' "$wf" || { echo "release.yml 仍有 tag 引用"; return 1; }
    grep -q 'secrets.ONECLICK_SIGNING_KEY' "$wf" || { echo "release.yml 未读取签名 secret"; return 1; }
    grep -q 'oneclick.sh.sig' "$wf" || { echo "release.yml 未发布签名附件"; return 1; }
    grep -q 'v\*' "$wf" || { echo "release.yml 缺 v* tag 触发"; return 1; }
    grep -q 'permissions:' "$wf" && grep -q 'contents: write' "$wf" || { echo "release.yml 缺最小 contents: write"; return 1; }
}
