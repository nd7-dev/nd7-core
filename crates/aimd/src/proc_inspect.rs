//! Live foreground process & ancestor inspection for PTY-backed blocks.
//!
//! Security rule (matching Rex's `process_changed`): only `argv0` and, for
//! known interpreters (`node`, `bun`, `deno`, `python*`, `ruby`, `perl`), the
//! first non-flag script path are ever extracted. Arbitrary CLI arguments and
//! flags are never exposed because they can contain secrets or tokens.

use std::collections::BTreeMap;
use std::os::unix::io::RawFd;
use std::path::{Path, PathBuf};

use nd7_proto::layout::ProcessInfo;

/// Exact in-memory launch image of a live process captured directly from the
/// kernel (`KERN_PROCARGS2` on macOS, `/proc/<pid>` on Linux) right before an
/// in-place sandbox respawn.
///
/// Security invariant: this struct is strictly ephemeral and in-memory inside
/// `aimd` for a single respawn call; it must NEVER be serialized to snapshots,
/// logged to audit records, or exposed over RPC.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LiveProcessLaunch {
    pub pid: u32,
    pub exec_path: PathBuf,
    pub argv: Vec<String>,
    pub env: BTreeMap<String, String>,
}

/// Internal Aim/nd7 environment variables that `aimd` injects itself on every
/// spawn and must not be carried over verbatim from a captured process image.
fn is_internal_aim_env_key(key: &str) -> bool {
    matches!(
        key,
        "ND7_TOKEN"
            | "ND7_BLOCK"
            | "ND7_SERVER"
            | "ND7_RUN_DIR"
            | "ND7_SANDBOX"
            | "ND7_SESSION"
            | "ND7_WINDOW"
            | "PWD"
            | "OLDPWD"
            | "SHLVL"
            | "_"
    )
}

/// Captures the exact `(exec_path, argv, env)` of a live same-UID process from
/// the kernel for in-place sandbox respawn (preserving custom binary locations,
/// wrapper env like `claudep`'s `CLAUDE_CONFIG_DIR`, `PATH`, and CLI flags).
pub fn inspect_process_launch(pid: u32) -> Option<LiveProcessLaunch> {
    if pid == 0 {
        return None;
    }
    #[cfg(target_os = "macos")]
    {
        macos::inspect_process_launch_macos(pid)
    }
    #[cfg(target_os = "linux")]
    {
        linux::inspect_process_launch_linux(pid)
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = pid;
        None
    }
}

/// Parses a macOS `KERN_PROCARGS2` buffer into `(exec_path, argv, env)`.
#[cfg_attr(not(any(target_os = "macos", test)), allow(dead_code))]
fn parse_procargs2_launch(
    pid: u32,
    buf: &[u8],
    fallback_exec_path: Option<PathBuf>,
) -> Option<LiveProcessLaunch> {
    if buf.len() < std::mem::size_of::<i32>() {
        return None;
    }
    let argc = i32::from_ne_bytes(buf[..4].try_into().ok()?);
    if argc <= 0 {
        return None;
    }
    let mut pos = 4usize;

    // 1. NUL-terminated exec_path.
    let exec_start = pos;
    while pos < buf.len() && buf[pos] != 0 {
        pos += 1;
    }
    let raw_exec = std::str::from_utf8(&buf[exec_start..pos]).ok().unwrap_or("");
    let exec_path = if !raw_exec.is_empty() && Path::new(raw_exec).is_absolute() {
        PathBuf::from(raw_exec)
    } else {
        fallback_exec_path?
    };

    // Skip trailing NUL padding after exec_path.
    while pos < buf.len() && buf[pos] == 0 {
        pos += 1;
    }

    // 2. `argc` NUL-terminated argv strings.
    let max_args = (argc as usize).min(256);
    let mut argv = Vec::with_capacity(max_args);
    for _ in 0..max_args {
        if pos >= buf.len() {
            break;
        }
        let start = pos;
        while pos < buf.len() && buf[pos] != 0 {
            pos += 1;
        }
        if let Ok(s) = std::str::from_utf8(&buf[start..pos]) {
            argv.push(s.to_owned());
        }
        if pos < buf.len() {
            pos += 1;
        }
    }

    // Skip any alignment NULs between argv and envp.
    while pos < buf.len() && buf[pos] == 0 {
        pos += 1;
    }

    // 3. NUL-terminated `KEY=VALUE` environment strings.
    let mut env = BTreeMap::new();
    let mut env_count = 0usize;
    while pos < buf.len() && env_count < 1024 {
        if buf[pos] == 0 {
            break;
        }
        let start = pos;
        while pos < buf.len() && buf[pos] != 0 {
            pos += 1;
        }
        if let Ok(entry) = std::str::from_utf8(&buf[start..pos])
            && let Some((k, v)) = entry.split_once('=')
            && !k.is_empty()
            && !k.contains('\0')
            && !v.contains('\0')
            && !is_internal_aim_env_key(k)
        {
            env.insert(k.to_owned(), v.to_owned());
            env_count += 1;
        }
        if pos < buf.len() {
            pos += 1;
        }
    }

    Some(LiveProcessLaunch {
        pid,
        exec_path,
        argv,
        env,
    })
}

