//! SSH target validation, `ssh -G` config resolution, `~/.ssh/config` alias
//! discovery, and `~/.config/aim/hosts.toml` persistence.

use std::{
    collections::{BTreeMap, BTreeSet},
    fs::{self, OpenOptions},
    io::{self, Read, Write},
    net::{IpAddr, Ipv4Addr, Ipv6Addr},
    os::unix::{
        fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt},
        io::AsRawFd,
    },
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::{
        OnceLock,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};

use serde::{Deserialize, Serialize};
use tokio::io::AsyncReadExt;

const SSH_G_TIMEOUT: Duration = Duration::from_secs(3);
const SSH_G_MAX_STDOUT_BYTES: usize = 64 * 1024;

/// Preferred hybrid post-quantum SSH key exchange algorithms in priority order.
/// Stock macOS `/etc/ssh/crypto.conf` puts classical `ecdh-sha2-nistp256` first;
/// prepending supported PQ algorithms via OpenSSH's `^` prefix ensures PQ kex
/// is negotiated whenever the remote supports it while preserving all classical
/// fallbacks.
const PREFERRED_PQ_SSH_KEX: &[&str] = &[
    "mlkem768x25519-sha256",
    "sntrup761x25519-sha512",
    "sntrup761x25519-sha512@openssh.com",
];

/// Pure parser for `ssh -Q kex` output returning an OpenSSH `-o` option
/// (`KexAlgorithms=^...`) that prepends locally supported PQ key exchanges.
/// Returns `None` if local `ssh` advertises no supported PQ kex algorithm.
pub fn select_pq_kex_override(ssh_q_kex_stdout: &str) -> Option<String> {
    let supported: BTreeSet<&str> = ssh_q_kex_stdout
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .collect();
    let chosen: Vec<&str> = PREFERRED_PQ_SSH_KEX
        .iter()
        .copied()
        .filter(|alg| supported.contains(alg))
        .collect();
    if chosen.is_empty() {
        None
    } else {
        Some(format!("KexAlgorithms=^{}", chosen.join(",")))
    }
}

/// Probes local `ssh -Q kex` once per process and returns an optional OpenSSH
/// `-o` argument (`KexAlgorithms=^...`) that prefers hybrid PQ key exchanges
/// without removing any classical fallback algorithms.
pub fn preferred_pq_ssh_kex_option() -> Option<&'static str> {
    static CACHED: OnceLock<Option<String>> = OnceLock::new();
    CACHED
        .get_or_init(|| {
            let mut child = Command::new("ssh")
                .args(["-Q", "kex"])
                .stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .spawn()
                .ok()?;
            let stdout_pipe = child.stdout.take();
            let reader_handle = stdout_pipe.map(|pipe| {
                std::thread::spawn(move || {
                    let mut buf = Vec::new();
                    let _ = pipe
                        .take(SSH_G_MAX_STDOUT_BYTES as u64)
                        .read_to_end(&mut buf);
                    buf
                })
            });
            let deadline = Instant::now() + SSH_G_TIMEOUT;
            let status = loop {
                match child.try_wait() {
                    Ok(Some(status)) => break Some(status),
                    Ok(None) => {
                        if Instant::now() >= deadline {
                            let _ = child.kill();
                            let _ = child.wait();
                            break None;
                        }
                        std::thread::sleep(Duration::from_millis(10));
                    }
                    Err(_) => {
                        let _ = child.kill();
                        let _ = child.wait();
                        break None;
                    }
                }
            }?;
            if !status.success() {
                return None;
            }
            let bytes = reader_handle
                .and_then(|h| h.join().ok())
                .unwrap_or_default();
            select_pq_kex_override(&String::from_utf8_lossy(&bytes))
        })
        .as_deref()
}

/// Persisted remote host entry in `~/.config/aim/hosts.toml`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HostConfigEntry {
    pub ssh_target: String,
    #[serde(default)]
    pub autoconnect: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quic_port: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quic_host: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tags: Vec<String>,
}

/// Top-level `~/.config/aim/hosts.toml` schema.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct HostsConfigFile {
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    pub ignored_ssh_hosts: BTreeSet<String>,
    #[serde(default)]
    pub hosts: BTreeMap<String, HostConfigEntry>,
}

