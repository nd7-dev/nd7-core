//! F3 CLI multiplexer commands (`new`, `ls`, `spawn`, `split`, `send`,
//! `send-key`, `capture`, `wait`, `kill`, `events`, `block`, `api`, `server`)
//! using `nd7-proto`'s blocking Unix-socket client (ADR-0003: zero `tokio`).

pub mod doctor;
pub mod mcp;
pub mod remote_cli;
pub mod skill;
pub mod target;

use std::{
    env,
    io::{self, IsTerminal, Read, Write},
    os::unix::process::CommandExt,
    path::{Path, PathBuf},
    process::{Command, ExitCode, Stdio},
    sync::atomic::{AtomicBool, Ordering},
    thread,
    time::{Duration, Instant},
};

use nd7_core::session;
use nd7_proto::{
    client::{ClientError, ControlClient},
    id::{BlockId, PermissionRequestId, SessionId, SplitId},
    layout::{AgentAttentionState, FocusDirection, LayoutNode, SessionView, SplitSide},
    methods::{
        BlockCaptureParams, BlockCaptureResult, BlockCloseParams, BlockCloseResult,
        BlockInputParams, BlockInputResult, BlockReportStatusParams, BlockRespawnParams,
        BlockSetLabelParams, BlockWaitParams, BlockWaitResult, Capability, CaptureFormat,
        EmptyParams, GrantEntry, GrantListParams, GrantListResult, GrantModifyParams,
        GrantRemoveResult, HelpAllResult, InputPart, ServerSnapshotResult, ServerStopParams,
        ServerStopResult, ServerVersionResult, SessionAttachParams, SessionAttachResult,
        SessionCloseWindowParams, SessionCloseWindowResult, SessionCreateParams,
        SessionCreateResult, SessionDestroyParams, SessionDestroyResult, SessionFocusBlockParams,
        SessionFocusDirectionParams, SessionListResult, SessionNewSplitParams,
        SessionNewSplitResult, SessionNewWindowParams, SessionNewWindowResult,
        SessionResizePaneParams, SessionSetLabelParams, SessionSwapBlocksParams,
        SessionZoomBlockParams, WindowSetLabelParams,
    },
    permissions::{
        PermissionChannel, PermissionDecision, PermissionListFilter, PermissionListParams,
        PermissionListResult, PermissionRequestView, PermissionResolveParams, PermissionScope,
    },
};
use serde_json::{Value, json};

use target::{
    TargetError, format_summary_id, resolve_all_sessions, resolve_session_in, resolve_target,
};

static INTERRUPTED: AtomicBool = AtomicBool::new(false);

extern "C" fn handle_sigint(_sig: libc::c_int) {
    INTERRUPTED.store(true, Ordering::SeqCst);
    // `std::io::Read::read_exact` retries on EINTR; `_exit(130)` is POSIX
    // async-signal-safe and ensures immediate exit 130 on Ctrl-C.
    unsafe {
        libc::_exit(130);
    }
}

fn install_sigint_handler() {
    INTERRUPTED.store(false, Ordering::SeqCst);
    unsafe {
        let mut sa: libc::sigaction = std::mem::zeroed();
        sa.sa_sigaction = handle_sigint as *const () as usize;
        libc::sigemptyset(&mut sa.sa_mask);
        // Deliberately omit SA_RESTART so blocking socket reads return EINTR -> exit 130.
        sa.sa_flags = 0;
        libc::sigaction(libc::SIGINT, &sa, std::ptr::null_mut());
    }
}

/// Resolves the socket path and optional block token according to ADR-0012.
fn socket_and_token() -> Result<(PathBuf, Option<String>, bool), String> {
    if let Ok(token) = env::var("ND7_TOKEN")
        && !token.is_empty()
    {
        let sock = match env::var_os("ND7_SERVER") {
            Some(p) if !p.is_empty() => PathBuf::from(p),
            _ => session::run_dir()
                .map_err(|e| format!("failed to resolve run dir: {e}"))?
                .join("aimd.sock"),
        };
        return Ok((sock, Some(token), false));
    }
    let sock = session::run_dir()
        .map_err(|e| format!("failed to resolve run dir: {e}"))?
        .join("owner.sock");
    Ok((sock, None, true))
}

fn connect_client(autostart: bool) -> Result<ControlClient, ClientError> {
    let (sock, token, is_owner) =
        socket_and_token().map_err(|msg| ClientError::Io(io::Error::other(msg)))?;
    let remote_host = remote_cli::active_rpc_host();

    match ControlClient::connect(&sock, token.clone()) {
        Ok(c) => Ok(c.with_host(remote_host)),
        Err(ClientError::PermissionDenied(_)) if is_owner => {
            Err(ClientError::PermissionDenied(format!(
                "cannot connect to {} (running inside a sandboxed block without ND7_TOKEN?)",
                sock.display()
            )))
        }
        Err(ClientError::Unreachable(e))
            if autostart && is_owner && env::var_os("ND7_NO_AUTOSTART").is_none() =>
        {
            if let Err(start_err) = start_daemon_background() {
                return Err(ClientError::Unreachable(io::Error::other(format!(
                    "{e}; autostart failed: {start_err}"
                ))));
            }
            ControlClient::connect(&sock, token).map(|c| c.with_host(remote_host))
        }
        Err(err) => Err(err),
    }
}

fn find_aimd_binary() -> Result<PathBuf, String> {
    if let Some(bin) = env::var_os("AIMD_BIN")
        && !bin.is_empty()
    {
        return Ok(PathBuf::from(bin));
    }
    if let Ok(exe) = env::current_exe()
        && let Ok(canon) = exe.canonicalize()
    {
        let sibling = canon.with_file_name("aimd");
        if sibling.is_file() {
            return Ok(sibling);
        }
        // When `aim` lives in `Aim.app/Contents/Resources/bin/aim`, `aimd`
        // lives in `Aim.app/Contents/MacOS/aimd`.
        if let Some(macos_aimd) = canon
            .parent()
            .and_then(|bin| bin.parent())
            .and_then(|res| res.parent())
            .map(|contents| contents.join("MacOS/aimd"))
            && macos_aimd.is_file()
        {
            return Ok(macos_aimd);
        }
    }
    if let Some(found) = nd7_core::agent_config::resolve("aimd") {
        return Ok(found);
    }
    Err("could not locate `aimd` binary next to `aim` or on PATH".to_owned())
}

#[cfg(target_os = "macos")]
fn aimd_launchd_label(run_dir: &Path) -> String {
    use sha2::{Digest, Sha256};
    let raw = run_dir.to_string_lossy();
    let normalized = if raw.len() > 1 {
        raw.trim_end_matches('/')
    } else {
        raw.as_ref()
    };
    let digest = Sha256::digest(normalized.as_bytes());
    let mut hex = String::with_capacity(16);
    for b in &digest[..8] {
        use std::fmt::Write;
        let _ = write!(&mut hex, "{b:02x}");
    }
    format!("dev.nd7.aimd.{hex}")
}

#[cfg(target_os = "macos")]
fn xml_escape(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&apos;")
}

#[cfg(target_os = "macos")]
fn try_start_daemon_via_launchd(aimd: &Path, run_dir: &Path, extra_args: &[&str]) -> bool {
    if std::env::var("ND7_NO_LAUNCHD").as_deref() == Ok("1") {
        return false;
    }
    // Only use launchd for non-temp user run dirs (e.g. ~/.nd7/run) unless explicitly requested;
    // temp test sockets under /tmp or /private/tmp keep fast setsid isolation.
    let run_str = run_dir.to_string_lossy();
    if run_str.starts_with("/tmp/")
        || run_str.starts_with("/private/tmp/")
        || run_str.starts_with("/var/folders/")
    {
        return false;
    }
    let Ok(home) = session::home() else {
        return false;
    };
    let plist_dir = home.join("Library/Application Support/dev.nd7.aim/launchd");
    if std::fs::create_dir_all(&plist_dir).is_err() {
        return false;
    }
    let _ = std::fs::create_dir_all(run_dir);

    let label = aimd_launchd_label(run_dir);
    let plist_path = plist_dir.join(format!("{label}.plist"));
    // Prefer `Aim.app/Contents/Resources/bin` over `Contents/MacOS` on PATH so
    // the macOS GUI `Aim` executable is never exposed to shells (on
    // case-insensitive APFS, `aim` would otherwise launch the GUI binary).
    let daemon_dir = aimd.parent().map(Path::to_path_buf);
    let resources_bin = daemon_dir
        .as_ref()
        .filter(|d| d.file_name().and_then(|n| n.to_str()) == Some("MacOS"))
        .and_then(|d| d.parent())
        .map(|contents| contents.join("Resources/bin"))
        .filter(|dir| dir.is_dir());
    let path_bin_dir = resources_bin
        .as_deref()
        .or(daemon_dir.as_deref())
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_default();
    let strip_macos_dir = resources_bin
        .is_some()
        .then(|| {
            daemon_dir
                .as_deref()
                .map(|p| p.to_string_lossy().into_owned())
        })
        .flatten();
    let existing_path = std::env::var("PATH").unwrap_or_else(|_| {
        "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin".into()
    });
    let mut parts: Vec<&str> = existing_path
        .split(':')
        .filter(|p| !p.is_empty() && strip_macos_dir.as_deref() != Some(*p))
        .collect();
    if !path_bin_dir.is_empty() && !parts.contains(&path_bin_dir.as_str()) {
        parts.insert(0, &path_bin_dir);
    }
    let full_path = parts.join(":");
    let log_path = run_dir.join("aimd.log");
    let user_entry = std::env::var("USER")
        .ok()
        .filter(|u| !u.is_empty())
        .map(|u| {
            format!(
                "        <key>USER</key>\n        <string>{}</string>\n",
                xml_escape(&u)
            )
        })
        .unwrap_or_default();

    let extra_args_xml: String = extra_args
        .iter()
        .map(|arg| format!("        <string>{}</string>\n", xml_escape(arg)))
        .collect();

    let plist_xml = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>{label}</string>
    <key>ProgramArguments</key>
    <array>
        <string>{aimd}</string>
        <string>--run-dir</string>
        <string>{run_dir}</string>
{extra_args_xml}    </array>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>AbandonProcessGroup</key>
    <true/>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>{path}</string>
        <key>ND7_RUN_DIR</key>
        <string>{run_dir}</string>
        <key>HOME</key>
        <string>{home}</string>
{user_entry}    </dict>
    <key>StandardOutPath</key>
    <string>{log}</string>
    <key>StandardErrorPath</key>
    <string>{log}</string>
</dict>
</plist>
"#,
        label = xml_escape(&label),
        aimd = xml_escape(&aimd.to_string_lossy()),
        run_dir = xml_escape(&run_dir.to_string_lossy()),
        extra_args_xml = extra_args_xml,
        path = xml_escape(&full_path),
        home = xml_escape(&home.to_string_lossy()),
        user_entry = user_entry,
        log = xml_escape(&log_path.to_string_lossy()),
    );

    if std::fs::write(&plist_path, plist_xml).is_err() {
        return false;
    }

    let uid = unsafe { libc::geteuid() };
    let _ = Command::new("/bin/launchctl")
        .args(["bootout", &format!("gui/{uid}/{label}")])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();

    Command::new("/bin/launchctl")
        .args([
            "bootstrap",
            &format!("gui/{uid}"),
            &plist_path.to_string_lossy(),
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
}

#[cfg(target_os = "macos")]
fn bootout_daemon_launchd_job(run_dir: &Path) {
    let label = aimd_launchd_label(run_dir);
    let uid = unsafe { libc::geteuid() };
    let _ = Command::new("/bin/launchctl")
        .args(["bootout", &format!("gui/{uid}/{label}")])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
}

/// Parses `launchctl print gui/<uid>/<label>` output to determine whether a
/// service currently has an active running process.
///
/// Only inspects top-level job properties (brace depth 1) so nested blocks
/// with unrelated `pid = ...` fields cannot false-positive, and treats an
/// explicit non-running `state` (e.g. `not running`, `spawn scheduled`) as
/// authoritative.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
fn parse_launchctl_service_running(output: &str) -> bool {
    let mut depth: usize = 0;
    let mut saw_top_level_pid = false;
    for raw_line in output.lines() {
        let trimmed = raw_line.trim();
        let opens = trimmed.bytes().filter(|&b| b == b'{').count();
        let closes = trimmed.bytes().filter(|&b| b == b'}').count();
        let effective_depth = depth;
        depth = depth.saturating_add(opens).saturating_sub(closes);

        if effective_depth != 1 || opens != 0 || closes != 0 {
            continue;
        }
        let Some((raw_key, raw_val)) = trimmed.split_once('=') else {
            continue;
        };
        let key = raw_key.trim().to_ascii_lowercase();
        let val = raw_val.trim().to_ascii_lowercase();
        if key == "state" {
            return val == "running";
        }
        if key == "pid" && val.parse::<u32>().is_ok_and(|pid| pid > 0) {
            saw_top_level_pid = true;
        }
    }
    saw_top_level_pid
}

#[cfg(target_os = "macos")]
fn is_daemon_launchd_service_running(run_dir: &Path) -> bool {
    let label = aimd_launchd_label(run_dir);
    let uid = unsafe { libc::geteuid() };
    let Ok(output) = Command::new("/bin/launchctl")
        .args(["print", &format!("gui/{uid}/{label}")])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
    else {
        return false;
    };
    output.status.success()
        && parse_launchctl_service_running(&String::from_utf8_lossy(&output.stdout))
}

fn spawn_daemon_detached(
    aimd: &Path,
    run_dir: &Path,
    extra_args: &[&str],
) -> Result<std::process::Child, String> {
    let mut cmd = Command::new(aimd);
    cmd.args(["--run-dir", &run_dir.to_string_lossy()])
        .args(extra_args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    unsafe {
        cmd.pre_exec(|| {
            libc::setsid();
            Ok(())
        });
    }
    cmd.spawn()
        .map_err(|e| format!("spawn {}: {e}", aimd.display()))
}

fn start_daemon_background() -> Result<ServerVersionResult, String> {
    start_daemon_background_with_args(&[])
}

fn start_daemon_background_with_args(extra_args: &[&str]) -> Result<ServerVersionResult, String> {
    let run_dir = session::run_dir().map_err(|e| format!("resolve run dir: {e}"))?;
    let owner_sock = run_dir.join("owner.sock");

    if let Ok(mut client) = ControlClient::connect(&owner_sock, None)
        && let Ok(ver) = client.call::<_, ServerVersionResult>("server.version", &EmptyParams {})
    {
        return Ok(ver);
    }

    let aimd = find_aimd_binary()?;
    let mut launched_child: Option<std::process::Child> = None;

    #[cfg(target_os = "macos")]
    let via_launchd = try_start_daemon_via_launchd(&aimd, &run_dir, extra_args);
    #[cfg(not(target_os = "macos"))]
    let via_launchd = false;

    if !via_launchd {
        launched_child = Some(spawn_daemon_detached(&aimd, &run_dir, extra_args)?);
    }

    let start = Instant::now();
    #[cfg_attr(not(target_os = "macos"), allow(unused_mut))]
    let mut deadline = start + Duration::from_secs(5);
    #[cfg(target_os = "macos")]
    let launchd_check_at = start + Duration::from_secs(1);
    #[cfg(target_os = "macos")]
    let mut checked_launchd_spawn = !via_launchd;

    while Instant::now() < deadline {
        if let Some(child) = launched_child.as_mut()
            && let Ok(Some(status)) = child.try_wait()
        {
            return Err(format!("aimd exited immediately with status {status}"));
        }
        if let Ok(mut client) = ControlClient::connect(&owner_sock, None)
            && let Ok(ver) =
                client.call::<_, ServerVersionResult>("server.version", &EmptyParams {})
        {
            return Ok(ver);
        }
        #[cfg(target_os = "macos")]
        if !checked_launchd_spawn && Instant::now() >= launchd_check_at {
            checked_launchd_spawn = true;
            if !is_daemon_launchd_service_running(&run_dir) {
                // If `gui/<uid>` is in macOS `on-demand-only mode`, `launchctl bootstrap`
                // returns 0 but defers `RunAtLoad` jobs as `pending spawn`. Unload the
                // deferred job so it cannot race later, then spawn detached directly.
                bootout_daemon_launchd_job(&run_dir);
                launched_child = Some(spawn_daemon_detached(&aimd, &run_dir, extra_args)?);
                let min_post_fallback = Instant::now() + Duration::from_secs(2);
                if deadline < min_post_fallback {
                    deadline = min_post_fallback;
                }
            }
        }
        thread::sleep(Duration::from_millis(20));
    }
    if let Ok(mut client) = ControlClient::connect(&owner_sock, None)
        && let Ok(ver) = client.call::<_, ServerVersionResult>("server.version", &EmptyParams {})
    {
        return Ok(ver);
    }
    Err(format!(
        "timed out waiting for aimd to listen at {}",
        owner_sock.display()
    ))
}

fn emit_error(cmd: &str, msg: &str, code: u8, json_mode: bool) -> ExitCode {
    if json_mode {
        let obj = json!({ "error": msg, "exit_code": code });
        eprintln!("{obj}");
    } else {
        eprintln!("aim {cmd}: {msg}");
    }
    ExitCode::from(code)
}

fn emit_client_error(cmd: &str, err: &ClientError, json_mode: bool) -> ExitCode {
    if INTERRUPTED.load(Ordering::SeqCst) {
        return ExitCode::from(130);
    }
    emit_error(cmd, &err.to_string(), err.exit_code(), json_mode)
}

fn emit_target_error(cmd: &str, err: &TargetError, json_mode: bool) -> ExitCode {
    emit_error(cmd, &err.to_string(), err.exit_code(), json_mode)
}

fn print_json<T: serde::Serialize>(val: &T) -> ExitCode {
    match serde_json::to_string_pretty(val) {
        Ok(s) => {
            println!("{s}");
            ExitCode::SUCCESS
        }
        Err(e) => {
            eprintln!("nd7: failed to serialize JSON: {e}");
            ExitCode::from(1)
        }
    }
}

fn parse_split_side(s: &str) -> Result<SplitSide, String> {
    match s.to_ascii_lowercase().as_str() {
        "right" | "r" | "h" | "horizontal" => Ok(SplitSide::Right),
        "left" | "l" => Ok(SplitSide::Left),
        "down" | "d" | "v" | "vertical" => Ok(SplitSide::Down),
        "up" | "u" => Ok(SplitSide::Up),
        _ => Err(format!(
            "invalid split direction `{s}` (expected right, left, down, or up)"
        )),
    }
}

fn parse_duration_ms(s: &str) -> Result<u64, String> {
    if let Some(ms) = s.strip_suffix("ms") {
        return ms
            .parse::<u64>()
            .map_err(|_| format!("invalid duration `{s}`"));
    }
    let unit_at = s.len().saturating_sub(1);
    let (count, mult_ms) = match s.split_at_checked(unit_at) {
        Some((n, "s")) => (n, 1_000u64),
        Some((n, "m")) => (n, 60_000u64),
        Some((n, "h")) => (n, 3_600_000u64),
        Some((n, "d")) => (n, 86_400_000u64),
        _ => {
            return Err(format!(
                "invalid duration `{s}` (expected e.g. 500ms, 5s, 2m)"
            ));
        }
    };
    let n = count
        .parse::<u64>()
        .map_err(|_| format!("invalid duration `{s}`"))?;
    n.checked_mul(mult_ms)
        .ok_or_else(|| format!("duration `{s}` is too large"))
}

fn default_cwd(explicit: Option<String>) -> Option<String> {
    if remote_cli::active_rpc_host().is_some() {
        return explicit;
    }
    explicit.or_else(|| {
        env::current_dir()
            .ok()
            .map(|p| p.to_string_lossy().into_owned())
    })
}

/// `nd7 new [LABEL] [-c DIR] [--no-sandbox] [--json] [-- CMD...]`
pub fn cmd_new(args: impl Iterator<Item = String>) -> ExitCode {
    let mut args = args.peekable();
    let mut label = None;
    let mut cwd = None;
    let mut no_sandbox = false;
    let mut json_mode = false;
    let mut argv: Vec<String> = Vec::new();

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--" => {
                argv.extend(args);
                break;
            }
            "--json" => json_mode = true,
            "--sandbox" => no_sandbox = false,
            "--no-sandbox" => no_sandbox = true,
            "-c" | "--cwd" => match args.next() {
                Some(d) => cwd = Some(d),
                None => return emit_error("new", "-c requires a directory", 2, json_mode),
            },
            "-l" | "--label" => match args.next() {
                Some(l) => label = Some(l),
                None => return emit_error("new", "--label requires a value", 2, json_mode),
            },
            s if s.starts_with('-') => {
                return emit_error("new", &format!("unknown flag `{s}`"), 2, json_mode);
            }
            pos if label.is_none() => label = Some(pos.to_owned()),
            other => {
                return emit_error(
                    "new",
                    &format!("unexpected argument `{other}` (use `--` before command)"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("new", &e, json_mode),
    };

    let params = SessionCreateParams {
        label,
        argv: (!argv.is_empty()).then_some(argv),
        cwd: default_cwd(cwd),
        cols: None,
        rows: None,
        no_sandbox,
        sandbox_policy: None,
        env: Default::default(),
    };

    match client.call::<_, SessionCreateResult>("session.create", &params) {
        Ok(res) => {
            if json_mode {
                print_json(&res)
            } else {
                println!("{}", res.session.id);
                ExitCode::SUCCESS
            }
        }
        Err(e) => emit_client_error("new", &e, json_mode),
    }
}

/// `nd7 ls [-s S] [-q] [--short] [--json]`
pub fn cmd_ls(mut args: impl Iterator<Item = String>) -> ExitCode {
    if let Some(spec) = remote_cli::active_host_spec()
        && (spec == "all" || spec.starts_with("tag:"))
    {
        return remote_cli::cmd_ls_fleet(&spec, args);
    }
    let mut session_arg = None;
    let mut quiet = false;
    let mut short = false;
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("ls", "-s requires a target", 2, json_mode),
            },
            "-q" | "--quiet" => quiet = true,
            "--short" => short = true,
            "--json" => json_mode = true,
            other => return emit_error("ls", &format!("unknown argument `{other}`"), 2, json_mode),
        }
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("ls", &e, json_mode),
    };

    if let Some(s_query) = session_arg {
        let all = match target::load_all_sessions(&mut client) {
            Ok(v) => v,
            Err(e) => return emit_target_error("ls", &e, json_mode),
        };
        let sid = match resolve_session_in(&all, &s_query) {
            Ok(id) => id,
            Err(e) => return emit_target_error("ls", &e, json_mode),
        };
        let view = all.into_iter().find(|s| s.id == sid).unwrap();
        if json_mode {
            return print_json(&view);
        }
        for w in &view.windows {
            for b in &w.blocks {
                let id_str = if short {
                    b.id.short()
                } else {
                    b.id.to_string()
                };
                if quiet {
                    println!("{id_str}");
                } else {
                    let label = b.label.as_deref().unwrap_or("-");
                    let state = if b.alive { "alive" } else { "exited" };
                    let sb = if b.sandboxed {
                        "sandboxed"
                    } else {
                        "unsandboxed"
                    };
                    println!("{id_str}\tw{}\t{label}\t{state}\t{sb}", w.index + 1);
                }
            }
        }
        return ExitCode::SUCCESS;
    }

    match client.call::<_, SessionListResult>("session.list", &EmptyParams {}) {
        Ok(list) => {
            if json_mode {
                return print_json(&list);
            }
            for s in &list.sessions {
                let id_str = format_summary_id(s, short);
                if quiet {
                    println!("{id_str}");
                } else {
                    let label = s.label.as_deref().unwrap_or("-");
                    println!(
                        "{id_str}\t{label}\t{}w\t{}b\trev={}",
                        s.window_count, s.block_count, s.revision
                    );
                }
            }
            ExitCode::SUCCESS
        }
        Err(e) => emit_client_error("ls", &e, json_mode),
    }
}