/// Snapshot of a block's live foreground process and ancestors up to and
/// including the block's root process (so root coding agents keep their
/// identity even while child MCP servers or subprocesses are at the leaf).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ForegroundSnapshot {
    pub generation: u64,
    pub foreground: Option<ProcessInfo>,
    pub ancestors: Vec<ProcessInfo>,
}

impl ForegroundSnapshot {
    /// Returns `true` when the meaningful process state changed compared to `other`.
    pub fn differs_from(&self, other: &Self) -> bool {
        self.foreground != other.foreground || self.ancestors != other.ancestors
    }
}

/// Per-tick reusable process inspection context.
///
/// On Linux this captures a single `/proc` scan per polling tick so polling
/// `N` blocks performs `O(1)` `/proc` directory scans instead of `O(N)`.
/// On macOS this is zero-sized.
pub struct ProcPollContext {
    #[cfg(target_os = "linux")]
    table: linux::ProcTable,
}

impl ProcPollContext {
    pub fn new() -> Self {
        Self {
            #[cfg(target_os = "linux")]
            table: linux::ProcTable::scan(),
        }
    }
}

impl Default for ProcPollContext {
    fn default() -> Self {
        Self::new()
    }
}

/// Inspects the live foreground process group of `master_fd` and walks its
/// ancestors up to and including `root_pid`.
pub fn inspect_foreground(
    master_fd: RawFd,
    root_pid: u32,
) -> (Option<ProcessInfo>, Vec<ProcessInfo>) {
    #[cfg(target_os = "macos")]
    {
        macos::inspect_foreground_macos(master_fd, root_pid)
    }
    #[cfg(target_os = "linux")]
    {
        linux::inspect_foreground_linux(master_fd, root_pid, None)
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = (master_fd, root_pid);
        (None, Vec::new())
    }
}

/// Inspects the live foreground process group using a shared per-tick [`ProcPollContext`].
pub fn inspect_foreground_with_ctx(
    master_fd: RawFd,
    root_pid: u32,
    ctx: &ProcPollContext,
) -> (Option<ProcessInfo>, Vec<ProcessInfo>) {
    #[cfg(target_os = "macos")]
    {
        let _ = ctx;
        macos::inspect_foreground_macos(master_fd, root_pid)
    }
    #[cfg(target_os = "linux")]
    {
        linux::inspect_foreground_linux(master_fd, root_pid, Some(&ctx.table))
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = (master_fd, root_pid, ctx);
        (None, Vec::new())
    }
}

/// Parses `(ppid, pgrp)` from a Linux `/proc/<pid>/stat` line.
///
/// Format: `<pid> (<comm>) <state> <ppid> <pgrp> ...` where `<comm>` may contain
/// spaces and parentheses, so we locate the LAST `')'`.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
fn parse_linux_stat_ppid_pgrp(stat: &str) -> Option<(u32, u32)> {
    let close = stat.rfind(')')?;
    let rest = stat.get(close + 1..)?.trim_start();
    let mut fields = rest.split_whitespace();
    let _state = fields.next()?;
    let ppid = fields.next()?.parse::<u32>().ok()?;
    let pgrp = fields.next()?.parse::<u32>().ok()?;
    Some((ppid, pgrp))
}

fn is_interpreter_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    matches!(
        lower.as_str(),
        "node" | "nodejs" | "bun" | "deno" | "python" | "python3" | "ruby" | "perl"
    ) || lower.starts_with("python3.")
}

