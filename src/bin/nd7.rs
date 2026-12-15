//! `nd7`: the flight recorder's command line. `USAGE` below lists its
//! commands.
//!
//! Plain blocking I/O; nothing here needs a runtime.
//!
//! `sessions` and `show` arrive with milestone M5.

#[path = "nd7_cli/mod.rs"]
mod mux;

use std::{
    env,
    io::{self, Read},
    path::{Path, PathBuf},
    process::ExitCode,
    time::Duration,
};

#[cfg(target_os = "macos")]
use std::process::ExitStatus;

use nd7_core::{
    agent_config::{self, Agent, Changed},
    hook::{Event, HookInput, Invocation},
    session_log::{ChainError, Report, SessionLog},
    ship,
};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

const USAGE: &str = "usage: nd7 <command>

commands:
  record                     read a Claude Code hook payload from stdin, append it to the session log
  verify <session-id>        check that a session's chain is intact
  enroll <server> <token>    bind this machine to a vault; --rotate replaces its signing key
  ship                       push unshipped frames to the vault; --every <duration> loops,
                             --prune-after <duration> deletes fully shipped sessions.
                             Durations are like 30s, 5m, 2h, 30d. See docs/VAULT.md.
  run <program> [args...]    run a program under nd7's sandbox: a session is created and
                             the floor profile applied; for claude and codex, the Bash hook
                             and the system-prompt note are added too. --profile <file>
                             applies that raw profile instead, with no session
  init [AGENTS...]           write nd7's hooks and MCP config into agent configurations, once,
                             and shell aliases that start them under nd7 run. Agents: claude,
                             codex, agy (antigravity), opencode, gemini. No agent named: all
                             detected on this machine. --global (default) writes under ~;
                             --project writes project-local configs; --config-dir <DIR>
                             targets an alternate profile (e.g. ~/.claude-p, or honors
                             CLAUDE_CONFIG_DIR); --no-alias leaves shell rc alone
  hook-prefix                the PreToolUse hook nd7 run installs: reads the payload on
                             stdin, replies with the Bash command routed through nd7-exec
  open <url>                 what the open shim on a session's PATH calls: hands the URL to
                             that session's nd7 run, which opens it outside the sandbox
  allow <path>               let the running session write under <path>, from the next
                             command on; --session <pid> picks one when several run
  deny <path>                take that grant back

multiplexer commands (nd7d):
  new [LABEL] [-- CMD]       create a new multiplexer session
  ls [-s S] [-q] [--short]   list sessions (or blocks in a session)
  spawn [OPTS] -- CMD        spawn a command in a new window or split (--split, --wait)
  split [OPTS] [-- CMD]      split a block (--split right|left|down|up, --ratio, --wait)
  send [--submit] [TEXT]     send text (and optional Enter atomically) to a block
  send-key KEY...            send named terminal keys to a block
  capture [OPTS]             capture a block's scrollback and screen (--format text|vt|unwrapped, --trim)
  wait [--for DUR] [TARGET]  wait for a block to exit and return its exit code
  kill SESSION...            destroy one or more sessions (resolves all targets first)
  events [-s S] [--all]      stream monotonic server events (--json emits flushed NDJSON)
  session <new|ls|inspect|rename|kill>  manage multiplexer sessions
  window <new|ls|inspect|rename|close>  manage windows (tabs)
  block <ls|inspect|rename|status|respawn|close|label> manage blocks (panes)
  grant <add|remove|list>    manage cross-block capability grants (owner only)
  approvals [--all|--watch]  list or stream pending F6 permission requests
  approve <req-id> [OPTS]    approve a pending permission request (--once|--ttl|--session)
  deny <req-id|path> [OPTS]  deny a pending permission request (or revoke an nd7 allow path)
  mcp                        run the stdio MCP server for interactive permission requests
  api <list|describe|call>   inspect schemas from help.all or invoke any RPC method
  server <start|stop|status> manage the background nd7d daemon";

/// What a clean verify does and does not prove. Printed with every success so
/// nobody reads it as more than it is.
const CAVEAT: &str = "note: proves the log is unchanged since its last frame was written by this machine; anyone with write access could rewrite the whole chain.";

