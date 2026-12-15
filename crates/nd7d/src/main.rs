//! `nd7d`: persistent terminal multiplexer daemon.

use std::{env, path::PathBuf, process::ExitCode, sync::Arc};

use nd7_core::{agent_config, session, session_log};
use nd7d::{
    audit::AuditLog,
    server::{SocketListeners, run_server},
    state::ServerState,
};

const USAGE: &str = "usage: nd7d [--run-dir <dir>] [--state-dir <dir>] [--version] [--help]";

fn main() -> ExitCode {
    let mut args = env::args().skip(1);
    let mut run_dir_override: Option<PathBuf> = None;
    let mut state_dir_override: Option<PathBuf> = None;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--run-dir" => match args.next() {
                Some(dir) if !dir.is_empty() => run_dir_override = Some(PathBuf::from(dir)),
                _ => {
                    eprintln!("nd7d: --run-dir requires a directory path\n{USAGE}");
                    return ExitCode::from(2);
                }
            },
            "--state-dir" => match args.next() {
                Some(dir) if !dir.is_empty() => state_dir_override = Some(PathBuf::from(dir)),
                _ => {
                    eprintln!("nd7d: --state-dir requires a directory path\n{USAGE}");
                    return ExitCode::from(2);
                }
            },
            "-V" | "--version" => {
                println!("nd7d {}", env!("CARGO_PKG_VERSION"));
                return ExitCode::SUCCESS;
            }
            "-h" | "--help" => {
                println!("{USAGE}");
                return ExitCode::SUCCESS;
            }
            other => {
                eprintln!("nd7d: unknown argument `{other}`\n{USAGE}");
                return ExitCode::from(2);
            }
        }
    }

    let home = match session::home() {
        Ok(h) => h,
        Err(e) => {
            eprintln!("nd7d: failed to resolve passwd home: {e}");
            return ExitCode::from(1);
        }
    };

    let run_dir = match run_dir_override {
        Some(dir) => dir,
        None => match session::run_dir() {
            Ok(d) => d,
            Err(e) => {
                eprintln!("nd7d: failed to resolve run dir: {e}");
                return ExitCode::from(1);
            }
        },
    };

    let state_dir = match state_dir_override {
        Some(dir) => dir,
        None => match session_log::state_root() {
            Ok(d) => d,
            Err(e) => {
                eprintln!("nd7d: failed to resolve state root: {e}");
                return ExitCode::from(1);
            }
        },
    };

    let audit = match AuditLog::open_in(&state_dir) {
        Ok(log) => Arc::new(log),
        Err(e) => {
            eprintln!("nd7d: failed to open audit log: {e}");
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
            eprintln!("nd7d: failed to start runtime: {e}");
            return ExitCode::from(1);
        }
    };

    rt.block_on(async move {
        let listeners = match SocketListeners::bind(&run_dir) {
            Ok(l) => l,
            Err(e) => {
                eprintln!("nd7d: failed to bind sockets in {}: {e}", run_dir.display());
                return ExitCode::from(1);
            }
        };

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

        match run_server(listeners, state).await {
            Ok(()) => ExitCode::SUCCESS,
            Err(e) => {
                eprintln!("nd7d: server error: {e}");
                ExitCode::from(1)
            }
        }
    })
}
