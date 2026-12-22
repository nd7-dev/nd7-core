//! One-shot SSH bootstrap (`aimd remote-accept`) and UDP candidate resolution.

use std::{
    net::{IpAddr, SocketAddr, ToSocketAddrs},
    process::Stdio,
    time::Duration,
};

use nd7_proto::{PROTOCOL_VERSION, methods::RemoteIssueTicketResult};
use tokio::{
    io::{AsyncRead, AsyncReadExt},
    process::Command,
};

use super::ssh_config::{
    ResolvedSshTarget, build_remote_aimd_command, preferred_pq_ssh_kex_option, validate_ssh_target,
};

/// Single-line sentinel emitted by `aimd remote-accept` on stdout.
pub const AIM_BOOTSTRAP_PREFIX: &str = "AIM_BOOTSTRAP_V1 ";
/// Maximum bytes captured from stdout or stderr of one-shot `ssh` bootstrap.
const MAX_BOOTSTRAP_STREAM_BYTES: usize = 64 * 1024;
/// Maximum number of untrusted `ticket.remote_addrs` entries considered.
pub const MAX_TICKET_REMOTE_ADDRS: usize = 16;
const DNS_LOOKUP_TIMEOUT: Duration = Duration::from_secs(2);

/// Reads up to `limit` bytes from `reader`, then drains any remaining bytes to EOF
/// without allocating further so the child process never receives `SIGPIPE`.
async fn read_bounded_and_drain<R: AsyncRead + Unpin>(
    mut reader: R,
    limit: usize,
) -> std::io::Result<Vec<u8>> {
    let mut captured = Vec::new();
    let mut chunk = [0u8; 4096];
    loop {
        let n = reader.read(&mut chunk).await?;
        if n == 0 {
            break;
        }
        if captured.len() < limit {
            let take = n.min(limit - captured.len());
            captured.extend_from_slice(&chunk[..take]);
        }
    }
    Ok(captured)
}

/// Runs a hardened one-shot `ssh -T` command executing `aimd remote-accept` on
/// `ssh_target` and parses the returned QUIC bootstrap ticket.
pub async fn run_ssh_bootstrap(
    ssh_target: &str,
    quic_port: Option<u16>,
) -> Result<RemoteIssueTicketResult, String> {
    let target = validate_ssh_target(ssh_target)?;
    let subcmd = match quic_port {
        Some(p) => format!("remote-accept --quic-port {p}"),
        None => "remote-accept".to_owned(),
    };
    let remote_cmd = build_remote_aimd_command(&subcmd);

    let mut cmd = Command::new("ssh");
    cmd.args([
        "-T",
        "-e",
        "none",
        "-o",
        "BatchMode=yes",
        "-o",
        "ConnectTimeout=8",
    ]);
    if let Some(kex_opt) = preferred_pq_ssh_kex_option() {
        cmd.args(["-o", kex_opt]);
    }
    cmd.args(["--", &target, &remote_cmd])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);

    let mut child = cmd
        .spawn()
        .map_err(|e| format!("failed to spawn ssh for {target}: {e}"))?;
    let stdout_pipe = child
        .stdout
        .take()
        .ok_or_else(|| "missing ssh bootstrap stdout".to_owned())?;
    let stderr_pipe = child
        .stderr
        .take()
        .ok_or_else(|| "missing ssh bootstrap stderr".to_owned())?;

    let io_and_wait = async {
        let (out_res, err_res, status_res) = tokio::join!(
            read_bounded_and_drain(stdout_pipe, MAX_BOOTSTRAP_STREAM_BYTES),
            read_bounded_and_drain(stderr_pipe, MAX_BOOTSTRAP_STREAM_BYTES),
            child.wait()
        );
        let status = status_res?;
        Ok::<_, std::io::Error>((
            out_res.unwrap_or_default(),
            err_res.unwrap_or_default(),
            status,
        ))
    };

    let (stdout_bytes, stderr_bytes, status) =
        match tokio::time::timeout(Duration::from_secs(12), io_and_wait).await {
            Ok(Ok(ok)) => ok,
            Ok(Err(e)) => return Err(format!("SSH bootstrap wait failed for {target}: {e}")),
            Err(_) => {
                let _ = child.kill().await;
                let _ = child.wait().await;
                return Err(format!("SSH bootstrap timed out for {target}"));
            }
        };

    let stdout = String::from_utf8_lossy(&stdout_bytes);
    let stderr = String::from_utf8_lossy(&stderr_bytes);

    if !status.success() {
        let code = status.code().unwrap_or(-1);
        let detail = stderr.trim();
        return Err(format!(
            "SSH bootstrap failed for {target} (exit {code}){}",
            if detail.is_empty() {
                String::new()
            } else {
                format!(": {detail}")
            }
        ));
    }

    parse_bootstrap_stdout(&stdout).map_err(|e| {
        if stderr.trim().is_empty() {
            format!("SSH bootstrap parse error for {target}: {e}")
        } else {
            format!(
                "SSH bootstrap parse error for {target}: {e} (stderr: {})",
                stderr.trim()
            )
        }
    })
}