fn main() -> ExitCode {
    // Environment first: `ts` marks when the hook fired, not when parsing ended.
    let inv = Invocation::now();
    let mut args = env::args().skip(1);

    match args.next().as_deref() {
        Some("record") => {
            // A hook must never block the agent: report on stderr, exit 0.
            // Claude Code treats exit 2 as a decision and other non-zero exits
            // as a hook error; neither is ours to make.
            if let Err(e) = record(inv) {
                eprintln!("nd7 record: {e}");
            }
            ExitCode::SUCCESS
        }
        Some("verify") => match args.next() {
            Some(session_id) => match verify(&session_id) {
                Ok(report) => {
                    let head = report.last_hash.as_deref().map_or("none", |h| &h[..16]);
                    println!("verified: {} frames, head {head}", report.frames);
                    println!("{CAVEAT}");
                    ExitCode::SUCCESS
                }
                Err(e) => {
                    eprintln!("nd7 verify: {e}");
                    ExitCode::from(1)
                }
            },
            None => {
                eprintln!("usage: nd7 verify <session-id>");
                ExitCode::from(2)
            }
        },
        Some("enroll") => {
            let rest: Vec<String> = args.collect();
            let rotate = rest.iter().any(|arg| arg == "--rotate");
            let named: Vec<&str> = rest
                .iter()
                .map(String::as_str)
                .filter(|arg| *arg != "--rotate")
                .collect();
            match named.as_slice() {
                [server, token] => match ship::enroll(server, token, rotate) {
                    Ok(machine_id) => {
                        println!("enrolled as {machine_id}");
                        ExitCode::SUCCESS
                    }
                    Err(e) => {
                        eprintln!("nd7 enroll: {e}");
                        ExitCode::from(1)
                    }
                },
                _ => {
                    eprintln!("usage: nd7 enroll <server> <token> [--rotate]");
                    ExitCode::from(2)
                }
            }
        }
        Some("ship") => match ship_options(args) {
            // The exit code is `ship`'s own; see its documentation.
            Ok((every, prune_after)) => match ship::ship(every, prune_after) {
                Ok(code) => ExitCode::from(code),
                Err(e) => {
                    eprintln!("nd7 ship: {e}");
                    ExitCode::from(1)
                }
            },
            Err(e) => {
                eprintln!(
                    "nd7 ship: {e}\nusage: nd7 ship [--every <duration>] [--prune-after <duration>]"
                );
                ExitCode::from(2)
            }
        },
        Some("run") => run(args),
        Some("init") => init(args),
        Some("hook-prefix") => hook_prefix(),
        Some("open") => open(args),
        Some("allow") => match grant("allow", args) {
            Ok(msg) => {
                println!("{msg}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("nd7 allow: {e}\nusage: nd7 allow [--session <pid>] <path>");
                ExitCode::from(2)
            }
        },
        Some("deny") => {
            let rest: Vec<String> = args.collect();
            if mux::looks_like_permission_deny(&rest) {
                mux::cmd_deny(rest.into_iter())
            } else {
                match grant("deny", rest.into_iter()) {
                    Ok(msg) => {
                        println!("{msg}");
                        ExitCode::SUCCESS
                    }
                    Err(e) => {
                        eprintln!(
                            "nd7 deny: {e}\nusage: nd7 deny <req-id> [--note TEXT] | nd7 deny [--session <pid>] <path>"
                        );
                        ExitCode::from(2)
                    }
                }
            }
        }
        Some("approvals") => mux::cmd_approvals(args),
        Some("approve") => mux::cmd_approve(args),
        Some("new") => mux::cmd_new(args),
        Some("ls") => mux::cmd_ls(args),
        Some("spawn") => mux::cmd_spawn_or_split(false, args),
        Some("split") => mux::cmd_spawn_or_split(true, args),
        Some("send") => mux::cmd_send(args),
        Some("send-key") => mux::cmd_send_key(args),
        Some("capture") => mux::cmd_capture(args),
        Some("wait") => mux::cmd_wait(args),
        Some("kill") => mux::cmd_kill(args),
        Some("events") => mux::cmd_events(args),
        Some("session") => mux::cmd_session(args),
        Some("window") => mux::cmd_window(args),
        Some("block") => mux::cmd_block(args),
        Some("grant") => mux::cmd_grant(args),
        Some("mcp") => mux::mcp::cmd_mcp(args),
        Some("api") => mux::cmd_api(args),
        Some("server") => mux::cmd_server(args),
        Some("-h" | "--help") => {
            println!("{USAGE}");
            ExitCode::SUCCESS
        }
        Some(other) => {
            eprintln!("nd7: unknown command `{other}`\n{USAGE}");
            ExitCode::from(2)
        }
        None => {
            eprintln!("{USAGE}");
            ExitCode::from(2)
        }
    }
}

fn record(inv: Invocation) -> Result<()> {
    let mut raw = String::new();
    io::stdin().read_to_string(&mut raw)?;

    let input: HookInput = raw.parse()?;
    let hook_event_name = input.common.hook_event_name.clone();
    let transcript_path = input.common.transcript_path.clone();
    let hook_cwd = input.common.cwd.clone();
    let raw_map = input.raw.clone();
    let event = Event::new(input, inv);
    let session_id = event.session_id.clone();
    SessionLog::open(&event.session_id)?.append(event)?;

    // Best-effort ~2 ms attention hint to nd7d.sock when running inside a block.
    // Strictly time-bounded (50 ms) and errors are swallowed so hooks never block or fail.
    mux::push_record_attention_hint(
        &hook_event_name,
        &raw_map,
        transcript_path.as_deref(),
        (!hook_cwd.is_empty()).then_some(hook_cwd.as_str()),
        &session_id,
    );
    Ok(())
}

fn verify(session_id: &str) -> std::result::Result<Report, ChainError> {
    SessionLog::open(session_id)
        .map_err(|e| ChainError::Io(e.to_string()))?
        .verify()
}

/// `nd7 run [--profile <file>] <program> [args...]`: the program runs under a
/// Seatbelt profile, with this process's stdin, stdout and stderr, and its exit
/// code becomes ours.
#[cfg(target_os = "macos")]
fn run(mut args: impl Iterator<Item = String>) -> ExitCode {
    use std::os::unix::process::ExitStatusExt;

    // `--profile` is ours only before the program: from the program on, every
    // argument is the child's, including the ones that look like options.
    let (mut profile, mut program) = (None, None);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--profile" => profile = args.next(),
            _ => {
                program = Some(arg);
                break;
            }
        }
    }
    let Some(program) = program else {
        eprintln!("usage: nd7 run [--profile <file>] <program> [args...]");
        return ExitCode::from(2);
    };

    // Inside a sandboxed multiplexer block (`ND7_BLOCK` set and already
    // Seatbelt-confined), Seatbelt refuses a second `sandbox_init` with EPERM.
    // Exec the program directly with agent flags only (ADR-0013).
    if profile.is_none() && env::var_os("ND7_BLOCK").is_some() && nd7_core::sandbox::is_confined() {
        return exec_in_block(&program, args);
    }

    let status = match profile {
        Some(path) => spawn_raw(&path, &program, args),
        None => spawn(&program, args),
    };
    match status {
        // No code means a signal killed it; report it as a shell would.
        Ok(status) => ExitCode::from(
            status
                .code()
                .unwrap_or_else(|| 128 + status.signal().unwrap_or(0)) as u8,
        ),
        Err(e) => {
            eprintln!("nd7 run: {e}");
            ExitCode::from(2)
        }
    }
}

