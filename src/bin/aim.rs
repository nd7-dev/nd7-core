//! `aim`: the Aim terminal multiplexer & workspace CLI.
//!
//! Controls sessions, windows, blocks (panes), live events, permissions, and the
//! background `aimd` daemon. Sandbox & audit log commands live on `nd7`.

#[path = "nd7_cli/mod.rs"]
#[allow(dead_code)]
mod mux;

use std::{env, process::ExitCode};

const USAGE: &str = "usage: aim [@HOST | --host HOST] <command>

remote targeting:
  @<host> | --host <host>    route any command to a remote aimd via Aim Roam (QUIC / SSH-Mux)
  @all | @tag:<tag>          instant fleet-wide Shadow Cache query (works offline: `aim @all ls`)
  host <ls|add|rm|connect|disconnect|probe|doctor|install|upgrade|revoke-all>  manage remote hosts
  attach [TARGET]            interactively attach to a local or remote block (Ctrl-] detaches)

multiplexer commands:
  new [LABEL] [-- CMD]       create a new session
  ls [-s S] [-q] [--short]   list sessions (or blocks in a session)
  spawn [OPTS] -- CMD        spawn a command in a new window or split (--split, --wait)
  split [OPTS] [-- CMD]      split a block (--split right|left|down|up, --ratio, --wait)
  focus <TARGET|DIR>         focus a block by target or direction (left|right|up|down)
  zoom [BLOCK] [--on|--off]  toggle, enable, or disable zoom on a block
  resize [TARGET] [OPTS]     resize a block's enclosing split (--ratio R | --delta D)
  swap <A> [B]               swap two blocks in the same window
  send [--submit] [TEXT]     send text (and optional Enter atomically) to a block
  send-key KEY...            send named terminal keys to a block
  capture [OPTS]             capture a block's scrollback and screen (--format text|vt|unwrapped, --trim)
  upload [OPTS] FILE...      upload local file(s) to the target host's staging dir (--paste)
  wait [--for DUR] [TARGET]  wait for a block to exit and return its exit code
  kill SESSION...            destroy one or more sessions (resolves all targets first)
  events [-s S] [--all]      stream monotonic server events (--json emits flushed NDJSON)
  session <new|ls|inspect|rename|kill>  manage sessions
  window <new|ls|inspect|rename|close>  manage windows (tabs)
  block <ls|inspect|rename|status|respawn|close|label> manage blocks (panes)
  grant <add|remove|list>    manage cross-block capability grants (owner only)
  approvals [--all|--watch]  list or stream pending permission requests
  approve <req-id> [OPTS]    approve a pending permission request (--once|--ttl|--session)
  deny <req-id> [OPTS]       deny a pending permission request
  api <list|describe|call>   inspect schemas from help.all or invoke any RPC method
  skill <show|setup|status|remove>  manage Aim agent skill stubs for coding agents
  server <start|stop|status> manage the background aimd daemon
  doctor [--json] [--strict] check aimd, sockets, sandbox, CLI PATH, config, and agent wiring";

fn main() -> ExitCode {
    let raw_args: Vec<String> = env::args().skip(1).collect();
    let (host, rest) = match mux::remote_cli::parse_global_host_args(raw_args) {
        Ok(parsed) => parsed,
        Err(msg) => {
            eprintln!("aim: {msg}\n{USAGE}");
            return ExitCode::from(2);
        }
    };
    mux::remote_cli::set_active_host(host);
    let mut args = rest.into_iter();

    match args.next().as_deref() {
        Some("host") => mux::remote_cli::cmd_host(args),
        Some("attach") => mux::remote_cli::cmd_attach(args),
        Some("new") => mux::cmd_new(args),
        Some("ls") => mux::cmd_ls(args),
        Some("spawn") => mux::cmd_spawn_or_split(false, args),
        Some("split") => mux::cmd_spawn_or_split(true, args),
        Some("focus") => mux::cmd_focus(args),
        Some("zoom") => mux::cmd_zoom(args),
        Some("resize") => mux::cmd_resize(args),
        Some("swap") => mux::cmd_swap(args),
        Some("send") => mux::cmd_send(args),
        Some("send-key") => mux::cmd_send_key(args),
        Some("capture") => mux::cmd_capture(args),
        Some("upload") => mux::cmd_upload(args),
        Some("wait") => mux::cmd_wait(args),
        Some("kill") => mux::cmd_kill(args),
        Some("events") => mux::cmd_events(args),
        Some("session") => mux::cmd_session(args),
        Some("window") => mux::cmd_window(args),
        Some("block") => mux::cmd_block(args),
        Some("grant") => mux::cmd_grant(args),
        Some("approvals") => mux::cmd_approvals(args),
        Some("approve") => mux::cmd_approve(args),
        Some("deny") => mux::cmd_deny(args),
        Some("api") => mux::cmd_api(args),
        Some("skill") => mux::skill::cmd_skill(args),
        Some("server") => mux::cmd_server(args),
        Some("doctor") => mux::doctor::cmd_doctor(args),
        Some("-V" | "--version") => {
            println!("aim {}", env!("CARGO_PKG_VERSION"));
            ExitCode::SUCCESS
        }
        Some("-h" | "--help") => {
            println!("{USAGE}");
            ExitCode::SUCCESS
        }
        Some(other) => {
            eprintln!("aim: unknown command `{other}`\n{USAGE}");
            ExitCode::from(2)
        }
        None => {
            eprintln!("{USAGE}");
            ExitCode::from(2)
        }
    }
}