/// Safely extracts `(argv0, optional_script)` from a NUL-separated `KERN_PROCARGS2`
/// or `/proc/<pid>/cmdline` argument slice without ever exposing arbitrary flags
/// or secret arguments.
pub fn extract_safe_argv0_and_script(
    exec_name: &str,
    args: &[&str],
) -> (Option<String>, Option<String>) {
    let argv0 = args
        .first()
        .filter(|s| !s.is_empty())
        .map(|s| truncate_utf8(s, 256));

    let script = if is_interpreter_name(exec_name) {
        extract_interpreter_script(args.get(1..).unwrap_or(&[]))
    } else {
        None
    };

    (argv0, script)
}

pub fn extract_interpreter_script(rest: &[&str]) -> Option<String> {
    let mut skip_next = false;
    for arg in rest {
        if skip_next {
            skip_next = false;
            continue;
        }
        if arg.is_empty() {
            continue;
        }
        if *arg == "--" {
            continue;
        }
        if arg.starts_with('-') {
            // Inline execution flags (`python -c`, `node -e/-p/--eval/--print`,
            // `python -m`): there is no script file, and any subsequent
            // positional args are script data that may contain secrets.
            if matches!(*arg, "-c" | "-e" | "-p" | "-m" | "--eval" | "--print")
                || arg.starts_with("--eval=")
                || arg.starts_with("--print=")
            {
                return None;
            }
            // Common interpreter flags that take a parameter value before the
            // actual script path (e.g. `node -r mod`, `node --require mod`).
            // Skip their value so we don't mistake it for a script path.
            if matches!(
                *arg,
                "-r" | "-W"
                    | "-X"
                    | "--require"
                    | "--import"
                    | "--loader"
                    | "--conditions"
                    | "--env-file"
            ) {
                skip_next = true;
            }
            continue;
        }
        // Only treat the first non-flag argument as a script if it looks like a
        // filesystem path or script filename (never arbitrary key=value tokens).
        if !arg.contains('=') {
            return Some(truncate_utf8(arg, 512));
        }
        return None;
    }
    None
}