/// Execs `program` inside an already-confined `nd7d` block without attempting
/// a nested `sandbox_init`, applying agent flags when `program` resolves to
/// `claude` or `codex`.
#[cfg(target_os = "macos")]
fn exec_in_block(program: &str, args: impl Iterator<Item = String>) -> ExitCode {
    use std::os::unix::process::CommandExt;

    let args: Vec<String> = args.collect();
    let final_args = match (
        agent_config::agent_of(program),
        nd7_core::session::home(),
        nd7_binary(),
    ) {
        (Some(agent), Ok(home), Ok(nd7)) => {
            agent_config::apply_agent_args(agent, &home, &nd7, &args)
        }
        _ => args,
    };
    let err = std::process::Command::new(program).args(&final_args).exec();
    eprintln!("nd7 run: exec {program}: {err}");
    ExitCode::from(126)
}

/// Seatbelt takes its parameters as strings, so a path that is not UTF-8
/// cannot be one.
#[cfg(target_os = "macos")]
fn param(path: PathBuf) -> Result<String> {
    path.into_os_string()
        .into_string()
        .map_err(|path| format!("path is not UTF-8: {path:?}").into())
}

/// `--profile <file>`: the raw profile, with PROJ, TMP and HOME as
/// parameters, and no session. For experiments.
#[cfg(target_os = "macos")]
fn spawn_raw(path: &str, program: &str, args: impl Iterator<Item = String>) -> Result<ExitStatus> {
    let profile = std::fs::read_to_string(path)?;
    // `subpath` matches resolved paths, so the parameters are canonical.
    let proj = param(env::current_dir()?.canonicalize()?)?;
    let tmp = param(env::temp_dir().canonicalize()?)?;
    let home = param(nd7_core::session::home()?)?;
    let params = [("PROJ", &*proj), ("TMP", &*tmp), ("HOME", &*home)];
    Ok(
        nd7_core::sandbox::spawn_with_profile(&profile, program, &params)
            .args(args)
            .status()?,
    )
}

/// The real thing: a session with this run's policy, and the floor
/// rendered from it applied to the program and everything it spawns.
#[cfg(target_os = "macos")]
fn spawn(program: &str, args: impl Iterator<Item = String>) -> Result<ExitStatus> {
    use std::fs;

    use nd7_core::{policy::Policy, session::Session};

    let state = nd7_core::session_log::state_root()?;
    fs::create_dir_all(&state)?;

    let session = Session::create(&nd7_core::session::sessions_root()?)?;
    let upstream = env::var_os("SSH_AUTH_SOCK").map(PathBuf::from);

    let policy = Policy {
        project: env::current_dir()?.canonicalize()?,
        state: state.canonicalize()?,
        tmp: env::temp_dir().canonicalize()?,
        exit: exit_path()?,
        home: nd7_core::session::home()?,
        grants: Vec::new(),
        ssh_agent: upstream.is_some().then(|| session.dir().join("ssh.sock")),
        open_sock: session.dir().join("open.sock"),
    };
    trusted(&policy.exit)?;
    session.write_policy(&policy)?;

    if let (Some(sock), Some(upstream)) = (policy.ssh_agent.as_deref(), upstream) {
        nd7_core::ssh_proxy::serve(sock, upstream, &state.join("ssh-agent.log"))?;
    }

    let nd7 = nd7_binary()?;
    let bin = open_shim(
        session.dir(),
        &nd7,
        &policy.open_sock,
        &state.join("open.log"),
    )?;
    let gnupg = gpg_stand_in(&policy.home);

    let agent = agent_config::agent_of(program);
    eprintln!(
        "nd7 run: session {} under nd7's policy; a sandbox the program applies itself is refused{}",
        std::process::id(),
        hooks_note(agent, &policy.home, &nd7)
    );

    let mut cmd = nd7_core::sandbox::spawn_with_profile(&policy.render_floor(), program, &[]);
    // The hook nd7 installs runs for every session the agent starts, so it
    // needs to know which of them are nd7's.
    cmd.env("ND7_SESSION", std::process::id().to_string());
    if let Some(sock) = &policy.ssh_agent {
        cmd.env("SSH_AUTH_SOCK", sock);
    }
    cmd.env(
        "PATH",
        env::join_paths(
            std::iter::once(bin).chain(env::split_paths(&env::var_os("PATH").unwrap_or_default())),
        )?,
    );
    if let Some(dir) = &gnupg {
        cmd.env("GNUPGHOME", dir);
    }

    let args: Vec<String> = args.collect();
    match agent {
        Some(agent) => {
            cmd.args(agent_config::apply_agent_args(
                agent,
                &policy.home,
                &nd7,
                &args,
            ));
        }
        None => {
            cmd.args(&args);
        }
    }
    let status = cmd.status()?;
    if let Some(dir) = gnupg {
        let _ = fs::remove_dir_all(dir);
    }
    Ok(status)
}

