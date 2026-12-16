//! `aimd`: persistent terminal multiplexer daemon.

use std::{
    env,
    os::unix::process::CommandExt,
    path::{Path, PathBuf},
    process::{Command, ExitCode, Stdio},
    sync::Arc,
    thread,
    time::{Duration, Instant},
};

use aimd::{
    audit::AuditLog,
    remote::{bootstrap::AIM_BOOTSTRAP_PREFIX, ssh_mux::run_remote_stdio_bridge},
    server::{SocketListeners, run_server},
    snapshot::RestorePolicy,
    state::ServerState,
};
use nd7_core::{agent_config, session, session_log};
use nd7_proto::{
    client::ControlClient,
    methods::{RemoteIssueTicketParams, RemoteIssueTicketResult},
};

const USAGE: &str = "usage: aimd [remote-accept [--quic-port <port>] | remote-stdio] [--run-dir <dir>] [--state-dir <dir>] [--no-restore] [--no-restore-agents] [--no-save] [--version] [--help]";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Mode {
    Daemon,
    RemoteAccept,
    RemoteStdio,
}

fn main() -> ExitCode {
    let mut args = env::args().skip(1).peekable();
    let mode = match args.peek().map(String::as_str) {
        Some("remote-accept") => {
            args.next();
            Mode::RemoteAccept
        }
        Some("remote-stdio") => {
            args.next();
            Mode::RemoteStdio
        }
        _ => Mode::Daemon,
    };

    let mut run_dir_override: Option<PathBuf> = None;
    let mut state_dir_override: Option<PathBuf> = None;
    let mut quic_port_override: Option<u16> = None;
    let mut no_restore = false;
    let mut no_restore_agents = false;
    let mut no_save = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--run-dir" => match args.next() {
                Some(dir) if !dir.is_empty() => run_dir_override = Some(PathBuf::from(dir)),
                _ => {
                    eprintln!("aimd: --run-dir requires a directory path\n{USAGE}");
                    return ExitCode::from(2);
                }
            },
            "--state-dir" => match args.next() {
                Some(dir) if !dir.is_empty() => state_dir_override = Some(PathBuf::from(dir)),
                _ => {
                    eprintln!("aimd: --state-dir requires a directory path\n{USAGE}");
                    return ExitCode::from(2);
                }
            },
            "--quic-port" => match args.next().and_then(|s| s.parse::<u16>().ok()) {
                Some(p) if p > 0 => quic_port_override = Some(p),
                _ => {
                    eprintln!("aimd: --quic-port requires a port in 1..=65535\n{USAGE}");
                    return ExitCode::from(2);
                }
            },
            "--no-restore" => no_restore = true,
            "--no-restore-agents" => no_restore_agents = true,
            "--no-save" => no_save = true,
            "-V" | "--version" => {
                println!("aimd {}", env!("CARGO_PKG_VERSION"));
                return ExitCode::SUCCESS;
            }
            "-h" | "--help" => {
                println!("{USAGE}");
                return ExitCode::SUCCESS;
            }
            other => {
                eprintln!("aimd: unknown argument `{other}`\n{USAGE}");
                return ExitCode::from(2);
            }
        }
    }

    let run_dir = match run_dir_override.clone() {
        Some(dir) => dir,
        None => match session::run_dir() {
            Ok(d) => d,
            Err(e) => {
                eprintln!("aimd: failed to resolve run dir: {e}");
                return ExitCode::from(1);
            }
        },
    };

    match mode {
        Mode::RemoteAccept => {
            return run_remote_accept(&run_dir, state_dir_override.as_deref(), quic_port_override);
        }
        Mode::RemoteStdio => {
            return run_remote_stdio(&run_dir, state_dir_override.as_deref());
        }
        Mode::Daemon => {}
    }

    let home = match session::home() {
        Ok(h) => h,
        Err(e) => {
            eprintln!("aimd: failed to resolve passwd home: {e}");
            return ExitCode::from(1);
        }
    };

    let state_dir = match state_dir_override {
        Some(dir) => dir,
        None => match session_log::state_root() {
            Ok(d) => d,
            Err(e) => {
                eprintln!("aimd: failed to resolve state root: {e}");
                return ExitCode::from(1);
            }
        },
    };

    let audit = match AuditLog::open_in(&state_dir) {
        Ok(log) => Arc::new(log),
        Err(e) => {
            eprintln!("aimd: failed to open audit log: {e}");
            return ExitCode::from(1);
        }
    };

    let nd7_bin = env::current_exe()
        .ok()
        .and_then(|p| p.canonicalize().ok())
        .map(|p| p.with_file_name("nd7"))
        .filter(|p| p.is_file())
        .or_else(|| agent_config::resolve("nd7"))
        .unwrap_or_else(|| PathBuf::from("nd7"));

    let nd7_exec_bin = env::current_exe()
        .ok()
        .and_then(|p| p.canonicalize().ok())
        .map(|p| p.with_file_name("nd7-exec"))
        .filter(|p| p.is_file())
        .or_else(|| agent_config::resolve("nd7-exec"));

    let rt = match tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            eprintln!("aimd: failed to start runtime: {e}");
            return ExitCode::from(1);
        }
    };

    rt.block_on(async move {
        let listeners = match SocketListeners::bind(&run_dir) {
            Ok(l) => l,
            Err(e) => {
                eprintln!("aimd: failed to bind sockets in {}: {e}", run_dir.display());
                return ExitCode::from(1);
            }
        };

        let mut policy = RestorePolicy::load_from_config(&home);
        if no_restore {
            policy.restore = false;
        }
        if no_restore_agents {
            policy.restore_agents = false;
        }
        if no_save {
            policy.save_enabled = false;
        }

        let state = ServerState::new(
            home,
            listeners.run_dir.clone(),
            state_dir,
            listeners.owner_sock.clone(),
            listeners.block_sock.clone(),
            nd7_bin,
            nd7_exec_bin,
            audit,
        );
        state.set_restore_policy(policy);

        match run_server(listeners, state).await {
            Ok(()) => ExitCode::SUCCESS,
            Err(e) => {
                eprintln!("aimd: server error: {e}");
                ExitCode::from(1)
            }
        }
    })
}