/// Scans stdout lines for `AIM_BOOTSTRAP_V1 <json>` and validates protocol version.
pub fn parse_bootstrap_stdout(stdout: &str) -> Result<RemoteIssueTicketResult, String> {
    for line in stdout.lines() {
        if let Some(json_str) = line.trim().strip_prefix(AIM_BOOTSTRAP_PREFIX) {
            let ticket: RemoteIssueTicketResult = serde_json::from_str(json_str)
                .map_err(|e| format!("invalid bootstrap JSON: {e}"))?;
            if ticket.protocol_version != PROTOCOL_VERSION {
                return Err(format!(
                    "protocol version mismatch: local={PROTOCOL_VERSION}, remote={} (aimd {})",
                    ticket.protocol_version, ticket.server_version
                ));
            }
            if ticket.quic_port == 0 {
                return Err("remote returned quic_port=0".to_owned());
            }
            if ticket.cert_spki_sha256.len() != 64 || ticket.bootstrap_token.len() < 32 {
                return Err("remote returned malformed bootstrap credentials".to_owned());
            }
            return Ok(ticket);
        }
    }
    Err(
        "no `AIM_BOOTSTRAP_V1` sentinel found in stdout (is `aimd` up to date on remote?)"
            .to_owned(),
    )
}

/// Builds an ordered, deduplicated list of UDP `SocketAddr` candidates to race
/// during QUIC handshake, prioritizing directly routable paths over local/Docker bridges:
/// 1. Explicit `quic_host` override from `hosts.toml`
/// 2. Public unicast IPs & Tailscale/CGNAT (`100.64.0.0/10`) from DNS + `remote_addrs`
/// 3. Remaining DNS-resolved IPs of `ssh -G`'s `hostname`
/// 4. Private LAN IPs (`192.168/10/172.16-31`) — with `172.17-31` Docker ranges last.
///
/// Rejects loopback, multicast, and broadcast addresses supplied via untrusted
/// `ticket.remote_addrs` and caps `ticket.remote_addrs` to [`MAX_TICKET_REMOTE_ADDRS`].
pub fn resolve_udp_candidates(
    resolved_ssh: &ResolvedSshTarget,
    explicit_quic_host: Option<&str>,
    ticket: &RemoteIssueTicketResult,
) -> Vec<SocketAddr> {
    let explicit_ips = explicit_quic_host
        .filter(|h| !h.trim().is_empty())
        .map(resolve_host_ips)
        .unwrap_or_default();
    let ssh_ips = resolve_host_ips(&resolved_ssh.hostname);
    build_udp_candidates(&explicit_ips, &ssh_ips, ticket)
}

/// Async version of [`resolve_udp_candidates`] that executes DNS lookups off
/// Tokio worker threads via `tokio::net::lookup_host`.
pub async fn resolve_udp_candidates_async(
    resolved_ssh: &ResolvedSshTarget,
    explicit_quic_host: Option<&str>,
    ticket: &RemoteIssueTicketResult,
) -> Vec<SocketAddr> {
    let explicit_ips = match explicit_quic_host.filter(|h| !h.trim().is_empty()) {
        Some(host) => resolve_host_ips_async(host).await,
        None => Vec::new(),
    };
    let ssh_ips = resolve_host_ips_async(&resolved_ssh.hostname).await;
    build_udp_candidates(&explicit_ips, &ssh_ips, ticket)
}

fn build_udp_candidates(
    explicit_ips: &[IpAddr],
    ssh_ips: &[IpAddr],
    ticket: &RemoteIssueTicketResult,
) -> Vec<SocketAddr> {
    let port = ticket.quic_port;
    let mut explicit: Vec<SocketAddr> = Vec::new();
    let mut public_or_tailscale: Vec<SocketAddr> = Vec::new();
    let mut lan: Vec<SocketAddr> = Vec::new();
    let mut container_bridge: Vec<SocketAddr> = Vec::new();

    let mut classify = |ip: IpAddr, is_explicit: bool, allow_loopback: bool| {
        if ip.is_unspecified()
            || is_link_local(ip)
            || ip.is_multicast()
            || is_ipv4_broadcast(ip)
            || (!allow_loopback && ip.is_loopback())
        {
            return;
        }
        let addr = SocketAddr::new(ip, port);
        if explicit.contains(&addr)
            || public_or_tailscale.contains(&addr)
            || lan.contains(&addr)
            || container_bridge.contains(&addr)
        {
            return;
        }
        if is_explicit {
            explicit.push(addr);
            return;
        }
        match ip {
            IpAddr::V4(v4) => {
                let o = v4.octets();
                if is_tailscale_cgnat(v4) || !v4.is_private() {
                    public_or_tailscale.push(addr);
                } else if o[0] == 172 && (16..=31).contains(&o[1]) {
                    // Common Docker / container bridge subnets (`172.17.0.0/16`..`172.31.0.0/16`).
                    container_bridge.push(addr);
                } else {
                    lan.push(addr);
                }
            }
            IpAddr::V6(_) => public_or_tailscale.push(addr),
        }
    };

    for &ip in explicit_ips {
        classify(ip, true, true);
    }

    for &ip in ssh_ips {
        classify(ip, false, true);
    }

    for raw in ticket.remote_addrs.iter().take(MAX_TICKET_REMOTE_ADDRS) {
        if let Ok(ip) = raw.parse::<IpAddr>() {
            classify(ip, false, false);
        }
    }

    let mut out = Vec::with_capacity(
        explicit.len() + public_or_tailscale.len() + lan.len() + container_bridge.len(),
    );
    out.extend(explicit);
    out.extend(public_or_tailscale);
    out.extend(lan);
    out.extend(container_bridge);
    out
}