/// The exit binary is the one thing allowed out of the sandbox, so it
/// must exist and be writable by nobody but its owner.
#[cfg(target_os = "macos")]
fn trusted(exit: &Path) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    let meta = std::fs::metadata(exit)
        .map_err(|e| format!("nd7-exec not found at {}: {e}", exit.display()))?;
    if !meta.is_file() {
        return Err(format!("{} is not a file", exit.display()).into());
    }
    for path in [exit, exit.parent().unwrap_or(exit)] {
        let mode = std::fs::metadata(path)?.permissions().mode();
        if mode & 0o022 != 0 {
            return Err(format!(
                "{} is writable by group or others (mode {:o}); refusing to use it as the sandbox exit",
                path.display(),
                mode & 0o777
            )
            .into());
        }
    }
    Ok(())
}

/// Writes the `open` shim into the session, starts the broker behind it, and
/// returns the directory to put first on the program's PATH. Claude Code signs
/// in by running the bare name `open`; what it finds there is the shim, so
/// what it gets is a request to the broker, which opens the URL outside the
/// sandbox.
#[cfg(target_os = "macos")]
fn open_shim(session: &Path, nd7: &Path, sock: &Path, log: &Path) -> Result<PathBuf> {
    use std::{fs, os::unix::fs::PermissionsExt};

    let bin = session.join("bin");
    fs::create_dir_all(&bin)?;
    let shim = bin.join("open");
    fs::write(
        &shim,
        format!("#!/bin/sh\nexec \"{}\" open \"$@\"\n", nd7.display()),
    )?;
    fs::set_permissions(&shim, fs::Permissions::from_mode(0o755))?;
    nd7_core::open_proxy::serve(sock, log, Path::new("/usr/bin/open"))?;
    Ok(bin)
}

/// The GNUPGHOME this run gets, so gpg can still sign under the floor. None
/// when the user set one themselves: gpg then looks for the agent in that
/// directory, the profile denies it, and signing fails closed. None too when
/// there is no `~/.gnupg` to stand in for.
#[cfg(target_os = "macos")]
fn gpg_stand_in(home: &Path) -> Option<PathBuf> {
    // A sandboxed gpg cannot start an agent, so start it while we still can.
    let _ = std::process::Command::new("gpgconf")
        .args(["--launch", "gpg-agent"])
        .status();
    if env::var_os("GNUPGHOME").is_some() {
        return None;
    }
    let dir = env::temp_dir().join(format!("nd7-gpg-{}", std::process::id()));
    match gpg_home(home, &dir) {
        Ok(true) => Some(dir),
        Ok(false) => None,
        Err(e) => {
            eprintln!("nd7 run: gpg signing unavailable: {e}");
            None
        }
    }
}

/// What the startup message says about the Bash hook: in the agent's own
/// configuration, on the command line, or there but no longer approved.
#[cfg(target_os = "macos")]
fn hooks_note(agent: Option<Agent>, home: &Path, nd7: &Path) -> &'static str {
    match agent {
        Some(Agent::Codex)
            if agent_config::installed(Agent::Codex, home, nd7)
                && !agent_config::codex_hooks_trusted(&Agent::Codex.config_path(home), nd7) =>
        {
            " (hooks: installed, not yet trusted; run `nd7 init codex` to record Codex's approval)"
        }
        Some(agent) if agent_config::installed(agent, home, nd7) => " (hooks: installed)",
        Some(_) => " (hooks: per-invocation; run `nd7 init` to install them)",
        None => "",
    }
}

/// `nd7 hook-prefix`: Claude Code's PreToolUse hook. Reads the payload on
/// stdin and, for a Bash command, replies with the same command routed through
/// `nd7-exec`. Anything that goes wrong is reported on stderr and the reply
/// is empty: the command then runs unprefixed, where the floor denies it, so
/// a failing hook can only make things stricter.
fn hook_prefix() -> ExitCode {
    // `nd7 init` leaves the hook in the agent's configuration for good, so it
    // also fires for sessions nd7 did not start. There is no session then, and
    // `nd7-exec` would refuse every command it was handed, so the hook says
    // nothing and the agent runs the command itself.
    if env::var_os("ND7_SESSION").is_none() {
        return ExitCode::SUCCESS;
    }
    let mut payload = String::new();
    if let Err(e) = io::stdin().read_to_string(&mut payload) {
        eprintln!("nd7 hook-prefix: {e}");
        return ExitCode::SUCCESS;
    }
    let exit = match exit_path() {
        Ok(p) => p,
        Err(e) => {
            eprintln!("nd7 hook-prefix: {e}");
            return ExitCode::SUCCESS;
        }
    };
    match nd7_core::hook_prefix::respond(&payload, &exit) {
        Ok(Some(reply)) => println!("{reply}"),
        Ok(None) => {}
        Err(e) => eprintln!("nd7 hook-prefix: {e}"),
    }
    ExitCode::SUCCESS
}

