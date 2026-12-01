# NOTICE

This repository (`oneclick`, containing the **OneClick** installer) is a merged,
single-file reimplementation of several community one-click proxy installers.
It was written for personal / internal use, not as a redistributable product.

## Upstream sources

The design and default parameters were derived from the following projects.
No source code from them is vendored in this repository: the upstream scripts
were used as reference only, and every runtime component is downloaded from
its own official release page.

| Component | Upstream | Used for |
|---|---|---|
| Hysteria2 | [Misaka-blog/hysteria-install](https://github.com/Misaka-blog/hysteria-install) | official install flow, self-signed cert + port hopping |
| Hysteria2 official installer | [apernet/hysteria](https://github.com/apernet/hysteria) — served at `https://get.hy2.sh/` (`bash <(curl -fsSL https://get.hy2.sh/)`) | systemd unit sandbox, upgrade restart semantics, version update API |
| Snell v6 | 翠花 Snell.sh (`git.io/Snell.sh`) | systemd unit, PSK / mode / version handling |
| Snell v6 (second reference) | [passeway/Snell](https://github.com/passeway/Snell) — **AGPL-3.0** | dual-stack `listen` for Snell v6, `dns-ip-preference` / `mode` key confirmation, keeping randomly chosen ports out of the kernel ephemeral range |
| SS-Rust | [xOS/Shadowsocks-Rust](https://github.com/xOS/Shadowsocks-Rust) + [shadowsocks/shadowsocks-rust](https://github.com/shadowsocks/shadowsocks-rust) | SS2022 config, ShadowTLS v3 |
| Menu layering | [jinqians](https://menu.jinqians.com) | common library / channel layering idea |
| Multi-protocol + subscription | [mozisen/surge](https://github.com/mozisen/surge) | protocol registry, Clash / Surge / sing-box subscription shapes |
| VLESS XHTTP transport | [XTLS/Xray-core](https://github.com/XTLS/Xray-core) `xhttpSettings` docs + [mihomo](https://github.com/MetaCubeX/mihomo) `xhttp-opts` | server field names, share-link query shape (`type=xhttp` / `path` / `mode`), per-client parameter naming |
| Mieru server | [enfein/mieru](https://github.com/enfein/mieru) (Apache-2.0) | `mita` release assets, server config JSON schema (`portBindings` / `users` / `mtu`), `mita run` + RPC `start` lifecycle, `mierus://` link format |

At the time of writing (November 2026) **none of the upstream repositories
declared a license, except [passeway/Snell](https://github.com/passeway/Snell)
(AGPL-3.0)**. That project is read as a reference only: no code was copied from
it, because AGPL-3.0 code cannot be relicensed under this repository's MIT terms.
What was taken is the behaviour described in its comments — Snell v6 accepts a
comma-separated `listen` (so `0.0.0.0:p,[::]:p` gives dual-stack), and a random
listener port should stay outside `/proc/sys/net/ipv4/ip_local_port_range`
— both re-implemented here against this project's own helpers (`oc_ipv6_ready`,
`net_port_random`). No source code from them is vendored here — they were
read as reference for install flows and default parameters, and everything in
`src/` is a reimplementation.

One deliberate divergence: the official Hysteria 2 installer runs the daemon as
a dedicated unprivileged user, while this project keeps every kernel under
`User=root`. Config files and certificate private keys here are `0600 root`, and
ACME renewals are written back by a root-owned acme.sh cron job — moving the
daemon off root would require re-granting access after every renewal, which is a
silent post-renewal outage risk. The trade-off is recorded here so it is not
mistaken for an oversight.

Consequently the license split is:

- **This repository's own code** (everything under `src/`, `build.sh`,
  `tests/`, `README*`, `NOTICE.md`): MIT, see [LICENSE](LICENSE).
- **Upstream projects**: no license granted by them, so no code is copied from
  them. If you are an upstream author and want attribution changed or content
  removed, open an issue.

If you redistribute this repository, keep `NOTICE.md` alongside it so the
upstream attribution travels with the code.

## Runtime components

`xray-core`, `hysteria`, `snell-server`, `ssserver` (shadowsocks-rust),
`shadow-tls`, `sing-box` and `mita` are **not** included in this repository. The
installer downloads them from their official GitHub / vendor release URLs at
install time and leaves them under their respective licenses:

- Xray-core — MPL-2.0
- Hysteria — MIT
- shadowsocks-rust — MIT
- shadow-tls — MIT
- sing-box — GPL-3.0-or-later (only used as the AnyTLS server)
- mita (Mieru) — Apache-2.0
- Snell — proprietary, distributed by Surge (dl.nssurge.com)

## Disclaimer

This software is provided "as is", without warranty of any kind. It installs
system services, issues TLS certificates and configures proxy kernels on the
host it runs on, and it can interrupt existing services that occupy the same
ports. It does not modify firewall rules (the only exception is Hysteria2 port
hopping, where hysteria itself manages the redirect rules for its own port
range). Use it only on machines you own or administer, and only where running
a proxy is lawful.