/// Effective SSH parameters resolved locally by `ssh -G -- <target>` (~3 ms, zero network).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedSshTarget {
    pub hostname: String,
    pub port: Option<u16>,
    pub user: Option<String>,
    /// True when `ProxyJump` or `ProxyCommand` is active (meaning direct UDP
    /// to `hostname` will likely fail and we should fast-path to SSH-Mux unless
    /// an explicit `quic_host` is configured).
    pub has_proxy: bool,
}

fn is_safe_ssh_token_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-')
}

fn parse_nonzero_port(port_str: &str, raw: &str) -> Result<u16, String> {
    if port_str.is_empty() || !port_str.bytes().all(|b| b.is_ascii_digit()) {
        return Err(format!(
            "invalid SSH target `{raw}`: invalid port `{port_str}`"
        ));
    }
    let port = port_str
        .parse::<u16>()
        .map_err(|_| format!("invalid SSH target `{raw}`: port `{port_str}` out of range"))?;
    if port == 0 {
        return Err(format!(
            "invalid SSH target `{raw}`: port must be 1..=65535"
        ));
    }
    Ok(port)
}

fn parse_ssh_target_parts(raw: &str) -> Result<(Option<String>, String, Option<u16>), String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("SSH target must not be empty".to_owned());
    }
    if trimmed.len() > 256 {
        return Err("SSH target exceeds 256 bytes".to_owned());
    }
    if trimmed.bytes().any(|b| b < 0x21 || b == 0x7f) {
        return Err(format!(
            "invalid SSH target `{trimmed}`: contains whitespace or control characters"
        ));
    }

    let (had_scheme, rest) = if let Some(rest) = trimmed.strip_prefix("ssh://") {
        let rest = rest.trim_end_matches('/');
        if rest.is_empty() || rest.contains('/') {
            return Err(format!("invalid ssh:// target `{trimmed}`"));
        }
        (true, rest)
    } else {
        if trimmed.contains("://") || trimmed.contains('/') {
            return Err(format!(
                "invalid SSH target `{trimmed}`: unsupported scheme or path"
            ));
        }
        (false, trimmed)
    };

    let (user_opt, host_port) = match rest.split_once('@') {
        Some((user, hp)) => {
            if user.is_empty() || user.starts_with('-') || !user.bytes().all(is_safe_ssh_token_byte)
            {
                return Err(format!(
                    "invalid SSH target `{trimmed}`: invalid username `{user}`"
                ));
            }
            (Some(user.to_owned()), hp)
        }
        None => (None, rest),
    };

    if host_port.is_empty() {
        return Err(format!("invalid SSH target `{trimmed}`: missing host"));
    }

    let (host, port_opt) = if host_port.starts_with('[') {
        let Some(close) = host_port.find(']') else {
            return Err(format!(
                "invalid SSH target `{trimmed}`: unclosed IPv6 bracket"
            ));
        };
        let inner = &host_port[1..close];
        if inner.parse::<Ipv6Addr>().is_err() {
            return Err(format!(
                "invalid SSH target `{trimmed}`: invalid IPv6 address"
            ));
        }
        let after = &host_port[close + 1..];
        let port = if after.is_empty() {
            None
        } else if let Some(port_str) = after.strip_prefix(':') {
            Some(parse_nonzero_port(port_str, trimmed)?)
        } else {
            return Err(format!(
                "invalid SSH target `{trimmed}`: invalid suffix after IPv6 address"
            ));
        };
        (host_port[..=close].to_owned(), port)
    } else {
        if host_port.contains('[') || host_port.contains(']') {
            return Err(format!(
                "invalid SSH target `{trimmed}`: misplaced IPv6 bracket"
            ));
        }
        if !had_scheme && host_port.parse::<Ipv6Addr>().is_ok() {
            (host_port.to_owned(), None)
        } else {
            let (host_str, port) = match host_port.split_once(':') {
                Some((h, port_str)) => (h, Some(parse_nonzero_port(port_str, trimmed)?)),
                None => (host_port, None),
            };
            if host_str.is_empty() || host_str.starts_with('-') || host_str.starts_with('.') {
                return Err(format!(
                    "invalid SSH target `{trimmed}`: invalid host `{host_str}`"
                ));
            }
            if host_str.parse::<Ipv4Addr>().is_err()
                && !host_str.bytes().all(is_safe_ssh_token_byte)
            {
                return Err(format!(
                    "invalid SSH target `{trimmed}`: host `{host_str}` contains disallowed characters"
                ));
            }
            (host_str.to_owned(), port)
        }
    };

    Ok((user_opt, host, port_opt))
}