fn truncate_utf8(s: &str, max_bytes: usize) -> String {
    if s.len() <= max_bytes {
        return s.to_owned();
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    s[..end].to_owned()
}

fn basename(path: &str) -> Option<&str> {
    Path::new(path).file_name().and_then(|s| s.to_str())
}

#[cfg(target_os = "macos")]
mod macos {
    use super::*;
    use std::ffi::CStr;

    pub fn inspect_foreground_macos(
        master_fd: RawFd,
        root_pid: u32,
    ) -> (Option<ProcessInfo>, Vec<ProcessInfo>) {
        if master_fd < 0 || root_pid == 0 {
            return (None, Vec::new());
        }

        let pgrp = unsafe { libc::tcgetpgrp(master_fd) };
        let (fg_pid, pgrp_members) = if pgrp > 0 {
            let members = list_pgrp_pids(pgrp as u32);
            let fg = pick_foreground_pid_from_members(pgrp as u32, &members).unwrap_or(pgrp as u32);
            (fg, members)
        } else {
            (root_pid, Vec::new())
        };

        let Some((foreground, mut cur_ppid)) = inspect_pid_with_ppid(fg_pid) else {
            return (None, Vec::new());
        };

        let mut ancestors = Vec::new();
        let mut visited = vec![fg_pid];
        let mut reached_root = fg_pid == root_pid;
        if !reached_root {
            for _ in 0..16 {
                if cur_ppid <= 1 || visited.contains(&cur_ppid) {
                    break;
                }
                let is_root = cur_ppid == root_pid;
                visited.push(cur_ppid);
                let Some((info, next_ppid)) = inspect_pid_with_ppid(cur_ppid) else {
                    break;
                };
                ancestors.push(info);
                if is_root {
                    reached_root = true;
                    break;
                }
                cur_ppid = next_ppid;
            }
        }

        // If `fg_pid` was reparented (e.g. an MCP server like `playwright-mcp`
        // or `mcp-grafana` whose `npx`/`sh` launcher exited, leaving `ppid == 1`
        // while staying in the foreground process group), also inspect sibling
        // members of `pgrp` and `root_pid` so the owning coding agent is never
        // lost from `ancestors`.
        if fg_pid != root_pid {
            let mut extras = pgrp_members;
            extras.sort_unstable();
            let mut inspected = 0usize;
            for pid in extras {
                if inspected >= 8 {
                    break;
                }
                if pid <= 1 || visited.contains(&pid) {
                    continue;
                }
                visited.push(pid);
                if let Some((info, _)) = inspect_pid_with_ppid(pid) {
                    ancestors.push(info);
                    inspected += 1;
                }
            }
            if !reached_root && root_pid > 1 && !visited.contains(&root_pid) {
                visited.push(root_pid);
                if let Some((info, _)) = inspect_pid_with_ppid(root_pid) {
                    ancestors.push(info);
                }
            }
        }

        (Some(foreground), ancestors)
    }

    /// macOS `<sys/proc_info.h>` constant: list PIDs belonging to a process group.
    const PROC_PGRP_ONLY: u32 = 2;

    fn list_pgrp_pids(pgrp: u32) -> Vec<u32> {
        let mut pids = vec![0i32; 64];
        let buf_bytes = (pids.len() * std::mem::size_of::<i32>()) as libc::c_int;
        let rc = unsafe {
            libc::proc_listpids(PROC_PGRP_ONLY, pgrp, pids.as_mut_ptr().cast(), buf_bytes)
        };
        if rc <= 0 {
            return Vec::new();
        }
        let count = ((rc as usize) / std::mem::size_of::<i32>()).min(pids.len());
        pids[..count]
            .iter()
            .copied()
            .filter(|&p| p > 0)
            .map(|p| p as u32)
            .collect()
    }

    fn pick_foreground_pid_from_members(pgrp: u32, live: &[u32]) -> Option<u32> {
        if live.is_empty() {
            return Some(pgrp);
        }
        if live.len() == 1 {
            return Some(live[0]);
        }

        // Prefer a leaf process in the foreground process group (one that is not
        // the parent of another process in the same pgrp), falling back to pgrp.
        let mut parents = Vec::with_capacity(live.len());
        for &pid in live {
            if let Some(ppid) = bsd_ppid(pid) {
                parents.push(ppid);
            }
        }
        let leaf = live
            .iter()
            .copied()
            .filter(|pid| !parents.contains(pid))
            .max();
        leaf.or(Some(pgrp))
    }

    fn bsd_info(pid: u32) -> Option<libc::proc_bsdinfo> {
        let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
        let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
        let rc = unsafe {
            libc::proc_pidinfo(
                pid as libc::c_int,
                libc::PROC_PIDTBSDINFO,
                0,
                (&mut info as *mut libc::proc_bsdinfo).cast(),
                size,
            )
        };
        if rc == size { Some(info) } else { None }
    }

    fn bsd_ppid(pid: u32) -> Option<u32> {
        bsd_info(pid).map(|i| i.pbi_ppid)
    }

    fn proc_path(pid: u32) -> Option<String> {
        let mut buf = vec![0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
        let rc = unsafe {
            libc::proc_pidpath(
                pid as libc::c_int,
                buf.as_mut_ptr().cast(),
                buf.len() as u32,
            )
        };
        if rc <= 0 {
            return None;
        }
        let len = (rc as usize).min(buf.len());
        let slice = &buf[..len];
        String::from_utf8(slice.to_vec())
            .ok()
            .filter(|s| !s.is_empty())
    }

    fn proc_cwd(pid: u32) -> Option<String> {
        let mut vnode: libc::proc_vnodepathinfo = unsafe { std::mem::zeroed() };
        let size = std::mem::size_of::<libc::proc_vnodepathinfo>() as libc::c_int;
        let rc = unsafe {
            libc::proc_pidinfo(
                pid as libc::c_int,
                libc::PROC_PIDVNODEPATHINFO,
                0,
                (&mut vnode as *mut libc::proc_vnodepathinfo).cast(),
                size,
            )
        };
        if rc != size {
            return None;
        }
        let bytes: &[u8] = unsafe {
            std::slice::from_raw_parts(
                vnode.pvi_cdir.vip_path.as_ptr().cast::<u8>(),
                std::mem::size_of_val(&vnode.pvi_cdir.vip_path),
            )
        };
        let cstr = CStr::from_bytes_until_nul(bytes).ok()?;
        cstr.to_str()
            .ok()
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
    }

    /// Reads `KERN_PROCARGS2` for `pid` and returns only `(argv0, interpreter_script)`.
    fn proc_safe_argv(pid: u32, exec_name: &str) -> (Option<String>, Option<String>) {
        let mut mib = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid as libc::c_int];
        let mut size: libc::size_t = 0;
        let rc = unsafe {
            libc::sysctl(
                mib.as_mut_ptr(),
                3,
                std::ptr::null_mut(),
                &mut size,
                std::ptr::null_mut(),
                0,
            )
        };
        if rc != 0 || size < std::mem::size_of::<i32>() {
            return (None, None);
        }
        // Cap allocation to keep inspection bounded even for huge environments.
        let cap = size.min(64 * 1024);
        let mut buf = vec![0u8; cap];
        let mut actual = cap;
        let rc = unsafe {
            libc::sysctl(
                mib.as_mut_ptr(),
                3,
                buf.as_mut_ptr().cast(),
                &mut actual,
                std::ptr::null_mut(),
                0,
            )
        };
        if rc != 0 || actual < std::mem::size_of::<i32>() {
            return (None, None);
        }
        let argc = i32::from_ne_bytes(buf[..4].try_into().unwrap_or([0; 4]));
        if argc <= 0 {
            return (None, None);
        }
        let mut pos = 4usize;
        // Skip exec_path (NUL-terminated).
        while pos < actual && buf[pos] != 0 {
            pos += 1;
        }
        // Skip trailing NUL padding after exec_path.
        while pos < actual && buf[pos] == 0 {
            pos += 1;
        }
        let max_args = (argc as usize).min(16);
        let mut args = Vec::with_capacity(max_args);
        for _ in 0..max_args {
            if pos >= actual {
                break;
            }
            let start = pos;
            while pos < actual && buf[pos] != 0 {
                pos += 1;
            }
            if let Ok(s) = std::str::from_utf8(&buf[start..pos]) {
                args.push(s);
            }
            pos += 1;
        }
        extract_safe_argv0_and_script(exec_name, &args)
    }

    pub fn inspect_process_launch_macos(pid: u32) -> Option<LiveProcessLaunch> {
        let mut mib = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid as libc::c_int];
        let mut size: libc::size_t = 0;
        let rc = unsafe {
            libc::sysctl(
                mib.as_mut_ptr(),
                3,
                std::ptr::null_mut(),
                &mut size,
                std::ptr::null_mut(),
                0,
            )
        };
        if rc != 0 || size < std::mem::size_of::<i32>() {
            return None;
        }
        let cap = size.min(256 * 1024);
        let mut buf = vec![0u8; cap];
        let mut actual = cap;
        let rc = unsafe {
            libc::sysctl(
                mib.as_mut_ptr(),
                3,
                buf.as_mut_ptr().cast(),
                &mut actual,
                std::ptr::null_mut(),
                0,
            )
        };
        if rc != 0 || actual < std::mem::size_of::<i32>() {
            return None;
        }
        let fallback = proc_path(pid).map(PathBuf::from);
        parse_procargs2_launch(pid, &buf[..actual], fallback)
    }

    pub fn inspect_pid_with_ppid(pid: u32) -> Option<(ProcessInfo, u32)> {
        let bsd = bsd_info(pid)?;
        let path = proc_path(pid);
        let comm_bytes: &[u8] = unsafe {
            std::slice::from_raw_parts(
                bsd.pbi_comm.as_ptr().cast::<u8>(),
                std::mem::size_of_val(&bsd.pbi_comm),
            )
        };
        let comm = CStr::from_bytes_until_nul(comm_bytes)
            .ok()
            .and_then(|c| c.to_str().ok())
            .unwrap_or("")
            .to_owned();
        let name = path
            .as_deref()
            .and_then(basename)
            .map(str::to_owned)
            .filter(|s| !s.is_empty())
            .unwrap_or(comm);
        if name.is_empty() {
            return None;
        }

        let (argv0, script) = proc_safe_argv(pid, &name);
        let invoked_path = argv0.as_deref().and_then(|a0| {
            if a0.starts_with('/') && path.as_deref() != Some(a0) {
                Some(a0.to_owned())
            } else {
                None
            }
        });
        let cwd = proc_cwd(pid);
        let sandboxed = nd7_core::sandbox::is_pid_confined(pid);

        Some((
            ProcessInfo {
                pid,
                name,
                path,
                invoked_path,
                argv0,
                script,
                cwd,
                sandboxed,
            },
            bsd.pbi_ppid,
        ))
    }
}