/// Shared implementation for `nd7 spawn` and `nd7 split`.
pub fn cmd_spawn_or_split(is_split: bool, args: impl Iterator<Item = String>) -> ExitCode {
    let cmd_name = if is_split { "split" } else { "spawn" };
    let mut args = args.peekable();
    let mut split_dir: Option<SplitSide> = if is_split {
        Some(SplitSide::Right)
    } else {
        None
    };
    let mut ratio: Option<f64> = None;
    let mut label: Option<String> = None;
    let mut focus = true;
    let mut wait = false;
    let mut cwd: Option<String> = None;
    let mut session_arg: Option<String> = None;
    let mut window_arg: Option<String> = None;
    let mut block_arg: Option<String> = None;
    let mut no_sandbox = false;
    let mut json_mode = false;
    let mut argv: Vec<String> = Vec::new();

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--" => {
                argv.extend(args);
                break;
            }
            "--split" => match args.next() {
                Some(d) => match parse_split_side(&d) {
                    Ok(s) => split_dir = Some(s),
                    Err(e) => return emit_error(cmd_name, &e, 2, json_mode),
                },
                None => return emit_error(cmd_name, "--split requires a direction", 2, json_mode),
            },
            "--ratio" => match args.next().and_then(|v| v.parse::<f64>().ok()) {
                Some(r) => ratio = Some(r),
                None => {
                    return emit_error(
                        cmd_name,
                        "--ratio requires a floating-point number",
                        2,
                        json_mode,
                    );
                }
            },
            "-l" | "--label" => match args.next() {
                Some(l) => label = Some(l),
                None => return emit_error(cmd_name, "--label requires a value", 2, json_mode),
            },
            "--focus" => focus = true,
            "--focus=true" => focus = true,
            "--focus=false" | "--no-focus" => focus = false,
            "--wait" => wait = true,
            "-c" | "--cwd" => match args.next() {
                Some(d) => cwd = Some(d),
                None => return emit_error(cmd_name, "-c requires a directory", 2, json_mode),
            },
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error(cmd_name, "-s requires a target", 2, json_mode),
            },
            "-w" | "--window" => match args.next() {
                Some(w) => window_arg = Some(w),
                None => return emit_error(cmd_name, "-w requires a target", 2, json_mode),
            },
            "-b" | "--block" => match args.next() {
                Some(b) => block_arg = Some(b),
                None => return emit_error(cmd_name, "-b requires a target", 2, json_mode),
            },
            "--sandbox" => no_sandbox = false,
            "--no-sandbox" => no_sandbox = true,
            "--json" => json_mode = true,
            "-h" | "--help" => {
                println!(
                    "usage: aim window new [LABEL] [-s SESSION] [-c DIR] [-l LABEL] [--no-focus] [--no-sandbox] [--json] [-- CMD...]"
                );
                return ExitCode::SUCCESS;
            }
            other => {
                return emit_error(
                    cmd_name,
                    &format!("unexpected argument `{other}` (use `-- CMD` for command)"),
                    2,
                    json_mode,
                );
            }
        }
    }

    if !is_split && argv.is_empty() {
        return emit_error(cmd_name, "missing command (pass `-- CMD...`)", 2, json_mode);
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error(cmd_name, &e, json_mode),
    };

    let cwd_resolved = default_cwd(cwd);
    let argv_opt = (!argv.is_empty()).then_some(argv);

    let (block_id, output_json): (nd7_proto::id::BlockId, Value) =
        if let Some(direction) = split_dir {
            let tgt = match resolve_target(
                &mut client,
                session_arg.as_deref(),
                window_arg.as_deref(),
                block_arg.as_deref(),
            ) {
                Ok(t) => t,
                Err(e) => return emit_target_error(cmd_name, &e, json_mode),
            };
            let params = SessionNewSplitParams {
                block: tgt.block.id,
                direction,
                ratio,
                label,
                argv: argv_opt,
                cwd: cwd_resolved,
                cols: None,
                rows: None,
                focus,
                no_sandbox,
                sandbox_policy: None,
                env: Default::default(),
            };
            match client.call::<_, SessionNewSplitResult>("session.new_split", &params) {
                Ok(res) => (res.block_id, serde_json::to_value(&res).unwrap()),
                Err(e) => return emit_client_error(cmd_name, &e, json_mode),
            }
        } else {
            // `nd7 spawn` without `--split`: new window in resolved session, or new session if none exist.
            match resolve_target(
                &mut client,
                session_arg.as_deref(),
                window_arg.as_deref(),
                block_arg.as_deref(),
            ) {
                Ok(tgt) => {
                    let params = SessionNewWindowParams {
                        session: tgt.session.id,
                        label: label.clone(),
                        argv: argv_opt,
                        cwd: cwd_resolved,
                        cols: None,
                        rows: None,
                        focus,
                        no_sandbox,
                        sandbox_policy: None,
                        env: Default::default(),
                    };
                    match client.call::<_, SessionNewWindowResult>("session.new_window", &params) {
                        Ok(res) => {
                            if let Some(l) = label {
                                let _ = client.call::<_, Value>(
                                    "block.set_label",
                                    &BlockSetLabelParams {
                                        block: res.block_id,
                                        label: Some(l),
                                    },
                                );
                            }
                            (res.block_id, serde_json::to_value(&res).unwrap())
                        }
                        Err(e) => return emit_client_error(cmd_name, &e, json_mode),
                    }
                }
                Err(TargetError::NoSessions)
                    if session_arg.is_none() && window_arg.is_none() && block_arg.is_none() =>
                {
                    let params = SessionCreateParams {
                        label: label.clone(),
                        argv: argv_opt,
                        cwd: cwd_resolved,
                        cols: None,
                        rows: None,
                        no_sandbox,
                        sandbox_policy: None,
                        env: Default::default(),
                    };
                    match client.call::<_, SessionCreateResult>("session.create", &params) {
                        Ok(res) => {
                            if let Some(l) = label {
                                let _ = client.call::<_, Value>(
                                    "block.set_label",
                                    &BlockSetLabelParams {
                                        block: res.block_id,
                                        label: Some(l),
                                    },
                                );
                            }
                            (res.block_id, serde_json::to_value(&res).unwrap())
                        }
                        Err(e) => return emit_client_error(cmd_name, &e, json_mode),
                    }
                }
                Err(e) => return emit_target_error(cmd_name, &e, json_mode),
            }
        };

    if wait {
        install_sigint_handler();
        match client.call::<_, BlockWaitResult>(
            "block.wait",
            &BlockWaitParams {
                block: block_id,
                timeout_ms: None,
            },
        ) {
            Ok(w) => {
                if json_mode {
                    let _ = print_json(&json!({
                        "block_id": block_id,
                        "exited": w.exited,
                        "exit_code": w.exit_code,
                    }));
                }
                let code = (w.exit_code.unwrap_or(0).rem_euclid(256)) as u8;
                return ExitCode::from(code);
            }
            Err(e) => return emit_client_error(cmd_name, &e, json_mode),
        }
    }

    if json_mode {
        print_json(&output_json)
    } else {
        println!("{block_id}");
        ExitCode::SUCCESS
    }
}

/// `nd7 send [--submit] [-b B] [-s S] [-w W] [--json] [TEXT]`
pub fn cmd_send(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut submit = false;
    let mut session_arg = None;
    let mut window_arg = None;
    let mut block_arg = None;
    let mut json_mode = false;
    let mut text: Option<String> = None;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--submit" => submit = true,
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("send", "-s requires a target", 2, json_mode),
            },
            "-w" | "--window" => match args.next() {
                Some(w) => window_arg = Some(w),
                None => return emit_error("send", "-w requires a target", 2, json_mode),
            },
            "-b" | "--block" => match args.next() {
                Some(b) => block_arg = Some(b),
                None => return emit_error("send", "-b requires a target", 2, json_mode),
            },
            "--json" => json_mode = true,
            "--" => {
                let rest: Vec<String> = args.collect();
                if !rest.is_empty() {
                    text = Some(rest.join(" "));
                }
                break;
            }
            s if s.starts_with('-') && text.is_none() => {
                return emit_error("send", &format!("unknown flag `{s}`"), 2, json_mode);
            }
            pos => match &mut text {
                None => text = Some(pos.to_owned()),
                Some(existing) => {
                    existing.push(' ');
                    existing.push_str(pos);
                }
            },
        }
    }

    if text.is_none() && !io::stdin().is_terminal() {
        let mut buf = String::new();
        if let Err(e) = io::stdin().read_to_string(&mut buf) {
            return emit_error("send", &format!("read stdin: {e}"), 1, json_mode);
        }
        if !buf.is_empty() {
            text = Some(buf);
        }
    }

    let mut parts = Vec::new();
    if let Some(t) = text {
        parts.push(InputPart::Paste { text: t });
    }
    if submit {
        parts.push(InputPart::Key {
            key: "Enter".to_owned(),
        });
    }
    if parts.is_empty() {
        return emit_error(
            "send",
            "nothing to send (pass TEXT, stdin, or --submit)",
            2,
            json_mode,
        );
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("send", &e, json_mode),
    };
    let tgt = match resolve_target(
        &mut client,
        session_arg.as_deref(),
        window_arg.as_deref(),
        block_arg.as_deref(),
    ) {
        Ok(t) => t,
        Err(e) => return emit_target_error("send", &e, json_mode),
    };

    match client.call::<_, BlockInputResult>(
        "block.input",
        &BlockInputParams {
            block: tgt.block.id,
            parts,
        },
    ) {
        Ok(res) => {
            if json_mode {
                print_json(&res)
            } else {
                ExitCode::SUCCESS
            }
        }
        Err(e) => emit_client_error("send", &e, json_mode),
    }
}