/// Validates an SSH target string (`[ssh://][user@]host[:port]`) structurally to
/// strictly block OpenSSH option-injection (`-oProxyCommand=...`, `user@-o...`),
/// shell/`%` metacharacters, and control chars. Preserves `ssh://` when `:port`
/// is present so `ssh -G` and `ssh` honor the explicit port.
pub fn validate_ssh_target(raw: &str) -> Result<String, String> {
    let (user_opt, host, port_opt) = parse_ssh_target_parts(raw)?;
    let user_prefix = match user_opt {
        Some(u) => format!("{u}@"),
        None => String::new(),
    };
    let normalized = match port_opt {
        Some(port) => format!("ssh://{user_prefix}{host}:{port}"),
        None => {
            let unbracketed = host
                .strip_prefix('[')
                .and_then(|s| s.strip_suffix(']'))
                .unwrap_or(&host);
            format!("{user_prefix}{unbracketed}")
        }
    };
    if normalized.len() > 256 {
        return Err("SSH target exceeds 256 bytes".to_owned());
    }
    Ok(normalized)
}

/// Validates a host alias name used in `hosts.toml` and `aim @<alias>`.
pub fn validate_host_alias(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > 64 {
        return Err("host name must be 1..=64 characters".to_owned());
    }
    if matches!(trimmed, "local" | "all") {
        return Err(format!("`{trimmed}` is a reserved host name"));
    }
    if trimmed.starts_with('-') || trimmed.starts_with('.') {
        return Err("host name must not start with '-' or '.'".to_owned());
    }
    if !trimmed
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
    {
        return Err(format!(
            "invalid host name `{trimmed}`: allowed characters are [A-Za-z0-9._-]"
        ));
    }
    Ok(trimmed.to_owned())
}

/// Validates a direct QUIC host override (IPv4, IPv6, bracketed `[IPv6]`, or DNS hostname).
/// Rejects empty values, >256 bytes, whitespace/control chars, schemes (`://`), paths (`/`),
/// and `host:port` strings (port belongs in `quic_port`).
pub fn validate_quic_host(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("QUIC host must not be empty".to_owned());
    }
    if trimmed.len() > 256 {
        return Err("QUIC host exceeds 256 bytes".to_owned());
    }
    if trimmed.bytes().any(|b| b < 0x21 || b == 0x7f) {
        return Err(format!(
            "invalid QUIC host `{trimmed}`: contains whitespace or control characters"
        ));
    }
    if trimmed.contains("://") || trimmed.contains('/') {
        return Err(format!(
            "invalid QUIC host `{trimmed}`: enter a hostname or IP address without scheme or path"
        ));
    }
    if trimmed.contains('[') || trimmed.contains(']') {
        if trimmed.starts_with('[') && trimmed.ends_with(']') {
            let inner = &trimmed[1..trimmed.len() - 1];
            if inner.parse::<Ipv6Addr>().is_ok() {
                return Ok(trimmed.to_owned());
            }
            return Err(format!(
                "invalid QUIC host `{trimmed}`: invalid IPv6 address"
            ));
        }
        return Err(format!(
            "invalid QUIC host `{trimmed}`: omit port (use QUIC Port) or enter a valid IPv6 address"
        ));
    }
    if trimmed.parse::<IpAddr>().is_ok() {
        return Ok(trimmed.to_owned());
    }
    if trimmed.contains(':') {
        return Err(format!(
            "invalid QUIC host `{trimmed}`: omit port (use QUIC Port) and enter a hostname or IP address"
        ));
    }

    let host_no_dot = trimmed.strip_suffix('.').unwrap_or(trimmed);
    if host_no_dot.is_empty() || host_no_dot.len() > 253 || trimmed.starts_with('.') {
        return Err(format!("invalid QUIC host `{trimmed}`: invalid hostname"));
    }
    let mut last_label = "";
    for label in host_no_dot.split('.') {
        if label.is_empty() || label.len() > 63 {
            return Err(format!("invalid QUIC host `{trimmed}`: invalid hostname"));
        }
        let bytes = label.as_bytes();
        if !bytes[0].is_ascii_alphanumeric()
            || !bytes[bytes.len() - 1].is_ascii_alphanumeric()
            || !bytes
                .iter()
                .all(|b| b.is_ascii_alphanumeric() || *b == b'-')
        {
            return Err(format!("invalid QUIC host `{trimmed}`: invalid hostname"));
        }
        last_label = label;
    }
    if last_label.bytes().all(|b| b.is_ascii_digit()) {
        return Err(format!(
            "invalid QUIC host `{trimmed}`: invalid IP address or hostname"
        ));
    }
    Ok(trimmed.to_owned())
}

