//! nd7 core: a flight recorder for AI coding agents.
//!
//! This library holds everything the binaries share:
//!
//! - [`agent_config`]: `nd7 init`: nd7's hooks in an agent's own
//!   configuration, and the shell aliases that start it under `nd7 run`.
//! - [`hook`]: Claude Code hook payload types, the nd7 event model, and the
//!   transform between them. Pure; no I/O.
//! - [`hook_prefix`]: the `PreToolUse` reply that routes Claude Code's Bash
//!   commands through `nd7-exec`. Pure; no I/O.
//! - [`open_proxy`]: the socket `nd7 run` serves for the `open` shim, which
//!   opens a URL from outside the sandbox the shim's caller is in.
//! - [`policy`]: what a session may do, rendered as the two Seatbelt
//!   profiles that enforce it. Pure; no I/O.
//! - [`pqc`]: hybrid post-quantum (`X25519MLKEM768`) `rustls` crypto provider
//!   combining `ring` with formally verified pure-Rust `libcrux-ml-kem`.
//! - [`sandbox`]: applying a Seatbelt profile, to this process or to one it
//!   spawns. macOS only.
//! - [`session`]: the directory one `nd7 run` owns, where `nd7-exec` finds
//!   the policy it applies to each command.
//! - [`session_log`]: the append-only per-session log. The only module that knows
//!   where events live on disk.
//! - [`ship`]: `nd7 enroll` and `nd7 ship`, the machine's half of the vault
//!   protocol: the session directory, the vault's own state, and the
//!   network.
//! - [`ssh_agent`]: the ssh-agent protocol, enough of it to say in one line
//!   what each message the ssh-agent proxy carries is.
//! - [`ssh_proxy`]: the ssh-agent socket `nd7 run` hands the program, which
//!   forwards every message to the user's own agent and logs it.
//! - [`vault`]: the wire format and cryptography the machine and the vault
//!   server share. No files and no network; it reads the OS random source.

pub mod agent_config;
pub mod hook;
pub mod hook_prefix;
pub mod open_proxy;
pub mod policy;
pub mod pqc;
#[cfg(target_os = "macos")]
pub mod sandbox;
pub mod session;
pub mod session_log;
pub mod ship;
pub mod ssh_agent;
pub mod ssh_proxy;
pub mod vault;