/// `nd7 open <url>`: what the `open` shim on a session's PATH runs. It sends
/// its arguments to the socket that session's `nd7 run` serves, one per line,
/// and reports the broker's verdict: silence when the URL was opened, the
/// reason on stderr when it was not.
fn open(args: impl Iterator<Item = String>) -> ExitCode {
    use std::{io::Write, net::Shutdown, os::unix::net::UnixStream};

    let Some(session) = env::var_os("ND7_SESSION") else {
        eprintln!("nd7 open: not inside an nd7 session");
        return ExitCode::from(1);
    };
    let asked = || -> Result<String> {
        let sock = nd7_core::session::sessions_root()?
            .join(session)
            .join("open.sock");
        let mut broker = UnixStream::connect(sock)?;
        for arg in args {
            writeln!(broker, "{arg}")?;
        }
        broker.shutdown(Shutdown::Write)?;
        let mut reply = String::new();
        broker.read_to_string(&mut reply)?;
        Ok(reply)
    }();
    match asked {
        Ok(reply) if reply.starts_with("ok") => ExitCode::SUCCESS,
        Ok(reply) => {
            eprintln!("nd7 open: {}", reply.trim());
            ExitCode::from(1)
        }
        Err(e) => {
            eprintln!("nd7 open: {e}");
            ExitCode::from(1)
        }
    }
}

/// `nd7 init [claude|codex|agy|opencode|gemini ...] [--global|--project] [--config-dir DIR] [--no-alias]`:
/// write nd7's hooks and MCP registration into the agents' own configuration,
/// and the aliases that start them under `nd7 run`. Everything it writes is
/// idempotent, so running it again after an upgrade is safe.
fn init(args: impl Iterator<Item = String>) -> ExitCode {
    match init_agents(args) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!(
                "nd7 init: {e}\nusage: nd7 init [claude|codex|agy|opencode|gemini ...] [--global|--project] [--config-dir DIR] [--no-alias]"
            );
            ExitCode::from(2)
        }
    }
}

fn init_agents(mut args: impl Iterator<Item = String>) -> Result<()> {
    let (mut named, mut project, mut aliases, mut config_dir) = (Vec::new(), false, true, None);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "claude" => {
                if !named.contains(&Agent::Claude) {
                    named.push(Agent::Claude);
                }
            }
            "codex" => {
                if !named.contains(&Agent::Codex) {
                    named.push(Agent::Codex);
                }
            }
            "agy" | "antigravity" => {
                if !named.contains(&Agent::Antigravity) {
                    named.push(Agent::Antigravity);
                }
            }
            "opencode" => {
                if !named.contains(&Agent::OpenCode) {
                    named.push(Agent::OpenCode);
                }
            }
            "gemini" => {
                if !named.contains(&Agent::Gemini) {
                    named.push(Agent::Gemini);
                }
            }
            "--global" => project = false,
            "--project" => project = true,
            "--no-alias" => aliases = false,
            "--config-dir" => {
                let dir = args.next().ok_or("--config-dir needs a directory path")?;
                config_dir = Some(PathBuf::from(dir));
            }
            other => return Err(format!("unexpected argument `{other}`").into()),
        }
    }

    let home = nd7_core::session::home()?;
    let config_dir = config_dir.map(|d| agent_config::expand_tilde(&d, &home));
    let nd7 = nd7_binary()?;
    let agents: Vec<Agent> = if !named.is_empty() {
        named
    } else {
        // Every supported agent detected on this machine; skip ones that have
        // no configuration directory/file of their own yet.
        let mut found = Vec::new();
        for agent in Agent::ALL {
            let marker = if agent == Agent::Claude {
                config_dir
                    .clone()
                    .unwrap_or_else(|| agent_config::claude_config_dir(&home))
            } else {
                agent.detect_path(&home)
            };
            if marker.exists() {
                found.push(agent);
            } else {
                println!("{agent}: no {}; skipped", marker.display());
            }
        }
        found
    };

    let root = if project {
        env::current_dir()?
    } else {
        home.clone()
    };
    for &agent in &agents {
        let (path, mcp_path, changed) = match agent {
            Agent::Claude => {
                let path = if let Some(dir) = &config_dir {
                    dir.join("settings.json")
                } else if project {
                    Agent::Claude.config_path_for(&root, true)
                } else {
                    agent_config::claude_config_dir(&home).join("settings.json")
                };
                let changed = agent_config::install_claude(&path, &nd7)?;
                (path, None, changed)
            }
            // Codex reads project-level hooks from `.codex/hooks.json`,
            // whose shape nd7 has not verified; `--global` is the one form it
            // writes.
            Agent::Codex if project => {
                println!("codex: project-level hooks not supported by nd7 init yet; use --global");
                continue;
            }
            Agent::Codex => {
                let path = Agent::Codex.config_path_for(&root, project);
                let changed = agent_config::install_codex(&path, &nd7)?;
                (path, None, changed)
            }
            Agent::Antigravity => {
                let path = Agent::Antigravity.config_path_for(&root, project);
                let mcp = Agent::Antigravity.mcp_config_path_for(&root, project);
                let changed = agent_config::install_antigravity(&path, mcp.as_deref(), &nd7)?;
                (path, mcp, changed)
            }
            Agent::OpenCode => {
                let path = Agent::OpenCode.config_path_for(&root, project);
                let mcp = Agent::OpenCode
                    .mcp_config_path_for(&root, project)
                    .expect("opencode always has an MCP config path");
                let changed = agent_config::install_opencode(&path, &mcp, &nd7)?;
                (path, Some(mcp), changed)
            }
            Agent::Gemini => {
                let path = Agent::Gemini.config_path_for(&root, project);
                let changed = agent_config::install_gemini(&path, &nd7)?;
                (path, None, changed)
            }
        };
        let status = match changed {
            Changed::Installed => "installed",
            Changed::AlreadyInstalled => "already installed",
        };
        if let Some(mcp) = mcp_path {
            println!(
                "{agent}: hooks & MCP {status} in {} and {}",
                path.display(),
                mcp.display()
            );
        } else {
            println!("{agent}: hooks & MCP {status} in {}", path.display());
        }
        if agent == Agent::Codex {
            println!(
                "note: the hooks are recorded as approved, so Codex does not ask about them at its next start."
            );
        }
    }

    if aliases {
        write_aliases(&home, &agents)?;
    }
    Ok(())
}