/// Normalizes a `Request.host` target: strips optional leading `@` and `ssh://`,
/// validates safety, and returns the canonical host lookup key.
pub fn normalize_request_host(raw: &str) -> Result<String, String> {
    let stripped = raw.trim().strip_prefix('@').unwrap_or(raw.trim());
    validate_ssh_target(stripped)
}

/// Builds a shell-agnostic remote command that works identically regardless of
/// whether the remote user's login shell is `bash`, `zsh`, `fish`, `csh`, `tcsh`,
/// `dash`, or `nushell`, and searches standard Linux & macOS install paths.
pub fn build_remote_aimd_command(aimd_subcommand_args: &str) -> String {
    // No `!` characters inside so csh/tcsh never performs history expansion.
    format!(
        "sh -c 'PATH=\"$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:/Applications/Aim.app/Contents/MacOS:$PATH\" exec aimd {aimd_subcommand_args}'"
    )
}

fn fallback_resolved_target(target: &str) -> ResolvedSshTarget {
    if let Ok((user, host, port)) = parse_ssh_target_parts(target) {
        let hostname = host
            .trim_start_matches('[')
            .trim_end_matches(']')
            .to_owned();
        return ResolvedSshTarget {
            hostname,
            port,
            user,
            has_proxy: false,
        };
    }
    ResolvedSshTarget {
        hostname: target
            .rsplit_once('@')
            .map(|(_, h)| h)
            .unwrap_or(target)
            .to_owned(),
        port: None,
        user: target.rsplit_once('@').map(|(u, _)| u.to_owned()),
        has_proxy: false,
    }
}

/// Resolves effective SSH hostname, port, user, and proxy configuration via
/// local `ssh -G -- <target>` (no network I/O), enforcing a 3-second timeout so
/// a hanging `Match exec` in `~/.ssh/config` never wedges a thread permanently.
pub fn resolve_ssh_config(target: &str) -> ResolvedSshTarget {
    let fallback = fallback_resolved_target(target);

    let Ok(clean) = validate_ssh_target(target) else {
        return fallback;
    };

    let Ok(mut child) = Command::new("ssh")
        .args(["-G", "--", &clean])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
    else {
        return fallback;
    };

    let stdout_pipe = child.stdout.take();
    let reader_handle = stdout_pipe.map(|pipe| {
        std::thread::spawn(move || {
            let mut buf = Vec::new();
            let _ = pipe
                .take(SSH_G_MAX_STDOUT_BYTES as u64)
                .read_to_end(&mut buf);
            buf
        })
    });

    let deadline = Instant::now() + SSH_G_TIMEOUT;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break Some(status),
            Ok(None) => {
                if Instant::now() >= deadline {
                    let _ = child.kill();
                    let _ = child.wait();
                    break None;
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            Err(_) => {
                let _ = child.kill();
                let _ = child.wait();
                break None;
            }
        }
    };

    let Some(status) = status else {
        return fallback;
    };
    if !status.success() {
        return fallback;
    }

    let stdout_bytes = reader_handle
        .and_then(|h| h.join().ok())
        .unwrap_or_default();
    parse_ssh_g_output(&String::from_utf8_lossy(&stdout_bytes), fallback)
}

