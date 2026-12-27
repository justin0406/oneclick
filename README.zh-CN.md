[English](README.md) | **简体中文**

# OneClick

**一键多协议代理安装器** — 一个脚本、一个入口、一套证书与状态管理。

把 VLESS-Reality、Hysteria2、Snell、SS-Rust、AnyTLS、Mieru 六种服务端收进同一个命令行工具：
安装、改端口、换凭据、升级内核、生成客户端配置、备份恢复、卸载，都在一个菜单里完成，不依赖任何面板。

- 单文件发行：`dist/oneclick.sh`，下载后即可运行
- Debian 13 / Ubuntu 22.04+ 优先，CentOS Stream / RHEL 9 兼容
- x86_64 / aarch64 / armv7l（AnyTLS 的 sing-box 不提供 i386；Mieru 只提供 amd64 / arm64）

## 快速开始

```bash
curl -fsSL https://raw.githubusercontent.com/justin0406/oneclick/main/dist/oneclick.sh -o oneclick.sh
sudo bash oneclick.sh
```

首次运行会把自身安装为 `/usr/local/bin/oneclick`（简写 `oc`），随后进入菜单。之后直接：

```bash
sudo oc
```

也可以完全不进菜单：

```bash
sudo oc --install hysteria2 --cert-mode self --yes
sudo oc --install vless_reality --yes
sudo oc --status
sudo oc --link snell --format surge
```

## 支持的协议

| 协议 | 服务端 | 端口 | 证书 | 说明 |
|---|---|---|---|---|
| VLESS-Reality | xray-core | 默认 443（可选随机） | 不需要 | REALITY + x25519，抗主动探测最强，建议作为主协议。可选 **TCP + Vision** 或 **XHTTP** 传输（Xray ≥24.10.31）。Xray ≥26.9.9 要求客户端带 ML-KEM，见下方说明 |
| Hysteria2 | hysteria | 随机高位 UDP | 自签 / ACME / 已有 | QUIC，高丢包网络表现好，支持 salamander 混淆与端口跳跃 |
| Snell v4 / v5 / v6 | snell-server 4.1.1 / 5.0.1 / 6.0.0 | 随机高位 | 不需要 | 单端口、PSK 认证，Surge 生态原生支持；v4 是老版本（纯 TCP，obfs），v5 是 QUIC（TCP+UDP），v6 是 TCP + mode；armv7l 只有 v4/v5，且 v4/v5 只监听 IPv4 |
| SS-Rust | ssserver | 随机高位 TCP + UDP | 仅 ShadowTLS 需要 | 默认 SS2022；ShadowTLS v3（strict）伪装可选、默认关闭，客户端需支持 v3（如 mihomo / Clash Meta） |
| AnyTLS | sing-box | 随机高位 TCP | **必须**自签 / ACME / 已有 | 低特征 TLS 代理，Surge、Loon、sing-box 客户端均可使用 |
| Mieru | mita | 随机高位 TCP | 不需要 | 全加密 + 可插拔流量混淆，无 TLS 也可抗主动探测；客户端：官方 App（≥ v3.31.0）/ mihomo（≥ v1.19.24）/ Loon 3.5.4+ |

> **VLESS 的 XHTTP 传输。** 安装时询问一次（默认 TCP + Vision；非交互模式沿用既有选择）：
> 选是则用 XHTTP，路径随机生成并写进状态库（形如 `/a1b2c3d4`），XHTTP 下不带 `flow`
> （Vision 只对 RAW/TCP 生效）。XHTTP 抗主动探测更强，但客户端侧要跟上：
>
> - **mihomo：** v1.19.22+ 才认 `network: xhttp`；片段里带 `xhttp-opts.path` 与 `mode: auto`。
> - **Surge：** 行内用 `xhttp=true, xhttp-path=...`；Surge 的 VLESS 策略类型需要 iOS 6.0.0+ / Mac 6.12.0+。
> - **Loon：** Loon 3.5.4+ —— `transport=xhttp`、`path=…`、`alpn=h2`、`over-tls=true`，REALITY 用 `public-key`/`short-id`，`xhttp-mode=auto`（无独立下行时取 stream-one）；REALITY 固定 HTTP/2。
> - **sing-box：** 没有 xhttp 传输，`--format singbox` 会直接报错说明，而不是生成一份起不来的配置。
>
> 想换回 TCP + Vision：重装该协议并在提问时选 N（或 `--install vless_reality --transport tcp`）。