/// The aliases that start each agent under `nd7 run`, and the line that loads
/// them from the user's shell rc. An agent that is not on PATH gets none.
fn write_aliases(home: &Path, agents: &[Agent]) -> Result<()> {
    let mut on_path = Vec::new();
    for &agent in agents {
        if agent_config::resolve(agent.name()).is_some() {
            on_path.push(agent);
        } else {
            println!("{agent}: not on PATH; no alias written");
        }
    }
    if on_path.is_empty() {
        return Ok(());
    }
    let lines = agent_config::install_aliases(home, &on_path)?;
    println!(
        "aliases: {} ({})",
        home.join(".nd7/aliases.sh").display(),
        lines.join("; ")
    );
    // zsh is macOS's login shell, so its rc is created if it is missing;
    // bash's is only added to when the user has one.
    let bashrc = home.join(".bashrc");
    for rc in [home.join(".zshrc")]
        .into_iter()
        .chain(bashrc.is_file().then_some(bashrc))
    {
        let added = agent_config::source_aliases(&rc)?;
        println!(
            "{}: {} them",
            rc.display(),
            if added { "now loads" } else { "already loads" }
        );
    }
    println!("restart your shell or run: source ~/.nd7/aliases.sh");
    Ok(())
}

/// `nd7 allow <path>` and `nd7 deny <path>`: add or remove a write root in a
/// running session's policy. Only the record changes; `nd7-exec` reads it
/// again for the next command, so no restart is involved. Refuses paths under
/// `~/.nd7` and under the nd7 state root, the two places holding nd7's own
/// records, which no policy may ever make writable.
fn grant(verb: &str, mut args: impl Iterator<Item = String>) -> Result<String> {
    let (mut session, mut path) = (None, None);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--session" => {
                session = Some(args.next().ok_or("--session needs a pid")?.parse::<u32>()?)
            }
            _ if path.is_none() => path = Some(arg),
            other => return Err(format!("unexpected argument `{other}`").into()),
        }
    }
    let path = path.ok_or("no path given")?;
    // `subpath` matches resolved paths, so grants are canonical. A grant whose
    // directory has since gone can still be taken back, as recorded.
    let path = match std::fs::canonicalize(&path) {
        Ok(p) => p,
        Err(_) if verb == "deny" => PathBuf::from(path),
        Err(e) => return Err(format!("{path}: {e}").into()),
    };
    let root = nd7_core::session::sessions_root()?;
    if path.starts_with(root.parent().unwrap_or(&root))
        || path.starts_with(nd7_core::session_log::state_root()?)
    {
        return Err("nd7's own records can never be made writable".into());
    }
    let pid = match session {
        Some(pid) => pid,
        None => {
            let mut live: Vec<u32> = std::fs::read_dir(&root)?
                .filter_map(|e| e.ok()?.file_name().to_str()?.parse().ok())
                .collect();
            live.sort_unstable();
            match live.as_slice() {
                [one] => *one,
                [] => return Err("no running nd7 session".into()),
                many => {
                    return Err(format!(
                        "several sessions are running ({many:?}); pass --session <pid>"
                    )
                    .into());
                }
            }
        }
    };
    let mut policy = nd7_core::session::load(&root, pid)?;
    let changed = match verb {
        "allow" if !policy.grants.contains(&path) => {
            policy.grants.push(path.clone());
            true
        }
        "deny" if policy.grants.contains(&path) => {
            policy.grants.retain(|g| g != &path);
            true
        }
        _ => false,
    };
    if changed {
        nd7_core::session::write_policy_at(&root.join(pid.to_string()), &policy)?;
    }
    Ok(match (verb, changed) {
        ("allow", true) => format!(
            "session {pid}: writes under {} allowed from the next command",
            path.display()
        ),
        ("allow", false) => format!("session {pid}: {} was already allowed", path.display()),
        (_, true) => format!(
            "session {pid}: writes under {} denied from the next command",
            path.display()
        ),
        _ => format!("session {pid}: {} was not a grant", path.display()),
    })
}

