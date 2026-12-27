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

ocp_mieru_dir() { oc_proto_dir mieru; }

ocp_mieru_cfg() { printf '%s/server_config.json' "$(oc_proto_dir mieru)"; }

# 客户端配置模板：官方客户端「导入 JSON」用（mierus:// 链接不带 socks5Port，
# 全新设备直接导入会失败，所以额外落一份完整 template）
ocp_mieru_client_cfg() { printf '%s/client.json' "$(oc_proto_dir mieru)"; }

ocp_mieru_bin() { printf '%s/mita' "${OC_BIN_DIR}"; }

# 启动脚本：mita run 会读已保存的配置并把代理拉起来（有配置即 RUNNING，配置空/非法则
# 停在 IDLE），所以正常路径不需要额外动作；这段脚本作为「配置写坏时立刻暴露」的兜底，
# 由 ExecStartPost 调用：已 RUNNING 直接 exit 0，仍是 IDLE 就补一次 start，30 秒不到
# RUNNING 就 exit 1，好让 systemd 把服务标成 failed 而不是静默空转。
ocp_mieru_start_script() { printf '%s/start-proxy.sh' "$(oc_proto_dir mieru)"; }

ocp_mieru_name() { printf '%s' "${OC_PROTO_TITLE[mieru]:-Mieru}"; }

# 端口校验统一委托 lib/net.sh 的 _net_port_num（唯一权威实现，含去前导零）
ocp_mieru_port_ok() { _net_port_num "${1:-}" >/dev/null; }

# 渲染/重生成前统一校验密码字符集（OC-05）：Clash/Loon 里裸插进双引号字段
ocp_mieru_creds_ok() { oc_cred_ok mieru password "$(db_get mieru password "")"; }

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
    local ver="${OC_MIERU_VER}" arch asset
    arch="$(ocp_mieru_arch)" || return 1
    asset="mita_${ver}_linux_${arch}.tar.gz"
    oc_dl_fetch_extract "$(ocp_mieru_bin)" \
        "https://github.com/enfein/mieru/releases/download/v${ver}/${asset}" \
        "$asset" none "${OC_MIERU_SHA256[$asset]:-}" \
        "$(dl_asset_digest enfein/mieru "v${ver}" "$asset")" \
        tar mita oneclick-mita-dl "压缩包内未找到 mita 可执行文件"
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
    oc_commit_secret "$tmp" "$cfg" --keep-same || return 1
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
    oc_commit_secret "$tmp" "$cfg" || return 1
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
    local unit port pw user="oneclick" have arch dir host
    oc_require_root
    [[ -n "${OC_ARCH:-}" ]] || os_detect
    oc_install_guard mieru Mieru --yes-msg "Mieru 已安装；非交互模式不覆盖，请先卸载后重装" || return 0
    # 1. 端口（先判占用再下载）：统一走 oc_port_negotiate（OC-11）
    port="$(oc_port_negotiate mieru tcp --prompt "Mieru 监听端口")" || oc_die "Mieru 端口协商失败，安装已中止"
    # 2. 架构（mita 只有 amd64 / arm64 两套 linux 构建）
    oc_arch_require "amd64 arm64" "Mieru 不支持当前架构：${OC_ARCH:-未知}（mita 仅提供 linux amd64/arm64）"
    arch="$(ocp_mieru_arch)"
    os_dep_install base || oc_die "基础依赖安装失败，无法继续"
    # 3. 二进制
    have="$(ocp_mieru_bin_version || true)"
    if [[ "$have" == "$OC_MIERU_VER" ]]; then
        oc_ok "复用已安装的 mita ${have}：$(ocp_mieru_bin)"
    else
        oc_info "下载 mita ${OC_MIERU_VER}（enfein/mieru，linux-${arch}）..."
        ocp_mieru_fetch || oc_die "mita 下载失败；请检查网络或设置 GitHub 镜像后重试（也可手动放二进制到 $(ocp_mieru_bin)）"
        have="$(ocp_mieru_bin_version || true)"
        [[ -n "$have" ]] || oc_die "mita 已落盘但无法执行（架构不匹配或缺少依赖），请检查 $(ocp_mieru_bin)"
        oc_ok "mita 已安装：$(ocp_mieru_bin)（${have}）"
    fi
    # 4. 凭据（密码上限 64 字节；hex 32 字符最稳，且不用再做 URL 编码）
    pw="$(os_random_hex 16)"
    [[ -n "$pw" ]] || oc_die "随机密码生成失败"
    # 5. 配置、启动脚本、unit
    dir="$(ocp_mieru_dir)"
    ocp_mieru_write_config "$port" "$pw" "$user" || oc_die "写入配置失败：$(ocp_mieru_cfg)"
    ocp_mieru_write_start_script || oc_die "写入启动脚本失败：$(ocp_mieru_start_script)"
    oc_ok "配置已写入：$(ocp_mieru_cfg)"
    unit="$(oc_unit_name mieru)"; ocp_mieru_write_unit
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
    oc_save_public_ip
    # 客户端模板（拿不到公网 IP 就不写，稍后 regen 会补）
    host="$(oc_server_ip)"
    if [[ -n "$host" ]]; then
        ocp_mieru_write_client_config "$host" "$port" "$pw" "$user" "oneclick" >/dev/null 2>&1 || true
    fi
    # 7. 收尾
    oc_ok "Mieru 安装完成"
    if [[ "${OC_YES:-0}" == "1" ]]; then proto_mieru_link; return 0; fi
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
# 渲染公共装载（OC-11 二期）：凭据校验 + 节点字段载入 N_* 全局
# 用法：ocp_mieru_load host|ip
ocp_mieru_load() {
    N_USER="$(db_get mieru username oneclick)"
    N_PW="$(db_get mieru password "")"; N_PORT="$(db_get mieru port "")"
    [[ -n "$N_PW" && -n "$N_PORT" ]] || return 1
    ocp_mieru_creds_ok || return 1
    N_NAME="$(ocp_mieru_name)"
    if [[ "${1:-ip}" == "host" ]]; then
        N_HOST="$(oc_server_host)" || return 1
    else
        N_HOST="$(oc_server_ip)"; [[ -n "$N_HOST" ]] || return 1
    fi
}