> **Mieru 的两个坑。** 服务端 `mita` 的 `run` 会读已保存的配置自动拉起代理（`mita status` 应为
> `RUNNING`，配置写坏时才停在 `IDLE`）；脚本仍用 `ExecStartPost` 兜底一次——真到不了 `RUNNING`
> 就把服务标成 failed，而不是静默空转。另外没有 `mita` 系统用户时，
> 守护进程会因「无法把 UDS chown 给 mita:mita」直接退出，所以 unit 里设 `MITA_INSECURE_UDS=1`
> 跳过该加固，改用 `UMask=0077` + `RuntimeDirectoryMode=0700` 把 socket 收紧到只允许 root。
> 分享用官方 `mierus://` 链接；它不带 `socks5Port`，全新设备直接导入会要求补本地端口，
> 因此安装时另写一份可直接导入的客户端模板 `/etc/oneclick/mieru/client.json`。
> 服务端 v3.41.0 起强制要求客户端发 user hint：mieru 客户端 ≤ v3.30.1、mihomo ≤ v1.19.23 连不上了。

端口默认在 `20000-60000` 内随机选取（TCP 与 UDP 都确认空闲），重装保持原值；
VLESS-Reality 例外：安装时询问是否用 443（Y，伪装最优），选 N 才用随机高位端口；
可用 `--port` 指定；REALITY 仍建议使用独占端口。

SS-Rust 固定使用 SS2022（`2022-blake3-aes-128-gcm`），安装时不再询问——服务端没有任何
信号能判断客户端能力。老客户端请加 `--method chacha20-ietf-poly1305`（或 `aes-256-gcm`）。

> **REALITY 与 ML-KEM（Xray ≥26.9.9）。** 自 Xray 26.9.9 起，REALITY 服务端会拒绝任何
> 未携带 `X25519MLKEM768` key share 的 ClientHello，因此客户端侧很关键：
>
> - **mihomo / Clash Meta：** 生成的 Clash 片段在 `reality-opts` 下带
>   `support-x25519mlkem768: true`，分享链接带 `support-x25519mlkem768=true`。需要
>   mihomo v1.19.31+；更老的版本会忽略该字段（连 ≥26.9.9 的服务端会失败）。
> - **Surge：** 自动处理——官方手册明确说明，Xray 26.9.9 及以上的服务端始终收到未修改的
>   ClientHello。无需任何配置。

> **REALITY 的伪装目标（`dest`）。** 默认 `www.debian.org`。有三条硬约束：
> ① Xray 源码 `infra/conf/transport_security.go` 对 `.ru` / `.ir` / `.cn` 结尾、以及含
> `apple` / `icloud` / `microsoft` 的目标会告警「会提高服务器 IP 被墙的概率」，所以不用
> `www.microsoft.com`（旧默认）；② `transports/reality` 文档警告——目标在 Cloudflare 之类
> CDN 后面时，服务器会变成 CDN 的端口转发器、可能被扫滥用；③ 目标必须是真站、TLS 1.3、
> 支持 h2（脚本默认 alpn h2），并且既然链接带 `support-x25519mlkem768`，最好也支持
> X25519MLKEM768。
>
> 实测同时满足三条的备选（`openssl s_client -connect <真实 IP> -servername <域名>` 逐个验过
> TLS1.3 + h2 + X25519MLKEM768）：`www.debian.org`（MIT 源站，AS3）、
> `www.postgresql.org`（conova 源站，AS5404）、`www.tesla.com`（Akamai）、
> `www.python.org`（Fastly）——后两个是 anycast，离 VPS 近、握手更快。
> 不支持的：`www.gnu.org`、`www.kernel.org`、`www.yahoo.co.jp` 没有 PQ 组，`www.swift.org` 无 ALPN。
> 自己挑的话，Xray 的「最佳实践」是借用**同一 ASN** 的证书；装完可用 `xray tls ping <域名>`
> 复核（会打印 TLS 版本、ALPN 和证书总长）。
> - **sing-box：** 1.14.5 已修复（SagerNet/sing-box#4520）：1.14.5+ 会发送 X25519MLKEM768 密钥共享，
>   能连 Xray ≥26.9.9 的 REALITY；1.14.4 及更早不行。片段仍按标准格式输出。注意 1.14.5+ 的
>   ClientHello 涨到约 1.7 KB，部分 DPI 路径会丢包——把 `utls.fingerprint` 改成 `firefox` 是常见绕法。
> - **Loon：** 尚未验证，请以你自己的版本实测为准。