/// Async version of [`resolve_ssh_config`] using `tokio::process::Command` with
/// `kill_on_drop(true)` and a 3-second timeout so hanging `Match exec` blocks
/// are terminated immediately without wedging a blocking thread pool worker.
pub async fn resolve_ssh_config_async(target: &str) -> ResolvedSshTarget {
    let fallback = fallback_resolved_target(target);

    let Ok(clean) = validate_ssh_target(target) else {
        return fallback;
    };

    let mut cmd = tokio::process::Command::new("ssh");
    cmd.args(["-G", "--", &clean])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);

    let Ok(mut child) = cmd.spawn() else {
        return fallback;
    };

    let Some(mut stdout_pipe) = child.stdout.take() else {
        let _ = child.kill().await;
        let _ = child.wait().await;
        return fallback;
    };

    let run = async {
        let mut buf = Vec::new();
        let mut chunk = [0u8; 4096];
        loop {
            match stdout_pipe.read(&mut chunk).await {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    if buf.len() < SSH_G_MAX_STDOUT_BYTES {
                        let take = n.min(SSH_G_MAX_STDOUT_BYTES - buf.len());
                        buf.extend_from_slice(&chunk[..take]);
                    }
                }
            }
        }
        let status = child.wait().await?;
        Ok::<_, io::Error>((status, buf))
    };

    match tokio::time::timeout(SSH_G_TIMEOUT, run).await {
        Ok(Ok((status, stdout_bytes))) if status.success() => {
            parse_ssh_g_output(&String::from_utf8_lossy(&stdout_bytes), fallback)
        }
        Ok(Ok(_)) | Ok(Err(_)) => fallback,
        Err(_) => {
            let _ = child.kill().await;
            let _ = child.wait().await;
            fallback
        }
    }
}

/// Pure parser for `ssh -G` output (unit-testable without spawning `ssh`).
pub fn parse_ssh_g_output(stdout: &str, mut out: ResolvedSshTarget) -> ResolvedSshTarget {
    for line in stdout.lines() {
        let Some((key, val)) = line.trim().split_once(' ') else {
            continue;
        };
        let val = val.trim();
        match key {
            "hostname" if !val.is_empty() => out.hostname = val.to_owned(),
            "user" if !val.is_empty() => out.user = Some(val.to_owned()),
            "port" => {
                if let Ok(p) = val.parse::<u16>() {
                    out.port = Some(p);
                }
            }
            "proxyjump" | "proxycommand"
                if !val.is_empty() && !val.eq_ignore_ascii_case("none") =>
            {
                out.has_proxy = true;
            }
            _ => {}
        }
    }
    out
}

/// Returns the default path to `~/.config/aim/hosts.toml`.
pub fn default_hosts_config_path(home: &Path) -> PathBuf {
    if let Ok(xdg) = std::env::var("XDG_CONFIG_HOME")
        && !xdg.is_empty()
    {
        return PathBuf::from(xdg).join("aim").join("hosts.toml");
    }
    home.join(".config").join("aim").join("hosts.toml")
}

/// Loads `hosts.toml` if present; returns an empty config when missing.
pub fn load_hosts_config(path: &Path) -> io::Result<HostsConfigFile> {
    match fs::read_to_string(path) {
        Ok(raw) => toml::from_str(&raw).map_err(|e| {
            io::Error::new(
                io::ErrorKind::InvalidData,
                format!("invalid {}: {e}", path.display()),
            )
        }),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(HostsConfigFile::default()),
        Err(e) => Err(e),
    }
}

/// Returns the advisory sibling lock file path for a `hosts.toml` config path
/// (e.g. `~/.config/aim/hosts.toml` -> `~/.config/aim/hosts.toml.lock`).
pub fn hosts_config_lock_path(path: &Path) -> PathBuf {
    let mut os = path.as_os_str().to_os_string();
    os.push(".lock");
    PathBuf::from(os)
}

