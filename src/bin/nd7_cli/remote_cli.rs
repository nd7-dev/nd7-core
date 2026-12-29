//! Aim Roam CLI support: global `@<host>` / `--host` targeting, `aim host ...`
//! fleet management, instant shadow-cached `aim @all ls` / `aim @tag:<t> ls`,
//! and interactive `aim attach [TARGET]` (local & roaming remote).

use std::{
    env,
    io::{self, IsTerminal, Read, Write},
    os::unix::io::AsRawFd,
    process::ExitCode,
    sync::{
        Mutex, OnceLock,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::Duration,
};

use nd7_proto::{
    client::{ControlClient, DataAttachOptions, DataClient},
    data::{
        FRAME_LINK_STATUS, FRAME_PTY_OUTPUT, FRAME_PTY_OUTPUT_ZSTD, FRAME_VT_SNAPSHOT,
        FRAME_VT_SNAPSHOT_ZSTD, FRAME_VT_VIEWPORT_ZSTD, LinkStatusPayload, ResizePayload,
    },
    methods::{
        EmptyParams, HostAddParams, HostConnectionState, HostDoctorResult, HostListResult,
        HostRemoveParams, HostRemoveResult, HostSessionsParams, HostSessionsResult, HostStatusView,
        HostTargetParams, HostTransportKind, HostUpgradeParams, HostUpgradeResult,
        RemoteRevokeAllResult, SessionListResult, SessionViewParams,
    },
};

use super::{
    connect_client, emit_client_error, emit_error, emit_target_error, print_json, socket_and_token,
    target::resolve_target,
};

static ACTIVE_HOST: OnceLock<Mutex<Option<String>>> = OnceLock::new();
static WINCH_FLAG: AtomicBool = AtomicBool::new(false);

fn host_slot() -> &'static Mutex<Option<String>> {
    ACTIVE_HOST.get_or_init(|| Mutex::new(None))
}

/// Sets the process-wide host target parsed from `@<host>`, `--host`, or `AIM_HOST`.
pub fn set_active_host(host: Option<String>) {
    if let Ok(mut g) = host_slot().lock() {
        *g = host.and_then(|h| {
            let trimmed = h.trim().strip_prefix('@').unwrap_or(h.trim());
            (!trimmed.is_empty() && trimmed != "local").then(|| trimmed.to_owned())
        });
    }
}

/// Returns the raw active host target spec (including `"all"` or `"tag:..."`).
pub fn active_host_spec() -> Option<String> {
    if let Ok(g) = host_slot().lock()
        && let Some(ref h) = *g
    {
        return Some(h.clone());
    }
    env::var("AIM_HOST").ok().and_then(|h| {
        let trimmed = h.trim().strip_prefix('@').unwrap_or(h.trim());
        (!trimmed.is_empty() && trimmed != "local").then(|| trimmed.to_owned())
    })
}

/// Returns the concrete remote host to put in `Request.host` (returns `None` for
/// local, `"all"`, or `"tag:..."` fleet selectors).
pub fn active_rpc_host() -> Option<String> {
    let spec = active_host_spec()?;
    if spec == "all" || spec.starts_with("tag:") {
        None
    } else {
        Some(spec)
    }
}

/// Extracts optional leading `@<host>` or `--host <host>` / `--host=<host>` from CLI args.
pub fn parse_global_host_args(
    raw_args: Vec<String>,
) -> Result<(Option<String>, Vec<String>), String> {
    let mut iter = raw_args.into_iter().peekable();
    let mut host: Option<String> = None;

    while let Some(arg) = iter.peek() {
        if let Some(h) = arg.strip_prefix('@') {
            if h.is_empty() {
                return Err("`@` host prefix requires a host name (e.g. `aim @gpu1 ls`)".to_owned());
            }
            host = Some(h.to_owned());
            iter.next();
        } else if arg == "--host" {
            iter.next();
            match iter.next() {
                Some(h) if !h.is_empty() => host = Some(h),
                _ => return Err("--host requires a host name or ssh target".to_owned()),
            }
        } else if let Some(h) = arg.strip_prefix("--host=") {
            if h.is_empty() {
                return Err("--host= requires a host name or ssh target".to_owned());
            }
            host = Some(h.to_owned());
            iter.next();
        } else {
            break;
        }
    }

    Ok((host, iter.collect()))
}