> AnyTLS 用 sing-box 而非 anytls-go：后者服务端的 TLS 是进程内生成的 1 小时临时证书（无 SAN），
> 无法使用脚本签发的证书；sing-box 的 anytls inbound 支持 `certificate_path` / `key_path`。

## 设计原则

**协议插件化。** 每个协议实现同一组 11 个函数（`meta / install / uninstall / status / link / regen / upgrade / clash / surge / loon / singbox`），
菜单、订阅、状态层只遍历注册表，不认识具体协议。新增协议 = 新增一个文件 + 注册一个 key。

**证书自主签发。** 每个需要 TLS 的协议都支持三条路径：`existing`（粘贴已有证书）、`acme`（acme.sh HTTP-01）、
`self`（EC P-256 + SAN 自签）。证书缺失时绝不静默生成随机证书，安装流程会停在证书步骤等你选择——
用编号菜单选择，不需要背英文单词。

**证书按域名共用。** 证书在 `certs/<域名>/` 下只存一份，使用同一域名的协议都指向同一组文件——
第二个 TLS 协议直接复用第一张证书，不再重复申请，也避开了 Let's Encrypt 的重复证书限额
（同一张证书一周内申请超过 5 次会被拒绝）。
acme.sh 本身从钉死版本的源码包（v3.1.8）安装：先与代码内置 SHA-256 比对，通过后才会执行其中内容，绝不运行 `get.acme.sh` 动态引导脚本。
acme.sh 续期时会 `systemctl restart` 所有登记过的服务，续期后的证书能真正落到运行中的服务上；
没有这个钩子，证书续期成功但服务还在用旧证书，到期就断。

ACME 需要一个**你自己拥有、且已解析到本机**的域名——没有默认值。脚本在调用 acme.sh 之前
会先检查域名解析和 80 端口，失败时展示 acme.sh 的真实输出，而不是一句笼统提示。

**不碰不属于自己的东西。** 完全不改防火墙：不写 iptables / nftables / firewalld / ufw 规则，
端口可达性由你自己的防火墙策略决定；也不 `chmod -R 777`、不改系统 SSH 配置、不调 sysctl。
唯一例外：启用 Hysteria2 端口跳跃时，由 hysteria 自己按其 `listen` 端口段安装并清理转发规则。

**下载可验证。** 所有二进制走统一下载层：3 次重试、可选镜像前缀（`OC_GH_PROXY`）、
`Cache-Control: no-cache`（防止缓存镜像返回旧版本二进制）、失败自动回滚不留下半截文件。
校验按优先级依次尝试：上游发布的校验文件（Xray `.dgst`、Hysteria2 `hashes.txt`、
shadowsocks-rust `.sha256`）→ GitHub release API 的逐资产 `digest`（不发校验文件的项目也能覆盖）→
代码内记录的 Snell / sing-box / mita 钉死版本 SHA-256 表。
**都拿不到哈希时区分对待**：直连 GitHub / 官方站只做结构校验（合法的 zip/gzip/xz 或 ELF，
能挡镜像错误页）；一旦本次下载经第三方镜像，则默认**拒绝安装**——镜像可以替换二进制，
没有哈希就没有依据。确认镜像可信时用 `OC_ALLOW_UNVERIFIED=1` 显式放行。
下载的 curl 默认限定 HTTPS（`--proto '=https' --proto-redir '=https'`，重定向也不能降级到明文 HTTP）；
非 `https://` 的镜像前缀会告警并默认被拒绝，确认要放开明文源时设 `OC_ALLOW_HTTP=1`。