/// Executes `f` while holding an exclusive advisory `flock(LOCK_EX)` on the sibling
/// `hosts.toml.lock` file (created mode `0600`), coordinating concurrent reads/writes
/// between `aimd` and external writers such as `Aim.app`.
pub fn with_hosts_config_lock<T>(path: &Path, f: impl FnOnce() -> io::Result<T>) -> io::Result<T> {
    if let Some(parent) = path.parent()
        && !parent.as_os_str().is_empty()
        && !parent.exists()
    {
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(parent)?;
    }

    let lock_path = hosts_config_lock_path(path);
    let lock_file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .open(&lock_path)?;
    let _ = fs::set_permissions(&lock_path, fs::Permissions::from_mode(0o600));

    let fd = lock_file.as_raw_fd();
    loop {
        let rc = unsafe { libc::flock(fd, libc::LOCK_EX) };
        if rc == 0 {
            break;
        }
        let err = io::Error::last_os_error();
        if err.kind() != io::ErrorKind::Interrupted {
            return Err(err);
        }
    }

    struct FlockGuard(std::fs::File);
    impl Drop for FlockGuard {
        fn drop(&mut self) {
            unsafe {
                let _ = libc::flock(self.0.as_raw_fd(), libc::LOCK_UN);
            }
        }
    }
    let _guard = FlockGuard(lock_file);

    f()
}

/// Atomically writes `hosts.toml` with mode `0600` inside a `0700` directory using a
/// unique per-call temp file created with `O_CREAT | O_EXCL` (`0600`) before rename.
pub fn save_hosts_config(path: &Path, cfg: &HostsConfigFile) -> io::Result<()> {
    static TMP_COUNTER: AtomicU64 = AtomicU64::new(0);

    if let Some(parent) = path.parent()
        && !parent.as_os_str().is_empty()
        && !parent.exists()
    {
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(parent)?;
    }
    let body = toml::to_string_pretty(cfg).map_err(io::Error::other)?;
    let counter = TMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    let tmp = path.with_extension(format!("toml.tmp.{}.{}", std::process::id(), counter));

    let write_res: io::Result<()> = (|| {
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp)?;
        file.write_all(body.as_bytes())?;
        file.flush()?;
        file.set_permissions(fs::Permissions::from_mode(0o600))?;
        drop(file);
        fs::rename(&tmp, path)?;
        Ok(())
    })();

    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp);
        return Err(err);
    }
    Ok(())
}

/// Discovers concrete (non-wildcard) `Host` aliases from `~/.ssh/config`.
pub fn discover_ssh_config_hosts(home: &Path) -> Vec<String> {
    let path = home.join(".ssh").join("config");
    let Ok(raw) = fs::read_to_string(path) else {
        return Vec::new();
    };
    parse_ssh_config_aliases(&raw)
}