fn fmt_state(s: HostConnectionState) -> &'static str {
    match s {
        HostConnectionState::Connected => "connected",
        HostConnectionState::Connecting => "connecting",
        HostConnectionState::Reconnecting => "reconnecting",
        HostConnectionState::Disconnected => "disconnected",
        HostConnectionState::AuthFailed => "auth_failed",
        HostConnectionState::Unknown => "unknown",
    }
}

fn fmt_transport(t: HostTransportKind) -> &'static str {
    match t {
        HostTransportKind::Quic => "quic",
        HostTransportKind::SshMux => "ssh-mux",
        HostTransportKind::None => "-",
        HostTransportKind::Unknown => "unknown",
    }
}

fn fmt_rtt(rtt: Option<u32>) -> String {
    match rtt {
        Some(ms) => format!("{ms}ms"),
        None => "-".to_owned(),
    }
}

fn fmt_attention(a: nd7_proto::methods::AttentionCounts) -> String {
    let mut parts = Vec::new();
    if a.blocked > 0 {
        parts.push(format!("{} blocked", a.blocked));
    }
    if a.working > 0 {
        parts.push(format!("{} working", a.working));
    }
    if a.done > 0 {
        parts.push(format!("{} done", a.done));
    }
    if parts.is_empty() {
        "-".to_owned()
    } else {
        parts.join(", ")
    }
}

fn connect_local_owner() -> Result<ControlClient, nd7_proto::client::ClientError> {
    let saved = active_host_spec();
    set_active_host(None);
    let res = connect_client(true);
    set_active_host(saved);
    res
}

/// `aim @all ls [--json] [-q]` or `aim @tag:<name> ls [--json] [-q]`
/// Serves instantly (<5 ms) from local `aimd`'s Fleet Shadow Cache, even offline.
pub fn cmd_ls_fleet(spec: &str, args: impl Iterator<Item = String>) -> ExitCode {
    let mut json_mode = false;
    let mut quiet = false;
    for arg in args {
        match arg.as_str() {
            "--json" => json_mode = true,
            "-q" | "--quiet" => quiet = true,
            other => {
                return emit_error("ls", &format!("unknown flag `{other}`"), 2, json_mode);
            }
        }
    }

    let mut client = match connect_local_owner() {
        Ok(c) => c,
        Err(e) => return emit_client_error("ls", &e, json_mode),
    };

    let (tag, include_local) = if let Some(t) = spec.strip_prefix("tag:") {
        (Some(t.to_owned()), false)
    } else {
        (None, true)
    };

    let res: HostSessionsResult = match client.call(
        "host.sessions",
        &HostSessionsParams {
            host: None,
            tag,
            include_local,
        },
    ) {
        Ok(r) => r,
        Err(e) => return emit_client_error("ls", &e, json_mode),
    };

    if json_mode {
        return print_json(&res);
    }

    if quiet {
        for entry in &res.entries {
            for s in &entry.sessions {
                println!("@{} {}", entry.host, s.id);
            }
        }
        return ExitCode::SUCCESS;
    }

    if res.entries.is_empty() {
        println!("no hosts configured or active (use `aim @<ssh-host> ls` or `aim host add`)");
        return ExitCode::SUCCESS;
    }

    for entry in &res.entries {
        let stale_tag = if entry.stale { " [stale/cached]" } else { "" };
        println!(
            "@{}  [{} · {} · {}]{}",
            entry.host,
            fmt_state(entry.state),
            if entry.is_local {
                "local"
            } else {
                fmt_transport(entry.transport)
            },
            fmt_rtt(entry.rtt_ms),
            stale_tag
        );
        if entry.sessions.is_empty() {
            if let Some(ref err) = entry.last_error {
                println!("  (error: {err})");
            } else {
                println!("  (no sessions)");
            }
            continue;
        }
        for s in &entry.sessions {
            let label = s.label.as_deref().unwrap_or("-");
            println!(
                "  {}  {:<18} {}w/{}b  {:?}",
                s.id, label, s.window_count, s.block_count, s.attention_state
            );
        }
    }
    ExitCode::SUCCESS
}