**自动更新。** 只在交互终端（菜单）里检查：从本仓库读取 `dist/oneclick.sh`，比较内嵌的 `OC_VERSION`，
有新版本就原子替换自身并立即重启为新版本。`--status`、`--sub`、`--link` 等非交互 CLI 调用不做检查，
交互检查按 TTL（默认 24 小时，`OC_UPDATE_TTL`）限频，时间戳记在 `$OC_ROOT/.update_check`。
任何失败（断网、镜像不可用、内容异常）都静默跳过，绝不阻塞菜单。
下载的脚本会以 root 执行，所以自更新是 **fail-closed** 的：默认只走官方直连（不套用 `OC_GH_PROXY`），
必须同时通过 `<url>.sha256` 哈希比对和 `<url>.sig` 的 Ed25519 签名验签（内嵌公钥，`OC_SIGNING_KEY_ID=oneclick-ed25519-20261227`），
再过结构哨兵后才原子替换；缺 SHA256/SIG、哈希不符、签名无效或系统没有 `openssl` 都会告警并放弃本次更新，
绝不执行下载内容。确实要让更新走镜像时设 `OC_UPDATE_MIRROR=1`（`.sha256`/`.sig` 始终从官方 URL 取，不跟镜像走），
用 `--no-update` / `OC_NO_UPDATE=1` 关闭检查，或用 `OC_UPDATE_URL` 指向自己的副本。没有菜单项，也不写 cron。
签名发布：私钥只存 GitHub 仓库 secret `ONECLICK_SIGNING_KEY`，公钥内嵌在 `src/00-header.sh`；
每次改动 `src/` 重建 `dist/oneclick.sh` 后必须用同一把私钥重签 `dist/oneclick.sh.sig`（Ed25519 签名确定性，
CI 会校验已提交 `.sig` 与内嵌公钥逐字节一致），推送 `v*` tag 触发 `.github/workflows/release.yml`
校验后发布 Release 附件 `oneclick.sh` / `oneclick.sh.sha256` / `oneclick.sh.sig`。

**卸载即卸载。** 停止服务、取消开机自启、删除 unit 并 `daemon-reload`。
卸载单个协议时内核二进制**默认保留**——它们可能被面板或其他脚本共用，悄悄删掉会让别人的服务起不来
（仍被非 OneClick 单元引用的二进制一定保留）。想在交互里选择删除，或者用 `oneclick --purge`
清掉脚本创建的一切——那个必须手动输入 `PURGE` 才执行。

**内核原地安全升级。** `oneclick --upgrade <key|all>`（或菜单*节点管理 → 内核版本*）只替换内核二进制，
不碰配置、端口和凭据。每次升级都会：备份旧二进制、按 GitHub release digest 校验下载、
用新版本校验现有配置（内核提供 check 子命令时）、然后重启——**只重启升级前就在运行的服务**
（你手动停掉的服务不会被升级拉起，新二进制在下次启动时生效）——并确认服务存活。
任何一步失败都会还原备份并重启旧版本——备份保留到新版本确认跑起来为止，
因为没有配置自检的内核（Hysteria2、ssserver）只能靠启动失败来发现不兼容。

Snell 是例外：`dl.nssurge.com` 不提供版本索引，`--upgrade snell` 需要
显式指定 `--kernel-version X.Y.Z`，无法自动查最新。Hysteria2 在 GitHub API 限流时
退回官方 `api.hy2.io` 更新接口；其 systemd unit 采用官方安装器同款沙箱
（`NoNewPrivileges` + 受限能力集）——端口跳跃需要 `CAP_NET_ADMIN`。
所有 unit 还统一带 `svc_create` 的公共加固（`PrivateTmp`、`ProtectHome`、`ProtectKernelTunables`、
`ProtectKernelModules`、`RestrictSUIDSGID`、`PrivateDevices`、`ProtectClock`、`ProtectControlGroups`、
`ProtectKernelLogs`、`ProtectHostname`、`RestrictRealtime`）；更强的 `ProtectSystem=strict`、
`RestrictAddressFamilies`、动态用户等未在真机逐协议验证前不全局启用，验证清单见 `src/lib/svc.sh` 末尾。