/// `nd7 send-key [-b B] [-s S] [-w W] [--json] KEY...`
pub fn cmd_send_key(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut session_arg = None;
    let mut window_arg = None;
    let mut block_arg = None;
    let mut json_mode = false;
    let mut keys: Vec<String> = Vec::new();

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("send-key", "-s requires a target", 2, json_mode),
            },
            "-w" | "--window" => match args.next() {
                Some(w) => window_arg = Some(w),
                None => return emit_error("send-key", "-w requires a target", 2, json_mode),
            },
            "-b" | "--block" => match args.next() {
                Some(b) => block_arg = Some(b),
                None => return emit_error("send-key", "-b requires a target", 2, json_mode),
            },
            "--json" => json_mode = true,
            "--" => {
                keys.extend(args);
                break;
            }
            s if s.starts_with('-') && keys.is_empty() => {
                return emit_error("send-key", &format!("unknown flag `{s}`"), 2, json_mode);
            }
            k => keys.push(k.to_owned()),
        }
    }

    if keys.is_empty() {
        return emit_error("send-key", "at least one KEY is required", 2, json_mode);
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("send-key", &e, json_mode),
    };
    let tgt = match resolve_target(
        &mut client,
        session_arg.as_deref(),
        window_arg.as_deref(),
        block_arg.as_deref(),
    ) {
        Ok(t) => t,
        Err(e) => return emit_target_error("send-key", &e, json_mode),
    };

    let parts = keys.into_iter().map(|key| InputPart::Key { key }).collect();
    match client.call::<_, BlockInputResult>(
        "block.input",
        &BlockInputParams {
            block: tgt.block.id,
            parts,
        },
    ) {
        Ok(res) => {
            if json_mode {
                print_json(&res)
            } else {
                ExitCode::SUCCESS
            }
        }
        Err(e) => emit_client_error("send-key", &e, json_mode),
    }
}