/// `aim host <ls|add|rm|connect|disconnect|probe|doctor|install|upgrade|revoke-all>`
pub fn cmd_host(mut args: impl Iterator<Item = String>) -> ExitCode {
    let Some(sub) = args.next() else {
        return emit_error(
            "host",
            "usage: aim host <ls|add|rm|connect|disconnect|probe|doctor|install|upgrade|revoke-all>",
            2,
            false,
        );
    };
    match sub.as_str() {
        "ls" | "list" => cmd_host_ls(args),
        "add" => cmd_host_add(args),
        "rm" | "remove" => cmd_host_rm(args),
        "connect" => cmd_host_simple_target("host.connect", "host connect", args),
        "disconnect" => cmd_host_simple_target("host.disconnect", "host disconnect", args),
        "probe" => cmd_host_simple_target("host.probe", "host probe", args),
        "doctor" => cmd_host_doctor(args),
        "install" => cmd_host_upgrade("host install", args),
        "upgrade" | "update" => cmd_host_upgrade("host upgrade", args),
        "revoke-all" => cmd_host_revoke_all(args),
        other => emit_error(
            "host",
            &format!(
                "unknown subcommand `{other}` (expected ls, add, rm, connect, disconnect, probe, doctor, install, upgrade, or revoke-all)"
            ),
            2,
            false,
        ),
    }
}

fn cmd_host_ls(args: impl Iterator<Item = String>) -> ExitCode {
    let mut json_mode = false;
    for arg in args {
        match arg.as_str() {
            "--json" => json_mode = true,
            other => {
                return emit_error("host ls", &format!("unknown flag `{other}`"), 2, json_mode);
            }
        }
    }
    let mut client = match connect_local_owner() {
        Ok(c) => c,
        Err(e) => return emit_client_error("host ls", &e, json_mode),
    };
    let res: HostListResult = match client.call("host.list", &EmptyParams {}) {
        Ok(r) => r,
        Err(e) => return emit_client_error("host ls", &e, json_mode),
    };
    if json_mode {
        return print_json(&res);
    }
    if res.hosts.is_empty() {
        println!(
            "no remote hosts found (add one with `aim host add <name> <ssh-target>` or configure ~/.ssh/config)"
        );
        return ExitCode::SUCCESS;
    }
    println!(
        "{:<18} {:<13} {:<9} {:<7} {:<8} {:<16} OS",
        "HOST", "STATE", "TRANSPORT", "RTT", "SESSIONS", "ATTENTION"
    );
    for h in &res.hosts {
        let os_str = match (&h.os, &h.arch) {
            (Some(o), Some(a)) => format!("{o}/{a}"),
            (Some(o), None) => o.clone(),
            _ => "-".to_owned(),
        };
        println!(
            "{:<18} {:<13} {:<9} {:<7} {:<8} {:<16} {}",
            h.name,
            fmt_state(h.state),
            fmt_transport(h.transport),
            fmt_rtt(h.rtt_ms),
            h.session_count,
            fmt_attention(h.attention),
            os_str
        );
    }
    ExitCode::SUCCESS
}