**Snell v4、v5 与 v6。** 用 `--snell-version 4|5|6` 选择（或回答安装时的提问）。v6 是纯 TCP + `mode`；
v5 是 **QUIC** 代理，需要 TCP 和 UDP 入站都放行；v4 是老的纯 TCP 版本，用 `obfs`（http/tls）。
三个版本都有 amd64/arm64/i386 构建，armv7l 只有 v4/v5。配置键不同（v6 用 `mode`，v4/v5 用 `obfs`），
切换时会重写配置，客户端输出跟随已装版本。Loon 支持 Snell v4/v5（不支持 v6）；sing-box 的 snell
outbound 支持 v4/v6 但**不支持 v5**——`--format singbox` 会直接报错说明，而不是生成一份起不来的
配置；v5 请用 Surge 或 Loon。v4/v5 只监听 IPv4（它们的二进制不接受 `0.0.0.0:p,[::]:p` 写法），
所以不给它们渲染 IPv6 节点。


**Snell 的 DNS 解析偏好。** `dns-ip-preference` 控制 Snell 服务端解析目标域名时用哪个地址族，
取值 `default` / `prefer-ipv4` / `prefer-ipv6` / `ipv4-only` / `ipv6-only`（Surge 手册
`policies/snell.html`）。用 `--snell-dns ipv4-only` 或菜单「节点管理 → Snell → DNS 解析偏好」
修改，改完自动重写配置并重启。服务器没有 IPv6 出口时选 `ipv4-only`，能省掉一次 AAAA 连接超时。
**单用户。** 不做多用户、流量统计、到期时间、Telegram 机器人 —— 这些交给面板，本脚本只负责把单机代理装好、管好。

## 目录结构

```
/etc/oneclick/
├── db.json                # 唯一状态库（jq 原子写 + flock）
├── certs/<域名>/          # cert.pem（644）/ key.pem（600），按域名共用
├── sub/                   # oneclick-clash.yaml / -surge.conf / -singbox.json / -uri.txt
└── <协议 key>/            # 各协议配置（600）

/usr/local/bin/oneclick    # 只放入口（oc 为简写），彻底卸载时删除
/opt/oneclick/bin/{xray,hysteria,snell-server,ssserver,shadow-tls,sing-box,mita}   # 私有内核目录
/etc/systemd/system/oneclick-<协议>.service
```

**双栈输出。** 机器同时有公网 IPv4 和 IPv6 时，每种格式各输出**两份完整节点**——每个地址一份，
客户端可以任选地址族；单栈机器只输出一份。节点名保持相同，靠地址区分。
sing-box 输出中第二份的 tag 会加 `-v6` 后缀，因为那里的 tag 是唯一键。

注意这是"报告地址"，不验证入站流量是否可达——上游挡 IPv6 入站时，IPv6 节点照样输出但连不上。
运营商 IPv6 可用性不确定时请自行测试可达性。

**IPv6 的写法差异（按客户端逐条验证）。** 同一个 IPv6 地址，链接与节点行写法不同：
订阅**链接**（`vless://`、`hysteria2://`、`ss://`、`anytls://`、`mierus://`）属于 URI 的
authority，按 RFC 3986 必须写成 `@[2400:...]:端口`；**Surge / Loon 节点行**的服务器列却必须
裸写 `2400:...`：写成 `[2400:...]` 时 Surge 直接判 `The value of \`hostname\` is invalid`，
裸写才是 `valid: true`；Loon 沿用同一写法（没有可用的离线校验器，未单独验证）。
这两种写法都用 Surge 官方校验服务（`services.nssurge.com/v1/config/validate`）逐条验过：
IPv4/IPv6 × 五种协议的节点行全部 `valid: true`。脚本已按格式分别渲染，不需要手改。