/// This binary, resolved: the hook command and the exit path are derived
/// from it, so `nd7 run` and the hook it installs always agree.
fn nd7_binary() -> Result<PathBuf> {
    Ok(env::current_exe()?.canonicalize()?)
}

/// `nd7-exec`, installed next to this binary. The floor lets exactly this
/// path out of the sandbox, so it is found by where nd7 itself is, never by
/// anything in the environment.
fn exit_path() -> Result<PathBuf> {
    Ok(nd7_binary()?.with_file_name("nd7-exec"))
}

#[cfg(not(target_os = "macos"))]
fn run(_args: impl Iterator<Item = String>) -> ExitCode {
    eprintln!("nd7 run: only supported on macOS");
    ExitCode::from(2)
}

/// `--every` and `--prune-after`, in either order, both optional.
fn ship_options(
    mut args: impl Iterator<Item = String>,
) -> Result<(Option<Duration>, Option<Duration>)> {
    let (mut every, mut prune_after) = (None, None);
    while let Some(arg) = args.next() {
        let target = match arg.as_str() {
            "--every" => &mut every,
            "--prune-after" => &mut prune_after,
            other => return Err(format!("unknown option `{other}`").into()),
        };
        let value = args.next().ok_or(format!("{arg} needs a duration"))?;
        *target = Some(parse_duration(&value)?);
    }
    Ok((every, prune_after))
}

/// A whole number of seconds, minutes, hours or days: `30s`, `5m`, `2h`,
/// `30d`. The only durations `ship` takes, and not worth a crate.
fn parse_duration(s: &str) -> Result<Duration> {
    let unit_at = s.len().saturating_sub(1);
    let secs = match s.split_at_checked(unit_at) {
        Some((count, "s")) => count.parse::<u64>().map(|n| (n, 1)),
        Some((count, "m")) => count.parse::<u64>().map(|n| (n, 60)),
        Some((count, "h")) => count.parse::<u64>().map(|n| (n, 60 * 60)),
        Some((count, "d")) => count.parse::<u64>().map(|n| (n, 24 * 60 * 60)),
        _ => return Err(format!("duration `{s}`: expected a number and s, m, h or d").into()),
    };
    let (count, unit) = secs.map_err(|_| format!("duration `{s}`: not a whole number"))?;
    let seconds = count
        .checked_mul(unit)
        .ok_or(format!("duration `{s}`: too long"))?;
    Ok(Duration::from_secs(seconds))
}

