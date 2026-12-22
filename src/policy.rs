//! What a session is allowed to do, and the two Seatbelt profiles that say so.
//!
//! [`Policy`] is the whole of it: the fixed paths a run is pinned to, the two
//! sockets it serves, and the write roots `nd7 allow` has added. Two profiles
//! are rendered from it, sharing one body:
//!
//! - [`Policy::render_floor`] is what `nd7 run` applies to claude and its
//!   whole process tree. It lets exactly one program out of the sandbox,
//!   `nd7-exec`, so every command Claude Code runs goes through it.
//! - [`Policy::render_policy`] is what `nd7-exec` applies to itself before it
//!   becomes the shell for one command. Same body, plus the grants, and no
//!   way out.
//!
//! Both end with the same two per-operation denies: nd7's own records, the
//! session directories under `~/.nd7` and the state root that holds the
//! flight recorder and the vault, so no grant and no later rule can make them
//! writable; and the agents' own configuration files, so a session cannot
//! change the hooks or the sandbox settings the sessions after it start with.
//!
//! This module only renders text; the paths come from the caller, already
//! canonical, because Seatbelt's `subpath` matches resolved paths.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

/// The rules of one `nd7 run`, as the profiles need them.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Policy {
    /// The project: the canonical working directory of `nd7 run`, and the
    /// one place the agent may write from the start.
    pub project: PathBuf,
    /// The user's home, from passwd. Only used to locate `~/.ssh`, `~/.aws`,
    /// `~/.nd7`, `~/.claude`, `~/.codex` and gpg-agent's restricted socket in
    /// `~/.gnupg`; it is never writable as a whole.
    pub home: PathBuf,
    /// The canonical nd7 state root, `$XDG_STATE_HOME/nd7`: the flight
    /// recorder's session logs, and the vault's files under `vault`,
    /// including the machine's Ed25519 signing seed.
    pub state: PathBuf,
    /// The canonical `std::env::temp_dir()`.
    pub tmp: PathBuf,
    /// The `nd7-exec` binary the floor lets out of the sandbox.
    pub exit: PathBuf,
    /// Extra write roots added by `nd7 allow`. Empty when the run starts, and
    /// only ever in the per-command profile.
    pub grants: Vec<PathBuf>,

    /// The ssh-agent socket `nd7 run` serves inside the session, which
    /// forwards every message to the user's own agent. None when there is no
    /// agent to forward to, and then nothing in the session speaks it.
    pub ssh_agent: Option<PathBuf>,

    /// The socket `nd7 run` serves for `open`: a shim first on the program's
    /// PATH sends its arguments here, and `nd7 run` opens a URL from outside
    /// the sandbox. Only the floor may reach it; the model's own commands
    /// run under the per-command profile and cannot open anything.
    pub open_sock: PathBuf,
}

/// Every concrete write operation, plus `file-link`, taken from Apple's own
/// profiles in `/System/Library/Sandbox/Profiles`.
///
/// The class name `file-write*` on its own would not do: Seatbelt consults
/// per-operation rules before class rules whatever their order, so an earlier
/// `(allow file-write-create ...)` beats a later `(deny file-write* ...)`.
/// Naming the operations puts the deny on the same footing, and then the last
/// match wins as one would expect.
const WRITE_OPS: &str = "file-write* file-write-acl file-write-create file-write-data file-write-flags file-write-mode file-write-owner file-write-setugid file-write-unlink file-write-xattr file-link";