**监听双栈。** 机器有 IPv6 栈时，SS-Rust、ShadowTLS、VLESS-Reality、AnyTLS、Mieru 绑 `::`（Linux 默认双栈，
IPv4 仍可连）；没有 IPv6 栈时自动退回 `0.0.0.0`。Hysteria2 默认双栈；Snell v6 有 IPv6 栈时写
`0.0.0.0:p,[::]:p`（v6 支持逗号分隔多地址），否则只写 `0.0.0.0:p`。

## 订阅

菜单「配置信息」只列出已安装的协议，选中后直接显示它的客户端写法。
需要落文件时用 `oc --sub`，只生成节点片段，方便粘进你已有的配置，而不是替换整份配置：

- `sub/oneclick-clash.yaml` — Clash / mihomo 节点项（粘到 `proxies:` 下；mihomo 支持 Snell v1–v6）
- `sub/oneclick-surge.conf` — Surge 节点行（粘到 `[Proxy]` 段；不含 Mieru：Surge 没有该协议。Surge 的 VLESS 策略类型需要 iOS 6.0.0+ / Mac 6.12.0+）
- `sub/oneclick-loon.conf` — Loon 节点行（粘到 `[Proxy]` 段；含 Mieru 与 Snell v4/v5——Loon 3.5.4 起支持两者；不含 Snell v6）
- `sub/oneclick-uri.txt` — 通用 URI 列表，可生成二维码
- sing-box 默认不生成，需要时用 `oneclick --sub --format singbox`

## 命令参考

```
oneclick                                        交互菜单
oneclick --install <key> [--port N] [--domain D] [--sni S] [--cert-mode M] [--yes]
oneclick --install ss_rust [--method chacha20-ietf-poly1305]   老客户端兼容加密方式
oneclick --install vless_reality --transport tcp|xhttp
                                                选择 VLESS 传输方式（默认 tcp = TCP + Vision）
oneclick --install snell --snell-version 4|5|6  选择 Snell 大版本
oneclick --uninstall <key> [--yes]
oneclick --regen <key>                          从状态库重写配置
oneclick --upgrade <key|all> [--kernel-version X.Y.Z]
                                                升级内核（备份 / 自检 / 失败回滚）
oneclick --upgrade snell --kernel-version X.Y.Z snell 无版本接口，需显式指定
oneclick --upgrade snell --snell-version 4|5|6  切换 Snell 大版本
oneclick --install snell --snell-dns PREF       Snell 的 DNS 解析偏好（default/prefer-ipv4/
                                                prefer-ipv6/ipv4-only/ipv6-only）
oneclick --link <key> [--format uri|clash|surge|loon|singbox|qr]
oneclick --status [--format json]
oneclick --list
oneclick --sub [--format uri|clash|surge|loon|singbox]
                                                节点片段（sing-box 需显式指定）
oneclick --cert-status
oneclick --check-ip                             重新探测并缓存公网 IPv4/IPv6
oneclick --purge                                彻底卸载（输入 PURGE 确认）
oneclick --version | --help
```

协议 key：`vless_reality hysteria2 snell ss_rust anytls mieru`。双栈主机上所有格式都会按地址各输出一份节点（见下文「目录结构」）。

## 构建与测试

```bash
./build.sh
```

按 18 个模块拼成 `dist/oneclick.sh`，并生成配套的 `dist/oneclick.sh.sha256`，随后执行四项校验：`bash -n`、`shellcheck -S warning`、
未定义函数扫描（只扫命令位，避免 jq 字段误报；扫描的函数名前缀是 `build.sh` 里显式登记的白名单，
新增前缀未登记会让构建直接失败）、重复函数定义。产物先写入临时文件，四项检查
全部通过后才原子替换 `dist/oneclick.sh`——构建失败不会留下半截或损坏的发布产物。
改代码只改 `src/`，不要改 `dist/`。

