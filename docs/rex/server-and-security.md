# Rex Server, Remote Access, and Security

Source: Rex docs (`https://www.superlogical.com/rex/docs/linux/*`, `freebsd/installation`, `server/device-policy`, `security/*`) as read on 2026-12-12 (Rex server build 2275 installed locally); facts may have changed.

Note: two docs pages (`linux/resources` and `server/resources-and-limits`) returned HTTP 404 (unpublished) on 2026-12-12. Resource limits noted below are gathered from other pages.

## Server modes and architecture

One Go binary (`/usr/bin/rex` on Linux, `/usr/local/bin/rex` on FreeBSD) serves as both CLI and server. It loads PAM dynamically at runtime (so even musl/Alpine builds are dynamically linked).

| Mode | Runs as | Started by | Socket / state |
| --- | --- | --- | --- |
| **Personal** | Current user | Any `rex` CLI command (autostart) or `rex server start` | `$XDG_RUNTIME_DIR/rex` (fallback `~/.local/state/rex/run`; override `REX_RUNTIME_DIR`). State: `~/.local/state/rex` (macOS: `~/Library/Application Support/rex`, Windows: `%LocalAppData%\rex`). |
| **Shared** | Locked system user `rex` (UID 729 on FreeBSD) | `rex.service` / `rex.socket` | `/run/rex/server.sock` (mode `0660`, group `rex`; FreeBSD `/var/run/rex/server.sock`). State: `/var/lib/rex` (FreeBSD `/var/db/rex`). Config: `/var/lib/rex/.config/rex/init.lua`. |
| **Login** | `root` broker → hands off to per-account servers | `rex-login-server.service` / `.socket` | `/run/rex/login-server.sock` (root only); account servers under `/run/rex/accounts/<account>` or user logind socket. |

- **Personal lifecycle:** autostarted servers exit ~10 s after the last session and last client close (`REX_AUTOSTART=0` disables autostart). `rex server start` persists. On Linux without `loginctl enable-linger`, logging out kills the user's personal server and all its sessions.
- **Shared NFS homes:** first host claims `~/.local/state/rex` via `machine-owner`; other hosts use `~/.local/state/rex/machines/<key>` keyed by `/etc/machine-id` (FreeBSD `kern.hostuuid`). `init.lua` stays shared.
- **Mutual exclusion:** shared and login servers share `/run/rex` and cannot run together. Personal servers coexist with either.

### Init systems and packaging

- **systemd:** ships disabled units `rex.service`, `rex.socket`, `rex-login-server.service`, `rex-login-server.socket`. Socket activation refuses `Accept=yes`, refuses world-connectable modes (`0666`), requires every `ListenStream=` to match `--listen`/`--extra-listen`, and requires `--allow-anonymous` for TCP `ListenStream=`. Personal user service via `rex server install` (no sudo).
- **OpenRC (Alpine):** `/etc/init.d/rex`, `/etc/init.d/rex-login-server` (`/etc/conf.d/*`); no socket activation.
- **FreeBSD `rc.d`:** `/usr/local/etc/rc.d/rex` and `rex-login-server`, configured in `/etc/rc.conf` (`rex_umask` defaults to `0007`), auto-restarts after 5 s.
- **Nix:** `rex.nixosModules.default` (`services.rex`, `services.rex.loginServer`, `programs.rex.devicePolicy`) and home-manager (`programs.rex`, `services.rex`, `programs.rex.sshGuard`).
- **Windows:** `rex server install [--user]` registers `RexServer-<SID>` Windows Service (Automatic Delayed Start, Event Log) or HKCU Run key, running with a reduced non-elevated token.
- **Packages** install the `rex` user/group, empty `/etc/rex/accounts.jsonc`, `/etc/pam.d/rex-login-server`, `xterm-rex` terminfo, and `/etc/ssh/ssh_config.d/50-rex.conf` (falls back to `xterm-256color` via `SetEnv`; requires OpenSSH ≥ 8.7 and breaks OpenSSH < 7.8). Channels: `stable`, `preview`, `snapshot`.

### Upgrades and version skew

Rex has **no live upgrade / fd handoff**:

| Server | On package upgrade | Running sessions | New binary takes effect |
| --- | --- | --- | --- |
| Shared | Restarted automatically | **All programs killed** (layouts restored; only trusted resumable programs come back) | Immediately |
| Login broker | Restarted automatically | Survive (per-account servers are separate processes) | Immediately |
| Account / Personal | Left running | Survive | After idle exit (~10 s) and restart |

- FreeBSD `pkg` and Windows do not auto-restart servers; WinGet fails while `rex.exe` is running.
- Client and server can differ in version; missing features return a version-mismatch error, and large skew refuses connection. An older Rex refuses to read newer on-disk formats rather than overwriting them.

## Remote access and multi-user

**Core model:** *"Rex trusts a caller based only on how they connect today."* There is **no built-in authentication** (no passwords, keys, or tokens); SSH-key authn/authz is planned. *"A connection to a server can do anything that server can."*

| Transport | Flag / URL | Modes | Caller identified? |
| --- | --- | --- | --- |
| Local socket / pipe | default | all | Yes (OS peer UID / SID) |
| SSH | `ssh://[USER@]HOST[:PORT][/SOCKET]` | personal, shared | Yes (SSH login) |
| Built-in Tailscale | `--tailscale` | personal, shared | Yes (owner by default; `--tailscale-allow-tailnet-members` widens) |
| Tailscale Serve | `--extra-listen tailnet-serve:///run/rex/serve.sock` | shared, login | Yes via tailscaled LocalAPI (not tagged devices) |
| Tailnet listener | `--extra-listen tailnet://:7297` | shared, login | Yes (`--tailnet-allow-identified` widens) |
| Plain HTTP / other VPN | `--extra-listen :7297` + `--allow-anonymous` | all | **No — full anonymous access** |

- **SSH bootstrap:** spawns the system `ssh` binary, locates `rex` on `PATH` or `~/.local/bin`, and proxies to the remote Unix socket (likely over stdio — inferred), autostarting the user's personal server.
- **Tailscale Serve footgun:** pointing Tailscale Serve at a `unix://` listener instead of `tailnet-serve://` succeeds without error but maps every tailnet caller to `tailscaled`'s OS account (usually `root`).
- **Device pairing:** connects across NATs without a VPN via Superlogical relays (`https://relays.superlogical.com/v1/relays.json`, TCP 443, UDP 3478 STUN, UPnP/NAT-PMP/PCP UDP 1900/5351), upgrading to direct UDP when possible. Tunnels use WireGuard with a pre-shared key (E2E encrypted; relays observe IPs, public keys, and traffic volume).
- **Shared server:** every member of group `rex` shares the `rex` OS account and can read/type into every session. Rex explicitly refuses to sandbox the service (*"Sandboxing would also restrict the programs people run in it, so the `rex` account is the security boundary"*).
- **Login server:** root broker maps caller principals (`tailscale:<login>`, `tailscale:tag:<t>`, `tailscale:*`, `peer:<uid>`, `identified`, `anonymous`) to OS accounts via `/etc/rex/accounts.jsonc`, opens a PAM account/session stack (rlimits, logind session, env; no password prompt), spawns/reuses that user's server, and hands off the connection (likely passing the fd over a Unix socket — inferred). `"*"` matches UID ≥ 1000 (`root` and system accounts must be named explicitly; `anonymous` is barred from `"*"` and `root`). `SIGHUP` / `systemctl reload` reloads and drops revoked connections.

## Device policy

Admin-locked policy file (no CLI flag or env var can override it):