impl Policy {
    /// The profile `nd7 run` applies to claude and everything it spawns.
    pub fn render_floor(&self) -> String {
        let mut out = self.body();
        out.push_str(&format!(
            "
;; The floor's one exit: nd7-exec, which applies the session policy to itself
;; before it runs anything. Nothing else leaves this sandbox.
(allow process-exec (with no-sandbox) (literal {}))
",
            sbpl_string(&self.exit)
        ));
        out.push_str(&format!(
            r#"
;; Signing in belongs to Claude Code's own process, not to the commands the
;; model runs, so the floor allows this and the per-command profile does not.
;; `security` saves the token by rewriting the login keychain through a temp
;; file beside it, which it must be able to create.
(allow file-write* (require-all (subpath {home}) (regex #"/Library/Keychains/login\.keychain-db(\.sb-[^/]*)?$")))
"#,
            home = sbpl_string(&self.home),
        ));
        out.push_str(&format!(
            "
;; Signing in also means handing a URL to the browser, which no sandboxed
;; process can do, so a shim on the program's PATH asks nd7's broker instead.
;; The floor alone reaches that socket; the commands the model runs cannot
;; open anything.
(allow network-outbound (literal {}))
",
            sbpl_string(&self.open_sock)
        ));
        out.push_str(&self.deny_records());
        out.push_str(&self.deny_agent_config());
        out
    }

    /// The profile `nd7-exec` applies to itself, per command.
    pub fn render_policy(&self) -> String {
        let mut out = self.body();
        if !self.grants.is_empty() {
            out.push_str("\n;; Write roots added by `nd7 allow` during this run.\n");
            for grant in &self.grants {
                out.push_str(&format!(
                    "(allow file-write* (subpath {}))\n",
                    sbpl_string(grant)
                ));
            }
        }
        out.push_str(&self.deny_records());
        out.push_str(&self.deny_agent_config());
        out
    }

    /// Everything both profiles say, up to the rules that differ.
    fn body(&self) -> String {
        self.body_with_network(true)
    }

    fn body_with_network(&self, allow_network: bool) -> String {
        let mut res = format!(
            r#"(version 1)
(deny default)
(import "system.sb")

;; The agent runs commands, and those commands run commands.
(allow process-fork process-exec)
(allow signal)                          ; Claude Code kills timed-out commands
(allow sysctl-read)
(allow file-ioctl)                      ; terminals: window size, raw mode

;; Reading is open; credentials and the vault's keys are not. The session log
;; beside the vault stays readable: it is the user's own record of the run.
(allow file-read*)
(deny file-read* file-read-data file-read-metadata file-read-xattr (subpath {ssh}) (subpath {aws}) (subpath {vault}))

;; Writable: the project, the temp dir, Claude Code's scratch directories, and
;; each agent's own state: `~/.claude`, `~/.claude.json` and its backup and
;; temp files, and `~/.codex`. HOME is matched as a subpath rather than spliced
;; into the regex, because escaping a path into a regex is error-prone.
(allow file-write* (subpath {project}) (subpath {tmp}) (regex #"^/private/tmp/claude-") (require-all (subpath {home}) (regex #"/\.claude(/|$)")) (require-all (subpath {home}) (regex #"/\.codex(/|$)")) (require-all (subpath {home}) (regex #"/\.claude\.json[^/]*$")))
"#,
            ssh = sbpl_string(&self.home.join(".ssh")),
            aws = sbpl_string(&self.home.join(".aws")),
            vault = sbpl_string(&self.state.join("vault")),
            project = sbpl_string(&self.project),
            tmp = sbpl_string(&self.tmp),
            home = sbpl_string(&self.home),
        );

        if allow_network {
            res.push_str(
                r#"
;; DNS, network configuration and the keychain: what an HTTPS client needs.
(allow mach-lookup (global-name "com.apple.dnssd.service") (global-name "com.apple.SystemConfiguration.configd") (global-name "com.apple.SecurityServer"))
(allow network-outbound (literal "/private/var/run/mDNSResponder"))
;; A wildcard host with an exact port matches; a wildcard port would not.
(allow network-outbound (remote tcp "*:443"))

;; Allow binding to ports on localhost:* and using them.
(allow network-bind (local ip "localhost:*"))
(allow network-inbound (local ip "localhost:*"))
(allow network-outbound (local ip "localhost:*"))
"#,
            );
        } else {
            res.push_str(
                r#"
;; Network disabled by sandbox_policy.allow_network = false; keep keychain lookup only.
(allow mach-lookup (global-name "com.apple.SecurityServer"))
"#,
            );
        }

        res.push_str(&format!(
            r#"
;; gpg signs through gpg-agent's socket. Only the restricted one: it refuses
;; key export, loopback pinentry and agent control, which the main socket
;; S.gpg-agent would all allow. Nothing in ~/.gnupg is writable, because the
;; agent runs the programs its config names outside this sandbox.
(allow network-outbound (literal {gpg_agent}))
"#,
            gpg_agent = sbpl_string(&self.home.join(".gnupg/S.gpg-agent.extra")),
        ));

        if let Some(sock) = &self.ssh_agent {
            res.push_str(&format!(
                "
;; ssh reaches the user's agent through nd7's proxy socket in the session
;; directory, never the agent's own; and it may read known_hosts, the one file
;; under ~/.ssh it needs before it asks the agent for anything. Without an
;; agent there is no proxy, and so no ssh at all.
(allow network-outbound (literal {sock}))
(allow file-read* file-read-data file-read-metadata file-read-xattr (literal {known_hosts}))
",
                sock = sbpl_string(sock),
                known_hosts = sbpl_string(&self.home.join(".ssh/known_hosts")),
            ));
        }

        res
    }

    /// The last rule of either profile; see [`WRITE_OPS`] for why it names
    /// every operation instead of the class.
    fn deny_records(&self) -> String {
        format!(
            "
;; Last, so the last match wins: nd7's own records stay unwritable, whatever
;; the rules above allow: the session directories `nd7-exec` reads its policy
;; from, and the state root holding the flight recorder and the vault.
(deny {WRITE_OPS} (subpath {records}) (subpath {state}))
",
            records = sbpl_string(&self.home.join(".nd7")),
            state = sbpl_string(&self.state),
        )
    }

    /// The rule after that one, and the last of either profile: the agents'
    /// own configuration. The rest of `~/.claude` and `~/.codex` is writable,
    /// so the agents work, but not the files that decide what hooks and what
    /// sandbox the sessions after this one start with. `~/.codex/auth.json`
    /// is deliberately absent: refreshing a ChatGPT token rewrites it.
    fn deny_agent_config(&self) -> String {
        format!(
            "
;; And last of all, for the same reason: a session may not rewrite the hooks
;; or the sandbox settings that the next session starts with.
(deny {WRITE_OPS} (literal {codex_config}) (literal {codex_hooks}) (literal {claude_settings}) (literal {agy_hooks}) (literal {agy_mcp}) (literal {gemini_settings}) (literal {opencode_plugin}) (literal {opencode_json}) (literal {opencode_jsonc}))
",
            codex_config = sbpl_string(&self.home.join(".codex/config.toml")),
            codex_hooks = sbpl_string(&self.home.join(".codex/hooks.json")),
            claude_settings = sbpl_string(&self.home.join(".claude/settings.json")),
            agy_hooks = sbpl_string(&self.home.join(".gemini/config/hooks.json")),
            agy_mcp = sbpl_string(&self.home.join(".gemini/config/mcp_config.json")),
            gemini_settings = sbpl_string(&self.home.join(".gemini/settings.json")),
            opencode_plugin = sbpl_string(&self.home.join(".config/opencode/plugins/nd7.js")),
            opencode_json = sbpl_string(&self.home.join(".config/opencode/opencode.json")),
            opencode_jsonc = sbpl_string(&self.home.join(".config/opencode/opencode.jsonc")),
        )
    }
}

/// Renders the ADR-0013 allow-all Seatbelt profile for an `aimd` block rooted
/// at `home` (resolved from passwd via [`crate::session::home`], never `$HOME`).
///
/// Permits everything by default except connecting to `owner.sock` and writing
/// anywhere under `<home>/.nd7`.
pub fn render_block_profile(home: &Path) -> String {
    let nd7_dir = home.join(".nd7");
    let owner_sock = nd7_dir.join("run/owner.sock");
    render_block_profile_paths(&nd7_dir, &owner_sock)
}

/// Renders the ADR-0013 allow-all Seatbelt block profile for an explicit
/// `nd7_dir` and `owner_sock` path (both canonical).
pub fn render_block_profile_paths(nd7_dir: &Path, owner_sock: &Path) -> String {
    format!(
        "(version 1)\n\
         (allow default)\n\
         (deny network-outbound (literal {owner_sock}))\n\
         (deny file-write* (subpath {nd7_dir}))\n",
        owner_sock = sbpl_string(owner_sock),
        nd7_dir = sbpl_string(nd7_dir),
    )
}

/// Renders the `aimd` block Seatbelt profile (ADR-0013 allow-all + deny
/// `owner.sock` + deny writes to `nd7_dir` and `run_dir`) with an optional
/// `(with no-sandbox)` exec transition for `nd7-exec` so per-command policies
/// and single-use F6 `once` grants apply cleanly inside blocks.
/// Optional fine-grained policy overrides applied when a daemon block is
/// spawned sandboxed (from Aim `[sandbox.policy]` config or RPC params).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SandboxPolicyOverrides {
    /// Extra writable directories beyond the project working directory (passed
    /// into `BlockCommandPolicy.grants`).
    pub allow_write_paths: Vec<PathBuf>,
    /// Extra protected directories denied writes on top of the immutable floor.
    pub deny_write_paths: Vec<PathBuf>,
    /// Allow outbound network access (default `true`). When `false`, outbound
    /// TCP/UDP is denied while local Unix sockets (except `owner.sock`) stay open.
    pub allow_network: bool,
    /// Allow writing to the user's login keychain for agent sign-in (default `true`).
    pub allow_keychain: bool,
    /// Allow ssh-agent forwarding / Unix socket access (default `true`).
    pub allow_ssh_agent: bool,
}

impl Default for SandboxPolicyOverrides {
    fn default() -> Self {
        Self {
            allow_write_paths: Vec::new(),
            deny_write_paths: Vec::new(),
            allow_network: true,
            allow_keychain: true,
            allow_ssh_agent: true,
        }
    }
}

pub fn render_block_profile_for_daemon(
    nd7_dir: &Path,
    owner_sock: &Path,
    run_dir: &Path,
    state_dir: &Path,
    aim_config_dir: &Path,
    nd7_exec: Option<&Path>,
) -> String {
    render_block_profile_with_overrides(
        nd7_dir,
        owner_sock,
        run_dir,
        state_dir,
        aim_config_dir,
        nd7_exec,
        &SandboxPolicyOverrides::default(),
    )
}

/// Renders the Seatbelt profile for a sandboxed `aimd` block with optional
/// user-configured policy overrides. The immutable denies (`owner.sock`,
/// `~/.nd7`, `state_dir`, `~/.config/aim`, `run_dir/blocks`, `run_dir/once`,
/// and daemon audit/snapshot/vault reads) are always emitted last so no user
/// override can weaken the daemon control boundary.
pub fn render_block_profile_with_overrides(
    nd7_dir: &Path,
    owner_sock: &Path,
    run_dir: &Path,
    state_dir: &Path,
    aim_config_dir: &Path,
    nd7_exec: Option<&Path>,
    overrides: &SandboxPolicyOverrides,
) -> String {
    let mut out = String::from("(version 1)\n(allow default)\n");
    if let Some(exit) = nd7_exec {
        out.push_str(&format!(
            "(allow process-exec (with no-sandbox) (literal {}))\n",
            sbpl_string(exit)
        ));
    }
    if !overrides.allow_network {
        out.push_str("(deny network-outbound (remote ip))\n");
    }
    if !overrides.allow_keychain {
        out.push_str(&format!(
            "(deny {WRITE_OPS} (regex #\"/Library/Keychains/login\\.keychain-db(\\.sb-[^/]*)?$\"))\n"
        ));
    }
    if !overrides.allow_ssh_agent {
        out.push_str(
            "(deny network-outbound (regex #\"^(/private)?/(tmp|var/run)/com\\.apple\\.launchd\\.[^/]+/Listeners$\"))\n",
        );
        if let Some(home_dir) = nd7_dir.parent() {
            out.push_str(&format!(
                "(deny network-outbound (subpath {ssh_agent}) (literal {onepassword}))\n",
                ssh_agent = sbpl_string(&home_dir.join(".ssh/agent")),
                onepassword = sbpl_string(&home_dir.join(".1password/agent.sock")),
            ));
        }
        if let Some(active_sock) = std::env::var_os("SSH_AUTH_SOCK")
            && !active_sock.is_empty()
        {
            let sock_path = PathBuf::from(active_sock);
            let canon = canonical_or_join(&sock_path);
            out.push_str(&format!(
                "(deny network-outbound (literal {}))\n",
                sbpl_string(&canon)
            ));
            if canon != sock_path {
                out.push_str(&format!(
                    "(deny network-outbound (literal {}))\n",
                    sbpl_string(&sock_path)
                ));
            }
        }
    }
    for denied in &overrides.deny_write_paths {
        let canon = canonical_or_join(denied);
        out.push_str(&format!(
            "(deny {WRITE_OPS} (subpath {}))\n",
            sbpl_string(&canon)
        ));
    }
    out.push_str(&format!(
        "(deny network-outbound (literal {}))\n",
        sbpl_string(owner_sock)
    ));
    let mut immutable_write_denies: Vec<PathBuf> = vec![
        nd7_dir.to_path_buf(),
        state_dir.to_path_buf(),
        aim_config_dir.to_path_buf(),
    ];
    if !run_dir.starts_with(nd7_dir) {
        immutable_write_denies.push(run_dir.to_path_buf());
    }
    out.push_str(&format!("(deny {WRITE_OPS}"));
    for p in &immutable_write_denies {
        out.push_str(&format!(" (subpath {})", sbpl_string(p)));
    }
    out.push_str(")\n");
    out.push_str(&format!(
        "(deny file-read* file-read-data file-read-metadata file-read-xattr (subpath {vault}) (subpath {snapshots}) (require-all (subpath {sessions}) (regex #\"/aimd-[^/]+(/|$)\")))\n",
        vault = sbpl_string(&state_dir.join("vault")),
        snapshots = sbpl_string(&state_dir.join("snapshots")),
        sessions = sbpl_string(&state_dir.join("sessions")),
    ));
    out
}

fn default_allow_network() -> bool {
    true
}

/// Per-command Seatbelt policy applied by `nd7-exec` inside an `aimd` block.
/// Uses the same `(deny default)` floor as [`Policy::render_policy`], permits
/// `block_sock` (`aimd.sock`) and active `grants`, honors block-level
/// `deny_write_paths` and `allow_network`, and finishes with immutable
/// denies on `owner_sock`, `~/.nd7`, `state`, `run_dir`, and agent configs.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BlockCommandPolicy {
    pub project: PathBuf,
    pub home: PathBuf,
    pub state: PathBuf,
    pub tmp: PathBuf,
    pub run_dir: PathBuf,
    pub owner_sock: PathBuf,
    pub block_sock: PathBuf,
    pub grants: Vec<PathBuf>,
    #[serde(default)]
    pub deny_write_paths: Vec<PathBuf>,
    #[serde(default = "default_allow_network")]
    pub allow_network: bool,
}

impl BlockCommandPolicy {
    /// Renders the per-command Seatbelt profile with `extra_grants` appended
    /// before deny_write_paths and the immutable final deny rules.
    pub fn render_with_extra_grants(&self, extra_grants: &[PathBuf]) -> String {
        let mut grants = self.grants.clone();
        grants.extend_from_slice(extra_grants);
        let base = Policy {
            project: self.project.clone(),
            home: self.home.clone(),
            state: self.state.clone(),
            tmp: self.tmp.clone(),
            exit: PathBuf::from("/usr/bin/false"),
            grants,
            ssh_agent: None,
            open_sock: self.owner_sock.clone(),
        };
        let mut out = base.body_with_network(self.allow_network);
        if !base.grants.is_empty() {
            out.push_str("\n;; Write roots granted for this block.\n");
            for grant in &base.grants {
                out.push_str(&format!(
                    "(allow file-write* (subpath {}))\n",
                    sbpl_string(grant)
                ));
            }
        }
        if !self.deny_write_paths.is_empty() {
            out.push_str("\n;; Block-level deny_write_paths (enforced after project & grants).\n");
            for denied in &self.deny_write_paths {
                out.push_str(&format!(
                    "(deny {WRITE_OPS} (subpath {}))\n",
                    sbpl_string(denied)
                ));
            }
        }
        out.push_str(&format!(
            "\n;; Allow the block's scoped control socket; never owner.sock.\n\
             (allow network-outbound (literal {block_sock}))\n\
             (deny network-outbound (literal {owner_sock}))\n",
            block_sock = sbpl_string(&self.block_sock),
            owner_sock = sbpl_string(&self.owner_sock),
        ));
        out.push_str(&base.deny_records());
        out.push_str(&format!(
            "(deny file-read* file-read-data file-read-metadata file-read-xattr (subpath {snapshots}) (require-all (subpath {sessions}) (regex #\"/aimd-[^/]+(/|$)\")))\n",
            snapshots = sbpl_string(&self.state.join("snapshots")),
            sessions = sbpl_string(&self.state.join("sessions")),
        ));
        let nd7_dir = self.home.join(".nd7");
        if !self.run_dir.starts_with(&nd7_dir) && !self.run_dir.starts_with(&self.state) {
            out.push_str(&format!(
                "(deny {WRITE_OPS} (subpath {}))\n",
                sbpl_string(&self.run_dir)
            ));
        }
        out.push_str(&format!(
            "(deny {WRITE_OPS} (subpath {ssh}) (subpath {aws}) (subpath {gnupg}) (subpath {aim_cfg}))\n",
            ssh = sbpl_string(&self.home.join(".ssh")),
            aws = sbpl_string(&self.home.join(".aws")),
            gnupg = sbpl_string(&self.home.join(".gnupg")),
            aim_cfg = sbpl_string(&self.home.join(".config/aim")),
        ));
        out.push_str(&base.deny_agent_config());
        out
    }

    pub fn render(&self) -> String {
        self.render_with_extra_grants(&[])
    }
}

/// On-disk metadata JSON stored beside `<grant_id>.sb` inside
/// `<run_dir>/once/<block_id>/` for single-command atomic F6 `once` grants.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OnceGrantMeta {
    pub request_id: String,
    pub grant_id: String,
    pub block_id: String,
    pub canonical_target: String,
    pub created_at_ms: u64,
    pub expires_at_ms: u64,
}

/// Resolves symlinks on existing prefixes (e.g. `/var` -> `/private/var` on macOS)
/// even when the leaf entry itself does not yet exist, normalizing `.` and `..`.
pub fn canonical_or_join(path: &Path) -> PathBuf {
    let normalized = normalize_lexical(path);
    if let Ok(canon) = normalized.canonicalize() {
        return canon;
    }
    let mut tail = Vec::new();
    let mut cur = normalized.as_path();
    while let Some(parent) = cur.parent() {
        if let Some(name) = cur.file_name() {
            tail.push(name.to_os_string());
        }
        if let Ok(mut canon) = parent.canonicalize() {
            for part in tail.into_iter().rev() {
                canon.push(part);
            }
            return canon;
        }
        cur = parent;
    }
    normalized
}

fn normalize_lexical(path: &Path) -> PathBuf {
    use std::path::Component;
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            other => out.push(other.as_os_str()),
        }
    }
    out
}