proto_mieru_link() {
    # 参数顺序与官方文档示例一致，且不加 #fragment（官方解析器只按 query 取值，profile 就是节点名）
    ocp_mieru_load host || return 1
    printf 'mierus://%s:%s@%s?mtu=1400&multiplexing=MULTIPLEXING_LOW&port=%s&profile=%s&protocol=TCP\n' \
        "$(ocp_mieru_pct "$N_USER")" "$(ocp_mieru_pct "$N_PW")" "$N_HOST" "$N_PORT" "$N_NAME"
}

proto_mieru_regen() {
    local unit port pw user host
    oc_regen_begin mieru Mieru || return 1
    port="$(db_get mieru port "")"; pw="$(db_get mieru password "")"
    user="$(db_get mieru username oneclick)"
    # regen 是可恢复操作：预期失败一律 oc_err + return 1，让菜单/CLI 拿到退出码
    ocp_mieru_port_ok "$port" || { oc_err "数据库中的端口无效：${port:-空}"; return 1; }
    port=$((10#$port))
    ocp_mieru_creds_ok || { oc_err "数据库中的密码不合法，请重新安装或换凭据"; return 1; }
    [[ ${#pw} -le 64 ]] || { oc_err "密码超过 64 字节上限，请换一个更短的凭据"; return 1; }

    ocp_mieru_write_config "$port" "$pw" "$user" || { oc_err "写入配置失败：$(ocp_mieru_cfg)"; return 1; }
    unit="$(oc_unit_name mieru)"
    ocp_mieru_write_start_script || { oc_err "写入启动脚本失败"; return 1; }
    ocp_mieru_write_unit
    # 配置变了必须重启：mita 只在 start 时读配置，restart 会重新跑 ExecStartPost，
    # 由它把代理拉回 RUNNING；--reset-failed 先清启动限流计数。
    if ! oc_service_cycle "$unit" restart --reset-failed; then
        oc_err "重启后 mita 守护进程未运行，最近日志："; svc_logs "$unit" 30; return 1
    fi
    if ! ocp_mieru_wait_running 30; then
        oc_err "重启后代理未进入 RUNNING，最近日志："; svc_logs "$unit" 30; return 1
    fi
    # 客户端模板跟着刷新（端口/密码可能变了）
    host="$(oc_server_ip)"
    if [[ -n "$host" ]]; then
        ocp_mieru_write_client_config "$host" "$port" "$pw" "$user" "oneclick" >/dev/null 2>&1 || true
    fi
    oc_ok "配置已重生成并重启：$(ocp_mieru_cfg)"
}

# mihomo 自 v1.19.0 起支持 mieru 出站（字段名以 mihomo 文档 Wiki 为准）
proto_mieru_clash() {
    ocp_mieru_load ip || return 1
    printf '  - name: "%s"\n' "$N_NAME"
    printf '    type: mieru\n'
    printf '    server: "%s"\n' "$N_HOST"
    printf '    port: %s\n' "$N_PORT"
    printf '    transport: TCP\n'
    printf '    username: "%s"\n' "$N_USER"
    printf '    password: "%s"\n' "$N_PW"
    printf '    multiplexing: MULTIPLEXING_LOW\n'
}

# Surge 没有 Mieru 协议（手册 policies 清单里没有该项），聚合渲染侧静默跳过
proto_mieru_surge() {
    _share_unsup "Surge 不支持 Mieru 协议；该节点请用官方客户端 / mihomo"
    return 2
}

# sing-box 没有 Mieru 出站类型
proto_mieru_singbox() {
    _share_unsup "sing-box 不支持 Mieru 协议；该节点请用官方客户端 / mihomo"
    return 2
}

# Loon 3.5.4 起支持 Mieru（官方文档 docs/Node：「Loon 使用 Mieru 的 TCP 传输」）：
#   名称 = mieru,服务器,端口,"用户名","密码"
# 服务器填 mita 的 TCP 监听地址。udp=true 表示业务 UDP 数据报也走这条 TCP 转发，
# 与 mihomo 侧的 multiplexing 是同一个能力（mita 把 UDP 复用在 TCP 流里）。
proto_mieru_loon() {
    ocp_mieru_load ip || return 1
    printf '%s = mieru,%s,%s,"%s","%s",udp=true\n' "$(oc_loon_name mieru)" "$N_HOST" "$N_PORT" "$N_USER" "$N_PW"
}

# 升级 mita（模板方法见 oc_upgrade_flow）。两道关卡：新二进制能否执行；
# 重启后守护进程存活且代理回到 RUNNING（仅升级前在运行时检查）。
ocp_mieru_upgrade_running() { ocp_mieru_wait_running 20; }

ocp_mieru_static_sha() { printf '%s' "${OC_MIERU_SHA256[$1]:-}"; }

proto_mieru_upgrade() {
    oc_upgrade_flow "mita" \
        --key mieru --title "Mieru" --bin "$(ocp_mieru_bin)" \
        --repo enfein/mieru --pre-fn ocp_mieru_reset_failed \
        --arch-fn ocp_mieru_arch --arch-err "当前架构 ${OC_ARCH} 无 mita 构建" \
        --asset-tpl 'mita_{ver}_linux_{arch}.tar.gz' \
        --style none --extract tar --member mita --tmp-prefix oneclick-mita-up \
        --missing-err "压缩包内未找到 mita 可执行文件" \
        --static-fn ocp_mieru_static_sha --check-fn oc_check_bin_version \
        --extra-gate-fn ocp_mieru_upgrade_running --extra-gate-active-only \
        --report mita --ok-msg "Mieru 内核已升级并重启" --db-field ver
}