#[cfg(target_os = "linux")]
mod linux {
    use super::*;
    use std::{
        collections::HashMap,
        fs::{self, File},
        io::Read,
    };

    const MAX_PROC_CMDLINE_BYTES: u64 = 64 * 1024;

    /// Single-tick snapshot of Linux `/proc` process-group membership (`pgrp -> [(pid, ppid)]`).
    pub struct ProcTable {
        by_pgrp: HashMap<u32, Vec<(u32, u32)>>,
    }

    impl ProcTable {
        pub fn scan() -> Self {
            let mut by_pgrp: HashMap<u32, Vec<(u32, u32)>> = HashMap::new();
            let Ok(entries) = fs::read_dir("/proc") else {
                return Self { by_pgrp };
            };
            for entry in entries.flatten() {
                let Ok(name) = entry.file_name().into_string() else {
                    continue;
                };
                let Ok(pid) = name.parse::<u32>() else {
                    continue;
                };
                let Ok(stat) = fs::read_to_string(format!("/proc/{pid}/stat")) else {
                    continue;
                };
                let Some((ppid, pgrp)) = parse_linux_stat_ppid_pgrp(&stat) else {
                    continue;
                };
                by_pgrp.entry(pgrp).or_default().push((pid, ppid));
            }
            Self { by_pgrp }
        }