发布签名（OC-04）：`./build.sh --strict` 后，用发布私钥生成签名并提交三者：
`openssl pkeyutl -sign -rawin -inkey oneclick-signing-key.pem -in dist/oneclick.sh -out dist/oneclick.sh.sig`
（`dist/oneclick.sh`、`dist/oneclick.sh.sha256`、`dist/oneclick.sh.sig`）。私钥绝不进仓库，
只存于 GitHub secret `ONECLICK_SIGNING_KEY`；CI 的 build 作业用内嵌公钥验签，`v*` tag 的
`.github/workflows/release.yml` 用 secret 重签并核对与已提交 `.sig` 一致后发布 Release 附件。
轮换密钥：生成新的 Ed25519 密钥，更新 `ONECLICK_SIGNING_KEY` secret、`src/00-header.sh` 内嵌公钥与
`OC_SIGNING_KEY_ID`，重建并重签 dist 后提交。

源级 shellcheck 使用 `.shellcheckrc` 只抑制两类结构性误报
（SC2148 片段无 shebang、SC2016 jq 单引号过滤器），跨文件全局变量在各文件内按行/按函数标注，
源级检查保持零告警。

加 `--strict` 可让"未安装 shellcheck"从跳过变成构建失败（CI 使用该模式）。

CI（`.github/workflows/build.yml`）在每次推送时执行同样的构建与单元测试、`--version` / `--help`
冒烟测试，检查 `dist/oneclick.sh` 与 `src/` 产物一致，对 `tools/` 下的辅助脚本做语法与 shellcheck
检查，并校验 `README.md` 与 `README.zh-CN.md` 是否同步改动——**双向**检查，任一份单独改都会失败。
工具链已钉死（shellcheck `v0.12.0` 与 bats-core `1.14.0` 下载后校验 SHA-256，`actions/checkout`
钉 commit SHA），另有矩阵任务在 Debian 12、Debian 13、Ubuntu 22.04、Rocky Linux 9（RHEL 系 dnf 路径）
容器（无 systemd）里跑冒烟：
`--version` / `--help`、`--status --format json`（假 `systemctl` 走真实 `main()`）以及全量纯函数
bats 套件（入口 `tools/container-smoke.sh`）。

运行时需要 **bash 4.0+**（用到 `declare -gA`、`${var,,}`）；macOS 自带的 bash 3.2 会直接退出并给出明确提示。
所有受支持的 Linux 发行版都自带 bash 4 以上。

Bash 单元测试在 `tests/` 下，用 [bats-core](https://github.com/bats-core/bats-core) 运行：

```bash
bats tests/
```

```
src/00-header.sh            常量、协议注册表
src/lib/{os,ui,store,dl,net,cert,svc,share,upgrade,proto_common}.sh
src/proto/{vless_reality,hysteria2,snell,ss_rust,anytls,mieru}.sh
src/99-menu.sh              菜单、CLI、main
```

每个版本都会先在干净的 Debian 13（trixie）VPS 上跑完整验证再推送。

## 致谢

设计参考了 [Misaka-blog/hysteria-install](https://github.com/Misaka-blog/hysteria-install)、
翠花 Snell.sh、[xOS/Shadowsocks-Rust](https://github.com/xOS/Shadowsocks-Rust)、
[jinqians 一键菜单](https://menu.jinqians.com)、[mozisen/surge](https://github.com/mozisen/surge)、
[enfein/mieru](https://github.com/enfein/mieru)（Mieru 服务端）、
[passeway/Snell](https://github.com/passeway/Snell)（AGPL-3.0，仅参考：Snell 双栈监听、端口避开临时端口段），
以及官方 [get.hy2.sh](https://github.com/apernet/hysteria) 安装脚本——
Hysteria2 的 unit 沙箱、升级重启语义与版本查询接口来自它。
没有复制上游代码（它们均未声明许可证，只作设计参考），本仓库的代码是重写的。

本仓库自身代码采用 **MIT** 许可，见 [LICENSE](LICENSE)；
运行时组件（Xray、Hysteria、sing-box 等）各自遵循其原始许可。详见 [NOTICE.md](NOTICE.md)。