/// Pure parser extracting concrete `Host` aliases from an OpenSSH config string.
pub fn parse_ssh_config_aliases(raw: &str) -> Vec<String> {
    let mut seen = BTreeSet::new();
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let Some((kw, rest)) = trimmed.split_once(char::is_whitespace) else {
            continue;
        };
        if !kw.eq_ignore_ascii_case("host") {
            continue;
        }
        for token in rest.split_whitespace() {
            let token = token.trim_matches('"');
            if token.is_empty()
                || token.contains('*')
                || token.contains('?')
                || token.starts_with('!')
                || token.starts_with('-')
                || matches!(
                    token.to_ascii_lowercase().as_str(),
                    "github.com"
                        | "gist.github.com"
                        | "ssh.github.com"
                        | "gitlab.com"
                        | "bitbucket.org"
                )
            {
                continue;
            }
            if validate_host_alias(token).is_ok() {
                seen.insert(token.to_owned());
            }
        }
    }
    seen.into_iter().collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_ssh_option_injection_and_metacharacters() {
        assert!(validate_ssh_target("-oProxyCommand=id").is_err());
        assert!(validate_ssh_target("user@-oProxyCommand=id").is_err());
        assert!(validate_ssh_target("-user@gpu1").is_err());
        assert!(validate_ssh_target("ssh://-oEvil").is_err());
        assert!(validate_ssh_target("host;rm -rf /").is_err());
        assert!(validate_ssh_target("host\nid").is_err());
        assert!(validate_ssh_target("host $(id)").is_err());
        assert!(validate_ssh_target("host%h").is_err());
        assert!(validate_ssh_target("host<a").is_err());
        assert!(validate_ssh_target("host:0").is_err());
        assert!(validate_ssh_target("host:65536").is_err());
        assert!(validate_ssh_target("").is_err());

        assert_eq!(validate_ssh_target("gpu1").unwrap(), "gpu1");
        assert_eq!(
            validate_ssh_target("alice@100.64.1.2").unwrap(),
            "alice@100.64.1.2"
        );
        assert_eq!(
            validate_ssh_target("ssh://alice@gpu1.internal").unwrap(),
            "alice@gpu1.internal"
        );
        assert_eq!(
            validate_ssh_target("ssh://alice@gpu1.internal:2222").unwrap(),
            "ssh://alice@gpu1.internal:2222"
        );
        assert_eq!(
            validate_ssh_target("alice@gpu1.internal:2222").unwrap(),
            "ssh://alice@gpu1.internal:2222"
        );
        assert_eq!(
            validate_ssh_target("ssh://[2001:db8::1]:2222").unwrap(),
            "ssh://[2001:db8::1]:2222"
        );
        assert_eq!(
            validate_ssh_target("[2001:db8::1]:2222").unwrap(),
            "ssh://[2001:db8::1]:2222"
        );
        assert_eq!(
            validate_ssh_target("alice@[2001:db8::1]:2222").unwrap(),
            "ssh://alice@[2001:db8::1]:2222"
        );
        assert_eq!(validate_ssh_target("[2001:db8::1]").unwrap(), "2001:db8::1");
        assert_eq!(
            validate_ssh_target("ssh://[2001:db8::1]").unwrap(),
            "2001:db8::1"
        );
        assert_eq!(
            validate_ssh_target("alice@[2001:db8::1]").unwrap(),
            "alice@2001:db8::1"
        );
        assert_eq!(
            validate_ssh_target("ssh://alice@[2001:db8::1]").unwrap(),
            "alice@2001:db8::1"
        );
        assert_eq!(
            validate_ssh_target("alice@2001:db8::1").unwrap(),
            "alice@2001:db8::1"
        );
    }

    #[test]
    fn parses_ssh_g_proxy_and_hostname() {
        let sample = "\
user ahmed
hostname 203.0.113.42
port 2222
proxyjump bastion.corp
proxycommand none
";
        let resolved = parse_ssh_g_output(
            sample,
            ResolvedSshTarget {
                hostname: "gpu1".into(),
                port: None,
                user: None,
                has_proxy: false,
            },
        );
        assert_eq!(resolved.hostname, "203.0.113.42");
        assert_eq!(resolved.port, Some(2222));
        assert_eq!(resolved.user.as_deref(), Some("ahmed"));
        assert!(resolved.has_proxy);

        let direct = parse_ssh_g_output(
            "hostname 100.64.0.5\nproxyjump none\nproxycommand none\n",
            ResolvedSshTarget {
                hostname: "tailbox".into(),
                port: None,
                user: None,
                has_proxy: false,
            },
        );
        assert!(!direct.has_proxy);
        assert_eq!(direct.hostname, "100.64.0.5");
    }

    #[test]
    fn discovers_concrete_ssh_config_aliases_without_wildcards() {
        let cfg = "\
# comment
Host *
    ServerAliveInterval 60

Host gpu1 gpu2 *.prod !badhost
    User ubuntu

Host mac-mini
    HostName 10.0.0.5
";
        assert_eq!(
            parse_ssh_config_aliases(cfg),
            vec!["gpu1".to_owned(), "gpu2".to_owned(), "mac-mini".to_owned()]
        );
    }

    #[test]
    fn hosts_config_file_round_trips_with_and_without_ignored_ssh_hosts() {
        // Legacy hosts.toml without `ignored_ssh_hosts` parses cleanly.
        let legacy_toml = r#"
[hosts.gpu1]
ssh_target = "ubuntu@gpu1.internal"
autoconnect = true
quic_port = 4433
quic_host = "100.64.0.10"
tags = ["gpu", "prod"]
"#;
        let parsed: HostsConfigFile = toml::from_str(legacy_toml).expect("parse legacy");
        assert!(parsed.ignored_ssh_hosts.is_empty());
        assert_eq!(parsed.hosts.len(), 1);
        let gpu1 = &parsed.hosts["gpu1"];
        assert_eq!(gpu1.ssh_target, "ubuntu@gpu1.internal");
        assert!(gpu1.autoconnect);
        assert_eq!(gpu1.quic_port, Some(4433));
        assert_eq!(gpu1.quic_host.as_deref(), Some("100.64.0.10"));
        assert_eq!(gpu1.tags, vec!["gpu".to_owned(), "prod".to_owned()]);

        // Serializing with empty `ignored_ssh_hosts` omits the key.
        let serialized_legacy = toml::to_string_pretty(&parsed).expect("serialize legacy");
        assert!(!serialized_legacy.contains("ignored_ssh_hosts"));

        // Serializing with both `ignored_ssh_hosts` and `[hosts.*]` round-trips cleanly.
        let mut with_ignored = parsed.clone();
        with_ignored.ignored_ssh_hosts.insert("bastion".to_owned());
        with_ignored.ignored_ssh_hosts.insert("staging".to_owned());
        let serialized = toml::to_string_pretty(&with_ignored).expect("serialize with ignored");
        assert!(serialized.contains("ignored_ssh_hosts"));
        let reparsed: HostsConfigFile = toml::from_str(&serialized).expect("reparse");
        assert_eq!(reparsed, with_ignored);
    }

    #[test]
    fn validates_quic_host_ips_and_hostnames_and_rejects_ports_or_schemes() {
        assert_eq!(validate_quic_host("100.64.0.10").unwrap(), "100.64.0.10");
        assert_eq!(
            validate_quic_host("  100.64.0.10  ").unwrap(),
            "100.64.0.10"
        );
        assert_eq!(validate_quic_host("::1").unwrap(), "::1");
        assert_eq!(
            validate_quic_host("fd7a:115c:a1e0::1").unwrap(),
            "fd7a:115c:a1e0::1"
        );
        assert_eq!(validate_quic_host("[::1]").unwrap(), "[::1]");
        assert_eq!(
            validate_quic_host("[2001:db8::1]").unwrap(),
            "[2001:db8::1]"
        );
        assert_eq!(
            validate_quic_host("gpu1.tailnet.ts.net").unwrap(),
            "gpu1.tailnet.ts.net"
        );
        assert_eq!(validate_quic_host("localhost").unwrap(), "localhost");
        assert_eq!(validate_quic_host("box.local.").unwrap(), "box.local.");

        for bad in [
            "",
            "   ",
            "gpu1:4433",
            "100.64.0.10:4433",
            "[::1]:4433",
            "[not-ipv6]",
            "[::1",
            "quic://gpu1",
            "https://gpu1.example.com",
            "gpu1/path",
            "gpu 1",
            "gpu1\nid",
            "-bad.host",
            "bad-.host",
            "a..b",
            "999.999.999.999",
            "user@gpu1",
        ] {
            assert!(
                validate_quic_host(bad).is_err(),
                "expected `{bad}` to be rejected"
            );
        }
        assert!(validate_quic_host(&"a".repeat(257)).is_err());
    }

    #[test]
    fn select_pq_kex_override_preserves_priority_and_handles_legacy_openssh() {
        let modern = "\
curve25519-sha256
sntrup761x25519-sha512@openssh.com
ecdh-sha2-nistp256
mlkem768x25519-sha256
sntrup761x25519-sha512
";
        assert_eq!(
            select_pq_kex_override(modern).as_deref(),
            Some(
                "KexAlgorithms=^mlkem768x25519-sha256,sntrup761x25519-sha512,sntrup761x25519-sha512@openssh.com"
            )
        );

        let openshh_9 = "curve25519-sha256\nsntrup761x25519-sha512@openssh.com\n";
        assert_eq!(
            select_pq_kex_override(openshh_9).as_deref(),
            Some("KexAlgorithms=^sntrup761x25519-sha512@openssh.com")
        );

        let legacy = "curve25519-sha256\necdh-sha2-nistp256\n";
        assert_eq!(select_pq_kex_override(legacy), None);
        assert_eq!(select_pq_kex_override(""), None);
    }
}
