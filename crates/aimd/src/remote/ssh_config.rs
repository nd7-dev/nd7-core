//! SSH target validation, `ssh -G` config resolution, `~/.ssh/config` alias
//! discovery, and `~/.config/aim/hosts.toml` persistence.

use std::{
    collections::{BTreeMap, BTreeSet},
    fs, io,
    os::unix::fs::{DirBuilderExt, PermissionsExt},
    path::{Path, PathBuf},
    process::Command,
};

use serde::{Deserialize, Serialize};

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

/// Validates an SSH target string (`host`, `user@host`, `ssh://user@host:22`, etc.)
/// to strictly block OpenSSH option-injection (`-oProxyCommand=...`) and control chars.
pub fn validate_ssh_target(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("SSH target must not be empty".to_owned());
    }
    if trimmed.len() > 256 {
        return Err("SSH target exceeds 256 bytes".to_owned());
    }
    if trimmed.starts_with('-') {
        return Err(format!(
            "invalid SSH target `{trimmed}`: must not start with '-'"
        ));
    }
    if trimmed.bytes().any(|b| {
        b < 0x21
            || b == 0x7f
            || matches!(b, b';' | b'|' | b'&' | b'$' | b'`' | b'\'' | b'"' | b'\\')
    }) {
        return Err(format!(
            "invalid SSH target `{trimmed}`: contains whitespace, control, or shell metacharacters"
        ));
    }
    // Strip optional `ssh://` scheme into `user@host` or `host` (if no port/path).
    let normalized = if let Some(rest) = trimmed.strip_prefix("ssh://") {
        let rest = rest.trim_end_matches('/');
        if rest.is_empty() || rest.starts_with('-') || rest.contains('/') {
            return Err(format!("invalid ssh:// target `{trimmed}`"));
        }
        rest.to_owned()
    } else {
        trimmed.to_owned()
    };
    if normalized.starts_with('-') {
        return Err(format!(
            "invalid SSH target `{trimmed}`: must not start with '-'"
        ));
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
    if trimmed.starts_with('-') {
        return Err("host name must not start with '-'".to_owned());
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

/// Resolves effective SSH hostname, port, user, and proxy configuration via
/// local `ssh -G -- <target>` (no network I/O).
pub fn resolve_ssh_config(target: &str) -> ResolvedSshTarget {
    let fallback = ResolvedSshTarget {
        hostname: target
            .rsplit_once('@')
            .map(|(_, h)| h)
            .unwrap_or(target)
            .to_owned(),
        port: None,
        user: target.rsplit_once('@').map(|(u, _)| u.to_owned()),
        has_proxy: false,
    };

    let Ok(clean) = validate_ssh_target(target) else {
        return fallback;
    };

    let output = Command::new("ssh").args(["-G", "--", &clean]).output();
    let Ok(out) = output else {
        return fallback;
    };
    if !out.status.success() {
        return fallback;
    }

    parse_ssh_g_output(&String::from_utf8_lossy(&out.stdout), fallback)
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

/// Atomically writes `hosts.toml` with mode `0600` inside a `0700` directory.
pub fn save_hosts_config(path: &Path, cfg: &HostsConfigFile) -> io::Result<()> {
    if let Some(parent) = path.parent()
        && !parent.exists()
    {
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(parent)?;
    }
    let body = toml::to_string_pretty(cfg).map_err(io::Error::other)?;
    let tmp = path.with_extension(format!("toml.tmp.{}", std::process::id()));
    fs::write(&tmp, body)?;
    fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600))?;
    fs::rename(&tmp, path)?;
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
        assert!(validate_ssh_target("ssh://-oEvil").is_err());
        assert!(validate_ssh_target("host;rm -rf /").is_err());
        assert!(validate_ssh_target("host\nid").is_err());
        assert!(validate_ssh_target("host $(id)").is_err());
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
}