        fn pick_foreground_pid(&self, target_pgrp: u32) -> Option<u32> {
            let members = self.by_pgrp.get(&target_pgrp)?;
            if members.is_empty() {
                return Some(target_pgrp);
            }
            if members.len() == 1 {
                return Some(members[0].0);
            }
            let parents: Vec<u32> = members.iter().map(|&(_, ppid)| ppid).collect();
            members
                .iter()
                .map(|&(pid, _)| pid)
                .filter(|pid| !parents.contains(pid))
                .max()
                .or(Some(target_pgrp))
        }
    }

    pub fn inspect_foreground_linux(
        master_fd: RawFd,
        root_pid: u32,
        table: Option<&ProcTable>,
    ) -> (Option<ProcessInfo>, Vec<ProcessInfo>) {
        if master_fd < 0 || root_pid == 0 {
            return (None, Vec::new());
        }

        let pgrp = unsafe { libc::tcgetpgrp(master_fd) };
        let (fg_pid, pgrp_members) = if pgrp > 0 {
            let owned_table;
            let t = match table {
                Some(existing) => existing,
                None => {
                    owned_table = ProcTable::scan();
                    &owned_table
                }
            };
            let members: Vec<u32> = t
                .by_pgrp
                .get(&(pgrp as u32))
                .map(|m| m.iter().map(|&(pid, _)| pid).collect())
                .unwrap_or_default();
            let fg = t.pick_foreground_pid(pgrp as u32).unwrap_or(pgrp as u32);
            (fg, members)
        } else {
            (root_pid, Vec::new())
        };

        let Some((foreground, mut cur_ppid)) = inspect_pid_with_ppid(fg_pid) else {
            return (None, Vec::new());
        };

        let mut ancestors = Vec::new();
        let mut visited = vec![fg_pid];
        let mut reached_root = fg_pid == root_pid;
        if !reached_root {
            for _ in 0..16 {
                if cur_ppid <= 1 || visited.contains(&cur_ppid) {
                    break;
                }
                let is_root = cur_ppid == root_pid;
                visited.push(cur_ppid);
                let Some((info, next_ppid)) = inspect_pid_with_ppid(cur_ppid) else {
                    break;
                };
                ancestors.push(info);
                if is_root {
                    reached_root = true;
                    break;
                }
                cur_ppid = next_ppid;
            }
        }

        if fg_pid != root_pid {
            let mut extras = pgrp_members;
            extras.sort_unstable();
            let mut inspected = 0usize;
            for pid in extras {
                if inspected >= 8 {
                    break;
                }
                if pid <= 1 || visited.contains(&pid) {
                    continue;
                }
                visited.push(pid);
                if let Some((info, _)) = inspect_pid_with_ppid(pid) {
                    ancestors.push(info);
                    inspected += 1;
                }
            }
            if !reached_root && root_pid > 1 && !visited.contains(&root_pid) {
                visited.push(root_pid);
                if let Some((info, _)) = inspect_pid_with_ppid(root_pid) {
                    ancestors.push(info);
                }
            }
        }

        (Some(foreground), ancestors)
    }