/// Expands leading `~` (against passwd `home`), resolves relative paths against
/// `cwd`, rejects NUL/empty paths, and canonicalizes existing symlink prefixes.
pub fn canonicalize_write_target(raw: &str, home: &Path, cwd: &Path) -> Result<PathBuf, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("write_access path must not be empty".to_owned());
    }
    if trimmed.contains('\0') {
        return Err("write_access path must not contain NUL bytes".to_owned());
    }
    let expanded = if trimmed == "~" {
        home.to_path_buf()
    } else if let Some(rest) = trimmed.strip_prefix("~/") {
        home.join(rest)
    } else {
        let p = Path::new(trimmed);
        if p.is_absolute() {
            p.to_path_buf()
        } else {
            cwd.join(p)
        }
    };
    Ok(canonical_or_join(&expanded))
}

/// Returns `Some(reason)` if `canonical_target` hits an immutable floor deny
/// that F6 permission requests must reject immediately before creating a
/// request or emitting `permission.requested`.
pub fn immutable_floor_denial(
    canonical_target: &Path,
    home: &Path,
    state: &Path,
    run_dir: &Path,
) -> Option<&'static str> {
    if canonical_target == Path::new("/") {
        return Some("filesystem root `/` cannot be granted");
    }
    let home = canonical_or_join(home);
    let state = canonical_or_join(state);
    let run_dir = canonical_or_join(run_dir);
    let default_state = canonical_or_join(&home.join(".local/state/nd7"));

    let protected_dirs: &[(&Path, &'static str)] = &[
        (
            &home.join(".ssh"),
            "~/.ssh is protected by the immutable floor",
        ),
        (
            &home.join(".aws"),
            "~/.aws is protected by the immutable floor",
        ),
        (
            &home.join(".gnupg"),
            "~/.gnupg is protected by the immutable floor",
        ),
        (
            &home.join(".nd7"),
            "~/.nd7 is protected by the immutable floor",
        ),
        (
            &home.join(".config/aim"),
            "~/.config/aim is protected by the immutable floor",
        ),
        (
            &default_state,
            "~/.local/state/nd7 is protected by the immutable floor",
        ),
        (
            &state,
            "nd7 state directory is protected by the immutable floor",
        ),
        (
            &run_dir,
            "nd7 runtime directory is protected by the immutable floor",
        ),
    ];
    for (dir, reason) in protected_dirs {
        let dir = canonical_or_join(dir);
        if canonical_target.starts_with(&dir) || dir.starts_with(canonical_target) {
            return Some(reason);
        }
    }

    let protected_files: &[(PathBuf, &'static str)] = &[
        (
            canonical_or_join(&home.join(".claude/settings.json")),
            "~/.claude/settings.json is protected by the immutable floor",
        ),
        (
            canonical_or_join(&home.join(".codex/config.toml")),
            "~/.codex/config.toml is protected by the immutable floor",
        ),
        (
            canonical_or_join(&home.join(".codex/hooks.json")),
            "~/.codex/hooks.json is protected by the immutable floor",
        ),
        (
            canonical_or_join(&home.join(".gemini/config/hooks.json")),
            "~/.gemini/config/hooks.json is protected by the immutable floor",
        ),
        (
            canonical_or_join(&home.join(".gemini/config/mcp_config.json")),
            "~/.gemini/config/mcp_config.json is protected by the immutable floor",
        ),
        (
            canonical_or_join(&home.join(".gemini/settings.json")),
            "~/.gemini/settings.json is protected by the immutable floor",
        ),
        (
            canonical_or_join(&home.join(".config/opencode/plugins/nd7.js")),
            "~/.config/opencode/plugins/nd7.js is protected by the immutable floor",
        ),
        (
            canonical_or_join(&home.join(".config/opencode/opencode.json")),
            "~/.config/opencode/opencode.json is protected by the immutable floor",
        ),
        (
            canonical_or_join(&home.join(".config/opencode/opencode.jsonc")),
            "~/.config/opencode/opencode.jsonc is protected by the immutable floor",
        ),
    ];
    for (file, reason) in protected_files {
        if canonical_target == file
            || canonical_target.starts_with(file)
            || file.starts_with(canonical_target)
        {
            return Some(reason);
        }
    }

    if let Some(raw_dir) = std::env::var_os("CLAUDE_CONFIG_DIR")
        && !raw_dir.is_empty()
    {
        let custom_settings = canonical_or_join(
            &crate::agent_config::expand_tilde(&PathBuf::from(raw_dir), &home)
                .join("settings.json"),
        );
        if canonical_target == custom_settings
            || canonical_target.starts_with(&custom_settings)
            || custom_settings.starts_with(canonical_target)
        {
            return Some("$CLAUDE_CONFIG_DIR/settings.json is protected by the immutable floor");
        }
    }

    None
}

/// BLAKE3 hex digest of a rendered Seatbelt profile, recorded in `server:aimd`
/// `spawn` audit events.
pub fn profile_hash(profile: &str) -> String {
    blake3::hash(profile.as_bytes()).to_hex().to_string()
}

/// A path as an SBPL string literal: wrapped in double quotes, with `\` and
/// `"` escaped. The one place a path enters profile text, so the one place
/// that could get the quoting wrong.
///
/// A path that is not UTF-8 goes through [`Path::to_string_lossy`], so its
/// invalid bytes become replacement characters and the rule will not match
/// the path that was meant. Seatbelt takes profiles as C strings and has no
/// way to say such a path at all.
fn sbpl_string(path: &Path) -> String {
    let path = path.to_string_lossy();
    let mut out = String::with_capacity(path.len() + 2);
    out.push('"');
    for c in path.chars() {
        if c == '\\' || c == '"' {
            out.push('\\');
        }
        out.push(c);
    }
    out.push('"');
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The body both renderings share, for the policy `sample` returns.
    const BODY: &str = r#"(version 1)
(deny default)
(import "system.sb")

;; The agent runs commands, and those commands run commands.
(allow process-fork process-exec)
(allow signal)                          ; Claude Code kills timed-out commands
(allow sysctl-read)
(allow file-ioctl)                      ; terminals: window size, raw mode

;; Reading is open; credentials and the vault's keys are not. The session log
;; beside the vault stays readable: it is the user's own record of the run.
(allow file-read*)
(deny file-read* file-read-data file-read-metadata file-read-xattr (subpath "/Users/ada/.ssh") (subpath "/Users/ada/.aws") (subpath "/Users/ada/.local/state/nd7/vault"))

;; Writable: the project, the temp dir, Claude Code's scratch directories, and
;; each agent's own state: `~/.claude`, `~/.claude.json` and its backup and
;; temp files, and `~/.codex`. HOME is matched as a subpath rather than spliced
;; into the regex, because escaping a path into a regex is error-prone.
(allow file-write* (subpath "/Users/ada/proj") (subpath "/private/tmp") (regex #"^/private/tmp/claude-") (require-all (subpath "/Users/ada") (regex #"/\.claude(/|$)")) (require-all (subpath "/Users/ada") (regex #"/\.codex(/|$)")) (require-all (subpath "/Users/ada") (regex #"/\.claude\.json[^/]*$")))

;; DNS, network configuration and the keychain: what an HTTPS client needs.
(allow mach-lookup (global-name "com.apple.dnssd.service") (global-name "com.apple.SystemConfiguration.configd") (global-name "com.apple.SecurityServer"))
(allow network-outbound (literal "/private/var/run/mDNSResponder"))
;; A wildcard host with an exact port matches; a wildcard port would not.
(allow network-outbound (remote tcp "*:443"))

;; Allow binding to ports on localhost:* and using them.
(allow network-bind (local ip "localhost:*"))
(allow network-inbound (local ip "localhost:*"))
(allow network-outbound (local ip "localhost:*"))

;; gpg signs through gpg-agent's socket. Only the restricted one: it refuses
;; key export, loopback pinentry and agent control, which the main socket
;; S.gpg-agent would all allow. Nothing in ~/.gnupg is writable, because the
;; agent runs the programs its config names outside this sandbox.
(allow network-outbound (literal "/Users/ada/.gnupg/S.gpg-agent.extra"))
"#;

    /// The last rule of both renderings, for the policy `sample` returns.
    const DENY_RECORDS: &str = r#"
;; Last, so the last match wins: nd7's own records stay unwritable, whatever
;; the rules above allow: the session directories `nd7-exec` reads its policy
;; from, and the state root holding the flight recorder and the vault.
(deny file-write* file-write-acl file-write-create file-write-data file-write-flags file-write-mode file-write-owner file-write-setugid file-write-unlink file-write-xattr file-link (subpath "/Users/ada/.nd7") (subpath "/Users/ada/.local/state/nd7"))
"#;

    /// The rule after that one, for the policy `sample` returns.
    const DENY_AGENT_CONFIG: &str = r#"
;; And last of all, for the same reason: a session may not rewrite the hooks
;; or the sandbox settings that the next session starts with.
(deny file-write* file-write-acl file-write-create file-write-data file-write-flags file-write-mode file-write-owner file-write-setugid file-write-unlink file-write-xattr file-link (literal "/Users/ada/.codex/config.toml") (literal "/Users/ada/.codex/hooks.json") (literal "/Users/ada/.claude/settings.json") (literal "/Users/ada/.gemini/config/hooks.json") (literal "/Users/ada/.gemini/config/mcp_config.json") (literal "/Users/ada/.gemini/settings.json") (literal "/Users/ada/.config/opencode/plugins/nd7.js") (literal "/Users/ada/.config/opencode/opencode.json") (literal "/Users/ada/.config/opencode/opencode.jsonc"))
"#;

    fn sample() -> Policy {
        Policy {
            project: PathBuf::from("/Users/ada/proj"),
            home: PathBuf::from("/Users/ada"),
            state: PathBuf::from("/Users/ada/.local/state/nd7"),
            tmp: PathBuf::from("/private/tmp"),
            exit: PathBuf::from("/usr/local/bin/nd7-exec"),
            grants: Vec::new(),
            ssh_agent: None,
            open_sock: PathBuf::from("/Users/ada/.nd7/sessions/1/open.sock"),
        }
    }

    /// The floor's own rules, between the body and the denies, for the policy
    /// `sample` returns.
    const FLOOR_RULES: &str = r#"
;; The floor's one exit: nd7-exec, which applies the session policy to itself
;; before it runs anything. Nothing else leaves this sandbox.
(allow process-exec (with no-sandbox) (literal "/usr/local/bin/nd7-exec"))

;; Signing in belongs to Claude Code's own process, not to the commands the
;; model runs, so the floor allows this and the per-command profile does not.
;; `security` saves the token by rewriting the login keychain through a temp
;; file beside it, which it must be able to create.
(allow file-write* (require-all (subpath "/Users/ada") (regex #"/Library/Keychains/login\.keychain-db(\.sb-[^/]*)?$")))

;; Signing in also means handing a URL to the browser, which no sandboxed
;; process can do, so a shim on the program's PATH asks nd7's broker instead.
;; The floor alone reaches that socket; the commands the model runs cannot
;; open anything.
(allow network-outbound (literal "/Users/ada/.nd7/sessions/1/open.sock"))
"#;

    #[test]
    fn floor_is_exactly_this() {
        let expected = format!("{BODY}{FLOOR_RULES}{DENY_RECORDS}{DENY_AGENT_CONFIG}");

        assert_eq!(sample().render_floor(), expected);
    }

    #[test]
    fn policy_is_exactly_this() {
        let policy = Policy {
            grants: vec![
                PathBuf::from("/Users/ada/data"),
                PathBuf::from("/Volumes/scratch"),
            ],
            ..sample()
        };
        let expected = format!(
            r#"{BODY}
;; Write roots added by `nd7 allow` during this run.
(allow file-write* (subpath "/Users/ada/data"))
(allow file-write* (subpath "/Volumes/scratch"))
{DENY_RECORDS}{DENY_AGENT_CONFIG}"#
        );

        assert_eq!(policy.render_policy(), expected);
    }

    #[test]
    fn an_agent_adds_its_socket_and_known_hosts_to_the_body() {
        let policy = Policy {
            ssh_agent: Some(PathBuf::from("/Users/ada/.nd7/sessions/1/ssh.sock")),
            ..sample()
        };
        let expected = format!(
            r#"{BODY}
;; ssh reaches the user's agent through nd7's proxy socket in the session
;; directory, never the agent's own; and it may read known_hosts, the one file
;; under ~/.ssh it needs before it asks the agent for anything. Without an
;; agent there is no proxy, and so no ssh at all.
(allow network-outbound (literal "/Users/ada/.nd7/sessions/1/ssh.sock"))
(allow file-read* file-read-data file-read-metadata file-read-xattr (literal "/Users/ada/.ssh/known_hosts"))
{DENY_RECORDS}{DENY_AGENT_CONFIG}"#
        );

        assert_eq!(policy.render_policy(), expected);
        assert!(!sample().render_policy().contains("known_hosts"));
    }

    #[test]
    fn policy_without_grants_is_the_body_and_the_deny() {
        assert_eq!(
            sample().render_policy(),
            format!("{BODY}{DENY_RECORDS}{DENY_AGENT_CONFIG}")
        );
    }

    #[test]
    fn grants_and_the_exit_belong_to_one_rendering_each() {
        let policy = Policy {
            grants: vec![PathBuf::from("/Users/ada/data")],
            ..sample()
        };

        assert!(policy.render_policy().contains("/Users/ada/data"));
        assert!(!policy.render_floor().contains("/Users/ada/data"));

        assert!(policy.render_floor().contains("/usr/local/bin/nd7-exec"));
        assert!(!policy.render_policy().contains("/usr/local/bin/nd7-exec"));
        assert!(!policy.render_policy().contains("no-sandbox"));
    }

    #[test]
    fn sbpl_string_escapes_quotes_and_backslashes() {
        assert_eq!(sbpl_string(Path::new("/a/b")), r#""/a/b""#);
        assert_eq!(
            sbpl_string(Path::new(r#"/a b/"c"/d\e"#)),
            r#""/a b/\"c\"/d\\e""#
        );
    }

    #[test]
    fn serde_round_trip() {
        let policy = Policy {
            grants: vec![PathBuf::from("/Users/ada/data")],
            ..sample()
        };
        let json = serde_json::to_string(&policy).unwrap();

        assert_eq!(serde_json::from_str::<Policy>(&json).unwrap(), policy);
    }

    #[test]
    fn block_profile_carries_both_deny_rules_after_allow_default() {
        let profile = render_block_profile(Path::new("/Users/ada"));
        let expected = "(version 1)\n\
                        (allow default)\n\
                        (deny network-outbound (literal \"/Users/ada/.nd7/run/owner.sock\"))\n\
                        (deny file-write* (subpath \"/Users/ada/.nd7\"))\n";
        assert_eq!(profile, expected);
        let allow_pos = profile.find("(allow default)").unwrap();
        let owner_deny_pos = profile.find("(deny network-outbound").unwrap();
        let nd7_deny_pos = profile.find("(deny file-write*").unwrap();
        assert!(owner_deny_pos > allow_pos);
        assert!(nd7_deny_pos > allow_pos);
    }

    #[test]
    fn immutable_floor_denies_protected_paths_and_symlinks() {
        let root = std::env::temp_dir()
            .join(format!("nd7-floor-deny-{}", std::process::id()))
            .canonicalize()
            .unwrap_or_else(|_| {
                let d = std::env::temp_dir().join(format!("nd7-floor-deny-{}", std::process::id()));
                let _ = std::fs::create_dir_all(&d);
                d.canonicalize().unwrap()
            });
        let home = root.join("home");
        let state = home.join(".local/state/nd7");
        let run_dir = home.join(".nd7/run");
        std::fs::create_dir_all(home.join(".claude")).unwrap();
        std::fs::create_dir_all(home.join(".codex")).unwrap();
        std::fs::create_dir_all(state.join("vault")).unwrap();
        std::fs::create_dir_all(&run_dir).unwrap();
        std::fs::write(home.join(".claude/settings.json"), "{}").unwrap();

        let symlink = root.join("sneaky-claude");
        let _ = std::fs::remove_file(&symlink);
        std::os::unix::fs::symlink(home.join(".claude/settings.json"), &symlink).unwrap();

        for denied in [
            "~",
            "~/.claude",
            "~/.codex",
            "~/.gemini",
            "~/.config",
            "~/.local",
            "~/.local/state",
            "~/.ssh",
            "~/.ssh/authorized_keys",
            "~/.aws",
            "~/.aws/credentials",
            "~/.gnupg",
            "~/.gnupg/gpg-agent.conf",
            "~/.nd7",
            "~/.nd7/run/once/block:1",
            "~/.local/state/nd7",
            "~/.local/state/nd7/vault/machine.key",
            "~/.claude/settings.json",
            "~/.codex/config.toml",
            "~/.codex/hooks.json",
            "~/.gemini/config/hooks.json",
            "~/.gemini/config/mcp_config.json",
            "~/.gemini/settings.json",
            "~/.config/opencode/plugins/nd7.js",
            "~/.config/opencode/opencode.json",
            "~/.config/opencode/opencode.jsonc",
            "/",
        ] {
            let canon = canonicalize_write_target(denied, &home, &root).unwrap();
            assert!(
                immutable_floor_denial(&canon, &home, &state, &run_dir).is_some(),
                "expected immutable denial for {denied} -> {}",
                canon.display()
            );
        }

        // Ancestor of home (e.g. `root`) must also be denied!
        assert!(immutable_floor_denial(&root, &home, &state, &run_dir).is_some());

        // BlockCommandPolicy must explicitly deny writes to ~/.ssh, ~/.aws, ~/.gnupg, and ~/.config/aim.
        let bcp = BlockCommandPolicy {
            project: root.join("workspace"),
            home: home.clone(),
            state: state.clone(),
            tmp: PathBuf::from("/private/tmp"),
            run_dir: run_dir.clone(),
            owner_sock: run_dir.join("owner.sock"),
            block_sock: run_dir.join("aimd.sock"),
            grants: Vec::new(),
            deny_write_paths: Vec::new(),
            allow_network: true,
        };
        let rendered = bcp.render();
        assert!(rendered.contains(&format!(
            "(deny {WRITE_OPS} (subpath {}) (subpath {}) (subpath {}) (subpath {}))",
            sbpl_string(&home.join(".ssh")),
            sbpl_string(&home.join(".aws")),
            sbpl_string(&home.join(".gnupg")),
            sbpl_string(&home.join(".config/aim")),
        )));

        // Symlink resolving to ~/.claude/settings.json is also denied.
        let canon_link =
            canonicalize_write_target(symlink.to_str().unwrap(), &home, &root).unwrap();
        assert!(immutable_floor_denial(&canon_link, &home, &state, &run_dir).is_some());

        // Normal directory outside protected roots is allowed to be requested.
        let ok_target = canonicalize_write_target("workspace/out", &home, &root).unwrap();
        assert_eq!(
            immutable_floor_denial(&ok_target, &home, &state, &run_dir),
            None
        );

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn block_command_policy_denies_snapshots_and_aimd_session_reads() {
        let home = PathBuf::from("/Users/tester");
        let state = home.join(".local/state/nd7");
        let run_dir = home.join(".nd7/run");
        let bcp = BlockCommandPolicy {
            project: home.join("workspace"),
            home: home.clone(),
            state: state.clone(),
            tmp: PathBuf::from("/private/tmp"),
            run_dir: run_dir.clone(),
            owner_sock: run_dir.join("owner.sock"),
            block_sock: run_dir.join("aimd.sock"),
            grants: vec![home.join("extra")],
            deny_write_paths: vec![home.join("workspace/secrets")],
            allow_network: false,
        };

        let extra_grant = home.join("once-dir");
        let rendered = bcp.render_with_extra_grants(std::slice::from_ref(&extra_grant));
        assert!(
            rendered.contains(&format!(
                "(deny {WRITE_OPS} (subpath {}))",
                sbpl_string(&home.join("workspace/secrets"))
            )),
            "BlockCommandPolicy must enforce deny_write_paths after grants"
        );
        assert!(
            !rendered.contains("(allow network-outbound (remote tcp \"*:443\"))"),
            "BlockCommandPolicy must suppress outbound network when allow_network == false"
        );
        let expected_deny = format!(
            "(deny file-read* file-read-data file-read-metadata file-read-xattr (subpath {snapshots}) (require-all (subpath {sessions}) (regex #\"/aimd-[^/]+(/|$)\")))\n",
            snapshots = sbpl_string(&state.join("snapshots")),
            sessions = sbpl_string(&state.join("sessions")),
        );
        let deny_pos = rendered
            .find(&expected_deny)
            .expect("BlockCommandPolicy must deny reading snapshots and aimd-* sessions");
        let grant_pos = rendered
            .find(&format!(
                "(allow file-write* (subpath {}))",
                sbpl_string(&extra_grant)
            ))
            .expect("extra grant must be emitted");
        assert!(
            deny_pos > grant_pos,
            "immutable read denies must appear after all grants"
        );
    }

    #[test]
    fn block_profile_with_overrides_applies_policy_and_keeps_immutable_denies_last() {
        let nd7_dir = PathBuf::from("/Users/tester/.nd7");
        let run_dir = nd7_dir.join("run");
        let owner_sock = run_dir.join("owner.sock");
        let state_dir = PathBuf::from("/Users/tester/.local/state/nd7");
        let aim_config_dir = PathBuf::from("/Users/tester/.config/aim");
        let overrides = SandboxPolicyOverrides {
            allow_write_paths: vec![PathBuf::from("/Users/tester/scratch")],
            deny_write_paths: vec![PathBuf::from("/Users/tester/.aws")],
            allow_network: false,
            allow_keychain: false,
            allow_ssh_agent: false,
        };
        let profile = render_block_profile_with_overrides(
            &nd7_dir,
            &owner_sock,
            &run_dir,
            &state_dir,
            &aim_config_dir,
            None,
            &overrides,
        );
        assert!(profile.contains("(deny network-outbound (remote ip))"));
        assert!(profile.contains("Library/Keychains"));
        assert!(profile.contains("com\\.apple\\.launchd\\.[^/]+/Listeners"));
        assert!(profile.contains("/Users/tester/.ssh/agent"));
        assert!(profile.contains("/Users/tester/.1password/agent.sock"));
        assert!(profile.contains("/Users/tester/.aws"));
        assert!(profile.contains("/Users/tester/.local/state/nd7"));
        assert!(profile.contains("/Users/tester/.config/aim"));
        assert!(profile.contains("aimd-[^/]+"));
        // Immutable floor denies must come AFTER user overrides (Seatbelt last-match-wins).
        let custom_pos = profile.find("/Users/tester/.aws").unwrap();
        let nd7_deny_pos = profile.find("/Users/tester/.nd7").unwrap();
        let state_deny_pos = profile.find("/Users/tester/.local/state/nd7").unwrap();
        let aim_cfg_deny_pos = profile.find("/Users/tester/.config/aim").unwrap();
        let owner_sock_pos = profile.find("owner.sock").unwrap();
        assert!(nd7_deny_pos > custom_pos);
        assert!(state_deny_pos > custom_pos);
        assert!(aim_cfg_deny_pos > custom_pos);
        assert!(owner_sock_pos > custom_pos);
    }

    #[test]
    fn block_profile_denies_writes_to_entire_custom_run_dir() {
        let nd7_dir = PathBuf::from("/Users/tester/.nd7");
        let custom_run_dir = PathBuf::from("/private/tmp/aim-custom-run");
        let owner_sock = custom_run_dir.join("owner.sock");
        let state_dir = PathBuf::from("/Users/tester/.local/state/nd7");
        let aim_config_dir = PathBuf::from("/Users/tester/.config/aim");

        let profile = render_block_profile_with_overrides(
            &nd7_dir,
            &owner_sock,
            &custom_run_dir,
            &state_dir,
            &aim_config_dir,
            None,
            &SandboxPolicyOverrides::default(),
        );
        assert!(
            profile.contains(r#"(subpath "/private/tmp/aim-custom-run")"#),
            "custom run_dir itself must be write-denied so owner.sock/aimd.sock cannot be unlinked or hijacked:\n{profile}"
        );
    }

    #[cfg(target_os = "macos")]
    mod kernel {
        //! These hand the rendered profiles to the kernel, which is the only
        //! judge of whether they compile and of what they permit.

        use super::*;
        use std::{
            fs,
            os::unix::net::UnixListener,
            process::{Command, Output, Stdio},
        };

        /// A fresh empty directory for one test, named after the test and
        /// this pid. Canonical, because `subpath` matches resolved paths.
        fn scratch(name: &str) -> PathBuf {
            let dir =
                std::env::temp_dir().join(format!("nd7-policy-{name}-{}", std::process::id()));
            let _ = fs::remove_dir_all(&dir);
            fs::create_dir_all(&dir).unwrap();
            dir.canonicalize().unwrap()
        }

        /// Runs `/usr/bin/true` under `profile`: the profile compiles, and a
        /// program can still start, or this fails.
        fn compiles(profile: &str) {
            let status = crate::sandbox::spawn_with_profile(profile, "/usr/bin/true", &[])
                .expect("valid profile CString")
                .status()
                .unwrap_or_else(|e| panic!("{e}\n{profile}"));
            assert!(status.success(), "{profile}");
        }

        /// `echo x > target` under `profile`. The path is an argument rather
        /// than part of the script, so awkward paths stay data.
        fn write_probe(profile: &str, target: &Path) -> Output {
            crate::sandbox::spawn_with_profile(profile, "/bin/sh", &[])
                .expect("valid profile CString")
                .args(["-c", r#"echo x > "$1""#, "_", &target.to_string_lossy()])
                .output()
                .unwrap()
        }

        /// `cat target` under `profile`, with the path kept out of the script
        /// for the same reason as in [`write_probe`].
        fn read_probe(profile: &str, target: &Path) -> Output {
            crate::sandbox::spawn_with_profile(profile, "/bin/sh", &[])
                .expect("valid profile CString")
                .args(["-c", r#"cat "$1""#, "_", &target.to_string_lossy()])
                .output()
                .unwrap()
        }

        fn assert_denied(profile: &str, target: &Path) {
            let out = write_probe(profile, target);
            let stderr = String::from_utf8_lossy(&out.stderr);
            assert_eq!(out.status.code(), Some(1), "stderr: {stderr}");
            assert!(
                stderr.contains("Operation not permitted"),
                "stderr: {stderr}"
            );
            assert!(!target.exists(), "{}", target.display());
        }

        fn assert_allowed(profile: &str, target: &Path) {
            let out = write_probe(profile, target);
            assert!(
                out.status.success(),
                "stderr: {}",
                String::from_utf8_lossy(&out.stderr)
            );
            assert_eq!(fs::read_to_string(target).unwrap(), "x\n");
        }

        /// A policy over `home`, with `/usr/bin/true` as a stand-in exit.
        fn over(home: &Path, grants: Vec<PathBuf>) -> Policy {
            Policy {
                project: home.join("proj"),
                home: home.to_path_buf(),
                state: home.join(".local/state/nd7"),
                tmp: PathBuf::from("/private/tmp"),
                exit: PathBuf::from("/usr/bin/true"),
                grants,
                ssh_agent: None,
                open_sock: home.join("open.sock"),
            }
        }

        /// Serves `path` by accepting and closing every connection, so a client
        /// such as `nc -U` sees EOF and exits instead of waiting.
        fn listen(path: &Path) {
            let listener = UnixListener::bind(path).unwrap();
            std::thread::spawn(move || {
                for conn in listener.incoming() {
                    drop(conn);
                }
            });
        }

        /// Whether `nc -U path` connects under `profile`.
        fn connects(profile: &str, path: &Path) -> bool {
            crate::sandbox::spawn_with_profile(profile, "/usr/bin/nc", &[])
                .expect("valid profile CString")
                .arg("-U")
                .arg(path)
                .stdin(Stdio::null())
                .status()
                .unwrap()
                .success()
        }

        #[test]
        fn a_session_reaches_the_restricted_gpg_socket_and_not_the_main_one() {
            // Not `scratch`: under the canonical temp dir the socket path is 102
            // bytes, one name change away from macOS's limit of 103.
            let root = PathBuf::from(format!("/private/tmp/nd7-gpg-{}", std::process::id()));
            let _ = fs::remove_dir_all(&root);
            fs::create_dir_all(root.join(".gnupg")).unwrap();
            let extra = root.join(".gnupg/S.gpg-agent.extra");
            let main = root.join(".gnupg/S.gpg-agent");

            listen(&extra);
            listen(&main);

            // Outside the sandbox the main socket answers, so a refusal below
            // is the profile's doing and not a missing listener.
            assert!(
                Command::new("/usr/bin/nc")
                    .arg("-U")
                    .arg(&main)
                    .stdin(Stdio::null())
                    .status()
                    .unwrap()
                    .success()
            );

            let policy = over(&root, Vec::new());
            for profile in [policy.render_floor(), policy.render_policy()] {
                assert!(connects(&profile, &extra));
                assert!(!connects(&profile, &main));
            }

            fs::remove_dir_all(&root).unwrap();
        }

        #[test]
        fn the_floor_reaches_the_open_socket_and_a_command_does_not() {
            let root = scratch("open");
            let policy = over(&root, Vec::new());
            listen(&policy.open_sock);

            assert!(connects(&policy.render_floor(), &policy.open_sock));
            assert!(!connects(&policy.render_policy(), &policy.open_sock));

            fs::remove_dir_all(&root).unwrap();
        }

        #[test]
        fn both_renderings_compile() {
            let root = scratch("compiles");
            let policy = over(&root, Vec::new());
            compiles(&policy.render_floor());
            compiles(&policy.render_policy());

            // A quote and a space in the project path: if `sbpl_string` got
            // the escaping wrong, the profile would not parse.
            let policy = Policy {
                project: root.join(r#"nd7 "proj""#),
                grants: vec![root.join(r#"grant "one""#)],
                ..policy
            };
            compiles(&policy.render_floor());
            compiles(&policy.render_policy());

            fs::remove_dir_all(&root).unwrap();
        }

        #[test]
        fn the_floor_writes_the_login_keychain_and_the_policy_does_not() {
            let root = scratch("keychain");
            fs::create_dir_all(root.join("Library/Keychains")).unwrap();
            let policy = over(&root, Vec::new());
            let keychain = root.join("Library/Keychains/login.keychain-db");
            let temp = root.join("Library/Keychains/login.keychain-db.sb-x");
            let other = root.join("Library/Keychains/other.keychain-db");

            let floor = policy.render_floor();
            assert_allowed(&floor, &temp);
            assert_allowed(&floor, &keychain);
            assert_denied(&floor, &other);

            fs::remove_file(&temp).unwrap();
            fs::remove_file(&keychain).unwrap();
            let profile = policy.render_policy();
            assert_denied(&profile, &temp);
            assert_denied(&profile, &keychain);
            assert_denied(&profile, &other);

            fs::remove_dir_all(&root).unwrap();
        }

        #[test]
        fn a_grant_over_home_still_cannot_write_the_records() {
            let root = scratch("grant-home");
            let policy = over(&root, vec![root.clone()]);
            fs::create_dir_all(root.join(".nd7")).unwrap();
            fs::create_dir_all(&policy.state).unwrap();
            let profile = policy.render_policy();

            assert_denied(&profile, &root.join(".nd7/probe"));
            assert_denied(&profile, &policy.state.join("probe"));
            assert_allowed(&profile, &root.join("elsewhere"));

            fs::remove_dir_all(&root).unwrap();
        }

        #[test]
        fn a_session_writes_its_agent_state_but_not_its_configuration() {
            let root = scratch("agent-state");
            fs::create_dir_all(root.join(".codex/sessions")).unwrap();
            let policy = over(&root, Vec::new());

            for profile in [policy.render_policy(), policy.render_floor()] {
                assert_allowed(&profile, &root.join(".codex/sessions/x"));
                assert_allowed(&profile, &root.join(".claude.json"));
                assert_denied(&profile, &root.join(".codex/config.toml"));
            }

            fs::remove_dir_all(&root).unwrap();
        }

        #[test]
        fn the_floor_cannot_write_the_records_either() {
            let root = scratch("floor-home");
            // The project is the home here, so the write rule above covers
            // both records directories and only the final deny can stop it.
            let policy = Policy {
                project: root.clone(),
                ..over(&root, Vec::new())
            };
            fs::create_dir_all(root.join(".nd7")).unwrap();
            fs::create_dir_all(&policy.state).unwrap();
            let profile = policy.render_floor();

            assert_denied(&profile, &root.join(".nd7/probe"));
            assert_denied(&profile, &policy.state.join("probe"));
            assert_allowed(&profile, &root.join("elsewhere"));

            fs::remove_dir_all(&root).unwrap();
        }

        #[test]
        fn a_session_reads_its_log_but_not_the_machine_key() {
            let root = scratch("vault-key");
            let policy = over(&root, Vec::new());
            let key = policy.state.join("vault/machine.key");
            let frame = policy.state.join("sessions/s/events.ndjson");
            fs::create_dir_all(key.parent().unwrap()).unwrap();
            fs::create_dir_all(frame.parent().unwrap()).unwrap();
            fs::write(&key, "seed").unwrap();
            fs::write(&frame, "frame").unwrap();

            let profile = policy.render_policy();
            assert!(!read_probe(&profile, &key).status.success());
            assert_eq!(read_probe(&profile, &frame).stdout, b"frame");

            fs::remove_dir_all(&root).unwrap();
        }

        #[test]
        fn known_hosts_opens_with_an_agent_and_nothing_else_under_ssh_does() {
            let root = scratch("known-hosts");
            let known_hosts = root.join(".ssh/known_hosts");
            let key = root.join(".ssh/id_ed25519");
            fs::create_dir_all(root.join(".ssh")).unwrap();
            fs::write(&known_hosts, "github.com ssh-ed25519 AAAA\n").unwrap();
            fs::write(&key, "secret").unwrap();

            let without = over(&root, Vec::new());
            let with = Policy {
                ssh_agent: Some(root.join("ssh.sock")),
                ..over(&root, Vec::new())
            };
            for profile in [with.render_floor(), with.render_policy()] {
                assert_eq!(
                    read_probe(&profile, &known_hosts).stdout,
                    b"github.com ssh-ed25519 AAAA\n"
                );
                assert!(!read_probe(&profile, &key).status.success());
            }
            for profile in [without.render_floor(), without.render_policy()] {
                assert!(!read_probe(&profile, &known_hosts).status.success());
            }

            fs::remove_dir_all(&root).unwrap();
        }

        #[test]
        fn block_profile_allows_outside_and_denies_owner_sock_and_nd7_writes() {
            // Short path under /private/tmp so socket paths stay well under macOS's 104B SUN_LEN.
            let root = PathBuf::from(format!("/private/tmp/nd7-blk-{}", std::process::id()));
            let _ = fs::remove_dir_all(&root);
            let run_dir = root.join(".nd7/run");
            fs::create_dir_all(&run_dir).unwrap();
            let owner_sock = run_dir.join("owner.sock");
            let block_sock = run_dir.join("aimd.sock");
            let existing = root.join(".nd7/keep");
            fs::write(&existing, "ok").unwrap();

            listen(&owner_sock);
            listen(&block_sock);

            let profile = render_block_profile(&root);
            compiles(&profile);

            // Writes outside ~/.nd7 succeed.
            assert_allowed(&profile, &root.join("outside"));

            // Writes anywhere under ~/.nd7 fail with EPERM, and existing files cannot be unlinked.
            assert_denied(&profile, &root.join(".nd7/probe"));
            assert_denied(&profile, &run_dir.join("probe"));
            let unlink = crate::sandbox::spawn_with_profile(&profile, "/bin/sh", &[])
                .expect("valid profile CString")
                .args(["-c", r#"rm "$1""#, "_", &existing.to_string_lossy()])
                .output()
                .unwrap();
            assert!(!unlink.status.success());
            assert!(existing.exists());

            // Connecting to owner.sock fails (direct and in grandchild), while aimd.sock succeeds.
            assert!(!connects(&profile, &owner_sock));
            assert!(connects(&profile, &block_sock));
            let grandchild = crate::sandbox::spawn_with_profile(&profile, "/bin/sh", &[])
                .expect("valid profile CString")
                .args([
                    "-c",
                    r#"/bin/sh -c '/usr/bin/nc -U "$1" </dev/null' _ "$1""#,
                    "_",
                    &owner_sock.to_string_lossy(),
                ])
                .output()
                .unwrap();
            assert!(!grandchild.status.success());

            fs::remove_dir_all(&root).unwrap();
        }
    }
}