/// `nd7 capture [--format text|vt] [--trim] [--unwrap] [-b B] [-s S] [-w W] [--json]`
pub fn cmd_capture(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut format = CaptureFormat::Text;
    let mut trim = false;
    let mut unwrap = false;
    let mut session_arg = None;
    let mut window_arg = None;
    let mut block_arg = None;
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--format" | "-f" => match args.next().as_deref() {
                Some("text") => format = CaptureFormat::Text,
                Some("vt") => format = CaptureFormat::Vt,
                Some("unwrapped") => format = CaptureFormat::Unwrapped,
                Some(other) => {
                    return emit_error(
                        "capture",
                        &format!("unsupported format `{other}` (expected text, vt, or unwrapped)"),
                        2,
                        json_mode,
                    );
                }
                None => {
                    return emit_error(
                        "capture",
                        "--format requires text, vt, or unwrapped",
                        2,
                        json_mode,
                    );
                }
            },
            "--trim" => trim = true,
            "--unwrap" => unwrap = true,
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("capture", "-s requires a target", 2, json_mode),
            },
            "-w" | "--window" => match args.next() {
                Some(w) => window_arg = Some(w),
                None => return emit_error("capture", "-w requires a target", 2, json_mode),
            },
            "-b" | "--block" => match args.next() {
                Some(b) => block_arg = Some(b),
                None => return emit_error("capture", "-b requires a target", 2, json_mode),
            },
            "--json" => json_mode = true,
            other => {
                return emit_error(
                    "capture",
                    &format!("unknown argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("capture", &e, json_mode),
    };
    let block_id = if session_arg.is_none()
        && window_arg.is_none()
        && let Some(raw) = block_arg.as_deref()
        && let Ok(bid) = raw.parse::<BlockId>()
    {
        bid
    } else {
        match resolve_target(
            &mut client,
            session_arg.as_deref(),
            window_arg.as_deref(),
            block_arg.as_deref(),
        ) {
            Ok(t) => t.block.id,
            Err(e) => return emit_target_error("capture", &e, json_mode),
        }
    };

    match client.call::<_, BlockCaptureResult>(
        "block.capture",
        &BlockCaptureParams {
            block: block_id,
            format,
            trim,
            unwrap,
        },
    ) {
        Ok(res) => {
            if json_mode {
                print_json(&res)
            } else {
                let mut out = io::stdout().lock();
                let _ = out.write_all(res.content.as_bytes());
                if !res.content.is_empty() && !res.content.ends_with('\n') {
                    let _ = out.write_all(b"\n");
                }
                let _ = out.flush();
                ExitCode::SUCCESS
            }
        }
        Err(e) => emit_client_error("capture", &e, json_mode),
    }
}

/// `nd7 wait [--for DURATION] [-s S] [-w W] [-b B] [--json] [TARGET]`
pub fn cmd_wait(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut timeout_ms: Option<u64> = None;
    let mut session_arg = None;
    let mut window_arg = None;
    let mut block_arg = None;
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--for" => match args.next() {
                Some(d) => match parse_duration_ms(&d) {
                    Ok(ms) => timeout_ms = Some(ms),
                    Err(e) => return emit_error("wait", &e, 2, json_mode),
                },
                None => return emit_error("wait", "--for requires a duration", 2, json_mode),
            },
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("wait", "-s requires a target", 2, json_mode),
            },
            "-w" | "--window" => match args.next() {
                Some(w) => window_arg = Some(w),
                None => return emit_error("wait", "-w requires a target", 2, json_mode),
            },
            "-b" | "--block" => match args.next() {
                Some(b) => block_arg = Some(b),
                None => return emit_error("wait", "-b requires a target", 2, json_mode),
            },
            "--json" => json_mode = true,
            s if s.starts_with('-') => {
                return emit_error("wait", &format!("unknown flag `{s}`"), 2, json_mode);
            }
            pos if block_arg.is_none() => block_arg = Some(pos.to_owned()),
            other => {
                return emit_error(
                    "wait",
                    &format!("unexpected argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("wait", &e, json_mode),
    };
    let tgt = match resolve_target(
        &mut client,
        session_arg.as_deref(),
        window_arg.as_deref(),
        block_arg.as_deref(),
    ) {
        Ok(t) => t,
        Err(e) => return emit_target_error("wait", &e, json_mode),
    };

    install_sigint_handler();
    match client.call::<_, BlockWaitResult>(
        "block.wait",
        &BlockWaitParams {
            block: tgt.block.id,
            timeout_ms,
        },
    ) {
        Ok(res) => {
            if json_mode {
                let _ = print_json(&res);
            }
            if res.timed_out {
                if !json_mode {
                    eprintln!("aim wait: timed out waiting for {}", res.block);
                }
                return ExitCode::from(1);
            }
            let code = (res.exit_code.unwrap_or(0).rem_euclid(256)) as u8;
            ExitCode::from(code)
        }
        Err(e) => emit_client_error("wait", &e, json_mode),
    }
}

/// `nd7 kill [--json] SESSION...`
pub fn cmd_kill(args: impl Iterator<Item = String>) -> ExitCode {
    let mut json_mode = false;
    let mut targets: Vec<String> = Vec::new();

    for arg in args {
        match arg.as_str() {
            "--json" => json_mode = true,
            s if s.starts_with('-') => {
                return emit_error("kill", &format!("unknown flag `{s}`"), 2, json_mode);
            }
            pos => targets.push(pos.to_owned()),
        }
    }

    if targets.is_empty() {
        return emit_error(
            "kill",
            "at least one SESSION target is required",
            2,
            json_mode,
        );
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("kill", &e, json_mode),
    };

    // Resolve EVERY target before destroying any session (F3 invariant).
    let session_ids = match resolve_all_sessions(&mut client, &targets) {
        Ok(ids) => ids,
        Err(e) => return emit_target_error("kill", &e, json_mode),
    };

    let mut destroyed = Vec::with_capacity(session_ids.len());
    for sid in session_ids {
        match client.call::<_, SessionDestroyResult>(
            "session.destroy",
            &SessionDestroyParams { session: sid },
        ) {
            Ok(_) => destroyed.push(sid),
            Err(e) => return emit_client_error("kill", &e, json_mode),
        }
    }

    if json_mode {
        print_json(&json!({ "destroyed": destroyed }))
    } else {
        for sid in destroyed {
            println!("killed {sid}");
        }
        ExitCode::SUCCESS
    }
}

/// `nd7 events [-s S] [--all] [--json]`
pub fn cmd_events(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut session_arg = None;
    let mut all = false;
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("events", "-s requires a target", 2, json_mode),
            },
            "--all" => all = true,
            "--json" => json_mode = true,
            other => {
                return emit_error(
                    "events",
                    &format!("unknown argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("events", &e, json_mode),
    };

    let session_filter = if let Some(s_query) = session_arg {
        let sessions = match target::load_all_sessions(&mut client) {
            Ok(v) => v,
            Err(e) => return emit_target_error("events", &e, json_mode),
        };
        match resolve_session_in(&sessions, &s_query) {
            Ok(sid) => Some(sid),
            Err(e) => return emit_target_error("events", &e, json_mode),
        }
    } else {
        None
    };

    let params = SessionAttachParams {
        session: session_filter,
        all: all || session_filter.is_none(),
    };
    if let Err(e) = client.call::<_, SessionAttachResult>("session.attach", &params) {
        return emit_client_error("events", &e, json_mode);
    }

    install_sigint_handler();
    let stdout = io::stdout();
    loop {
        if INTERRUPTED.load(Ordering::SeqCst) {
            return ExitCode::from(130);
        }
        match client.read_event() {
            Ok(ev) => {
                let mut out = stdout.lock();
                if json_mode {
                    if let Ok(line) = serde_json::to_string(&ev) {
                        let _ = writeln!(out, "{line}");
                    }
                } else {
                    let _ = writeln!(out, "[{}] {} {}", ev.seq, ev.event, ev.payload);
                }
                let _ = out.flush();
            }
            Err(_) if INTERRUPTED.load(Ordering::SeqCst) => return ExitCode::from(130),
            Err(ClientError::Io(e))
                if e.kind() == io::ErrorKind::UnexpectedEof
                    || e.kind() == io::ErrorKind::BrokenPipe =>
            {
                return ExitCode::SUCCESS;
            }
            Err(e) => return emit_client_error("events", &e, json_mode),
        }
    }
}

/// `nd7 session new|ls|inspect|rename|kill ...`
pub fn cmd_session(mut args: impl Iterator<Item = String>) -> ExitCode {
    match args.next().as_deref() {
        Some("new") => cmd_new(args),
        Some("ls") => cmd_ls(args),
        Some("inspect") => cmd_session_inspect(args),
        Some("rename") => cmd_session_rename(args),
        Some("kill") => cmd_kill(args),
        Some(other) => emit_error(
            "session",
            &format!("unknown subcommand `{other}` (expected new, ls, inspect, rename, or kill)"),
            2,
            false,
        ),
        None => emit_error(
            "session",
            "usage: aim session <new|ls|inspect|rename|kill>",
            2,
            false,
        ),
    }
}

fn cmd_session_inspect(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut session_arg = None;
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("session inspect", "-s requires a target", 2, json_mode),
            },
            "--json" => json_mode = true,
            s if s.starts_with('-') => {
                return emit_error(
                    "session inspect",
                    &format!("unknown flag `{s}`"),
                    2,
                    json_mode,
                );
            }
            pos if session_arg.is_none() => session_arg = Some(pos.to_owned()),
            other => {
                return emit_error(
                    "session inspect",
                    &format!("unexpected argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("session inspect", &e, json_mode),
    };
    let tgt = match resolve_target(&mut client, session_arg.as_deref(), None, None) {
        Ok(t) => t,
        Err(e) => return emit_target_error("session inspect", &e, json_mode),
    };

    if json_mode {
        print_json(&tgt.session)
    } else {
        let label = tgt.session.label.as_deref().unwrap_or("-");
        println!(
            "{}\tlabel={label}\trev={}\twindows={}\tattention={}\tcompletion_seq={}",
            tgt.session.id,
            tgt.session.revision,
            tgt.session.windows.len(),
            tgt.session.attention_state,
            tgt.session.completion_seq,
        );
        ExitCode::SUCCESS
    }
}

fn cmd_session_rename(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut session_arg = None;
    let mut label: Option<String> = None;
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("session rename", "-s requires a target", 2, json_mode),
            },
            "--json" => json_mode = true,
            s if s.starts_with('-') => {
                return emit_error(
                    "session rename",
                    &format!("unknown flag `{s}`"),
                    2,
                    json_mode,
                );
            }
            pos if label.is_none() => label = Some(pos.to_owned()),
            other => {
                return emit_error(
                    "session rename",
                    &format!("unexpected argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let Some(new_label) = label else {
        return emit_error(
            "session rename",
            "usage: aim session rename <LABEL> [-s SESSION] [--json]",
            2,
            json_mode,
        );
    };

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("session rename", &e, json_mode),
    };

    // If `-s` is an explicit `session:<uuid>` ID, pass it directly to the server
    // so cross-session attempts from a block principal hit nd7d's F4 permission
    // check (exit 5 + audit log) rather than failing local lookup.
    let session_id: SessionId = if let Some(s_query) = session_arg.as_deref()
        && let Ok(sid) = s_query.parse::<SessionId>()
    {
        sid
    } else {
        match resolve_target(&mut client, session_arg.as_deref(), None, None) {
            Ok(t) => t.session.id,
            Err(e) => return emit_target_error("session rename", &e, json_mode),
        }
    };

    match client.call::<_, nd7_proto::layout::SessionView>(
        "session.set_label",
        &SessionSetLabelParams {
            session: session_id,
            label: Some(new_label),
        },
    ) {
        Ok(view) => {
            if json_mode {
                print_json(&view)
            } else {
                println!("{}", view.label.as_deref().unwrap_or(""));
                ExitCode::SUCCESS
            }
        }
        Err(e) => emit_client_error("session rename", &e, json_mode),
    }
}

/// `nd7 window new|ls|inspect|rename|close ...`
pub fn cmd_window(mut args: impl Iterator<Item = String>) -> ExitCode {
    match args.next().as_deref() {
        Some("new") => cmd_window_new(args),
        Some("ls") => cmd_window_ls(args),
        Some("inspect") => cmd_window_inspect(args),
        Some("rename") => cmd_window_rename(args),
        Some("close") => cmd_window_close(args),
        Some(other) => emit_error(
            "window",
            &format!("unknown subcommand `{other}` (expected new, ls, inspect, rename, or close)"),
            2,
            false,
        ),
        None => emit_error(
            "window",
            "usage: aim window <new|ls|inspect|rename|close>",
            2,
            false,
        ),
    }
}

fn cmd_window_new(args: impl Iterator<Item = String>) -> ExitCode {
    let mut args = args.peekable();
    let mut label = None;
    let mut session_arg = None;
    let mut cwd = None;
    let mut focus = true;
    let mut no_sandbox = false;
    let mut json_mode = false;
    let mut argv: Vec<String> = Vec::new();

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--" => {
                argv.extend(args);
                break;
            }
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("window new", "-s requires a target", 2, json_mode),
            },
            "-c" | "--cwd" => match args.next() {
                Some(d) => cwd = Some(d),
                None => return emit_error("window new", "-c requires a directory", 2, json_mode),
            },
            "-l" | "--label" => match args.next() {
                Some(l) => label = Some(l),
                None => return emit_error("window new", "--label requires a value", 2, json_mode),
            },
            "--focus" | "--focus=true" => focus = true,
            "--focus=false" | "--no-focus" => focus = false,
            "--sandbox" => no_sandbox = false,
            "--no-sandbox" => no_sandbox = true,
            "--json" => json_mode = true,
            "-h" | "--help" => {
                println!(
                    "usage: aim window new [LABEL] [-s SESSION] [-c DIR] [-l LABEL] [--no-focus] [--no-sandbox] [--json] [-- CMD...]"
                );
                return ExitCode::SUCCESS;
            }
            s if s.starts_with('-') => {
                return emit_error("window new", &format!("unknown flag `{s}`"), 2, json_mode);
            }
            pos if label.is_none() => label = Some(pos.to_owned()),
            other => {
                return emit_error(
                    "window new",
                    &format!("unexpected argument `{other}` (use `--` before command)"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("window new", &e, json_mode),
    };
    let tgt = match resolve_target(&mut client, session_arg.as_deref(), None, None) {
        Ok(t) => t,
        Err(e) => return emit_target_error("window new", &e, json_mode),
    };

    let params = SessionNewWindowParams {
        session: tgt.session.id,
        label,
        argv: (!argv.is_empty()).then_some(argv),
        cwd: default_cwd(cwd),
        cols: None,
        rows: None,
        focus,
        no_sandbox,
        sandbox_policy: None,
        env: Default::default(),
    };

    match client.call::<_, SessionNewWindowResult>("session.new_window", &params) {
        Ok(res) => {
            if json_mode {
                print_json(&res)
            } else {
                println!("{}", res.window_id);
                ExitCode::SUCCESS
            }
        }
        Err(e) => emit_client_error("window new", &e, json_mode),
    }
}

fn cmd_window_ls(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut session_arg = None;
    let mut quiet = false;
    let mut short = false;
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("window ls", "-s requires a target", 2, json_mode),
            },
            "-q" | "--quiet" => quiet = true,
            "--short" => short = true,
            "--json" => json_mode = true,
            other => {
                return emit_error(
                    "window ls",
                    &format!("unknown argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("window ls", &e, json_mode),
    };
    let tgt = match resolve_target(&mut client, session_arg.as_deref(), None, None) {
        Ok(t) => t,
        Err(e) => return emit_target_error("window ls", &e, json_mode),
    };

    if json_mode {
        return print_json(&json!({
            "session": tgt.session.id,
            "windows": tgt.session.windows,
        }));
    }
    for w in &tgt.session.windows {
        let id_str = if short {
            w.id.short()
        } else {
            w.id.to_string()
        };
        if quiet {
            println!("{id_str}");
        } else {
            let label = w.label.as_deref().unwrap_or("-");
            let active = if w.id == tgt.session.active_window {
                "*"
            } else {
                ""
            };
            println!(
                "{id_str}\tw{}{active}\t{label}\t{}b\t{}",
                w.index + 1,
                w.blocks.len(),
                w.attention_state
            );
        }
    }
    ExitCode::SUCCESS
}

fn cmd_window_inspect(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut session_arg = None;
    let mut window_arg = None;
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("window inspect", "-s requires a target", 2, json_mode),
            },
            "-w" | "--window" => match args.next() {
                Some(w) => window_arg = Some(w),
                None => return emit_error("window inspect", "-w requires a target", 2, json_mode),
            },
            "--json" => json_mode = true,
            s if s.starts_with('-') => {
                return emit_error(
                    "window inspect",
                    &format!("unknown flag `{s}`"),
                    2,
                    json_mode,
                );
            }
            pos if window_arg.is_none() => window_arg = Some(pos.to_owned()),
            other => {
                return emit_error(
                    "window inspect",
                    &format!("unexpected argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("window inspect", &e, json_mode),
    };
    let tgt = match resolve_target(
        &mut client,
        session_arg.as_deref(),
        window_arg.as_deref(),
        None,
    ) {
        Ok(t) => t,
        Err(e) => return emit_target_error("window inspect", &e, json_mode),
    };

    if json_mode {
        print_json(&tgt.window)
    } else {
        let label = tgt.window.label.as_deref().unwrap_or("-");
        println!(
            "{}\tindex={}\tlabel={label}\tblocks={}\tattention={}\tcompletion_seq={}",
            tgt.window.id,
            tgt.window.index + 1,
            tgt.window.blocks.len(),
            tgt.window.attention_state,
            tgt.window.completion_seq,
        );
        ExitCode::SUCCESS
    }
}

fn cmd_window_rename(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut session_arg = None;
    let mut window_arg = None;
    let mut label: Option<String> = None;
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("window rename", "-s requires a target", 2, json_mode),
            },
            "-w" | "--window" => match args.next() {
                Some(w) => window_arg = Some(w),
                None => return emit_error("window rename", "-w requires a target", 2, json_mode),
            },
            "--json" => json_mode = true,
            s if s.starts_with('-') => {
                return emit_error(
                    "window rename",
                    &format!("unknown flag `{s}`"),
                    2,
                    json_mode,
                );
            }
            pos if label.is_none() => label = Some(pos.to_owned()),
            other => {
                return emit_error(
                    "window rename",
                    &format!("unexpected argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let Some(new_label) = label else {
        return emit_error(
            "window rename",
            "usage: aim window rename <LABEL> [-s SESSION] [-w WINDOW] [--json]",
            2,
            json_mode,
        );
    };

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("window rename", &e, json_mode),
    };
    let tgt = match resolve_target(
        &mut client,
        session_arg.as_deref(),
        window_arg.as_deref(),
        None,
    ) {
        Ok(t) => t,
        Err(e) => return emit_target_error("window rename", &e, json_mode),
    };

    match client.call::<_, nd7_proto::layout::SessionView>(
        "window.set_label",
        &WindowSetLabelParams {
            session: tgt.session.id,
            window: tgt.window.id,
            label: Some(new_label),
        },
    ) {
        Ok(view) => {
            if json_mode {
                print_json(&view)
            } else {
                let updated = view
                    .windows
                    .iter()
                    .find(|w| w.id == tgt.window.id)
                    .and_then(|w| w.label.as_deref())
                    .unwrap_or("");
                println!("{updated}");
                ExitCode::SUCCESS
            }
        }
        Err(e) => emit_client_error("window rename", &e, json_mode),
    }
}

fn cmd_window_close(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut session_arg = None;
    let mut window_arg = None;
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("window close", "-s requires a target", 2, json_mode),
            },
            "-w" | "--window" => match args.next() {
                Some(w) => window_arg = Some(w),
                None => return emit_error("window close", "-w requires a target", 2, json_mode),
            },
            "--json" => json_mode = true,
            s if s.starts_with('-') => {
                return emit_error("window close", &format!("unknown flag `{s}`"), 2, json_mode);
            }
            pos if window_arg.is_none() => window_arg = Some(pos.to_owned()),
            other => {
                return emit_error(
                    "window close",
                    &format!("unexpected argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("window close", &e, json_mode),
    };
    let tgt = match resolve_target(
        &mut client,
        session_arg.as_deref(),
        window_arg.as_deref(),
        None,
    ) {
        Ok(t) => t,
        Err(e) => return emit_target_error("window close", &e, json_mode),
    };

    match client.call::<_, SessionCloseWindowResult>(
        "session.close_window",
        &SessionCloseWindowParams {
            session: tgt.session.id,
            window: tgt.window.id,
        },
    ) {
        Ok(res) => {
            if json_mode {
                print_json(&res)
            } else {
                println!("closed {}", tgt.window.id);
                ExitCode::SUCCESS
            }
        }
        Err(e) => emit_client_error("window close", &e, json_mode),
    }
}

/// `nd7 block ls|inspect|rename|status|respawn|close|label ...`
pub fn cmd_block(mut args: impl Iterator<Item = String>) -> ExitCode {
    match args.next().as_deref() {
        Some("ls") => cmd_block_ls(args),
        Some("inspect") => cmd_block_inspect(args),
        Some("rename" | "label") => cmd_block_label(args),
        Some("status") => cmd_block_status(args),
        Some("respawn") => cmd_block_respawn(args),
        Some("close") => cmd_block_close(args),
        Some(other) => emit_error(
            "block",
            &format!(
                "unknown subcommand `{other}` (expected ls, inspect, rename, status, respawn, close, or label)"
            ),
            2,
            false,
        ),
        None => emit_error(
            "block",
            "usage: aim block <ls|inspect|rename|status|respawn|close|label> [-b B] [-s S] [-w W]",
            2,
            false,
        ),
    }
}

fn cmd_block_ls(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut session_arg = None;
    let mut window_arg = None;
    let mut quiet = false;
    let mut short = false;
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("block ls", "-s requires a target", 2, json_mode),
            },
            "-w" | "--window" => match args.next() {
                Some(w) => window_arg = Some(w),
                None => return emit_error("block ls", "-w requires a target", 2, json_mode),
            },
            "-q" | "--quiet" => quiet = true,
            "--short" => short = true,
            "--json" => json_mode = true,
            other => {
                return emit_error(
                    "block ls",
                    &format!("unknown argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("block ls", &e, json_mode),
    };
    let tgt = match resolve_target(
        &mut client,
        session_arg.as_deref(),
        window_arg.as_deref(),
        None,
    ) {
        Ok(t) => t,
        Err(e) => return emit_target_error("block ls", &e, json_mode),
    };

    let windows: Vec<&nd7_proto::layout::WindowView> = if window_arg.is_some() {
        vec![&tgt.window]
    } else {
        tgt.session.windows.iter().collect()
    };

    if json_mode {
        let blocks: Vec<&nd7_proto::layout::BlockView> =
            windows.iter().flat_map(|w| w.blocks.iter()).collect();
        return print_json(&json!({
            "session": tgt.session.id,
            "blocks": blocks,
        }));
    }
    for w in windows {
        for b in &w.blocks {
            let id_str = if short {
                b.id.short()
            } else {
                b.id.to_string()
            };
            if quiet {
                println!("{id_str}");
            } else {
                let label = b.label.as_deref().unwrap_or("-");
                let state = if b.alive { "alive" } else { "exited" };
                let sb = if b.sandboxed {
                    "sandboxed"
                } else {
                    "unsandboxed"
                };
                println!(
                    "{id_str}\tw{}\t{label}\t{state}\t{}\t{sb}",
                    w.index + 1,
                    b.attention_state
                );
            }
        }
    }
    ExitCode::SUCCESS
}

fn cmd_block_inspect(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut session_arg = None;
    let mut window_arg = None;
    let mut block_arg = None;
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("block inspect", "-s requires a target", 2, json_mode),
            },
            "-w" | "--window" => match args.next() {
                Some(w) => window_arg = Some(w),
                None => return emit_error("block inspect", "-w requires a target", 2, json_mode),
            },
            "-b" | "--block" => match args.next() {
                Some(b) => block_arg = Some(b),
                None => return emit_error("block inspect", "-b requires a target", 2, json_mode),
            },
            "--json" => json_mode = true,
            s if s.starts_with('-') => {
                return emit_error(
                    "block inspect",
                    &format!("unknown flag `{s}`"),
                    2,
                    json_mode,
                );
            }
            pos if block_arg.is_none() => block_arg = Some(pos.to_owned()),
            other => {
                return emit_error(
                    "block inspect",
                    &format!("unexpected argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("block inspect", &e, json_mode),
    };
    let tgt = match resolve_target(
        &mut client,
        session_arg.as_deref(),
        window_arg.as_deref(),
        block_arg.as_deref(),
    ) {
        Ok(t) => t,
        Err(e) => return emit_target_error("block inspect", &e, json_mode),
    };

    if json_mode {
        print_json(&tgt.block)
    } else {
        let label = tgt.block.label.as_deref().unwrap_or("-");
        let state = if tgt.block.alive { "alive" } else { "exited" };
        println!(
            "{}\tlabel={label}\t{state}\tattention={}\tstate_seq={}\tcompletion_seq={}\tcwd={}",
            tgt.block.id,
            tgt.block.attention_state,
            tgt.block.state_change_seq,
            tgt.block.completion_seq,
            tgt.block.cwd,
        );
        ExitCode::SUCCESS
    }
}

fn cmd_block_status(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut session_arg = None;
    let mut window_arg = None;
    let mut block_arg = None;
    let mut agent = None;
    let mut agent_session_id = None;
    let mut state_arg: Option<String> = None;
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("block status", "-s requires a target", 2, json_mode),
            },
            "-w" | "--window" => match args.next() {
                Some(w) => window_arg = Some(w),
                None => return emit_error("block status", "-w requires a target", 2, json_mode),
            },
            "-b" | "--block" => match args.next() {
                Some(b) => block_arg = Some(b),
                None => return emit_error("block status", "-b requires a target", 2, json_mode),
            },
            "--agent" => match args.next() {
                Some(a) => agent = Some(a),
                None => return emit_error("block status", "--agent requires a name", 2, json_mode),
            },
            "--agent-session-id" => match args.next() {
                Some(id) => agent_session_id = Some(id),
                None => {
                    return emit_error(
                        "block status",
                        "--agent-session-id requires a value",
                        2,
                        json_mode,
                    );
                }
            },
            "--json" => json_mode = true,
            s if s.starts_with('-') => {
                return emit_error("block status", &format!("unknown flag `{s}`"), 2, json_mode);
            }
            pos if state_arg.is_none() => state_arg = Some(pos.to_owned()),
            other => {
                return emit_error(
                    "block status",
                    &format!("unexpected argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let Some(raw_state) = state_arg else {
        return emit_error(
            "block status",
            "usage: aim block status <unknown|idle|working|done|blocked> [--agent NAME] [--agent-session-id ID] [-b BLOCK] [--json]",
            2,
            json_mode,
        );
    };
    let state: AgentAttentionState = match raw_state.parse() {
        Ok(s) => s,
        Err(e) => return emit_error("block status", &e, 2, json_mode),
    };

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("block status", &e, json_mode),
    };

    // If an explicit `block:<uuid>` was given (or ND7_BLOCK is set with no flags),
    // send it directly to `block.report_status` (avoiding extra RPCs and ensuring
    // cross-block attempts hit nd7d's F4 permission check with exit 5).
    let block_id: BlockId = if let Some(b_query) = block_arg.as_deref()
        && let Ok(bid) = b_query.parse::<BlockId>()
    {
        bid
    } else if session_arg.is_none()
        && window_arg.is_none()
        && block_arg.is_none()
        && let Ok(env_b) = env::var("ND7_BLOCK")
        && let Ok(bid) = env_b.parse::<BlockId>()
    {
        bid
    } else {
        match resolve_target(
            &mut client,
            session_arg.as_deref(),
            window_arg.as_deref(),
            block_arg.as_deref(),
        ) {
            Ok(t) => t.block.id,
            Err(e) => return emit_target_error("block status", &e, json_mode),
        }
    };

    match client.call::<_, nd7_proto::layout::BlockView>(
        "block.report_status",
        &BlockReportStatusParams {
            block: block_id,
            state,
            agent,
            agent_session_id,
        },
    ) {
        Ok(view) => {
            if json_mode {
                print_json(&view)
            } else {
                println!(
                    "{}\t{}\tstate_seq={}\tcompletion_seq={}",
                    view.id, view.attention_state, view.state_change_seq, view.completion_seq
                );
                ExitCode::SUCCESS
            }
        }
        Err(e) => emit_client_error("block status", &e, json_mode),
    }
}

fn cmd_block_respawn(args: impl Iterator<Item = String>) -> ExitCode {
    let mut args = args.peekable();
    let mut session_arg = None;
    let mut window_arg = None;
    let mut block_arg = None;
    let mut cwd = None;
    let mut no_sandbox = false;
    let mut explicit_sandbox: Option<bool> = None;
    let mut json_mode = false;
    let mut argv: Vec<String> = Vec::new();

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--" => {
                argv.extend(args);
                break;
            }
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("block respawn", "-s requires a target", 2, json_mode),
            },
            "-w" | "--window" => match args.next() {
                Some(w) => window_arg = Some(w),
                None => return emit_error("block respawn", "-w requires a target", 2, json_mode),
            },
            "-b" | "--block" => match args.next() {
                Some(b) => block_arg = Some(b),
                None => return emit_error("block respawn", "-b requires a target", 2, json_mode),
            },
            "-c" | "--cwd" => match args.next() {
                Some(d) => cwd = Some(d),
                None => {
                    return emit_error("block respawn", "-c requires a directory", 2, json_mode);
                }
            },
            "--sandbox" => {
                no_sandbox = false;
                explicit_sandbox = Some(true);
            }
            "--no-sandbox" => {
                no_sandbox = true;
                explicit_sandbox = Some(false);
            }
            "--json" => json_mode = true,
            "-h" | "--help" => {
                println!(
                    "usage: aim block respawn [-b BLOCK] [-s SESSION] [-w WINDOW] [-c DIR] [--sandbox|--no-sandbox] [--json] [-- CMD...]"
                );
                return ExitCode::SUCCESS;
            }
            other => {
                return emit_error(
                    "block respawn",
                    &format!("unknown argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("block respawn", &e, json_mode),
    };
    let tgt = match resolve_target(
        &mut client,
        session_arg.as_deref(),
        window_arg.as_deref(),
        block_arg.as_deref(),
    ) {
        Ok(t) => t,
        Err(e) => return emit_target_error("block respawn", &e, json_mode),
    };

    match client.call::<_, nd7_proto::layout::BlockView>(
        "block.respawn",
        &BlockRespawnParams {
            block: tgt.block.id,
            argv: (!argv.is_empty()).then_some(argv),
            cwd,
            no_sandbox,
            sandboxed: explicit_sandbox,
            sandbox_policy: None,
            env: Default::default(),
        },
    ) {
        Ok(view) => {
            if json_mode {
                print_json(&view)
            } else {
                println!("{}", view.id);
                ExitCode::SUCCESS
            }
        }
        Err(e) => emit_client_error("block respawn", &e, json_mode),
    }
}

fn cmd_block_close(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut session_arg = None;
    let mut window_arg = None;
    let mut block_arg = None;
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("block close", "-s requires a target", 2, json_mode),
            },
            "-w" | "--window" => match args.next() {
                Some(w) => window_arg = Some(w),
                None => return emit_error("block close", "-w requires a target", 2, json_mode),
            },
            "-b" | "--block" => match args.next() {
                Some(b) => block_arg = Some(b),
                None => return emit_error("block close", "-b requires a target", 2, json_mode),
            },
            "--json" => json_mode = true,
            other => {
                return emit_error(
                    "block close",
                    &format!("unknown argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("block close", &e, json_mode),
    };
    let tgt = match resolve_target(
        &mut client,
        session_arg.as_deref(),
        window_arg.as_deref(),
        block_arg.as_deref(),
    ) {
        Ok(t) => t,
        Err(e) => return emit_target_error("block close", &e, json_mode),
    };

    match client.call::<_, BlockCloseResult>(
        "block.close",
        &BlockCloseParams {
            block: tgt.block.id,
        },
    ) {
        Ok(res) => {
            if json_mode {
                print_json(&res)
            } else {
                println!("closed {}", tgt.block.id);
                ExitCode::SUCCESS
            }
        }
        Err(e) => emit_client_error("block close", &e, json_mode),
    }
}

fn cmd_block_label(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut session_arg = None;
    let mut window_arg = None;
    let mut block_arg = None;
    let mut json_mode = false;
    let mut label: Option<String> = None;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("block label", "-s requires a target", 2, json_mode),
            },
            "-w" | "--window" => match args.next() {
                Some(w) => window_arg = Some(w),
                None => return emit_error("block label", "-w requires a target", 2, json_mode),
            },
            "-b" | "--block" => match args.next() {
                Some(b) => block_arg = Some(b),
                None => return emit_error("block label", "-b requires a target", 2, json_mode),
            },
            "--json" => json_mode = true,
            s if s.starts_with('-') => {
                return emit_error("block label", &format!("unknown flag `{s}`"), 2, json_mode);
            }
            pos if label.is_none() => label = Some(pos.to_owned()),
            other => {
                return emit_error(
                    "block label",
                    &format!("unexpected argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("block label", &e, json_mode),
    };
    let tgt = match resolve_target(
        &mut client,
        session_arg.as_deref(),
        window_arg.as_deref(),
        block_arg.as_deref(),
    ) {
        Ok(t) => t,
        Err(e) => return emit_target_error("block label", &e, json_mode),
    };

    match client.call::<_, nd7_proto::layout::BlockView>(
        "block.set_label",
        &BlockSetLabelParams {
            block: tgt.block.id,
            label,
        },
    ) {
        Ok(view) => {
            if json_mode {
                print_json(&view)
            } else {
                println!("{}", view.label.as_deref().unwrap_or(""));
                ExitCode::SUCCESS
            }
        }
        Err(e) => emit_client_error("block label", &e, json_mode),
    }
}

fn parse_focus_direction(s: &str) -> Option<FocusDirection> {
    match s.to_ascii_lowercase().as_str() {
        "left" => Some(FocusDirection::Left),
        "right" => Some(FocusDirection::Right),
        "up" => Some(FocusDirection::Up),
        "down" => Some(FocusDirection::Down),
        _ => None,
    }
}

/// Finds the immediate enclosing split node containing `target` in a window layout tree.
fn find_parent_split(node: &LayoutNode, target: BlockId) -> Option<SplitId> {
    match node {
        LayoutNode::Leaf { .. } => None,
        LayoutNode::Split {
            id, first, second, ..
        } => {
            if matches!(first.as_ref(), LayoutNode::Leaf { block } if *block == target)
                || matches!(second.as_ref(), LayoutNode::Leaf { block } if *block == target)
            {
                return Some(*id);
            }
            find_parent_split(first, target).or_else(|| find_parent_split(second, target))
        }
    }
}

/// `aim focus [-s S] [-w W] [-b B] [--json] <TARGET|left|right|up|down>`
pub fn cmd_focus(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut session_arg: Option<String> = None;
    let mut window_arg: Option<String> = None;
    let mut block_arg: Option<String> = None;
    let mut target_arg: Option<String> = None;
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-h" | "--help" => {
                println!(
                    "usage: aim focus [-s SESSION] [-w WINDOW] [--json] <TARGET|left|right|up|down>\n\n\
                     Focus a block by target (ID, label, index, suffix) or direction."
                );
                return ExitCode::SUCCESS;
            }
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("focus", "-s requires a target", 2, json_mode),
            },
            "-w" | "--window" => match args.next() {
                Some(w) => window_arg = Some(w),
                None => return emit_error("focus", "-w requires a target", 2, json_mode),
            },
            "-b" | "--block" => match args.next() {
                Some(b) => block_arg = Some(b),
                None => return emit_error("focus", "-b requires a target", 2, json_mode),
            },
            "--json" => json_mode = true,
            s if s.starts_with('-') => {
                return emit_error("focus", &format!("unknown flag `{s}`"), 2, json_mode);
            }
            pos if target_arg.is_none() => target_arg = Some(pos.to_owned()),
            other => {
                return emit_error(
                    "focus",
                    &format!("unexpected argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("focus", &e, json_mode),
    };

    if let Some(dir) = target_arg.as_deref().and_then(parse_focus_direction) {
        let tgt = match resolve_target(
            &mut client,
            session_arg.as_deref(),
            window_arg.as_deref(),
            block_arg.as_deref(),
        ) {
            Ok(t) => t,
            Err(e) => return emit_target_error("focus", &e, json_mode),
        };
        let params = SessionFocusDirectionParams {
            session: tgt.session.id,
            window: Some(tgt.window.id),
            direction: dir,
        };
        return match client.call::<_, SessionView>("session.focus_direction", &params) {
            Ok(view) => {
                if json_mode {
                    print_json(&view)
                } else {
                    if let Some(w) = view.windows.iter().find(|w| w.id == tgt.window.id) {
                        println!("{}", w.focused_block);
                    }
                    ExitCode::SUCCESS
                }
            }
            Err(e) => emit_client_error("focus", &e, json_mode),
        };
    }

    let resolved_block_query = target_arg.or(block_arg);
    let tgt = match resolve_target(
        &mut client,
        session_arg.as_deref(),
        window_arg.as_deref(),
        resolved_block_query.as_deref(),
    ) {
        Ok(t) => t,
        Err(e) => return emit_target_error("focus", &e, json_mode),
    };

    match client.call::<_, SessionView>(
        "session.focus_block",
        &SessionFocusBlockParams {
            block: tgt.block.id,
        },
    ) {
        Ok(view) => {
            if json_mode {
                print_json(&view)
            } else {
                println!("{}", tgt.block.id);
                ExitCode::SUCCESS
            }
        }
        Err(e) => emit_client_error("focus", &e, json_mode),
    }
}

/// `aim zoom [-s S] [-w W] [-b B] [--on|--off] [--json] [BLOCK]`
pub fn cmd_zoom(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut session_arg: Option<String> = None;
    let mut window_arg: Option<String> = None;
    let mut block_arg: Option<String> = None;
    let mut zoomed: Option<bool> = None;
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-h" | "--help" => {
                println!(
                    "usage: aim zoom [-s SESSION] [-w WINDOW] [-b BLOCK] [--on|--off] [--json] [BLOCK]\n\n\
                     Toggle, enable (--on), or disable (--off) zoom on a pane."
                );
                return ExitCode::SUCCESS;
            }
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("zoom", "-s requires a target", 2, json_mode),
            },
            "-w" | "--window" => match args.next() {
                Some(w) => window_arg = Some(w),
                None => return emit_error("zoom", "-w requires a target", 2, json_mode),
            },
            "-b" | "--block" => match args.next() {
                Some(b) => block_arg = Some(b),
                None => return emit_error("zoom", "-b requires a target", 2, json_mode),
            },
            "--on" => {
                if zoomed == Some(false) {
                    return emit_error("zoom", "cannot pass both --on and --off", 2, json_mode);
                }
                zoomed = Some(true);
            }
            "--off" => {
                if zoomed == Some(true) {
                    return emit_error("zoom", "cannot pass both --on and --off", 2, json_mode);
                }
                zoomed = Some(false);
            }
            "--json" => json_mode = true,
            s if s.starts_with('-') => {
                return emit_error("zoom", &format!("unknown flag `{s}`"), 2, json_mode);
            }
            pos if block_arg.is_none() => block_arg = Some(pos.to_owned()),
            other => {
                return emit_error(
                    "zoom",
                    &format!("unexpected argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("zoom", &e, json_mode),
    };
    let tgt = match resolve_target(
        &mut client,
        session_arg.as_deref(),
        window_arg.as_deref(),
        block_arg.as_deref(),
    ) {
        Ok(t) => t,
        Err(e) => return emit_target_error("zoom", &e, json_mode),
    };

    match client.call::<_, SessionView>(
        "session.zoom_block",
        &SessionZoomBlockParams {
            block: tgt.block.id,
            zoomed,
        },
    ) {
        Ok(view) => {
            if json_mode {
                print_json(&view)
            } else {
                let zoomed_now = view
                    .windows
                    .iter()
                    .find(|w| w.id == tgt.window.id)
                    .and_then(|w| w.zoomed_block);
                match zoomed_now {
                    Some(bid) => println!("zoomed {bid}"),
                    None => println!("unzoomed"),
                }
                ExitCode::SUCCESS
            }
        }
        Err(e) => emit_client_error("zoom", &e, json_mode),
    }
}

/// `aim resize [-s S] [-w W] [-b B] [--split SPLIT] [--ratio R | --delta D] [--json] [BLOCK|SPLIT]`
pub fn cmd_resize(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut session_arg: Option<String> = None;
    let mut window_arg: Option<String> = None;
    let mut block_arg: Option<String> = None;
    let mut split_arg: Option<String> = None;
    let mut ratio: Option<f64> = None;
    let mut delta: Option<f64> = None;
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-h" | "--help" => {
                println!(
                    "usage: aim resize [-s SESSION] [-w WINDOW] [-b BLOCK] [--split SPLIT_ID] (--ratio R | --delta D) [--json] [BLOCK|SPLIT]\n\n\
                     Resize a pane's enclosing split (ratio in 0.1..0.9 or relative delta)."
                );
                return ExitCode::SUCCESS;
            }
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("resize", "-s requires a target", 2, json_mode),
            },
            "-w" | "--window" => match args.next() {
                Some(w) => window_arg = Some(w),
                None => return emit_error("resize", "-w requires a target", 2, json_mode),
            },
            "-b" | "--block" => match args.next() {
                Some(b) => block_arg = Some(b),
                None => return emit_error("resize", "-b requires a target", 2, json_mode),
            },
            "--split" => match args.next() {
                Some(sp) => split_arg = Some(sp),
                None => return emit_error("resize", "--split requires a split ID", 2, json_mode),
            },
            "--ratio" => match args.next().and_then(|v| v.parse::<f64>().ok()) {
                Some(r) => ratio = Some(r),
                None => {
                    return emit_error(
                        "resize",
                        "--ratio requires a floating-point number (e.g. 0.6)",
                        2,
                        json_mode,
                    );
                }
            },
            "--delta" => match args.next().and_then(|v| v.parse::<f64>().ok()) {
                Some(d) => delta = Some(d),
                None => {
                    return emit_error(
                        "resize",
                        "--delta requires a floating-point number (e.g. 0.1 or -0.1)",
                        2,
                        json_mode,
                    );
                }
            },
            "--json" => json_mode = true,
            s if s.starts_with("--ratio=") => match s["--ratio=".len()..].parse::<f64>() {
                Ok(r) => ratio = Some(r),
                Err(_) => {
                    return emit_error(
                        "resize",
                        "--ratio requires a floating-point number (e.g. 0.6)",
                        2,
                        json_mode,
                    );
                }
            },
            s if s.starts_with("--delta=") => match s["--delta=".len()..].parse::<f64>() {
                Ok(d) => delta = Some(d),
                Err(_) => {
                    return emit_error(
                        "resize",
                        "--delta requires a floating-point number (e.g. 0.1 or -0.1)",
                        2,
                        json_mode,
                    );
                }
            },
            s if s.starts_with('-') => {
                return emit_error("resize", &format!("unknown flag `{s}`"), 2, json_mode);
            }
            pos if split_arg.is_none() && pos.parse::<SplitId>().is_ok() => {
                split_arg = Some(pos.to_owned());
            }
            pos if block_arg.is_none() => block_arg = Some(pos.to_owned()),
            other => {
                return emit_error(
                    "resize",
                    &format!("unexpected argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    match (ratio, delta) {
        (None, None) => {
            return emit_error(
                "resize",
                "specify either --ratio <0.1..0.9> or --delta <FLOAT>",
                2,
                json_mode,
            );
        }
        (Some(_), Some(_)) => {
            return emit_error(
                "resize",
                "cannot specify both --ratio and --delta",
                2,
                json_mode,
            );
        }
        _ => {}
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("resize", &e, json_mode),
    };

    let split_id = if let Some(sp) = split_arg {
        match sp.parse::<SplitId>() {
            Ok(id) => id,
            Err(e) => {
                return emit_error(
                    "resize",
                    &format!("invalid split ID `{sp}`: {e}"),
                    2,
                    json_mode,
                );
            }
        }
    } else {
        let tgt = match resolve_target(
            &mut client,
            session_arg.as_deref(),
            window_arg.as_deref(),
            block_arg.as_deref(),
        ) {
            Ok(t) => t,
            Err(e) => return emit_target_error("resize", &e, json_mode),
        };
        match find_parent_split(&tgt.window.layout, tgt.block.id) {
            Some(id) => id,
            None => {
                return emit_error(
                    "resize",
                    &format!("block {} is not inside a split", tgt.block.id),
                    1,
                    json_mode,
                );
            }
        }
    };

    match client.call::<_, SessionView>(
        "session.resize_pane",
        &SessionResizePaneParams {
            split: split_id,
            ratio,
            delta,
        },
    ) {
        Ok(view) => {
            if json_mode {
                print_json(&view)
            } else {
                println!("{split_id}");
                ExitCode::SUCCESS
            }
        }
        Err(e) => emit_client_error("resize", &e, json_mode),
    }
}

/// `aim swap [-s S] [-w W] [--json] <BLOCK_A> [BLOCK_B]`
pub fn cmd_swap(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut session_arg: Option<String> = None;
    let mut window_arg: Option<String> = None;
    let mut pos_args: Vec<String> = Vec::new();
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-h" | "--help" => {
                println!(
                    "usage: aim swap [-s SESSION] [-w WINDOW] [--json] <BLOCK_A> [BLOCK_B]\n\n\
                     Swap two panes in the same window. With one argument, swaps the current pane with <BLOCK_A>."
                );
                return ExitCode::SUCCESS;
            }
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("swap", "-s requires a target", 2, json_mode),
            },
            "-w" | "--window" => match args.next() {
                Some(w) => window_arg = Some(w),
                None => return emit_error("swap", "-w requires a target", 2, json_mode),
            },
            "--json" => json_mode = true,
            s if s.starts_with('-') => {
                return emit_error("swap", &format!("unknown flag `{s}`"), 2, json_mode);
            }
            pos => pos_args.push(pos.to_owned()),
        }
    }

    if pos_args.is_empty() || pos_args.len() > 2 {
        return emit_error(
            "swap",
            "usage: aim swap [-s SESSION] [-w WINDOW] [--json] <BLOCK_A> [BLOCK_B]",
            2,
            json_mode,
        );
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("swap", &e, json_mode),
    };

    let (a, b) = if pos_args.len() == 1 {
        let first = match resolve_target(
            &mut client,
            session_arg.as_deref(),
            window_arg.as_deref(),
            None,
        ) {
            Ok(t) => t,
            Err(e) => return emit_target_error("swap", &e, json_mode),
        };
        let sid_str = first.session.id.to_string();
        let wid_str = first.window.id.to_string();
        let second = match resolve_target(
            &mut client,
            Some(&sid_str),
            Some(&wid_str),
            Some(&pos_args[0]),
        ) {
            Ok(t) => t,
            Err(e) => return emit_target_error("swap", &e, json_mode),
        };
        (first.block.id, second.block.id)
    } else {
        let first = match resolve_target(
            &mut client,
            session_arg.as_deref(),
            window_arg.as_deref(),
            Some(&pos_args[0]),
        ) {
            Ok(t) => t,
            Err(e) => return emit_target_error("swap", &e, json_mode),
        };
        let sid_str = first.session.id.to_string();
        let wid_str = first.window.id.to_string();
        let second = match resolve_target(
            &mut client,
            Some(&sid_str),
            Some(&wid_str),
            Some(&pos_args[1]),
        ) {
            Ok(t) => t,
            Err(e) => return emit_target_error("swap", &e, json_mode),
        };
        (first.block.id, second.block.id)
    };

    match client.call::<_, SessionView>("session.swap_blocks", &SessionSwapBlocksParams { a, b }) {
        Ok(view) => {
            if json_mode {
                print_json(&view)
            } else {
                println!("swapped {a} <-> {b}");
                ExitCode::SUCCESS
            }
        }
        Err(e) => emit_client_error("swap", &e, json_mode),
    }
}

fn shell_escape_posix(path: &str) -> String {
    if path.is_empty() {
        return "''".to_owned();
    }
    let mut out = String::with_capacity(path.len() + 8);
    for ch in path.chars() {
        if " \t\n\r\"'\\$`!&*?()[]{};<>|#^".contains(ch) {
            out.push('\\');
        }
        out.push(ch);
    }
    out
}

/// `aim [@HOST] upload [--paste] [-s S] [-w W] [-b B] [--json] FILE...`
pub fn cmd_upload(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut paste = false;
    let mut session_arg: Option<String> = None;
    let mut window_arg: Option<String> = None;
    let mut block_arg: Option<String> = None;
    let mut json_mode = false;
    let mut files: Vec<PathBuf> = Vec::new();

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-h" | "--help" => {
                println!(
                    "usage: aim [@HOST] upload [--paste] [-s SESSION] [-w WINDOW] [-b BLOCK] [--json] <FILE...>\n\n\
                     Stream local file(s) to the target host's private staging directory (/tmp/aim-paste-<uid>)\n\
                     with SHA-256 verification. Pass --paste to inject the shell-escaped remote path(s) into a block."
                );
                return ExitCode::SUCCESS;
            }
            "--paste" => paste = true,
            "-s" | "--session" => match args.next() {
                Some(s) => session_arg = Some(s),
                None => return emit_error("upload", "-s requires a target", 2, json_mode),
            },
            "-w" | "--window" => match args.next() {
                Some(w) => window_arg = Some(w),
                None => return emit_error("upload", "-w requires a target", 2, json_mode),
            },
            "-b" | "--block" => match args.next() {
                Some(b) => block_arg = Some(b),
                None => return emit_error("upload", "-b requires a target", 2, json_mode),
            },
            "--json" => json_mode = true,
            "--" => {
                files.extend(args.map(PathBuf::from));
                break;
            }
            s if s.starts_with('-') => {
                return emit_error("upload", &format!("unknown flag `{s}`"), 2, json_mode);
            }
            pos => files.push(PathBuf::from(pos)),
        }
    }

    if files.is_empty() {
        return emit_error("upload", "at least one FILE is required", 2, json_mode);
    }

    // Ensure local daemon is running and resolve target block if `--paste` or `-b/-s/-w` is passed.
    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("upload", &e, json_mode),
    };
    let target_block =
        if paste || block_arg.is_some() || session_arg.is_some() || window_arg.is_some() {
            match resolve_target(
                &mut client,
                session_arg.as_deref(),
                window_arg.as_deref(),
                block_arg.as_deref(),
            ) {
                Ok(t) => Some(t.block.id),
                Err(e) => return emit_target_error("upload", &e, json_mode),
            }
        } else {
            None
        };

    let (sock, token, _) = match socket_and_token() {
        Ok(v) => v,
        Err(msg) => return emit_error("upload", &msg, 1, json_mode),
    };
    let remote_host = remote_cli::active_rpc_host();

    let mut results = Vec::with_capacity(files.len());
    for file in &files {
        match nd7_proto::client::upload_file(
            &sock,
            token.clone(),
            remote_host.clone(),
            file,
            target_block,
        ) {
            Ok(res) => results.push(res),
            Err(e) => return emit_client_error("upload", &e, json_mode),
        }
    }

    if paste && let Some(block_id) = target_block {
        let escaped = results
            .iter()
            .map(|r| shell_escape_posix(&r.path))
            .collect::<Vec<_>>()
            .join(" ")
            + " ";
        if let Err(e) = client.call::<_, BlockInputResult>(
            "block.input",
            &BlockInputParams {
                block: block_id,
                parts: vec![InputPart::Paste { text: escaped }],
            },
        ) {
            return emit_client_error("upload", &e, json_mode);
        }
    }

    if json_mode {
        print_json(&results)
    } else {
        for r in &results {
            println!("{}", r.path);
        }
        ExitCode::SUCCESS
    }
}

/// `nd7 grant add|remove|list ...` (owner only).
pub fn cmd_grant(mut args: impl Iterator<Item = String>) -> ExitCode {
    match args.next().as_deref() {
        Some("add") => cmd_grant_modify(true, args),
        Some("remove") => cmd_grant_modify(false, args),
        Some("list") => cmd_grant_list(args),
        Some(other) => emit_error(
            "grant",
            &format!("unknown subcommand `{other}` (expected add, remove, or list)"),
            2,
            false,
        ),
        None => emit_error("grant", "usage: aim grant <add|remove|list> ...", 2, false),
    }
}

fn parse_capabilities(raw: &[String]) -> Result<Vec<Capability>, String> {
    let mut caps = Vec::new();
    for token in raw {
        for part in token.split(',') {
            if part.is_empty() {
                continue;
            }
            let cap: Capability = part.parse()?;
            if !caps.contains(&cap) {
                caps.push(cap);
            }
        }
    }
    if caps.is_empty() {
        return Err("at least one capability (read, input, lifecycle) is required".to_owned());
    }
    Ok(caps)
}

fn cmd_grant_modify(is_add: bool, mut args: impl Iterator<Item = String>) -> ExitCode {
    let cmd_name = if is_add { "grant add" } else { "grant remove" };
    let mut target_arg: Option<String> = None;
    let mut grantee_arg: Option<String> = None;
    let mut raw_caps: Vec<String> = Vec::new();
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--to" => match args.next() {
                Some(b) => grantee_arg = Some(b),
                None => return emit_error(cmd_name, "--to requires a grantee block", 2, json_mode),
            },
            "--target" => match args.next() {
                Some(b) => target_arg = Some(b),
                None => {
                    return emit_error(cmd_name, "--target requires a target block", 2, json_mode);
                }
            },
            "--json" => json_mode = true,
            s if s.starts_with('-') => {
                return emit_error(cmd_name, &format!("unknown flag `{s}`"), 2, json_mode);
            }
            pos if target_arg.is_none() => target_arg = Some(pos.to_owned()),
            pos => raw_caps.push(pos.to_owned()),
        }
    }

    let Some(target_query) = target_arg else {
        return emit_error(
            cmd_name,
            &format!(
                "usage: aim {cmd_name} <target-block> --to <grantee-block> <read|input|lifecycle>..."
            ),
            2,
            json_mode,
        );
    };
    let Some(grantee_query) = grantee_arg else {
        return emit_error(cmd_name, "--to <grantee-block> is required", 2, json_mode);
    };
    let capabilities = match parse_capabilities(&raw_caps) {
        Ok(c) => c,
        Err(e) => return emit_error(cmd_name, &e, 2, json_mode),
    };

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error(cmd_name, &e, json_mode),
    };
    let target_block = match resolve_target(&mut client, None, None, Some(&target_query)) {
        Ok(t) => t.block.id,
        Err(e) => return emit_target_error(cmd_name, &e, json_mode),
    };
    let grantee_block = match resolve_target(&mut client, None, None, Some(&grantee_query)) {
        Ok(t) => t.block.id,
        Err(e) => return emit_target_error(cmd_name, &e, json_mode),
    };

    let params = GrantModifyParams {
        target_block,
        grantee_block,
        capabilities,
    };

    if is_add {
        match client.call::<_, GrantEntry>("grant.add", &params) {
            Ok(entry) => {
                if json_mode {
                    print_json(&entry)
                } else {
                    let caps: Vec<&str> = entry.capabilities.iter().map(|c| c.as_str()).collect();
                    println!(
                        "{} -> {}: {}",
                        entry.grantee_block,
                        entry.target_block,
                        caps.join(",")
                    );
                    ExitCode::SUCCESS
                }
            }
            Err(e) => emit_client_error(cmd_name, &e, json_mode),
        }
    } else {
        match client.call::<_, GrantRemoveResult>("grant.remove", &params) {
            Ok(res) => {
                if json_mode {
                    print_json(&res)
                } else {
                    let caps: Vec<&str> = res.remaining.iter().map(|c| c.as_str()).collect();
                    let rem = if caps.is_empty() {
                        "none".to_owned()
                    } else {
                        caps.join(",")
                    };
                    println!("{} -> {}: {rem}", res.grantee_block, res.target_block);
                    ExitCode::SUCCESS
                }
            }
            Err(e) => emit_client_error(cmd_name, &e, json_mode),
        }
    }
}