    pub fn inspect_process_launch_linux(pid: u32) -> Option<LiveProcessLaunch> {
        let exec_path = fs::read_link(format!("/proc/{pid}/exe")).ok()?;
        if !exec_path.is_absolute() {
            return None;
        }
        let cmdline = fs::read(format!("/proc/{pid}/cmdline")).ok()?;
        let argv: Vec<String> = cmdline
            .split(|&b| b == 0)
            .filter(|s| !s.is_empty())
            .take(256)
            .filter_map(|s| std::str::from_utf8(s).ok().map(str::to_owned))
            .collect();

        let mut env = BTreeMap::new();
        if let Ok(raw_env) = fs::read(format!("/proc/{pid}/environ")) {
            for entry in raw_env.split(|&b| b == 0).take(1024) {
                if let Ok(s) = std::str::from_utf8(entry)
                    && let Some((k, v)) = s.split_once('=')
                    && !k.is_empty()
                    && !is_internal_aim_env_key(k)
                {
                    env.insert(k.to_owned(), v.to_owned());
                }
            }
        }
        Some(LiveProcessLaunch {
            pid,
            exec_path,
            argv,
            env,
        })
    }

    pub fn inspect_pid_with_ppid(pid: u32) -> Option<(ProcessInfo, u32)> {
        let stat = fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
        let (ppid, _pgrp) = parse_linux_stat_ppid_pgrp(&stat)?;

        let comm = fs::read_to_string(format!("/proc/{pid}/comm"))
            .ok()
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty());

        let exe_path = fs::read_link(format!("/proc/{pid}/exe"))
            .ok()
            .map(|p| p.to_string_lossy().into_owned())
            .filter(|s| !s.is_empty());

        let cwd = fs::read_link(format!("/proc/{pid}/cwd"))
            .ok()
            .map(|p| p.to_string_lossy().into_owned())
            .filter(|s| !s.is_empty());

        let name = exe_path
            .as_deref()
            .and_then(basename)
            .map(|s| s.to_owned())
            .or(comm)
            .unwrap_or_else(|| format!("pid:{pid}"));

        let (argv0, script) = read_safe_cmdline(pid, &name);