/// Ensures the local `aimd` daemon is listening on `<run_dir>/owner.sock`,
/// launching it detached with closed stdio fds (and `systemd-run --user --scope`
/// on Linux when available so SSH logout never kills it).
fn ensure_local_daemon_running(
    run_dir: &Path,
    state_dir: Option<&Path>,
) -> Result<PathBuf, String> {
    let owner_sock = run_dir.join("owner.sock");
    if ControlClient::connect(&owner_sock, None).is_ok() {
        return Ok(owner_sock);
    }

    let exe = env::current_exe().map_err(|e| format!("failed to locate aimd binary: {e}"))?;
    let mut daemon_args: Vec<String> = vec![
        "--run-dir".to_owned(),
        run_dir.to_string_lossy().into_owned(),
    ];
    if let Some(sd) = state_dir {
        daemon_args.push("--state-dir".to_owned());
        daemon_args.push(sd.to_string_lossy().into_owned());
    }

    #[cfg_attr(not(target_os = "linux"), allow(unused_mut))]
    let mut started = false;
    #[cfg(target_os = "linux")]
    {
        if Path::new("/run/systemd/system").exists() {
            let mut cmd = Command::new("systemd-run");
            cmd.args(["--user", "--scope", "--quiet", "--"])
                .arg(&exe)
                .args(&daemon_args)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null());
            if let Ok(mut child) = cmd.spawn() {
                // `systemd-run --user` exits immediately non-zero when no user
                // D-Bus session is active (e.g. non-interactive SSH); detect
                // immediate failure so we fall back to direct `setsid` spawn.
                thread::sleep(Duration::from_millis(120));
                match child.try_wait() {
                    Ok(Some(status)) if !status.success() => {}
                    _ => started = true,
                }
            }
        }
    }

    if !started {
        let mut cmd = Command::new(&exe);
        cmd.args(&daemon_args)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        unsafe {
            cmd.pre_exec(|| {
                let _ = libc::setsid();
                Ok(())
            });
        }
        cmd.spawn()
            .map_err(|e| format!("failed to autostart aimd: {e}"))?;
    }

    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        if ControlClient::connect(&owner_sock, None).is_ok() {
            return Ok(owner_sock);
        }
        thread::sleep(Duration::from_millis(25));
    }
    Err(format!(
        "timed out waiting for aimd to listen on {}",
        owner_sock.display()
    ))
}

fn run_remote_accept(run_dir: &Path, state_dir: Option<&Path>, quic_port: Option<u16>) -> ExitCode {
    let owner_sock = match ensure_local_daemon_running(run_dir, state_dir) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("aimd remote-accept: {e}");
            return ExitCode::from(1);
        }
    };

    let mut client = match ControlClient::connect(&owner_sock, None) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("aimd remote-accept: failed connecting to owner.sock: {e}");
            return ExitCode::from(1);
        }
    };

    let ticket: RemoteIssueTicketResult = match client.call(
        "remote.issue_ticket",
        &RemoteIssueTicketParams {
            quic_port,
            ttl_secs: None,
        },
    ) {
        Ok(t) => t,
        Err(e) => {
            eprintln!("aimd remote-accept: remote.issue_ticket failed: {e}");
            return ExitCode::from(1);
        }
    };

    match serde_json::to_string(&ticket) {
        Ok(json) => {
            println!("{AIM_BOOTSTRAP_PREFIX}{json}");
            ExitCode::SUCCESS
        }
        Err(e) => {
            eprintln!("aimd remote-accept: serialization error: {e}");
            ExitCode::from(1)
        }
    }
}

fn run_remote_stdio(run_dir: &Path, state_dir: Option<&Path>) -> ExitCode {
    let owner_sock = match ensure_local_daemon_running(run_dir, state_dir) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("aimd remote-stdio: {e}");
            return ExitCode::from(1);
        }
    };

    let rt = match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            eprintln!("aimd remote-stdio: failed to start runtime: {e}");
            return ExitCode::from(1);
        }
    };

    match rt.block_on(run_remote_stdio_bridge(owner_sock)) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("aimd remote-stdio: bridge error: {e}");
            ExitCode::from(1)
        }
    }
}
