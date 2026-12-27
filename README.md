**English** | [简体中文](README.zh-CN.md)

# OneClick

**One-click multi-protocol proxy installer** — one script, one entry point, one certificate and state layer.

It puts six server implementations behind a single CLI: VLESS-Reality, Hysteria2, Snell,
SS-Rust, AnyTLS and Mieru. Install, change ports, rotate credentials, upgrade kernels, generate client
configs, back up and restore, or uninstall — all from one menu. No panel required.

- Single-file release: `dist/oneclick.sh`, run it right after download
- Debian 13 / Ubuntu 22.04+ first, CentOS Stream / RHEL 9 compatible
- x86_64 / aarch64 / armv7l (sing-box, used by AnyTLS, has no i386 build; Mieru ships amd64 / arm64 only)

## Quick start

```bash
curl -fsSL https://raw.githubusercontent.com/justin0406/oneclick/main/dist/oneclick.sh -o oneclick.sh
sudo bash oneclick.sh
```

The first run installs itself to `/usr/local/bin/oneclick` (short alias `oc`) and opens the menu.
From then on:

```bash
sudo oc
```

Or skip the menu entirely:

```bash
sudo oc --install hysteria2 --cert-mode self --yes
sudo oc --install vless_reality --yes
sudo oc --status
sudo oc --link snell --format surge
```

## Supported protocols

| Protocol | Server | Port | Certificate | Notes |
|---|---|---|---|---|
| VLESS-Reality | xray-core | 443 by default (or random) | not needed | REALITY + x25519, strongest against active probing; good default. Carries either **TCP + Vision** or **XHTTP** (Xray ≥24.10.31). Xray ≥26.9.9 requires ML-KEM in the ClientHello — see the note below |
| Hysteria2 | hysteria | random high UDP | self-signed / ACME / existing | QUIC, good on lossy links; salamander obfuscation and port hopping optional |
| Snell v4 / v5 / v6 | snell-server 4.1.1 / 5.0.1 / 6.0.0 | random high | not needed | single port, PSK auth, native Surge support; v4 is TCP-only legacy (obfs), v5 is QUIC (TCP+UDP), v6 is TCP with mode; v4/v5 are the armv7l options and listen on IPv4 only |
| SS-Rust | ssserver | random high TCP + UDP | only for ShadowTLS | SS2022 by default; ShadowTLS v3 (strict) available as an opt-in disguise, off by default. Client must support v3 (e.g. mihomo / Clash Meta) |
| AnyTLS | sing-box | random high TCP | **required**: self-signed / ACME / existing | low-fingerprint TLS proxy; works with Surge, Loon and sing-box clients |
| Mieru | mita | random high TCP | not needed | fully encrypted, pluggable traffic obfuscation; resists active probing without TLS. Clients: official app (≥ v3.31.0) / mihomo (≥ v1.19.24) / Loon 3.5.4+ |

> **VLESS XHTTP transport.** Asked once at install time (default TCP + Vision; non-interactive runs
> keep the existing choice). Choosing it generates a random path (e.g. `/a1b2c3d4`), stores it in the
> state DB, and drops `flow` from the config — Vision only applies to RAW/TCP. XHTTP is stronger
> against active probing, but the client side has to keep up:
>
> - **mihomo:** needs v1.19.22+ to accept `network: xhttp`; the snippet carries `xhttp-opts.path` and `mode: auto`.
> - **Surge:** `xhttp=true, xhttp-path=...` in the line; Surge's VLESS policy type needs iOS 6.0.0+ / Mac 6.12.0+.
> - **Loon:** Loon 3.5.4+ — `transport=xhttp`, `path=…`, `alpn=h2`, `over-tls=true`, REALITY `public-key`/`short-id`, `xhttp-mode=auto` (stream-one without a separate download). REALITY always uses HTTP/2.
> - **sing-box:** has no xhttp transport at all — `--format singbox` reports that instead of emitting a node that cannot start.
>
> Back to TCP + Vision: reinstall and answer N, or `--install vless_reality --transport tcp`.