fn cmd_grant_list(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut target_arg: Option<String> = None;
    let mut grantee_arg: Option<String> = None;
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--target" => match args.next() {
                Some(b) => target_arg = Some(b),
                None => return emit_error("grant list", "--target requires a block", 2, json_mode),
            },
            "--to" | "--grantee" => match args.next() {
                Some(b) => grantee_arg = Some(b),
                None => return emit_error("grant list", "--to requires a block", 2, json_mode),
            },
            "--json" => json_mode = true,
            other => {
                return emit_error(
                    "grant list",
                    &format!("unknown argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("grant list", &e, json_mode),
    };
    let target_block = match target_arg {
        Some(q) => match resolve_target(&mut client, None, None, Some(&q)) {
            Ok(t) => Some(t.block.id),
            Err(e) => return emit_target_error("grant list", &e, json_mode),
        },
        None => None,
    };
    let grantee_block = match grantee_arg {
        Some(q) => match resolve_target(&mut client, None, None, Some(&q)) {
            Ok(t) => Some(t.block.id),
            Err(e) => return emit_target_error("grant list", &e, json_mode),
        },
        None => None,
    };

    match client.call::<_, GrantListResult>(
        "grant.list",
        &GrantListParams {
            target_block,
            grantee_block,
        },
    ) {
        Ok(list) => {
            if json_mode {
                print_json(&list)
            } else {
                for g in &list.grants {
                    let caps: Vec<&str> = g.capabilities.iter().map(|c| c.as_str()).collect();
                    println!(
                        "{}\t->\t{}\t{}",
                        g.grantee_block,
                        g.target_block,
                        caps.join(",")
                    );
                }
                ExitCode::SUCCESS
            }
        }
        Err(e) => emit_client_error("grant list", &e, json_mode),
    }
}

/// `nd7 api list|describe|call`
pub fn cmd_api(mut args: impl Iterator<Item = String>) -> ExitCode {
    match args.next().as_deref() {
        Some("list") => {
            let mut json_mode = false;
            for arg in args {
                match arg.as_str() {
                    "--json" => json_mode = true,
                    other => {
                        return emit_error(
                            "api list",
                            &format!("unknown argument `{other}`"),
                            2,
                            json_mode,
                        );
                    }
                }
            }
            let mut client = match connect_client(true) {
                Ok(c) => c,
                Err(e) => return emit_client_error("api list", &e, json_mode),
            };
            match client.call::<_, HelpAllResult>("help.all", &EmptyParams {}) {
                Ok(help) => {
                    if json_mode {
                        print_json(&help)
                    } else {
                        for m in &help.methods {
                            println!("{} — {}", m.name, m.description);
                            println!("  params: {}", m.params_schema);
                            println!("  result: {}", m.result_schema);
                        }
                        ExitCode::SUCCESS
                    }
                }
                Err(e) => emit_client_error("api list", &e, json_mode),
            }
        }
        Some("describe") => {
            let mut json_mode = false;
            let mut method_name = None;
            for arg in args {
                match arg.as_str() {
                    "--json" => json_mode = true,
                    s if s.starts_with('-') => {
                        return emit_error(
                            "api describe",
                            &format!("unknown flag `{s}`"),
                            2,
                            json_mode,
                        );
                    }
                    pos if method_name.is_none() => method_name = Some(pos.to_owned()),
                    other => {
                        return emit_error(
                            "api describe",
                            &format!("unexpected argument `{other}`"),
                            2,
                            json_mode,
                        );
                    }
                }
            }
            let Some(method_name) = method_name else {
                return emit_error(
                    "api describe",
                    "usage: aim api describe <method> [--json]",
                    2,
                    json_mode,
                );
            };
            let mut client = match connect_client(true) {
                Ok(c) => c,
                Err(e) => return emit_client_error("api describe", &e, json_mode),
            };
            match client.call::<_, HelpAllResult>("help.all", &EmptyParams {}) {
                Ok(help) => match help.methods.into_iter().find(|m| m.name == method_name) {
                    Some(doc) => {
                        if json_mode {
                            print_json(&doc)
                        } else {
                            println!("{} — {}", doc.name, doc.description);
                            println!(
                                "params schema:\n{}",
                                serde_json::to_string_pretty(&doc.params_schema).unwrap()
                            );
                            println!(
                                "result schema:\n{}",
                                serde_json::to_string_pretty(&doc.result_schema).unwrap()
                            );
                            ExitCode::SUCCESS
                        }
                    }
                    None => emit_error(
                        "api describe",
                        &format!("method not found: `{method_name}`"),
                        3,
                        json_mode,
                    ),
                },
                Err(e) => emit_client_error("api describe", &e, json_mode),
            }
        }
        Some("call") => {
            let mut json_mode = false;
            let mut method_name = None;
            let mut raw_params = None;
            for arg in args {
                match arg.as_str() {
                    "--json" => json_mode = true,
                    s if s.starts_with('-') && method_name.is_none() => {
                        return emit_error(
                            "api call",
                            &format!("unknown flag `{s}`"),
                            2,
                            json_mode,
                        );
                    }
                    pos if method_name.is_none() => method_name = Some(pos.to_owned()),
                    pos if raw_params.is_none() => raw_params = Some(pos.to_owned()),
                    other => {
                        return emit_error(
                            "api call",
                            &format!("unexpected argument `{other}`"),
                            2,
                            json_mode,
                        );
                    }
                }
            }
            let Some(method_name) = method_name else {
                return emit_error(
                    "api call",
                    "usage: aim api call <method> [json-params]",
                    2,
                    json_mode,
                );
            };
            let params: Value = match raw_params {
                Some(s) => match serde_json::from_str(&s) {
                    Ok(v) => v,
                    Err(e) => {
                        return emit_error(
                            "api call",
                            &format!("invalid JSON params: {e}"),
                            2,
                            json_mode,
                        );
                    }
                },
                None if !io::stdin().is_terminal() => {
                    let mut s = String::new();
                    if let Err(e) = io::stdin().read_to_string(&mut s) {
                        return emit_error("api call", &format!("read stdin: {e}"), 1, json_mode);
                    }
                    if s.trim().is_empty() {
                        json!({})
                    } else {
                        match serde_json::from_str(&s) {
                            Ok(v) => v,
                            Err(e) => {
                                return emit_error(
                                    "api call",
                                    &format!("invalid stdin JSON: {e}"),
                                    2,
                                    json_mode,
                                );
                            }
                        }
                    }
                }
                None => json!({}),
            };

            let mut client = match connect_client(true) {
                Ok(c) => c,
                Err(e) => return emit_client_error("api call", &e, json_mode),
            };
            match client.call_raw(&method_name, params) {
                Ok(val) => print_json(&val),
                Err(e) => emit_client_error("api call", &e, json_mode),
            }
        }
        Some(other) => emit_error(
            "api",
            &format!("unknown subcommand `{other}` (expected list, describe, or call)"),
            2,
            false,
        ),
        None => emit_error("api", "usage: aim api <list|describe|call>", 2, false),
    }
}

/// `aim server start|stop|restart|status|snapshot [--json]`
pub fn cmd_server(mut args: impl Iterator<Item = String>) -> ExitCode {
    let Some(sub) = args.next() else {
        return emit_error(
            "server",
            "usage: aim server <start|stop|restart|status|snapshot> [--json] [--discard] [--no-restore]",
            2,
            false,
        );
    };
    let mut json_mode = false;
    let mut discard = false;
    let mut no_restore = false;
    let mut no_restore_agents = false;
    let mut no_save = false;
    for arg in args {
        match arg.as_str() {
            "--json" => json_mode = true,
            "--discard" => discard = true,
            "--no-restore" => no_restore = true,
            "--no-restore-agents" => no_restore_agents = true,
            "--no-save" => no_save = true,
            other => {
                return emit_error(
                    "server",
                    &format!("unknown argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    if discard && sub != "stop" {
        return emit_error(
            "server",
            "`--discard` is only valid with `aim server stop`",
            2,
            json_mode,
        );
    }
    if (no_restore || no_restore_agents || no_save) && sub != "start" && sub != "restart" {
        return emit_error(
            "server",
            "`--no-restore`, `--no-restore-agents`, and `--no-save` are only valid with `start` or `restart`",
            2,
            json_mode,
        );
    }

    let mut start_args: Vec<&str> = Vec::new();
    if no_restore {
        start_args.push("--no-restore");
    }
    if no_restore_agents {
        start_args.push("--no-restore-agents");
    }
    if no_save {
        start_args.push("--no-save");
    }

    let remote_host = remote_cli::active_rpc_host();
    match sub.as_str() {
        "start" => {
            if let Some(host) = remote_host {
                return emit_error(
                    "server start",
                    &format!(
                        "remote host '@{host}' cannot be started via local `server start`; run `aim host connect {host}` instead"
                    ),
                    2,
                    json_mode,
                );
            }
            match start_daemon_background_with_args(&start_args) {
                Ok(ver) => {
                    if json_mode {
                        print_json(&json!({
                            "running": true,
                            "version": ver.version,
                            "protocol_version": ver.protocol_version,
                            "pid": ver.pid,
                            "audit_session_id": ver.audit_session_id,
                        }))
                    } else {
                        println!("aimd running (pid {}, version {})", ver.pid, ver.version);
                        ExitCode::SUCCESS
                    }
                }
                Err(e) => emit_error("server start", &e, 1, json_mode),
            }
        }
        "stop" => {
            let mut client = match connect_client(false) {
                Ok(c) => c,
                Err(e) => return emit_client_error("server stop", &e, json_mode),
            };
            match client.call::<_, ServerStopResult>("server.stop", &ServerStopParams { discard }) {
                Ok(res) => {
                    // Only wait on local sockets and unload launchd when stopping the LOCAL daemon.
                    // When targeting `@<host>`, `server.stop` stopped the remote aimd; touching
                    // local launchd here would kill the local daemon.
                    if remote_host.is_none()
                        && let Ok(run_dir) = session::run_dir()
                    {
                        wait_for_sockets_removed(&run_dir);
                        #[cfg(target_os = "macos")]
                        bootout_daemon_launchd_job(&run_dir);
                    }
                    if json_mode {
                        print_json(&res)
                    } else if let Some(host) = remote_host {
                        if discard {
                            println!("aimd on @{host} stopped (session snapshot discarded)");
                        } else {
                            println!("aimd on @{host} stopped (sessions saved for next start)");
                        }
                        ExitCode::SUCCESS
                    } else if discard {
                        println!("aimd stopped (session snapshot discarded)");
                        ExitCode::SUCCESS
                    } else {
                        println!("aimd stopped (sessions saved for next start)");
                        ExitCode::SUCCESS
                    }
                }
                Err(e) => emit_client_error("server stop", &e, json_mode),
            }
        }
        "restart" => {
            if let Some(host) = remote_host {
                return emit_error(
                    "server restart",
                    &format!(
                        "remote host '@{host}' cannot be restarted via local `server restart`; run `aim @{host} server stop` followed by `aim host connect {host}`"
                    ),
                    2,
                    json_mode,
                );
            }
            // Stop any running local daemon gracefully so it flushes its final snapshot.
            if let Ok(mut client) = connect_client(false) {
                if let Err(e) = client.call::<_, ServerStopResult>(
                    "server.stop",
                    &ServerStopParams { discard: false },
                ) {
                    return emit_client_error("server restart", &e, json_mode);
                }
                if let Ok(run_dir) = session::run_dir() {
                    wait_for_sockets_removed(&run_dir);
                    #[cfg(target_os = "macos")]
                    bootout_daemon_launchd_job(&run_dir);
                }
            }
            match start_daemon_background_with_args(&start_args) {
                Ok(ver) => {
                    let sessions_restored = connect_client(false)
                        .ok()
                        .and_then(|mut c| {
                            c.call::<_, SessionListResult>("session.list", &EmptyParams {})
                                .ok()
                        })
                        .map_or(0, |list| list.sessions.len());
                    if json_mode {
                        print_json(&json!({
                            "running": true,
                            "restarted": true,
                            "version": ver.version,
                            "protocol_version": ver.protocol_version,
                            "pid": ver.pid,
                            "audit_session_id": ver.audit_session_id,
                            "sessions_restored": sessions_restored,
                        }))
                    } else {
                        println!(
                            "aimd restarted (pid {}, version {}, {} session(s) restored)",
                            ver.pid, ver.version, sessions_restored
                        );
                        ExitCode::SUCCESS
                    }
                }
                Err(e) => emit_error("server restart", &e, 1, json_mode),
            }
        }
        "snapshot" => {
            let mut client = match connect_client(false) {
                Ok(c) => c,
                Err(e) => return emit_client_error("server snapshot", &e, json_mode),
            };
            match client.call::<_, ServerSnapshotResult>("server.snapshot", &EmptyParams {}) {
                Ok(snap) => {
                    if json_mode {
                        print_json(&snap)
                    } else {
                        println!(
                            "saved snapshot: {} session(s), {} window(s), {} block(s) ({} B VT) -> {}",
                            snap.sessions, snap.windows, snap.blocks, snap.vt_bytes, snap.path
                        );
                        ExitCode::SUCCESS
                    }
                }
                Err(e) => emit_client_error("server snapshot", &e, json_mode),
            }
        }
        "status" => {
            let mut client = match connect_client(false) {
                Ok(c) => c,
                Err(e) => return emit_client_error("server status", &e, json_mode),
            };
            match client.call::<_, ServerVersionResult>("server.version", &EmptyParams {}) {
                Ok(ver) => {
                    if json_mode {
                        print_json(&json!({
                            "running": true,
                            "version": ver.version,
                            "protocol_version": ver.protocol_version,
                            "pid": ver.pid,
                            "audit_session_id": ver.audit_session_id,
                        }))
                    } else {
                        println!(
                            "aimd running (pid {}, version {}, proto v{})",
                            ver.pid, ver.version, ver.protocol_version
                        );
                        ExitCode::SUCCESS
                    }
                }
                Err(e) => emit_client_error("server status", &e, json_mode),
            }
        }
        other => emit_error(
            "server",
            &format!(
                "unknown subcommand `{other}` (expected start, stop, restart, status, or snapshot)"
            ),
            2,
            json_mode,
        ),
    }
}

fn wait_for_sockets_removed(run_dir: &Path) {
    let owner = run_dir.join("owner.sock");
    let block = run_dir.join("aimd.sock");
    let deadline = Instant::now() + Duration::from_secs(3);
    while Instant::now() < deadline {
        if !owner.exists() && !block.exists() {
            return;
        }
        thread::sleep(Duration::from_millis(15));
    }
}

/// Extracts the tool name from either snake_case (`tool_name`) or Antigravity
/// camelCase (`toolCall.name`) hook payloads.
fn hook_tool_name(raw: &serde_json::Map<String, Value>) -> Option<&str> {
    raw.get("tool_name").and_then(Value::as_str).or_else(|| {
        raw.get("toolCall")
            .and_then(Value::as_object)
            .and_then(|tc| tc.get("name"))
            .and_then(Value::as_str)
    })
}

/// Interactive user-prompt tools that block the agent loop waiting on a human
/// response (`ask_question` in Antigravity, `AskUserQuestion` in Claude Code,
/// `question` in OpenCode, etc.).
fn is_user_input_tool(tool_name: &str) -> bool {
    matches!(
        tool_name.to_ascii_lowercase().as_str(),
        "ask_question" | "askuserquestion" | "question" | "request_user_input" | "elicitation"
    )
}

/// Returns `true` when a hook payload originated from a background subagent
/// rather than the root conversation displayed in an Aim pane:
///
/// - Antigravity sets `conversationId != rootConversationId` on every subagent.
/// - Claude Code sets `agent_id` (and emits `SubagentStart` / `SubagentStop`).
/// - Other harnesses may set `agentId`, `subagent_id`, `subagentId`,
///   `parentConversationId`, or `is_subagent` / `isSubagent`.
///
/// Subagent events are still recorded verbatim in `SessionLog`, but must not
/// flip the parent pane's attention state or trigger spurious "Completed"
/// notifications while the parent session is idle.
pub fn is_subagent_hook(hook_event_name: &str, raw: &serde_json::Map<String, Value>) -> bool {
    if matches!(hook_event_name, "SubagentStart" | "SubagentStop") {
        return true;
    }
    if let (Some(conv), Some(root)) = (
        raw.get("conversationId")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty()),
        raw.get("rootConversationId")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty()),
    ) && conv != root
    {
        return true;
    }
    for key in [
        "agent_id",
        "agentId",
        "subagent_id",
        "subagentId",
        "parent_conversation_id",
        "parentConversationId",
    ] {
        if raw
            .get(key)
            .and_then(Value::as_str)
            .is_some_and(|s| !s.is_empty())
        {
            return true;
        }
    }
    for key in ["is_subagent", "isSubagent"] {
        if raw.get(key).and_then(Value::as_bool) == Some(true) {
            return true;
        }
    }
    false
}

/// Maps a Claude Code / Codex / Antigravity / OpenCode / Gemini CLI hook event
/// to an [`AgentAttentionState`] hint.
pub fn attention_hint_for_hook(
    hook_event_name: &str,
    raw: &serde_json::Map<String, Value>,
) -> Option<AgentAttentionState> {
    if is_subagent_hook(hook_event_name, raw) {
        return None;
    }
    match hook_event_name {
        "SessionStart" | "SessionEnd" => Some(AgentAttentionState::Idle),
        "UserPromptSubmit" | "PreInvocation" | "BeforeAgent" => Some(AgentAttentionState::Working),
        "PreToolUse" | "BeforeTool" => {
            if hook_tool_name(raw).is_some_and(is_user_input_tool) {
                Some(AgentAttentionState::Blocked)
            } else {
                Some(AgentAttentionState::Working)
            }
        }
        "PostToolUse" | "PostToolUseFailure" | "AfterTool" => {
            if hook_tool_name(raw).is_some_and(is_user_input_tool) {
                Some(AgentAttentionState::Working)
            } else {
                None
            }
        }
        "PermissionRequest" => Some(AgentAttentionState::Blocked),
        "Notification" => {
            // Treat permission/approval/elicitation notifications (or unspecified
            // notifications without an explicit idle type) as `blocked`.
            let ntype = raw
                .get("notification_type")
                .or_else(|| raw.get("notificationType"))
                .and_then(Value::as_str)
                .unwrap_or("");
            if ntype.is_empty()
                || ntype.eq_ignore_ascii_case("permission_prompt")
                || ntype.eq_ignore_ascii_case("elicitation_dialog")
                || ntype.to_ascii_lowercase().contains("permission")
                || ntype.to_ascii_lowercase().contains("approval")
            {
                Some(AgentAttentionState::Blocked)
            } else {
                None
            }
        }
        "Stop" | "AfterAgent" => {
            // Do not emit Done when a Stop hook is forcing continuation or when
            // Antigravity explicitly reports background tasks are still active
            // (`fullyIdle: false`).
            if raw.get("continuationActive").and_then(Value::as_bool) == Some(true)
                || raw.get("stop_hook_active").and_then(Value::as_bool) == Some(true)
                || raw.get("fullyIdle").and_then(Value::as_bool) == Some(false)
            {
                None
            } else {
                Some(AgentAttentionState::Done)
            }
        }
        _ => None,
    }
}

fn infer_agent_name_for_hook(
    hook_event_name: &str,
    raw: &serde_json::Map<String, Value>,
    transcript_path: Option<&str>,
) -> Option<String> {
    if let Some(explicit) = raw
        .get("agent")
        .or_else(|| raw.get("agent_type"))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
    {
        return Some(explicit.to_ascii_lowercase());
    }
    if raw.contains_key("hookEventName") || raw.contains_key("conversationId") {
        return Some("antigravity".to_owned());
    }
    if let Some(path) = transcript_path {
        let lower = path.to_ascii_lowercase();
        if lower.contains("antigravity") {
            return Some("antigravity".to_owned());
        }
        if lower.contains(".codex") {
            return Some("codex".to_owned());
        }
        if lower.contains("opencode") {
            return Some("opencode".to_owned());
        }
        if lower.contains(".gemini") {
            return Some("gemini".to_owned());
        }
        if lower.contains(".claude") {
            return Some("claude".to_owned());
        }
    }
    if matches!(
        hook_event_name,
        "BeforeAgent" | "AfterAgent" | "BeforeTool" | "AfterTool"
    ) {
        return Some("gemini".to_owned());
    }
    if hook_event_name == "SessionStart" {
        return Some("claude".to_owned());
    }
    None
}

/// Best-effort, strictly time-bounded (50 ms) attention hint pushed from `nd7 record`
/// to `aimd.sock` (when `ND7_BLOCK` + `ND7_TOKEN` are set) or, for unsandboxed
/// shared-daemon hooks (like Antigravity's Language Server spawned outside Aim),
/// matched by `agent_session_id` / `cwd` over `owner.sock`.
/// Swallows all errors so `nd7 record` never slows down or fails if `aimd` is unreachable.
pub fn push_record_attention_hint(
    hook_event_name: &str,
    raw: &serde_json::Map<String, Value>,
    transcript_path: Option<&str>,
    hook_cwd: Option<&str>,
    agent_session_id: &str,
) {
    let Some(state) = attention_hint_for_hook(hook_event_name, raw) else {
        return;
    };

    let inferred_agent = infer_agent_name_for_hook(hook_event_name, raw, transcript_path);
    let report_agent = if matches!(
        hook_event_name,
        "SessionStart" | "UserPromptSubmit" | "PreInvocation" | "BeforeAgent"
    ) {
        inferred_agent.clone()
    } else {
        None
    };

    // Fast path: hook runs inside an Aim/aimd block with its own block token.
    if let (Ok(block_str), Ok(token)) = (env::var("ND7_BLOCK"), env::var("ND7_TOKEN"))
        && !token.is_empty()
        && let Ok(block) = block_str.parse::<BlockId>()
    {
        let sock = match env::var_os("ND7_SERVER") {
            Some(p) if !p.is_empty() => PathBuf::from(p),
            _ => match session::run_dir() {
                Ok(dir) => dir.join("aimd.sock"),
                Err(_) => return,
            },
        };
        if let Ok(mut client) = ControlClient::connect(&sock, Some(token)) {
            let timeout = Some(Duration::from_millis(50));
            let _ = client.set_read_timeout(timeout);
            let _ = client.set_write_timeout(timeout);

            let params = BlockReportStatusParams {
                block,
                state,
                agent: report_agent.clone(),
                agent_session_id: (!agent_session_id.is_empty())
                    .then(|| agent_session_id.to_owned()),
            };
            if client
                .call::<_, nd7_proto::layout::BlockView>("block.report_status", &params)
                .is_ok()
            {
                return;
            }
        }
    }

    // Fallback for unsandboxed shared-daemon hooks (e.g., Antigravity's LS
    // started outside Aim while an `agy` TUI client is attached inside an Aim
    // pane): match a live block by `agent_session_id` or (`agent` + `cwd`) via
    // `owner.sock` (which Seatbelt denies to sandboxed blocks).
    let Some(hook_cwd) = hook_cwd.filter(|c| !c.is_empty()) else {
        return;
    };
    let Ok(dir) = session::run_dir() else {
        return;
    };
    let owner_sock = dir.join("owner.sock");
    let Ok(mut client) = ControlClient::connect(&owner_sock, None) else {
        return;
    };
    let timeout = Some(Duration::from_millis(50));
    let _ = client.set_read_timeout(timeout);
    let _ = client.set_write_timeout(timeout);

    let Ok(list) = client.call::<_, SessionListResult>("session.list", &json!({})) else {
        return;
    };
    let mut matched_by_cwd: Vec<BlockId> = Vec::new();
    let mut matched_by_session: Option<BlockId> = None;

    for summary in list.sessions {
        let Ok(view) = client.call::<_, nd7_proto::layout::SessionView>(
            "session.view",
            &json!({ "session": summary.id }),
        ) else {
            continue;
        };
        for win in view.windows {
            for blk in win.blocks {
                if !blk.alive {
                    continue;
                }
                if !agent_session_id.is_empty()
                    && blk.agent_session_id.as_deref() == Some(agent_session_id)
                {
                    matched_by_session = Some(blk.id);
                    break;
                }
                // Never hijack a block that is already bound to a different
                // active agent conversation in the same directory.
                if !agent_session_id.is_empty() && blk.agent_session_id.is_some() {
                    continue;
                }
                let blk_cwd = blk
                    .foreground_process
                    .as_ref()
                    .and_then(|p| p.cwd.as_deref())
                    .filter(|c| !c.is_empty())
                    .unwrap_or(blk.cwd.as_str());
                if blk_cwd != hook_cwd {
                    continue;
                }
                let agent_matches = match inferred_agent.as_deref() {
                    Some("antigravity") => {
                        blk.agent_name.as_deref() == Some("antigravity")
                            || blk
                                .foreground_process
                                .as_ref()
                                .is_some_and(|p| p.name == "agy")
                            || blk.process_ancestors.iter().any(|p| p.name == "agy")
                    }
                    Some(want) => {
                        blk.agent_name.as_deref() == Some(want)
                            || blk
                                .foreground_process
                                .as_ref()
                                .is_some_and(|p| p.name.eq_ignore_ascii_case(want))
                    }
                    None => false,
                };
                if agent_matches {
                    matched_by_cwd.push(blk.id);
                }
            }
            if matched_by_session.is_some() {
                break;
            }
        }
        if matched_by_session.is_some() {
            break;
        }
    }

    let target_block = matched_by_session.or_else(|| {
        if matched_by_cwd.len() == 1 {
            Some(matched_by_cwd[0])
        } else {
            None
        }
    });
    if let Some(block) = target_block {
        let params = BlockReportStatusParams {
            block,
            state,
            agent: report_agent,
            agent_session_id: (!agent_session_id.is_empty()).then(|| agent_session_id.to_owned()),
        };
        let _ = client.call::<_, nd7_proto::layout::BlockView>("block.report_status", &params);
    }
}

// --- F6 interactive permission approvals CLI ---

/// `nd7 approvals [--json] [--all] [--watch]`
pub fn cmd_approvals(args: impl Iterator<Item = String>) -> ExitCode {
    let mut json_mode = false;
    let mut all = false;
    let mut watch = false;

    for arg in args {
        match arg.as_str() {
            "--json" => json_mode = true,
            "--all" => all = true,
            "--watch" => watch = true,
            "-h" | "--help" => {
                println!("usage: aim approvals [--json] [--all] [--watch]");
                return ExitCode::SUCCESS;
            }
            other => {
                return emit_error(
                    "approvals",
                    &format!("unknown argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("approvals", &e, json_mode),
    };

    if watch {
        if let Err(e) = client.call::<_, SessionAttachResult>(
            "session.attach",
            &SessionAttachParams {
                session: None,
                all: true,
            },
        ) {
            return emit_client_error("approvals", &e, json_mode);
        }
        install_sigint_handler();
        let stdout = io::stdout();
        loop {
            if INTERRUPTED.load(Ordering::SeqCst) {
                return ExitCode::from(130);
            }
            match client.read_event() {
                Ok(ev) => {
                    if !ev.event.starts_with("permission.") {
                        continue;
                    }
                    let mut out = stdout.lock();
                    if json_mode {
                        if let Ok(line) = serde_json::to_string(&ev) {
                            let _ = writeln!(out, "{line}");
                        }
                    } else {
                        let _ = writeln!(out, "[{}] {} {}", ev.seq, ev.event, ev.payload);
                    }
                    let _ = out.flush();
                }
                Err(_) if INTERRUPTED.load(Ordering::SeqCst) => return ExitCode::from(130),
                Err(ClientError::Io(e))
                    if e.kind() == io::ErrorKind::UnexpectedEof
                        || e.kind() == io::ErrorKind::BrokenPipe =>
                {
                    return ExitCode::SUCCESS;
                }
                Err(e) => return emit_client_error("approvals", &e, json_mode),
            }
        }
    }

    let filter = if all {
        PermissionListFilter::All
    } else {
        PermissionListFilter::Pending
    };
    match client.call::<_, PermissionListResult>(
        "permission.list",
        &PermissionListParams {
            status_filter: Some(filter),
            limit: None,
        },
    ) {
        Ok(res) => {
            if json_mode {
                print_json(&res)
            } else {
                for r in &res.requests {
                    println!(
                        "{}\t{}\t{}\t{}\t{}\t{}\t{}",
                        r.request_id.short(),
                        r.status,
                        r.kind.tag(),
                        r.granted_scope.unwrap_or(r.requested_scope),
                        r.block_id.short(),
                        r.canonical_target,
                        r.reason
                    );
                }
                ExitCode::SUCCESS
            }
        }
        Err(e) => emit_client_error("approvals", &e, json_mode),
    }
}

/// `nd7 approve <req-id> [--once | --ttl <duration> | --session] [--note TEXT] [--json]`
pub fn cmd_approve(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut target: Option<String> = None;
    let mut scope: Option<PermissionScope> = None;
    let mut note: Option<String> = None;
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--once" => {
                if scope.is_some() {
                    return emit_error(
                        "approve",
                        "specify at most one of --once, --ttl, or --session",
                        2,
                        json_mode,
                    );
                }
                scope = Some(PermissionScope::Once);
            }
            "--session" => {
                if scope.is_some() {
                    return emit_error(
                        "approve",
                        "specify at most one of --once, --ttl, or --session",
                        2,
                        json_mode,
                    );
                }
                scope = Some(PermissionScope::Session);
            }
            "--ttl" => {
                if scope.is_some() {
                    return emit_error(
                        "approve",
                        "specify at most one of --once, --ttl, or --session",
                        2,
                        json_mode,
                    );
                }
                let Some(val) = args.next() else {
                    return emit_error(
                        "approve",
                        "--ttl requires a duration (e.g. 5m, 30s)",
                        2,
                        json_mode,
                    );
                };
                match parse_ttl_duration_secs(&val) {
                    Ok(secs) => scope = Some(PermissionScope::Ttl { ttl_seconds: secs }),
                    Err(msg) => return emit_error("approve", &msg, 2, json_mode),
                }
            }
            "--note" => match args.next() {
                Some(n) => note = Some(n),
                None => return emit_error("approve", "--note requires text", 2, json_mode),
            },
            "--json" => json_mode = true,
            "-h" | "--help" => {
                println!(
                    "usage: aim approve <req-id> [--once | --ttl <duration> | --session] [--note TEXT] [--json]"
                );
                return ExitCode::SUCCESS;
            }
            s if s.starts_with('-') => {
                return emit_error("approve", &format!("unknown flag `{s}`"), 2, json_mode);
            }
            pos if target.is_none() => target = Some(pos.to_owned()),
            other => {
                return emit_error(
                    "approve",
                    &format!("unexpected argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let Some(req_arg) = target else {
        return emit_error(
            "approve",
            "usage: aim approve <req-id> [--once | --ttl <duration> | --session] [--note TEXT] [--json]",
            2,
            json_mode,
        );
    };

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("approve", &e, json_mode),
    };
    let request_id = match resolve_permission_request_id(&mut client, &req_arg) {
        Ok(id) => id,
        Err((code, msg)) => return emit_error("approve", &msg, code, json_mode),
    };

    match client.call::<_, PermissionRequestView>(
        "permission.resolve",
        &PermissionResolveParams {
            request_id,
            decision: PermissionDecision::Approved,
            scope,
            note,
            channel: Some(PermissionChannel::Cli),
        },
    ) {
        Ok(view) => {
            if json_mode {
                print_json(&view)
            } else {
                let scope_disp = view.granted_scope.unwrap_or(view.requested_scope);
                let grant = view.grant_id.map(|g| format!(" ({g})")).unwrap_or_default();
                println!("approved {} [{scope_disp}]{grant}", view.request_id);
                ExitCode::SUCCESS
            }
        }
        Err(e) => emit_client_error("approve", &e, json_mode),
    }
}

/// `nd7 deny <req-id> [--note TEXT] [--json]`
pub fn cmd_deny(mut args: impl Iterator<Item = String>) -> ExitCode {
    let mut target: Option<String> = None;
    let mut note: Option<String> = None;
    let mut json_mode = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--note" => match args.next() {
                Some(n) => note = Some(n),
                None => return emit_error("deny", "--note requires text", 2, json_mode),
            },
            "--json" => json_mode = true,
            "-h" | "--help" => {
                println!("usage: aim deny <req-id> [--note TEXT] [--json]");
                return ExitCode::SUCCESS;
            }
            s if s.starts_with('-') => {
                return emit_error("deny", &format!("unknown flag `{s}`"), 2, json_mode);
            }
            pos if target.is_none() => target = Some(pos.to_owned()),
            other => {
                return emit_error(
                    "deny",
                    &format!("unexpected argument `{other}`"),
                    2,
                    json_mode,
                );
            }
        }
    }

    let Some(req_arg) = target else {
        return emit_error(
            "deny",
            "usage: aim deny <req-id> [--note TEXT] [--json]",
            2,
            json_mode,
        );
    };

    let mut client = match connect_client(true) {
        Ok(c) => c,
        Err(e) => return emit_client_error("deny", &e, json_mode),
    };
    let request_id = match resolve_permission_request_id(&mut client, &req_arg) {
        Ok(id) => id,
        Err((code, msg)) => return emit_error("deny", &msg, code, json_mode),
    };

    match client.call::<_, PermissionRequestView>(
        "permission.resolve",
        &PermissionResolveParams {
            request_id,
            decision: PermissionDecision::Denied,
            scope: None,
            note,
            channel: Some(PermissionChannel::Cli),
        },
    ) {
        Ok(view) => {
            if json_mode {
                print_json(&view)
            } else {
                println!("denied {}", view.request_id);
                ExitCode::SUCCESS
            }
        }
        Err(e) => emit_client_error("deny", &e, json_mode),
    }
}

/// Disambiguates `nd7 deny <req-id> [--note TEXT]` (F6) from legacy
/// `nd7 deny [--session <pid>] <path>` (`nd7 run` write-root revocation).
pub fn looks_like_permission_deny(args: &[String]) -> bool {
    if args.iter().any(|a| a == "--session") {
        return false;
    }
    if args.iter().any(|a| a == "--note" || a == "--json") {
        return true;
    }
    let Some(first_pos) = args.iter().find(|a| !a.starts_with('-')) else {
        return false;
    };
    if first_pos.starts_with("req:") {
        return true;
    }
    if first_pos.contains('/') || first_pos.starts_with('.') || first_pos.starts_with('~') {
        return false;
    }
    if Path::new(first_pos).exists() {
        return false;
    }
    let clean: String = first_pos.chars().filter(|&c| c != '-').collect();
    clean.len() >= 4 && clean.chars().all(|c| c.is_ascii_hexdigit())
}

fn resolve_permission_request_id(
    client: &mut ControlClient,
    query: &str,
) -> Result<PermissionRequestId, (u8, String)> {
    if let Ok(id) = query.parse::<PermissionRequestId>() {
        return Ok(id);
    }
    let list = client
        .call::<_, PermissionListResult>(
            "permission.list",
            &PermissionListParams {
                status_filter: Some(PermissionListFilter::Pending),
                limit: None,
            },
        )
        .map_err(|e| match &e {
            ClientError::PermissionDenied(_) => (5, e.to_string()),
            ClientError::Rpc(r) if r.code == nd7_proto::control::ErrorCode::PermissionDenied => {
                (5, r.message.clone())
            }
            _ => (1, e.to_string()),
        })?;

    let matches: Vec<PermissionRequestId> = list
        .requests
        .iter()
        .map(|r| r.request_id)
        .filter(|id| id.matches_hex_suffix(query))
        .collect();

    match matches.as_slice() {
        [only] => Ok(*only),
        [] => Err((
            4,
            format!("no pending permission request matches `{query}`"),
        )),
        many => Err((
            3,
            format!(
                "ambiguous permission request `{query}` matches {} pending requests",
                many.len()
            ),
        )),
    }
}

fn parse_ttl_duration_secs(raw: &str) -> Result<u64, String> {
    let s = raw.trim();
    if s.is_empty() {
        return Err("empty --ttl duration".to_owned());
    }
    let (num_str, mult) = if let Some(n) = s.strip_suffix('s') {
        (n, 1u64)
    } else if let Some(n) = s.strip_suffix('m') {
        (n, 60u64)
    } else if let Some(n) = s.strip_suffix('h') {
        (n, 3600u64)
    } else if let Some(n) = s.strip_suffix('d') {
        (n, 86_400u64)
    } else {
        (s, 1u64)
    };
    let n: u64 = num_str
        .parse()
        .map_err(|_| format!("invalid --ttl duration `{raw}` (examples: 30s, 5m, 1h)"))?;
    let total = n.saturating_mul(mult);
    if total == 0 {
        return Err("--ttl duration must be >= 1s".to_owned());
    }
    Ok(total)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_ttl_duration_and_deny_disambiguation_work() {
        assert_eq!(parse_ttl_duration_secs("2s").unwrap(), 2);
        assert_eq!(parse_ttl_duration_secs("5m").unwrap(), 300);
        assert_eq!(parse_ttl_duration_secs("1h").unwrap(), 3600);
        assert_eq!(parse_ttl_duration_secs("45").unwrap(), 45);
        assert!(parse_ttl_duration_secs("0s").is_err());
        assert!(parse_ttl_duration_secs("bad").is_err());

        assert!(looks_like_permission_deny(&[
            "req:01900000-0000-7000-8000-000000000001".to_owned()
        ]));
        assert!(looks_like_permission_deny(&["a1b2c3d4".to_owned()]));
        assert!(looks_like_permission_deny(&[
            "a1b2c3d4".to_owned(),
            "--note".to_owned(),
            "no".to_owned()
        ]));
        assert!(!looks_like_permission_deny(&["/tmp/foo".to_owned()]));
        assert!(!looks_like_permission_deny(&["./relative".to_owned()]));
        assert!(!looks_like_permission_deny(&[
            "--session".to_owned(),
            "1234".to_owned(),
            "/tmp/foo".to_owned()
        ]));
    }

    #[test]
    fn hook_events_map_to_expected_attention_states() {
        let empty = serde_json::Map::new();
        assert_eq!(
            attention_hint_for_hook("SessionStart", &empty),
            Some(AgentAttentionState::Idle)
        );
        assert_eq!(
            attention_hint_for_hook("UserPromptSubmit", &empty),
            Some(AgentAttentionState::Working)
        );
        assert_eq!(
            attention_hint_for_hook("PreToolUse", &empty),
            Some(AgentAttentionState::Working)
        );
        assert_eq!(
            attention_hint_for_hook("Stop", &empty),
            Some(AgentAttentionState::Done)
        );
        assert_eq!(
            attention_hint_for_hook("SessionEnd", &empty),
            Some(AgentAttentionState::Idle)
        );
        assert_eq!(
            attention_hint_for_hook("Notification", &empty),
            Some(AgentAttentionState::Blocked)
        );

        let mut perm = serde_json::Map::new();
        perm.insert("notification_type".into(), json!("permission_prompt"));
        assert_eq!(
            attention_hint_for_hook("Notification", &perm),
            Some(AgentAttentionState::Blocked)
        );

        let mut idle_notice = serde_json::Map::new();
        idle_notice.insert("notification_type".into(), json!("idle_prompt"));
        assert_eq!(attention_hint_for_hook("Notification", &idle_notice), None);

        assert_eq!(attention_hint_for_hook("PostToolUse", &empty), None);

        // Interactive user-prompt tools transition to Blocked on PreToolUse and
        // back to Working once answered on PostToolUse.
        let mut agy_ask = serde_json::Map::new();
        agy_ask.insert(
            "toolCall".into(),
            json!({ "id": "call_1", "name": "ask_question", "args": {} }),
        );
        assert_eq!(
            attention_hint_for_hook("PreToolUse", &agy_ask),
            Some(AgentAttentionState::Blocked)
        );
        assert_eq!(
            attention_hint_for_hook("PostToolUse", &agy_ask),
            Some(AgentAttentionState::Working)
        );

        let mut claude_ask = serde_json::Map::new();
        claude_ask.insert("tool_name".into(), json!("AskUserQuestion"));
        assert_eq!(
            attention_hint_for_hook("PreToolUse", &claude_ask),
            Some(AgentAttentionState::Blocked)
        );
        assert_eq!(
            attention_hint_for_hook("PostToolUse", &claude_ask),
            Some(AgentAttentionState::Working)
        );

        let mut opencode_ask = serde_json::Map::new();
        opencode_ask.insert("tool_name".into(), json!("question"));
        assert_eq!(
            attention_hint_for_hook("PreToolUse", &opencode_ask),
            Some(AgentAttentionState::Blocked)
        );

        // Antigravity subagent hooks (`conversationId != rootConversationId`)
        // must never emit attention transitions for the parent pane.
        let mut agy_subagent = serde_json::Map::new();
        agy_subagent.insert("conversationId".into(), json!("sub-conv-1"));
        agy_subagent.insert("rootConversationId".into(), json!("root-conv-0"));
        assert!(is_subagent_hook("PreInvocation", &agy_subagent));
        assert_eq!(
            attention_hint_for_hook("PreInvocation", &agy_subagent),
            None
        );
        assert_eq!(attention_hint_for_hook("PreToolUse", &agy_subagent), None);
        assert_eq!(attention_hint_for_hook("Stop", &agy_subagent), None);

        // Root Antigravity conversation (`conversationId == rootConversationId`)
        // still reports Working and Done when `fullyIdle` is true (or absent).
        let mut agy_root = serde_json::Map::new();
        agy_root.insert("conversationId".into(), json!("root-conv-0"));
        agy_root.insert("rootConversationId".into(), json!("root-conv-0"));
        assert!(!is_subagent_hook("PreInvocation", &agy_root));
        assert_eq!(
            attention_hint_for_hook("PreInvocation", &agy_root),
            Some(AgentAttentionState::Working)
        );
        agy_root.insert("fullyIdle".into(), json!(false));
        assert_eq!(
            attention_hint_for_hook("Stop", &agy_root),
            None,
            "Stop with fullyIdle=false must wait until background tasks finish"
        );
        agy_root.insert("fullyIdle".into(), json!(true));
        assert_eq!(
            attention_hint_for_hook("Stop", &agy_root),
            Some(AgentAttentionState::Done)
        );
        agy_root.insert("continuationActive".into(), json!(true));
        assert_eq!(attention_hint_for_hook("Stop", &agy_root), None);

        // Claude Code subagent hooks (`agent_id` present) are also ignored.
        let mut claude_subagent = serde_json::Map::new();
        claude_subagent.insert("agent_id".into(), json!("subagent-abc"));
        assert!(is_subagent_hook("Stop", &claude_subagent));
        assert_eq!(
            attention_hint_for_hook("PreToolUse", &claude_subagent),
            None
        );
        assert_eq!(attention_hint_for_hook("Stop", &claude_subagent), None);
    }

    #[test]
    fn find_parent_split_locates_immediate_enclosing_split() {
        use nd7_proto::layout::SplitDirection;

        let b1 = BlockId::new_v7();
        let b2 = BlockId::new_v7();
        let b3 = BlockId::new_v7();
        let outer = SplitId::new_v7();
        let inner = SplitId::new_v7();

        let single = LayoutNode::Leaf { block: b1 };
        assert_eq!(find_parent_split(&single, b1), None);

        let nested = LayoutNode::Split {
            id: outer,
            direction: SplitDirection::Horizontal,
            ratio: 0.5,
            first: Box::new(LayoutNode::Leaf { block: b1 }),
            second: Box::new(LayoutNode::Split {
                id: inner,
                direction: SplitDirection::Vertical,
                ratio: 0.5,
                first: Box::new(LayoutNode::Leaf { block: b2 }),
                second: Box::new(LayoutNode::Leaf { block: b3 }),
            }),
        };
        assert_eq!(find_parent_split(&nested, b1), Some(outer));
        assert_eq!(find_parent_split(&nested, b2), Some(inner));
        assert_eq!(find_parent_split(&nested, b3), Some(inner));
        assert_eq!(find_parent_split(&nested, BlockId::new_v7()), None);
    }

    #[test]
    fn parse_launchctl_service_running_distinguishes_running_and_deferred_jobs() {
        let running = "\
gui/501/dev.nd7.aimd.1234 = {
    active count = 1
    state = running
    pid = 4219
}";
        let exited = "\
gui/501/dev.nd7.aimd.1234 = {
    active count = 0
    state = not running
    last exit code = 0
}";
        let deferred_with_nested_pid = "\
gui/501/dev.nd7.aimd.1234 = {
    active count = 0
    endpoints = {
        0x1234 = {
            pid = 999
        }
    }
    state = spawn scheduled
}";
        assert!(parse_launchctl_service_running(running));
        assert!(!parse_launchctl_service_running(exited));
        assert!(!parse_launchctl_service_running(deferred_with_nested_pid));
        assert!(!parse_launchctl_service_running(""));
    }

    #[test]
    fn remote_server_start_and_restart_refuse_touching_local_daemon() {
        remote_cli::set_active_host(Some("gpu1".to_owned()));
        let start_code = cmd_server(["start".to_owned(), "--json".to_owned()].into_iter());
        let restart_code = cmd_server(["restart".to_owned(), "--json".to_owned()].into_iter());
        remote_cli::set_active_host(None);
        assert_eq!(start_code, ExitCode::from(2));
        assert_eq!(restart_code, ExitCode::from(2));
    }
}
