#!/usr/bin/env bash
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
        # 提示走 stderr：--status --format json 等 CLI 的 stdout 必须保持纯数据（OC-19 容器冒烟发现）
        oc_ok "已安装命令：$OC_ENTRY（简写 oc）" >&2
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
#
# OC-04 完整性门（fail-closed）：下载的脚本会以 root exec，必须同时满足
#   1) 内嵌 OC_VERSION 比本地新；2) `$url.sha256` 校验匹配；3) `$url.sig` 对脚本原始
#   字节的 Ed25519 签名用内嵌公钥（oc_signing_pubkey_pem）验签通过；4) 结构哨兵完整。
# 缺失 SHA256/SIG、哈希不符、签名无效或系统没有 openssl 时告警并放弃本次更新，
# 绝不执行下载内容；没有“仅结构哨兵”的降级路径，也没有跳过验签的开关。
# 测试通过 OC_TESTING=1 + OC_TEST_ONLY_UPDATE_PUBKEY_FILE 用临时公钥，生产不读该变量。
oc_self_update_sig_verify() {
    local file="$1" sig="$2" pub="$3"
    [[ -s "$file" && -s "$sig" && -s "$pub" ]] || return 1
    command -v openssl >/dev/null 2>&1 || return 1
    openssl pkeyutl -verify -pubin -inkey "$pub" -rawin -in "$file" -sigfile "$sig" >/dev/null 2>&1
}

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
    local url="${OC_UPDATE_URL:-}" tmpd tmp ver src target dir newf
    local sha_file sig_file pub_file want_sha got_sha
    local -a urls=()
    [[ -n "$url" ]] || return 0
    command -v curl >/dev/null 2>&1 || return 0
    tmpd="$(mktemp -d 2>/dev/null)" || return 0
    tmp="$tmpd/oneclick.sh"
    sha_file="$tmpd/oneclick.sh.sha256"
    sig_file="$tmpd/oneclick.sh.sig"
    pub_file="$tmpd/signing-pub.pem"
    urls=("$url")
    # 自更新下载的是要 exec 成 root 的 shell 脚本，默认只认官方直连。
    # 用户为装内核设的 gh_proxy 不应把 root 代码执行权交给第三方镜像——
    # 需要走镜像时显式设 OC_UPDATE_MIRROR=1。校验文件（.sha256/.sig）始终从
    # 官方 $url 取，绝不跟着镜像走。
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
    ((ok)) || { rm -rf "$tmpd"; return 0; }
    ver="$(sed -n 's/^OC_VERSION="\([0-9][0-9.]*\)"$/\1/p' "$tmp" | head -1)"
    if [[ -z "$ver" ]] || ! oc_version_gt "$ver" "$OC_VERSION"; then
        rm -rf "$tmpd"; return 0
    fi
    bash -n "$tmp" 2>/dev/null || { rm -rf "$tmpd"; return 0; }
    # 完整性校验（fail-closed）：哈希与 Ed25519 签名缺一不可，验签依赖 openssl。
    if ! command -v openssl >/dev/null 2>&1; then
        oc_warn "自更新需要 openssl 校验签名，但系统未找到 openssl，已放弃本次更新"
        rm -rf "$tmpd"; return 0
    fi
    if ! curl -fsSL "${cproto[@]}" --connect-timeout 3 --max-time 8 -o "$sha_file" "$url.sha256" 2>/dev/null \
        || [[ ! -s "$sha_file" ]]; then
        oc_warn "自更新缺少校验文件（$url.sha256），已放弃本次更新"
        rm -rf "$tmpd"; return 0
    fi
    want_sha="$(awk 'NF {print $1; exit}' "$sha_file" 2>/dev/null)"
    if [[ ! "$want_sha" =~ ^[0-9a-fA-F]{64}$ ]]; then
        oc_warn "自更新 SHA256 校验文件格式异常，已放弃本次更新"
        rm -rf "$tmpd"; return 0
    fi
    got_sha="$( (sha256sum "$tmp" 2>/dev/null || shasum -a 256 "$tmp" 2>/dev/null) | awk '{print $1}')"
    if [[ "${got_sha,,}" != "${want_sha,,}" ]]; then
        oc_warn "自更新 SHA256 校验失败（哈希不符），已放弃本次更新"
        rm -rf "$tmpd"; return 0
    fi
    if ! curl -fsSL "${cproto[@]}" --connect-timeout 3 --max-time 8 -o "$sig_file" "$url.sig" 2>/dev/null \
        || [[ ! -s "$sig_file" ]]; then
        oc_warn "自更新缺少签名文件（$url.sig），已放弃本次更新"
        rm -rf "$tmpd"; return 0
    fi
    if [[ "${OC_TESTING:-0}" == "1" && -n "${OC_TEST_ONLY_UPDATE_PUBKEY_FILE:-}" ]]; then
        # 仅测试：用临时公钥文件验证测试签名；生产环境永不读该变量，固定用内嵌公钥。
        if [[ ! -s "$OC_TEST_ONLY_UPDATE_PUBKEY_FILE" ]]; then
            oc_warn "自更新测试公钥文件不可读，已放弃本次更新"
            rm -rf "$tmpd"; return 0
        fi
        cat "$OC_TEST_ONLY_UPDATE_PUBKEY_FILE" > "$pub_file"
    else
        oc_signing_pubkey_pem > "$pub_file"
    fi
    if ! oc_self_update_sig_verify "$tmp" "$sig_file" "$pub_file"; then
        oc_warn "自更新签名校验失败（key ${OC_SIGNING_KEY_ID:-unknown}），已放弃本次更新"
        rm -rf "$tmpd"; return 0
    fi
    # 哈希与签名都通过后再做结构哨兵（防完整产物缺段），不再作为降级替代。
    if ! grep -q '^OC_PROTOS=(' "$tmp" 2>/dev/null \
        || ! grep -q '^main "\$@"$' "$tmp" 2>/dev/null \
        || ! grep -q '^oc_self_update()' "$tmp" 2>/dev/null; then
        oc_warn "自更新内容结构异常（缺少脚本标志段），已放弃本次更新"
        rm -rf "$tmpd"; return 0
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
        rm -f "$newf"
        rm -rf "$tmpd"
        # 直接用新版本重启当前进程；OC_JUST_UPDATED 防止重复检查形成环路
        if [[ -x "$target" ]]; then
            OC_JUST_UPDATED=1
            export OC_JUST_UPDATED
            exec "$target" "${OC_ARGV[@]}"
        fi
        return 0
    fi
    rm -f "$newf"
    rm -rf "$tmpd"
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