> **Two Mieru traps.** `mita run` loads the saved config and starts the proxy by itself (so
> `mita status` should say `RUNNING`; it stays `IDLE` only when the config is empty or invalid).
> The unit still runs an `ExecStartPost` helper as a safety net: if the proxy never reaches
> `RUNNING`, the helper fails so systemd marks the unit failed instead of idling silently. And
> without a `mita` system user the daemon aborts on startup because it cannot
> chown its UDS to `mita:mita`, so the unit sets `MITA_INSECURE_UDS=1` to skip that hardening and
> tightens the socket instead with `UMask=0077` and `RuntimeDirectoryMode=0700` (root only).
> Sharing uses the official `mierus://` link; that link carries no `socks5Port`, so a fresh device
> would be asked to fill in a local port — hence the installer also writes an importable client
> template at `/etc/oneclick/mieru/client.json`.
> Since mita v3.41.0 the server requires the client's user hint: official mieru clients ≤ v3.30.1 and
> mihomo ≤ v1.19.23 can no longer connect.

Ports are picked at random in `20000-60000` on install (verified free for both TCP and UDP), and keep
their value on reinstall. VLESS-Reality is the exception: it asks whether to use 443 (Y, best for
camouflage) and only falls back to a random high port on N. Pass `--port` to override.

SS-Rust always installs with SS2022 (`2022-blake3-aes-128-gcm`) and never asks — there is no
server-side signal for client capability. For clients without SS2022, pass
`--method chacha20-ietf-poly1305` (or `aes-256-gcm`).

