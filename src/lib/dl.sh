#!/usr/bin/env bash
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

# dl_ensure_xz —— .tar.xz 解压需要 xz（os_dep_install 的 base 里没有），按发行族补装
dl_ensure_xz() {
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