fn is_ipv4_broadcast(ip: IpAddr) -> bool {
    matches!(ip, IpAddr::V4(v4) if v4.is_broadcast())
}

fn is_tailscale_cgnat(v4: std::net::Ipv4Addr) -> bool {
    let o = v4.octets();
    o[0] == 100 && (64..=127).contains(&o[1])
}

fn resolve_host_ips(host: &str) -> Vec<IpAddr> {
    let trimmed = host.trim().trim_start_matches('[').trim_end_matches(']');
    if let Ok(ip) = trimmed.parse::<IpAddr>() {
        return vec![ip];
    }
    let Ok(iter) = (trimmed, 0u16).to_socket_addrs() else {
        return Vec::new();
    };
    sort_v4_then_v6(iter.map(|sa| sa.ip()))
}

async fn resolve_host_ips_async(host: &str) -> Vec<IpAddr> {
    let trimmed = host.trim().trim_start_matches('[').trim_end_matches(']');
    if let Ok(ip) = trimmed.parse::<IpAddr>() {
        return vec![ip];
    }
    let lookup =
        tokio::time::timeout(DNS_LOOKUP_TIMEOUT, tokio::net::lookup_host((trimmed, 0u16))).await;
    let Ok(Ok(iter)) = lookup else {
        return Vec::new();
    };
    sort_v4_then_v6(iter.map(|sa| sa.ip()))
}

fn sort_v4_then_v6(iter: impl Iterator<Item = IpAddr>) -> Vec<IpAddr> {
    let mut v4 = Vec::new();
    let mut v6 = Vec::new();
    for ip in iter {
        match ip {
            IpAddr::V4(_) => v4.push(ip),
            IpAddr::V6(_) => v6.push(ip),
        }
    }
    v4.extend(v6);
    v4
}

fn is_link_local(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => v4.is_link_local(),
        IpAddr::V6(v6) => (v6.segments()[0] & 0xffc0) == 0xfe80,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_bootstrap_line_ignoring_motd() {
        let ticket = RemoteIssueTicketResult {
            protocol_version: PROTOCOL_VERSION,
            server_version: "0.1.0-canary.5".into(),
            os: "linux".into(),
            arch: "x86_64".into(),
            linger_enabled: Some(true),
            quic_port: 47290,
            remote_addrs: vec!["100.64.1.2".into()],
            cert_spki_sha256: "a".repeat(64),
            bootstrap_token: "b".repeat(64),
            expires_in_secs: 300,
        };
        let stdout = format!(
            "Welcome banner\n{AIM_BOOTSTRAP_PREFIX}{}\n",
            serde_json::to_string(&ticket).unwrap()
        );
        assert_eq!(parse_bootstrap_stdout(&stdout).unwrap(), ticket);
    }

    #[test]
    fn orders_udp_candidates_with_explicit_first_and_filters_link_local() {
        let resolved = ResolvedSshTarget {
            hostname: "203.0.113.10".into(),
            port: Some(22),
            user: Some("ubuntu".into()),
            has_proxy: false,
        };
        let ticket = RemoteIssueTicketResult {
            protocol_version: PROTOCOL_VERSION,
            server_version: "0.1.0".into(),
            os: "linux".into(),
            arch: "x86_64".into(),
            linger_enabled: None,
            quic_port: 50000,
            remote_addrs: vec![
                "fe80::1".into(),
                "169.254.1.2".into(),
                "100.64.2.3".into(),
                "203.0.113.10".into(),
            ],
            cert_spki_sha256: "a".repeat(64),
            bootstrap_token: "b".repeat(64),
            expires_in_secs: 300,
        };
        let addrs = resolve_udp_candidates(&resolved, Some("10.0.0.9"), &ticket);
        assert_eq!(
            addrs,
            vec![
                "10.0.0.9:50000".parse().unwrap(),
                "203.0.113.10:50000".parse().unwrap(),
                "100.64.2.3:50000".parse().unwrap(),
            ]
        );
    }
}