- Linux: `/etc/rex/device-policy.jsonc`; FreeBSD: `/usr/local/etc/rex/device-policy.jsonc`.
- macOS: `/Library/Application Support/rex/device-policy.jsonc` or MDM profile domain `com.superlogical.rex`, forced key `RexDevicePolicy`.
- Windows: `C:\Program Files\Rex\device-policy.jsonc` or `HKLM\SOFTWARE\Policies\Superlogical\Rex\RexDevicePolicy` (`HKCU` and `defaults write` ignored).
- **Keys (`version: 1`):** `managed_by`, `allow_remote_access`, `allow_tailscale`, `allow_anonymous`, `allow_pairing`, `websocket_origins`, `minimum_version`.
- **Tamper & merge rules:** multiple stores merge to the strictest value per key. Files and parent directories must be root-owned (Windows: Administrators/SYSTEM/TrustedInstaller), non-group/world-writable, and not symlinks. Any untrusted or malformed store **fails closed (all remote features locked)** and makes `rex server device-policy` exit `1`.
- **Gaps:** re-checked once per minute for Tailscale/pairing, but **already-open listeners (TCP, tailnet, serve) and `websocket_origins` persist until server restart**. Does not control local capabilities (spawning, Lua config, block plugins, agents), update checks, or iOS.

## Resources, privacy, and cryptography

- **Resource limits (scattered facts; dedicated doc pages 404):** `--max-sessions` (default 64 in CLI reference), `--max-blocks` (1024), `--max-windows` (64), `--max-panes` (64); PAM/login-class rlimits in login mode; ~64 MiB scrollback per terminal (from CLI doc); no cgroups or per-pane CPU/memory quotas documented.
- **Privacy & telemetry:** no telemetry, analytics, crash reporting, or licence checks in server/CLI; zero outbound traffic by default. Mac app runs Sparkle update checks (~daily, hourly on snapshot) to `blob.superlogical.com` that **cannot be turned off**. Egress hosts: `{blob,pkgs,dl,relays}.superlogical.com`, Tailscale control/DERP, `acme-v02.api.letsencrypt.org`.
- **Cryptography:**

| Channel | Key exchange | Post-quantum? |
| --- | --- | --- |
| Rex TLS (HTTPS, WebSocket, tailnet, login server) & Superlogical hosts | `X25519MLKEM768` (Go default) | Yes |
| Built-in Tailscale peer-to-peer | WireGuard + ML-KEM-768 hybrid | Yes (when peer supports) |
| Tailscale control plane | `X25519` | No |
| Pairing tunnels | WireGuard + PSK | Claimed via PSK (PSK derivation undocumented) |
| `ssh://` (desktop) | System `ssh` (OpenSSH ≥ 10 uses `mlkem768x25519-sha256`; macOS defaults prefer P-256; Windows OpenSSH 9.5 classical) | Depends |
| iOS SSH | `swift-nio-ssh` | No |

- **Package & binary signing (all classical today):** apt/rpm/pacman OpenPGP RSA-4096 (offline primary `E28636AC71905C6DDE40C1EDFAA6B80F641307A7`, signing subkey `E032B88AE0C279B9EA9BDF27C00363666EE29BCE`); Alpine/FreeBSD RSA-4096/SHA-256 (`hello@superlogical.com-33cd23a8`); Windows Authenticode (Azure Artifact Signing); macOS Developer ID + notarization; Sparkle Ed25519. PQ signing is planned.
- **Enterprise status (`adopt-rex-at-work`):** privacy policy, device policy, and egress docs complete; binary signing docs in progress; authn/authz planned; EULA, VDP, SOC 2, and Tailscale-free builds in progress.

## Security gaps relevant to nd7

1. **No built-in authentication:** transport-only trust; plain HTTP listeners are anonymous full-access.
2. **No authorization inside a server:** no per-session/per-pane ACLs, no read-only roles, no capability scoping for agents; shared-server users can type into each other's panes.
3. **No pane or agent sandboxing:** deliberately omitted on the server.
4. **No tamper-evident audit log:** operational journal logs only; no record of input injection, capture, spawn, or policy changes.
5. **Device policy gaps:** open listeners survive policy tightening until restart; no local capability restrictions; no signed policies.
6. **Shared-server upgrades kill all sessions:** no PTY fd-holder or `SCM_RIGHTS` exec handoff.
7. **Plaintext persisted state:** snapshots and resume commands sit unencrypted at mode `0600`.
8. **Footguns:** `unix://` vs. `tailnet-serve://` silently escalates to root; `:7297` binds all interfaces; Linux logout kills personal servers without linger.
9. **Crypto & supply chain:** classical signatures only, undocumented pairing PSK provenance, classical iOS SSH, `curl | sh` installer without SLSA/Sigstore provenance.