fn cmd_host_add(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut json_mode = false;
    let mut autoconnect = false;
    let mut quic_port: Option<u16> = None;
    let mut quic_host: Option<String> = None;
    let mut tags: Vec<String> = Vec::new();
    let mut pos: Vec<String> = Vec::new();

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--json" => json_mode = true,
            "--autoconnect" => autoconnect = true,
            "--quic-port" => match args.next().and_then(|s| s.parse::<u16>().ok()) {
                Some(p) if p > 0 => quic_port = Some(p),
                _ => {
                    return emit_error(
                        "host add",
                        "--quic-port requires a valid port (1..=65535)",
                        2,
                        json_mode,
                    );
                }
            },
            "--quic-host" => match args.next() {
                Some(h) if !h.is_empty() => quic_host = Some(h),
                _ => return emit_error("host add", "--quic-host requires a host/IP", 2, json_mode),
            },
            "--tag" => match args.next() {
                Some(t) if !t.is_empty() => tags.push(t),
                _ => return emit_error("host add", "--tag requires a tag name", 2, json_mode),
            },
            s if s.starts_with('-') => {
                return emit_error("host add", &format!("unknown flag `{s}`"), 2, json_mode);
            }
            other => pos.push(other.to_owned()),
        }
    }

    if pos.is_empty() || pos.len() > 2 {
        return emit_error(
            "host add",
            "usage: aim host add <name> [ssh-target] [--autoconnect] [--quic-port PORT] [--quic-host IP] [--tag TAG]",
            2,
            json_mode,
        );
    }
    let name = pos[0].clone();
    let ssh_target = pos.get(1).cloned().unwrap_or_else(|| name.clone());

    let mut client = match connect_local_owner() {
        Ok(c) => c,
        Err(e) => return emit_client_error("host add", &e, json_mode),
    };
    let view: HostStatusView = match client.call(
        "host.add",
        &HostAddParams {
            name,
            ssh_target,
            autoconnect,
            quic_port,
            quic_host,
            tags,
        },
    ) {
        Ok(v) => v,
        Err(e) => return emit_client_error("host add", &e, json_mode),
    };
    if json_mode {
        return print_json(&view);
    }
    println!("added host @{} ({})", view.name, view.ssh_target);
    ExitCode::SUCCESS
}