        Some((
            ProcessInfo {
                pid,
                name: truncate_utf8(&name, 128),
                path: exe_path.map(|p| truncate_utf8(&p, 1024)),
                invoked_path: None,
                argv0,
                script,
                cwd: cwd.map(|c| truncate_utf8(&c, 1024)),
                sandboxed: false,
            },
            ppid,
        ))
    }

    fn read_safe_cmdline(pid: u32, exec_name: &str) -> (Option<String>, Option<String>) {
        let Ok(file) = File::open(format!("/proc/{pid}/cmdline")) else {
            return (None, None);
        };
        let mut bytes = Vec::new();
        if file.take(MAX_PROC_CMDLINE_BYTES).read_to_end(&mut bytes).is_err() || bytes.is_empty() {
            return (None, None);
        }
        let args: Vec<&str> = bytes
            .split(|&b| b == 0)
            .filter(|s| !s.is_empty())
            .filter_map(|s| std::str::from_utf8(s).ok())
            .collect();
        extract_safe_argv0_and_script(exec_name, &args)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extracts_interpreter_script_without_leaking_flags_or_secrets() {
        let (argv0, script) = extract_safe_argv0_and_script(
            "node",
            &[
                "node",
                "--max-old-space-size=4096",
                "-r",
                "dotenv/config",
                "/opt/homebrew/bin/claude",
                "--api-key",
                "sk-secret-1234",
            ],
        );
        assert_eq!(argv0.as_deref(), Some("node"));
        assert_eq!(script.as_deref(), Some("/opt/homebrew/bin/claude"));

        // Inline execution flags (-c/-e/-p/-m/--eval/--print) must return None
        // immediately so trailing positional args (potentially secrets) are never leaked.
        for flag in [
            "-c",
            "-e",
            "-p",
            "-m",
            "--eval",
            "--print",
            "--eval=console.log(1)",
            "--print=1+1",
        ] {
            let (argv0, script) = extract_safe_argv0_and_script(
                "python3",
                &["python3", flag, "code", "SECRET_TOKEN_LEAK"],
            );
            assert_eq!(argv0.as_deref(), Some("python3"));
            assert_eq!(
                script, None,
                "inline flag {flag} must never leak trailing positional args"
            );
        }

        // Non-interpreters never expose script/arguments beyond argv0.
        let (argv0_curl, script_curl) = extract_safe_argv0_and_script(
            "curl",
            &[
                "curl",
                "-H",
                "Authorization: Bearer SECRET",
                "https://example.com",
            ],
        );
        assert_eq!(argv0_curl.as_deref(), Some("curl"));
        assert_eq!(script_curl, None);
    }

    #[test]
    fn parses_linux_proc_stat_with_parens_and_spaces() {
        assert_eq!(
            parse_linux_stat_ppid_pgrp("42 (Web Content (1)) S 12 42 12 0 -1 4194304"),
            Some((12, 42))
        );
        assert_eq!(
            parse_linux_stat_ppid_pgrp("100 (zsh) S 99 100 99"),
            Some((99, 100))
        );
        assert_eq!(parse_linux_stat_ppid_pgrp("malformed"), None);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn inspects_current_process_on_macos() {
        let pid = std::process::id();
        let (info, ppid) = macos::inspect_pid_with_ppid(pid).expect("inspect self");
        assert_eq!(info.pid, pid);
        assert!(!info.name.is_empty());
        assert!(info.path.is_some());
        assert!(info.cwd.is_some());
        assert!(ppid > 0);

        let launch = inspect_process_launch(pid).expect("inspect self launch");
        assert_eq!(launch.pid, pid);
        assert!(launch.exec_path.is_absolute());
        assert!(!launch.argv.is_empty());
        assert!(launch.env.contains_key("PATH"));
        assert!(!launch.env.contains_key("ND7_TOKEN"));
    }

    #[test]
    fn parse_procargs2_launch_captures_exec_argv_and_env_while_stripping_internal_nd7_keys() {
        let mut buf = Vec::new();
        buf.extend_from_slice(&3i32.to_ne_bytes());
        buf.extend_from_slice(b"/Users/me/.local/share/claude/versions/2.1.351\0\0\0");
        buf.extend_from_slice(b"claude\0--model\0opus\0");
        buf.extend_from_slice(b"\0");
        buf.extend_from_slice(b"CLAUDE_CONFIG_DIR=/Users/me/.claude-p\0");
        buf.extend_from_slice(b"PATH=/opt/homebrew/bin:/usr/bin\0");
        buf.extend_from_slice(b"ND7_TOKEN=secret-do-not-copy\0");
        buf.extend_from_slice(b"ND7_BLOCK=block:old\0");
        buf.extend_from_slice(b"\0");

        let parsed = parse_procargs2_launch(42, &buf, None).expect("parsed");
        assert_eq!(parsed.pid, 42);
        assert_eq!(
            parsed.exec_path,
            PathBuf::from("/Users/me/.local/share/claude/versions/2.1.351")
        );
        assert_eq!(parsed.argv, vec!["claude", "--model", "opus"]);
        assert_eq!(
            parsed.env.get("CLAUDE_CONFIG_DIR").map(String::as_str),
            Some("/Users/me/.claude-p")
        );
        assert_eq!(
            parsed.env.get("PATH").map(String::as_str),
            Some("/opt/homebrew/bin:/usr/bin")
        );
        assert!(!parsed.env.contains_key("ND7_TOKEN"));
        assert!(!parsed.env.contains_key("ND7_BLOCK"));
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn inspects_current_process_on_linux() {
        let pid = std::process::id();
        let (info, ppid) = linux::inspect_pid_with_ppid(pid).expect("inspect self");
        assert_eq!(info.pid, pid);
        assert!(!info.name.is_empty());
        assert!(info.cwd.is_some());
        assert!(!info.sandboxed);
        assert!(ppid > 0);
    }
}