> **REALITY and ML-KEM (Xray ≥26.9.9).** Since Xray 26.9.9 the REALITY server rejects any
> ClientHello that does not carry an `X25519MLKEM768` key share, so the client side matters:
>
> - **mihomo / Clash Meta:** the generated Clash snippet sets `support-x25519mlkem768: true` under
>   `reality-opts`, and the share link carries `support-x25519mlkem768=true`. Requires mihomo
>   v1.19.31+; older versions ignore the field (and will fail against a ≥26.9.9 server).
> - **Surge:** handles this automatically — per the official manual, servers running Xray 26.9.9 or
>   later always receive the unmodified ClientHello. Nothing to configure.
> - **sing-box:** fixed in 1.14.5 (SagerNet/sing-box#4520): 1.14.5+ sends the X25519MLKEM768 key
>   share and connects to Xray ≥26.9.9; 1.14.4 and older cannot. The snippet is emitted in the
>   standard shape either way. Note: since 1.14.5 the ClientHello grew to ~1.7 KB, and some DPI
>   paths drop it — switching `utls.fingerprint` to `firefox` is the usual workaround.
> - **Loon:** not verified either way — check on your own build.

> **REALITY's masquerade target (`dest`).** The default is `www.debian.org`, for three reasons:
> ① Xray's `infra/conf/transport_security.go` warns when the target ends in `.ru` / `.ir` / `.cn` or
> contains `apple` / `icloud` / `microsoft` ("will increase the likelihood of your server's IP being
> blocked by the GFW") — so `www.microsoft.com` (the old default) is out; ② the `transports/reality`
> docs warn that a target behind a CDN such as Cloudflare turns your server into that CDN's port
> forwarder, which gets port scanners' attention; ③ the target must be a real site with TLS 1.3 and
> h2 (we advertise alpn h2), and since the link carries `support-x25519mlkem768` it should also
> support X25519MLKEM768.
>
> Candidates that pass all three (checked with `openssl s_client -connect <real IP> -servername
> <domain>` for TLS 1.3 + h2 + X25519MLKEM768): `www.debian.org` (MIT origin, AS3),
> `www.postgresql.org` (conova origin, AS5404), `www.tesla.com` (Akamai) and `www.python.org`
> (Fastly) — the last two are anycast, so handshakes are quicker from most VPS locations.
> Failing the PQ check: `www.gnu.org`, `www.kernel.org`, `www.yahoo.co.jp`; `www.swift.org` has no ALPN.
> Picking your own? Xray's best practice is a target in the **same ASN** as your VPS. Verify any
> choice afterwards with `xray tls ping <domain>` (prints TLS version, ALPN and certificate size).

> **Why AnyTLS runs on sing-box instead of anytls-go:** the anytls-go server generates its TLS
> certificate in-process — a one-hour RSA key with no SAN — so it can never use a certificate the
> script issues. The sing-box `anytls` inbound accepts `certificate_path` / `key_path`, which is the
> only way to keep AnyTLS on the same certificate workflow as everything else.

## Design principles

**Protocols are plugins.** Every protocol implements the same eleven functions
(`meta / install / uninstall / status / link / regen / upgrade / clash / surge / loon / singbox`). The menu,
subscription and status layers only walk a registry; they never know which protocol they are dealing
with. Adding a protocol means adding one file and registering one key.

**You own the certificates.** Every TLS protocol supports three paths: `existing` (paste a certificate
you already have), `acme` (acme.sh HTTP-01), or `self` (EC P-256 with SAN). A missing certificate never
silently becomes a random throwaway one — installation stops at the certificate step and asks, using a
numbered menu rather than requiring you to type a mode name.

**Certificates are shared by domain.** A certificate is stored once under `certs/<domain>/` and every
protocol using that domain points at the same files — the second TLS protocol reuses the first one's
certificate instead of requesting another, which also avoids Let's Encrypt's duplicate-certificate
limit (the same certificate requested more than 5 times a week is refused). acme.sh itself is installed from a pinned source archive (v3.1.8) whose SHA-256 is checked against a hard-coded value before anything from it is executed — the dynamic `get.acme.sh` bootstrap is never run. acme.sh is told to `systemctl restart` every registered consumer on renewal, so a renewed
certificate actually reaches the running services; without that hook a renewed cert sits on disk while
the service keeps serving the expired one.

ACME requires a domain **you own that already resolves to this machine** — there is no default, and the
script checks resolution and port 80 before calling acme.sh, then prints acme.sh's real output on
failure instead of a generic message.

**Nothing outside its own scope is touched.** No firewall changes — the script never writes
iptables / nftables / firewalld / ufw rules, so your firewall policy stays yours. No `chmod -R 777`,
no edits to the system SSH configuration, no sysctl tuning. Only exception: if you enable Hysteria2
port hopping, hysteria itself installs and cleans up the redirect rules for its `listen` port range.

**Downloads are verifiable.** All binaries go through one download layer: three retries, an optional
mirror prefix (`OC_GH_PROXY`), `Cache-Control: no-cache` so a caching mirror cannot serve a stale
binary, and rollback on failure so no half-written file is left behind. Verification, in order of
preference: the upstream checksum file when the project publishes one (Xray `.dgst`, Hysteria2
`hashes.txt`, shadowsocks-rust `.sha256`); the GitHub release API's per-asset `digest`, which also
covers projects that publish no checksum file; and the SHA-256 table in the code for pinned Snell,
sing-box and mita versions. **When no hash is obtainable at all** the behaviour depends on the route: a direct
download from GitHub or the vendor site falls back to a structural check — the file must be a valid
zip/gzip/xz archive or ELF binary, which blocks mirror error pages — while a download that went
through a third-party mirror is **refused**, because a mirror can substitute the binary and without a
hash there is nothing to compare against. Set `OC_ALLOW_UNVERIFIED=1` to proceed anyway if you trust
your mirror. Downloads are HTTPS-only (`--proto '=https' --proto-redir '=https'`, so a redirect cannot
downgrade to plain HTTP); a mirror prefix that is not `https://` triggers a warning and is refused
unless you explicitly opt out with `OC_ALLOW_HTTP=1`.

**It updates itself.** In interactive runs (the menu) the script fetches `dist/oneclick.sh` from this
repository, compares the embedded `OC_VERSION`, atomically replaces itself and re-executes the new
version immediately when one exists. Non-interactive CLI calls (`--status`, `--sub`, `--link`, …) skip
the check entirely, and interactive checks are rate-limited to once per 24 h (`OC_UPDATE_TTL`, timestamp
in `$OC_ROOT/.update_check`). The check is silent on failure (offline, mirror down, bad response) and
never blocks the menu. Because the downloaded script runs as root, the self-update is **fail-closed**:
it only follows the official URL by default (`OC_GH_PROXY` is not applied), and it must pass both the
`<url>.sha256` hash comparison and Ed25519 verification of `<url>.sig` against an embedded public key
(`OC_SIGNING_KEY_ID=oneclick-ed25519-20261227`), followed by the structural sentinels, before the
atomic replace. Missing SHA256/SIG, a hash mismatch, an invalid signature or a missing `openssl` warns
and skips the update — downloaded content is never executed. Set `OC_UPDATE_MIRROR=1` if you really
want the mirror for updates (`.sha256`/`.sig` are always fetched from the official URL, never the
mirror), `--no-update` / `OC_NO_UPDATE=1` to skip the check, or `OC_UPDATE_URL` to point at your own
copy. No menu item, no cron. Signing: the private key lives only in the GitHub repository secret
`ONECLICK_SIGNING_KEY`; the public key is embedded in `src/00-header.sh`. After any `src/` change
rebuild `dist/oneclick.sh` and re-sign `dist/oneclick.sh.sig` with the same key (Ed25519 is
deterministic; CI checks the committed `.sig` against the embedded key). Pushing a `v*` tag runs
`.github/workflows/release.yml`, which verifies, re-signs with the secret and publishes the release
assets `oneclick.sh`, `oneclick.sh.sha256` and `oneclick.sh.sig`.

**Uninstall means uninstall.** Services are stopped, disabled, their units removed, and
`daemon-reload` is run. Kernel binaries are **kept by default** on a single-protocol uninstall —
they may be shared with a panel or another script, and deleting them silently breaks that service
(anything still referenced by a non-OneClick unit is always kept). Choose to delete them in the
prompt, or use `oneclick --purge` to remove everything it ever created — that one requires typing
`PURGE` to confirm.

**Kernels upgrade in place, safely.** `oneclick --upgrade <key|all>` (or *Node management → kernel
versions*) replaces a kernel binary without touching your config, port or credentials. Every upgrade
backs up the old binary, verifies the download against the GitHub release digest, checks that the new
version still accepts your existing config (where the kernel offers a check subcommand), then
restarts — **only if the service was running before the upgrade** (a service you stopped on purpose
stays stopped) — and confirms it is alive. Any failure restores the backup and restarts the old
version — the backup is kept until the new one is proven running, because for kernels without a
config check (Hysteria2, ssserver) a failed start is the only signal that something broke.

Snell is the exception: `dl.nssurge.com` publishes no version index, so `--upgrade snell` needs an
explicit `--kernel-version X.Y.Z` instead of discovering the latest. Hysteria2 falls back to the
official `api.hy2.io` update API when the GitHub API is rate-limited. The Hysteria2 systemd unit
carries the same sandbox as the official installer (`NoNewPrivileges`, bounded capabilities) — it
needs `CAP_NET_ADMIN` for port hopping. Every unit also gets the common hardening in `svc_create`
(`PrivateTmp`, `ProtectHome`, `ProtectKernelTunables`, `ProtectKernelModules`, `RestrictSUIDSGID`,
`PrivateDevices`, `ProtectClock`, `ProtectControlGroups`, `ProtectKernelLogs`, `ProtectHostname`,
`RestrictRealtime`); stronger knobs (`ProtectSystem=strict`, `RestrictAddressFamilies`, dynamic users)
are deliberately not enabled globally until each protocol is verified on real hosts — the per-protocol
checklist lives at the end of `src/lib/svc.sh`.

**Snell v4, v5 and v6.** Pick with `--snell-version 4|5|6` (or answer the prompt). v6 is plain TCP
with `mode`; v5 is a **QUIC** proxy that needs both TCP and UDP inbound open; v4 is the legacy
TCP-only release with `obfs` (http/tls). All three have amd64/arm64/i386 builds; armv7l works on
v4/v5 only. The config keys differ (`mode` for v6 vs `obfs` for v4/v5), so the config is rewritten on
switch, and client output follows the installed version. Loon supports Snell v4/v5 (not v6);
sing-box's snell outbound supports v4/v6 but **not v5** — `--format singbox` fails with an
explanation rather than emitting a config that will not start; use Surge or Loon for v5. v4/v5
listen on IPv4 only — their binary rejects the `0.0.0.0:p,[::]:p` form, so no IPv6 node is rendered
for them.

**Snell's DNS resolution preference.** `dns-ip-preference` decides which address family Snell's server
uses when resolving target hostnames: `default` / `prefer-ipv4` / `prefer-ipv6` / `ipv4-only` /
`ipv6-only` (Surge manual, `policies/snell.html`). Change it with `--snell-dns ipv4-only`, or via
*Manage → Snell → DNS preference*; the config is rewritten and the service restarted for you. On a
server without IPv6 egress, `ipv4-only` saves one AAAA connect timeout per lookup.

**Single user by design.** No multi-user accounts, traffic accounting, expiry dates or Telegram bot —
those belong in a panel. This script's job is to install and operate one machine's proxies well.

## Layout

```
/etc/oneclick/
├── db.json                # single state store (jq atomic writes + flock)
├── certs/<domain>/        # cert.pem (0644) / key.pem (0600); shared by domain
├── sub/                   # oneclick-clash.yaml / -surge.conf / -singbox.json / -uri.txt
└── <protocol key>/        # per-protocol config (0600)

/usr/local/bin/oneclick    # entry point only (oc is an alias); removed on purge
/opt/oneclick/bin/{xray,hysteria,snell-server,ssserver,shadow-tls,sing-box,mita}   # private kernels
/etc/systemd/system/oneclick-<protocol>.service
```

**Dual-stack output.** When the machine has both a public IPv4 and a public IPv6 address, every
generated format emits **two complete nodes** — one per address — so clients can pick either family.
Single-stack machines get one. Node names stay identical; the address tells them apart. In sing-box
output the tags gain a `-v6` suffix on the second entry, because tag is a unique key there.

Note this reports addresses, it does not verify that inbound traffic reaches them — an upstream that
blocks IPv6 inbound still yields an IPv6 node that will not connect. Check reachability yourself if
your provider's IPv6 is uncertain.

**How IPv6 is written (verified per client).** The same IPv6 address is spelled differently
depending on where it lands: in **share links** (`vless://`, `hysteria2://`, `ss://`, `anytls://`,
`mierus://`) it is the URI authority, so RFC 3986 requires `@[2400:...]:port`; in **Surge / Loon
node lines** the server column must instead be the bare address `2400:...` — with brackets Surge
rejects the line outright (`The value of \`hostname\` is invalid`) while the bare form is
`valid: true`; Loon follows the same spelling (no offline validator available, so unverified there). Both spellings were checked
against Surge's official validation service (`services.nssurge.com/v1/config/validate`): IPv4/IPv6 ×
five protocols all return `valid: true`. The renderers already pick the right form; nothing to edit.

**Dual-stack listeners.** SS-Rust, ShadowTLS, VLESS-Reality, AnyTLS and Mieru bind `::` (dual-stack, IPv4
still reachable) when the machine has an IPv6 stack, and fall back to `0.0.0.0` when it does not.
Hysteria2 listens on both families by default; Snell v6 writes `0.0.0.0:p,[::]:p` (v6 accepts
comma-separated addresses) when an IPv6 stack exists and plain `0.0.0.0:p` when it does not.

## Subscriptions

The **Config info** menu lists only the protocols you have installed; pick one to see its Surge
and Loon node lines straight away. To write files instead, `oc --sub` renders node-only snippets for the installed protocols, so you can paste them into
an existing config instead of replacing it.

- `sub/oneclick-clash.yaml` — Clash / mihomo proxy entries (paste under `proxies:`; mihomo supports Snell v1–v6)
- `sub/oneclick-surge.conf` — Surge node lines (paste under `[Proxy]`; Mieru is omitted — Surge has no such protocol. Surge's VLESS policy type needs iOS 6.0.0+ / Mac 6.12.0+)
- `sub/oneclick-loon.conf` — Loon node lines (paste under `[Proxy]`; Mieru and Snell v4/v5 are included — Loon supports both since 3.5.4; Snell v6 is omitted)
- `sub/oneclick-uri.txt` — plain URI list, also usable for QR codes
- sing-box is not generated by default; use `oneclick --sub --format singbox` if you need it

## Command reference

```
oneclick                                        interactive menu
oneclick --install <key> [--port N] [--domain D] [--sni S] [--cert-mode M] [--yes]
oneclick --install ss_rust [--method chacha20-ietf-poly1305]   legacy-client cipher
oneclick --install snell --snell-version 4|5|6  pick the Snell major version
oneclick --uninstall <key> [--yes]
oneclick --regen <key>                          rewrite config from the state store
oneclick --upgrade <key|all> [--kernel-version X.Y.Z]
                                                upgrade kernels (backup, check, rollback)
oneclick --upgrade snell --kernel-version X.Y.Z snell has no version index; ask for one
oneclick --install vless_reality --transport tcp|xhttp
                                                pick the VLESS transport (default tcp = TCP + Vision)
oneclick --upgrade snell --snell-version 4|5|6  switch the Snell major version
oneclick --install snell --snell-dns PREF       Snell DNS preference (default/prefer-ipv4/
                                                prefer-ipv6/ipv4-only/ipv6-only)
oneclick --link <key> [--format uri|clash|surge|loon|singbox|qr]
oneclick --status [--format json]
oneclick --list
oneclick --sub [--format uri|clash|surge|loon|singbox]
                                                node snippets (sing-box opt-in)
oneclick --cert-status
oneclick --check-ip                             re-probe and cache public IPv4/IPv6
oneclick --purge                                full removal (type PURGE to confirm)
oneclick --version | --help
```

Protocol keys: `vless_reality hysteria2 snell ss_rust anytls mieru`. Formats emitting more than one node on
a dual-stack host print one node per address (see *Layout* below).

## Build and test

```bash
./build.sh
```

The build concatenates 18 modules into `dist/oneclick.sh`, emits the matching
`dist/oneclick.sh.sha256`, and runs four checks: `bash -n`,
`shellcheck -S warning`, an undefined-function scan (command positions only, so jq field names are not
misread; the scanned function-name prefixes are an explicit, registered list in `build.sh`, and a
defined function with an unregistered prefix fails the build), and duplicate-definition detection.
Source-level `shellcheck` shares a `.shellcheckrc` that only silences the two structural false
positives (SC2148 for shebang-less fragments, SC2016 for jq filters); cross-file globals are annotated
per file, so the source tree lints clean. The output is written to a temporary file and only moved
over `dist/oneclick.sh` after every check passes, so a failed build never leaves a truncated or
half-written release artefact behind. Edit `src/`, never `dist/`.

Release signing (OC-04): after `./build.sh --strict`, sign with the release key and commit all three
files: `openssl pkeyutl -sign -rawin -inkey oneclick-signing-key.pem -in dist/oneclick.sh -out dist/oneclick.sh.sig`
(`dist/oneclick.sh`, `dist/oneclick.sh.sha256`, `dist/oneclick.sh.sig`). The private key never enters
the repo; it lives only in the GitHub secret `ONECLICK_SIGNING_KEY`. The CI build job verifies the
committed `.sig` against the embedded public key; a `v*` tag runs `.github/workflows/release.yml`,
which re-signs with the secret, requires the result to match the committed `.sig` byte for byte, and
publishes the Release assets. To rotate the key: generate a new Ed25519 key, update the
`ONECLICK_SIGNING_KEY` secret, the embedded public key and `OC_SIGNING_KEY_ID` in `src/00-header.sh`,
then rebuild and re-sign dist before committing.

Pass `--strict` to make a missing `shellcheck` a build failure instead of a skip (CI uses it).

CI (`.github/workflows/build.yml`) runs the same build on every push, plus the unit tests, a smoke
test of `--version` / `--help`, a check that `dist/oneclick.sh` matches what `src/` produces, linting
of the helper scripts in `tools/`, and a bilingual check that `README.md` and `README.zh-CN.md` are
changed together — in either direction. The toolchain is pinned (shellcheck `v0.12.0` and bats-core
`1.14.0` downloaded with SHA-256 checks, `actions/checkout` pinned to a commit SHA), and a separate
matrix job runs a container smoke test on Debian 12, Debian 13, Ubuntu 22.04 and Rocky Linux 9
(RHEL-family dnf path) without systemd:
`--version` / `--help`, `--status --format json` (through the real `main()` with a stub `systemctl`)
and the full pure-function bats suite via `tools/container-smoke.sh`.

Requires **bash 4.0+** at runtime (`declare -gA`, `${var,,}`); bash 3.2 — the macOS default — exits
immediately with a clear message. Every supported Linux target ships bash 4 or newer.

Bash unit tests live in `tests/` and run with [bats-core](https://github.com/bats-core/bats-core):

```bash
bats tests/
```

```
src/00-header.sh            constants, protocol registry
src/lib/{os,ui,store,dl,net,cert,svc,share,upgrade,proto_common}.sh
src/proto/{vless_reality,hysteria2,snell,ss_rust,anytls,mieru}.sh
src/99-menu.sh              menu, CLI, main
```

Every release is verified end-to-end on a fresh Debian 13 (trixie) VPS before it is pushed.

## Credits

The design borrows from [Misaka-blog/hysteria-install](https://github.com/Misaka-blog/hysteria-install),
翠花's Snell.sh, [xOS/Shadowsocks-Rust](https://github.com/xOS/Shadowsocks-Rust),
[jinqians' menu](https://menu.jinqians.com), [mozisen/surge](https://github.com/mozisen/surge),
[enfein/mieru](https://github.com/enfein/mieru) (Mieru server),
[passeway/Snell](https://github.com/passeway/Snell) (AGPL-3.0; reference only — Snell dual-stack listening
and keeping random ports out of the ephemeral range), and —
for the Hysteria2 unit sandbox, upgrade restart semantics and version API — the official
[get.hy2.sh](https://github.com/apernet/hysteria) installer.
No upstream code is copied — their repositories declared no license, so they were used as
design reference only, and everything here is a reimplementation.

This repository's own code is **MIT** (see [LICENSE](LICENSE)).
Runtime components (Xray, Hysteria, sing-box, …) remain under their own licenses.
See [NOTICE.md](NOTICE.md) for details.