fn cmd_host_rm(args: impl Iterator<Item = String>) -> ExitCode {
    let mut json_mode = false;
    let mut name: Option<String> = None;
    for arg in args {
        match arg.as_str() {
            "--json" => json_mode = true,
            s if s.starts_with('-') => {
                return emit_error("host rm", &format!("unknown flag `{s}`"), 2, json_mode);
            }
            other if name.is_none() => name = Some(other.to_owned()),
            other => {
                return emit_error(
                    "host rm",
                    &format!("unexpected argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }
    let Some(name) = name else {
        return emit_error("host rm", "usage: aim host rm <name>", 2, json_mode);
    };
    let mut client = match connect_local_owner() {
        Ok(c) => c,
        Err(e) => return emit_client_error("host rm", &e, json_mode),
    };
    let res: HostRemoveResult = match client.call("host.remove", &HostRemoveParams { name }) {
        Ok(r) => r,
        Err(e) => return emit_client_error("host rm", &e, json_mode),
    };
    if json_mode {
        return print_json(&res);
    }
    if res.removed {
        println!("removed host @{}", res.name);
    } else {
        println!("host @{} was not configured", res.name);
    }
    ExitCode::SUCCESS
}

fn cmd_host_simple_target(
    method: &str,
    cmd_label: &str,
    args: impl Iterator<Item = String>,
) -> ExitCode {
    let mut json_mode = false;
    let mut host: Option<String> = None;
    for arg in args {
        match arg.as_str() {
            "--json" => json_mode = true,
            s if s.starts_with('-') => {
                return emit_error(cmd_label, &format!("unknown flag `{s}`"), 2, json_mode);
            }
            other if host.is_none() => host = Some(other.to_owned()),
            other => {
                return emit_error(
                    cmd_label,
                    &format!("unexpected argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }
    let Some(host) = host else {
        return emit_error(
            cmd_label,
            &format!("usage: aim {cmd_label} <host>"),
            2,
            json_mode,
        );
    };
    let mut client = match connect_local_owner() {
        Ok(c) => c,
        Err(e) => return emit_client_error(cmd_label, &e, json_mode),
    };
    let view: HostStatusView = match client.call(method, &HostTargetParams { host }) {
        Ok(v) => v,
        Err(e) => return emit_client_error(cmd_label, &e, json_mode),
    };
    if json_mode {
        return print_json(&view);
    }
    println!(
        "@{}  {}  transport={}  rtt={}  sessions={}",
        view.name,
        fmt_state(view.state),
        fmt_transport(view.transport),
        fmt_rtt(view.rtt_ms),
        view.session_count
    );
    ExitCode::SUCCESS
}

fn cmd_host_doctor(args: impl Iterator<Item = String>) -> ExitCode {
    let mut json_mode = false;
    let mut host: Option<String> = None;
    for arg in args {
        match arg.as_str() {
            "--json" => json_mode = true,
            s if s.starts_with('-') => {
                return emit_error("host doctor", &format!("unknown flag `{s}`"), 2, json_mode);
            }
            other if host.is_none() => host = Some(other.to_owned()),
            other => {
                return emit_error(
                    "host doctor",
                    &format!("unexpected argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }
    let Some(host) = host else {
        return emit_error("host doctor", "usage: aim host doctor <host>", 2, json_mode);
    };
    let mut client = match connect_local_owner() {
        Ok(c) => c,
        Err(e) => return emit_client_error("host doctor", &e, json_mode),
    };
    let res: HostDoctorResult = match client.call("host.doctor", &HostTargetParams { host }) {
        Ok(r) => r,
        Err(e) => return emit_client_error("host doctor", &e, json_mode),
    };
    if json_mode {
        return print_json(&res);
    }
    println!(
        "aim host doctor @{} ({})  winner={}  rtt={}",
        res.host,
        res.ssh_target,
        fmt_transport(res.transport),
        fmt_rtt(res.rtt_ms)
    );
    for chk in &res.checks {
        let icon = if chk.ok { "OK" } else { "WARN" };
        println!("  [{icon:<4}] {}: {}", chk.name, chk.detail);
        if let Some(ref hint) = chk.hint {
            println!("         hint: {hint}");
        }
    }
    if res.transport == HostTransportKind::None {
        ExitCode::from(4)
    } else {
        ExitCode::SUCCESS
    }
}

fn cmd_host_upgrade(cmd_label: &str, mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut json_mode = false;
    let mut no_restart = false;
    let mut host: Option<String> = None;
    let mut version: Option<String> = None;
    let mut archive_path: Option<String> = None;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--json" => json_mode = true,
            "--no-restart" => no_restart = true,
            "--version" => match args.next() {
                Some(v) if !v.is_empty() => version = Some(v),
                _ => {
                    return emit_error(
                        cmd_label,
                        "--version requires a version string (or `latest`)",
                        2,
                        json_mode,
                    );
                }
            },
            s if s.starts_with("--version=") => {
                let v = &s["--version=".len()..];
                if v.is_empty() {
                    return emit_error(
                        cmd_label,
                        "--version= requires a version string (or `latest`)",
                        2,
                        json_mode,
                    );
                }
                version = Some(v.to_owned());
            }
            "--archive" => match args.next() {
                Some(p) if !p.is_empty() => archive_path = Some(p),
                _ => {
                    return emit_error(
                        cmd_label,
                        "--archive requires a local release archive path",
                        2,
                        json_mode,
                    );
                }
            },
            s if s.starts_with("--archive=") => {
                let p = &s["--archive=".len()..];
                if p.is_empty() {
                    return emit_error(
                        cmd_label,
                        "--archive= requires a local release archive path",
                        2,
                        json_mode,
                    );
                }
                archive_path = Some(p.to_owned());
            }
            s if s.starts_with('-') => {
                return emit_error(cmd_label, &format!("unknown flag `{s}`"), 2, json_mode);
            }
            other if host.is_none() => host = Some(other.to_owned()),
            other => {
                return emit_error(
                    cmd_label,
                    &format!("unexpected argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let Some(host) = host else {
        return emit_error(
            cmd_label,
            &format!(
                "usage: aim {cmd_label} <host> [--version <ver>|latest] [--archive <path>] [--no-restart] [--json]"
            ),
            2,
            json_mode,
        );
    };

    let mut client = match connect_local_owner() {
        Ok(c) => c,
        Err(e) => return emit_client_error(cmd_label, &e, json_mode),
    };
    let _ = client.set_read_timeout(Some(Duration::from_secs(240)));

    if !json_mode {
        eprintln!(
            "Deploying aimd to @{host} ({})...",
            version.as_deref().unwrap_or(env!("CARGO_PKG_VERSION"))
        );
    }

    let res: HostUpgradeResult = match client.call(
        "host.upgrade",
        &HostUpgradeParams {
            host,
            version,
            archive_path,
            no_restart,
        },
    ) {
        Ok(r) => r,
        Err(e) => return emit_client_error(cmd_label, &e, json_mode),
    };

    if json_mode {
        return print_json(&res);
    }

    let prev = res.previous_version.as_deref().unwrap_or("none");
    println!(
        "@{} ({}/{})  {} -> {}  path={}",
        res.host, res.os, res.arch, prev, res.installed_version, res.install_path
    );
    if res.reconnected {
        if let Some(ref view) = res.status {
            println!(
                "  connected via {} (rtt {}, {} sessions)",
                fmt_transport(view.transport),
                fmt_rtt(view.rtt_ms),
                view.session_count
            );
        }
    } else if res.restarted {
        println!(
            "  remote aimd restarted, reconnect pending (run `aim host connect {}`)",
            res.host
        );
    } else if no_restart {
        println!("  installed without restart (--no-restart)");
    }
    if res.os == "linux" && res.linger_enabled == Some(false) {
        println!(
            "  tip: run `sudo loginctl enable-linger $USER` on {} so sessions survive SSH logout",
            res.ssh_target
        );
    }
    ExitCode::SUCCESS
}

fn cmd_host_revoke_all(args: impl Iterator<Item = String>) -> ExitCode {
    let mut json_mode = false;
    for arg in args {
        match arg.as_str() {
            "--json" => json_mode = true,
            other => {
                return emit_error(
                    "host revoke-all",
                    &format!("unknown flag `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }
    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("host revoke-all", &e, json_mode),
    };
    let res: RemoteRevokeAllResult = match client.call("remote.revoke_all", &EmptyParams {}) {
        Ok(r) => r,
        Err(e) => return emit_client_error("host revoke-all", &e, json_mode),
    };
    if json_mode {
        return print_json(&res);
    }
    println!(
        "revoked {} active QUIC connection(s) and {} credential(s)",
        res.revoked_connections, res.revoked_credentials
    );
    ExitCode::SUCCESS
}

// ============================================================================
// Interactive `aim attach [TARGET]` (works locally and over Aim Roam)
// ============================================================================

extern "C" fn handle_sigwinch(_sig: libc::c_int) {
    WINCH_FLAG.store(true, Ordering::SeqCst);
}

struct RawTermGuard {
    fd: i32,
    orig: libc::termios,
}

impl RawTermGuard {
    fn enter(fd: i32) -> io::Result<Self> {
        let mut orig: libc::termios = unsafe { std::mem::zeroed() };
        if unsafe { libc::tcgetattr(fd, &mut orig) } != 0 {
            return Err(io::Error::last_os_error());
        }
        let mut raw = orig;
        unsafe { libc::cfmakeraw(&mut raw) };
        if unsafe { libc::tcsetattr(fd, libc::TCSANOW, &raw) } != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(Self { fd, orig })
    }
}

impl Drop for RawTermGuard {
    fn drop(&mut self) {
        unsafe {
            let _ = libc::tcsetattr(self.fd, libc::TCSANOW, &self.orig);
        }
    }
}

fn query_tty_size(fd: i32) -> Option<ResizePayload> {
    let mut ws: libc::winsize = unsafe { std::mem::zeroed() };
    #[allow(clippy::unnecessary_cast)]
    if unsafe { libc::ioctl(fd, libc::TIOCGWINSZ as libc::c_ulong, &mut ws) } == 0
        && ws.ws_col > 0
        && ws.ws_row > 0
    {
        Some(ResizePayload {
            cols: ws.ws_col,
            rows: ws.ws_row,
            cell_width_px: None,
            cell_height_px: None,
        })
    } else {
        None
    }
}

/// Interactive terminal attach (`aim attach [TARGET]` or `aim @gpu1 attach [TARGET]`).
/// Press `Ctrl-]` (0x1D) to detach cleanly without stopping the remote block.
pub fn cmd_attach(args: impl Iterator<Item = String>) -> ExitCode {
    let mut target_arg: Option<String> = None;
    for arg in args {
        match arg.as_str() {
            "-h" | "--help" => {
                println!(
                    "usage: aim [@HOST] attach [TARGET]\n\nAttach interactively to a local or remote block (detach with Ctrl-])."
                );
                return ExitCode::SUCCESS;
            }
            s if s.starts_with('-') => {
                return emit_error("attach", &format!("unknown flag `{s}`"), 2, false);
            }
            other if target_arg.is_none() => target_arg = Some(other.to_owned()),
            other => {
                return emit_error(
                    "attach",
                    &format!("unexpected argument `{other}`"),
                    2,
                    false,
                );
            }
        }
    }

    let mut ctrl = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("attach", &e, false),
    };

    let block_id = if let Some(ref spec) = target_arg {
        match resolve_target(&mut ctrl, Some(spec.as_str()), None, None) {
            Ok(resolved) => resolved.block.id,
            Err(e) => return emit_target_error("attach", &e, false),
        }
    } else {
        // Default to the active session's focused block.
        let list: SessionListResult = match ctrl.call("session.list", &EmptyParams {}) {
            Ok(l) => l,
            Err(e) => return emit_client_error("attach", &e, false),
        };
        let Some(first) = list.sessions.first() else {
            return emit_error(
                "attach",
                "no active sessions to attach to (create one with `aim new`)",
                3,
                false,
            );
        };
        let view: nd7_proto::layout::SessionView =
            match ctrl.call("session.view", &SessionViewParams { session: first.id }) {
                Ok(v) => v,
                Err(e) => return emit_client_error("attach", &e, false),
            };
        let Some(win) = view
            .windows
            .iter()
            .find(|w| w.id == view.active_window)
            .or_else(|| view.windows.first())
        else {
            return emit_error("attach", "session has no active window", 3, false);
        };
        win.focused_block
    };

    let (sock, token, _) = match socket_and_token() {
        Ok(v) => v,
        Err(msg) => return emit_error("attach", &msg, 1, false),
    };
    let remote_host = active_rpc_host();
    let is_remote = remote_host.is_some();

    let (mut reader_client, initial_vt, _ack) = match DataClient::attach_with_options(
        &sock,
        block_id,
        DataAttachOptions {
            token,
            host: remote_host,
            last_seq: None,
            accept_zstd: true,
            remote_pacing: is_remote,
            accept_link_status: true,
        },
    ) {
        Ok(ok) => ok,
        Err(e) => return emit_client_error("attach", &e, false),
    };

    let mut writer_client = match reader_client.try_clone() {
        Ok(c) => c,
        Err(e) => {
            return emit_error(
                "attach",
                &format!("failed cloning data socket: {e}"),
                1,
                false,
            );
        }
    };

    let stdin_fd = io::stdin().as_raw_fd();
    let is_tty = io::stdin().is_terminal() && io::stdout().is_terminal();
    let _raw_guard = if is_tty {
        match RawTermGuard::enter(stdin_fd) {
            Ok(g) => Some(g),
            Err(e) => {
                return emit_error(
                    "attach",
                    &format!("failed entering raw mode: {e}"),
                    1,
                    false,
                );
            }
        }
    } else {
        None
    };

    if is_tty {
        WINCH_FLAG.store(false, Ordering::SeqCst);
        unsafe {
            let mut sa: libc::sigaction = std::mem::zeroed();
            sa.sa_sigaction = handle_sigwinch as *const () as usize;
            libc::sigemptyset(&mut sa.sa_mask);
            sa.sa_flags = 0;
            libc::sigaction(libc::SIGWINCH, &sa, std::ptr::null_mut());
        }
        if let Some(sz) = query_tty_size(stdin_fd) {
            let _ = writer_client.send_resize(sz);
        }
    }

    // Write initial VT replay snapshot.
    {
        let mut out = io::stdout().lock();
        let _ = out.write_all(&initial_vt);
        let _ = out.flush();
    }

    let done = std::sync::Arc::new(AtomicBool::new(false));
    let done_reader = std::sync::Arc::clone(&done);
    let _ = reader_client.set_read_timeout(Some(Duration::from_millis(250)));

    let read_thread = thread::spawn(move || {
        let mut buf = Vec::with_capacity(16 * 1024);
        while !done_reader.load(Ordering::Relaxed) {
            match reader_client.read_frame_decoded(&mut buf) {
                Ok(
                    FRAME_PTY_OUTPUT
                    | FRAME_PTY_OUTPUT_ZSTD
                    | FRAME_VT_SNAPSHOT
                    | FRAME_VT_SNAPSHOT_ZSTD
                    | FRAME_VT_VIEWPORT_ZSTD,
                ) => {
                    let mut out = io::stdout().lock();
                    if out.write_all(&buf).is_err() || out.flush().is_err() {
                        break;
                    }
                }
                Ok(FRAME_LINK_STATUS) => {
                    if let Ok(status) = serde_json::from_slice::<LinkStatusPayload>(&buf) {
                        let title = match status.state.as_str() {
                            "reconnecting" => format!(
                                "\x1b]0;[aim: reconnecting @{} (attempt {})...]\x07",
                                status.host.as_deref().unwrap_or("remote"),
                                status.attempt
                            ),
                            "connected" => format!(
                                "\x1b]0;[aim: @{} connected ({})]\x07",
                                status.host.as_deref().unwrap_or("remote"),
                                status.transport.as_deref().unwrap_or("roam")
                            ),
                            _ => String::new(),
                        };
                        if !title.is_empty() {
                            let mut out = io::stdout().lock();
                            let _ = out.write_all(title.as_bytes());
                            let _ = out.flush();
                        }
                    }
                }
                Ok(_) => {}
                Err(e)
                    if matches!(
                        e.kind(),
                        io::ErrorKind::WouldBlock
                            | io::ErrorKind::TimedOut
                            | io::ErrorKind::Interrupted
                    ) =>
                {
                    continue;
                }
                Err(_) => break,
            }
        }
        done_reader.store(true, Ordering::Release);
    });

    // Forward stdin -> 0x02 input frames and SIGWINCH -> 0x03 resize frames.
    // Detach cleanly on Ctrl-] (0x1D).
    let mut stdin = io::stdin();
    let mut in_buf = [0u8; 4096];
    let mut detached = false;

    while !done.load(Ordering::Acquire) {
        if WINCH_FLAG.swap(false, Ordering::SeqCst)
            && let Some(sz) = query_tty_size(stdin_fd)
        {
            let _ = writer_client.send_resize(sz);
        }

        let mut pfd = libc::pollfd {
            fd: stdin_fd,
            events: libc::POLLIN,
            revents: 0,
        };
        let rc = unsafe { libc::poll(&mut pfd, 1, 100) };
        if rc <= 0 {
            continue;
        }
        if (pfd.revents & (libc::POLLIN | libc::POLLHUP)) == 0 {
            continue;
        }
        match stdin.read(&mut in_buf) {
            Ok(0) => break,
            Ok(n) => {
                let slice = &in_buf[..n];
                if let Some(pos) = slice.iter().position(|&b| b == 0x1d) {
                    if pos > 0 {
                        let _ = writer_client.send_input(&slice[..pos]);
                    }
                    detached = true;
                    break;
                }
                if writer_client.send_input(slice).is_err() {
                    break;
                }
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        }
    }

    done.store(true, Ordering::Release);
    drop(_raw_guard);
    let _ = read_thread.join();
    if detached {
        eprintln!("\r\n[aim: detached]");
    }
    ExitCode::SUCCESS
}