/// Makes `dir` a stand-in GNUPGHOME for a session: gpg finds its keyring and
/// config there, symlinks into `~/.gnupg`, a copy of its trust database, and
/// its agent socket, which is a symlink to gpg-agent's restricted socket, the
/// only one the profile lets a session reach. False when there is no
/// `~/.gnupg`, so nothing to stand in for.
#[cfg(target_os = "macos")]
fn gpg_home(home: &Path, dir: &Path) -> io::Result<bool> {
    use std::{
        fs,
        os::unix::fs::{DirBuilderExt, symlink},
    };

    let gnupg = home.join(".gnupg");
    if !gnupg.is_dir() {
        return Ok(false);
    }
    let _ = fs::remove_dir_all(dir);
    fs::DirBuilder::new().mode(0o700).create(dir)?;
    for name in ["pubring.kbx", "gpg.conf"] {
        if gnupg.join(name).exists() {
            symlink(gnupg.join(name), dir.join(name))?;
        }
    }
    // A copy, not a link: gpg opens the trust database read-write even to list
    // keys or pick the default one, and dies on the sandbox's EPERM, where it
    // would fall back to read-only on EACCES. Changes stay in this session.
    if gnupg.join("trustdb.gpg").exists() {
        fs::copy(gnupg.join("trustdb.gpg"), dir.join("trustdb.gpg"))?;
    }
    symlink(gnupg.join("S.gpg-agent.extra"), dir.join("S.gpg-agent"))?;
    Ok(true)
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    use std::fs;

    /// The name is resolved the way `Command` resolves it, so a symlink chain
    /// and a shim under another name both land on the agent they really are.
    #[test]
    fn agent_of_follows_path_and_symlinks() {
        use std::os::unix::fs::symlink;

        let root = env::temp_dir().join(format!("nd7-agent-of-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let bin = root.join("bin");
        fs::create_dir_all(&bin).unwrap();
        fs::create_dir_all(root.join("releases/1.2.3/bin")).unwrap();
        fs::write(root.join("releases/1.2.3/bin/codex"), "").unwrap();
        fs::write(bin.join("claude"), "").unwrap();
        // As codex is installed: bin/codex -> current/bin/codex -> releases/…
        symlink(root.join("releases/1.2.3"), root.join("current")).unwrap();
        symlink(root.join("current/bin/codex"), bin.join("codex")).unwrap();
        symlink(bin.join("claude"), bin.join("my-agent")).unwrap();

        // SAFETY: the one test in this binary that touches the environment.
        unsafe { env::set_var("PATH", &bin) };

        assert_eq!(agent_config::agent_of("codex"), Some(Agent::Codex));
        assert_eq!(agent_config::agent_of("my-agent"), Some(Agent::Claude));
        assert_eq!(
            agent_config::agent_of(bin.join("codex").to_str().unwrap()),
            Some(Agent::Codex)
        );
        assert_eq!(agent_config::agent_of("zsh"), None);
        // Nothing to resolve: the name as given is all there is.
        assert_eq!(
            agent_config::agent_of("/nowhere/claude"),
            Some(Agent::Claude)
        );

        fs::remove_dir_all(&root).unwrap();
    }

    /// Both agents' flags carry the hook only while it is not in their own
    /// configuration; what makes them work with the floor stays either way.
    #[test]
    fn flags_leave_out_a_hook_the_agent_already_has() {
        let home = env::temp_dir().join(format!("nd7-flags-{}", std::process::id()));
        let _ = fs::remove_dir_all(&home);
        fs::create_dir_all(&home).unwrap();
        let nd7 = home.join("nd7");

        let claude = agent_config::claude_flags(&home, &nd7);
        assert!(claude.join(" ").contains("hook-prefix"));
        assert!(claude.contains(&"--append-system-prompt".to_owned()));
        let codex = agent_config::codex_flags(&home, &nd7);
        assert!(codex.join(" ").contains("hook-prefix"));
        assert!(codex.contains(&"--dangerously-bypass-hook-trust".to_owned()));

        nd7_core::agent_config::install_claude(&home.join(".claude/settings.json"), &nd7).unwrap();
        nd7_core::agent_config::install_codex(&home.join(".codex/config.toml"), &nd7).unwrap();

        let claude = agent_config::claude_flags(&home, &nd7);
        assert!(!claude.join(" ").contains("hook-prefix"));
        assert!(
            claude
                .join(" ")
                .contains(r#"{"sandbox":{"enabled":false}}"#)
        );
        // Installed, and `nd7 init` wrote the approval with it: no hook on the
        // command line, and no trust bypass either.
        let codex = agent_config::codex_flags(&home, &nd7);
        assert!(!codex.join(" ").contains("hook-prefix"));
        assert!(!codex.contains(&"--dangerously-bypass-hook-trust".to_owned()));
        assert!(codex.join(" ").contains("developer_instructions="));
        assert!(codex.contains(&"danger-full-access".to_owned()));
        // The approval taken away again by hand: the bypass comes back.
        let config = home.join(".codex/config.toml");
        let edited = fs::read_to_string(&config)
            .unwrap()
            .replace("trusted_hash", "was_trusted_hash");
        fs::write(&config, edited).unwrap();
        let codex = agent_config::codex_flags(&home, &nd7);
        assert!(!codex.join(" ").contains("hook-prefix"));
        assert!(codex.contains(&"--dangerously-bypass-hook-trust".to_owned()));

        fs::remove_dir_all(&home).unwrap();
    }

    /// The stand-in links the keyring files that exist, skips the ones that do
    /// not, copies the trust database, and points the agent socket at the
    /// restricted one.
    #[test]
    fn gpg_home_links_the_keyring_and_the_restricted_socket() {
        use std::os::unix::fs::PermissionsExt;

        let root = env::temp_dir().join(format!("nd7-gpg-home-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(root.join(".gnupg")).unwrap();
        fs::write(root.join(".gnupg/pubring.kbx"), "").unwrap();
        fs::write(root.join(".gnupg/trustdb.gpg"), "trust").unwrap();
        let dir = root.join("stand-in");

        assert!(gpg_home(&root, &dir).unwrap());
        assert_eq!(
            fs::metadata(&dir).unwrap().permissions().mode() & 0o777,
            0o700
        );
        assert_eq!(
            fs::read_link(dir.join("S.gpg-agent")).unwrap(),
            root.join(".gnupg/S.gpg-agent.extra")
        );
        assert_eq!(
            fs::read_link(dir.join("pubring.kbx")).unwrap(),
            root.join(".gnupg/pubring.kbx")
        );
        let trustdb = dir.join("trustdb.gpg");
        assert!(
            fs::symlink_metadata(&trustdb)
                .unwrap()
                .file_type()
                .is_file()
        );
        assert_eq!(fs::read_to_string(&trustdb).unwrap(), "trust");
        assert!(
            !dir.join("gpg.conf").exists() && fs::symlink_metadata(dir.join("gpg.conf")).is_err()
        );

        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn gpg_home_without_gnupg_makes_nothing() {
        let root = env::temp_dir().join(format!("nd7-gpg-none-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();

        assert!(!gpg_home(&root, &root.join("stand-in")).unwrap());
        assert!(!root.join("stand-in").exists());

        fs::remove_dir_all(&root).unwrap();
    }
}
