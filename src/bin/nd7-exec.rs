//! `nd7-exec`: the one program the outer Seatbelt profile lets out of the
//! sandbox. It applies the current session or block policy (or an atomically
//! claimed single-use F6 `once` grant) to itself and becomes the shell that
//! runs the command.

use std::process::ExitCode;

#[cfg(target_os = "macos")]
use std::{
    env::{self, args},
    ffi::{c_char, c_int, c_void},
    fs::{self, OpenOptions},
    os::unix::{
        fs::{FileTypeExt, MetadataExt},
        io::AsRawFd,
        net::UnixStream,
        process::CommandExt,
    },
    path::{Path, PathBuf},
    process::Command,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

#[cfg(target_os = "macos")]
use nd7_core::{policy::OnceGrantMeta, sandbox};
#[cfg(target_os = "macos")]
use nd7_proto::{
    client::ControlClient,
    id::PermissionGrantId,
    permissions::{PermissionMarkConsumedParams, PermissionMarkConsumedResult},
};

#[cfg(not(target_os = "macos"))]
fn main() -> ExitCode {
    eprintln!("nd7-exec: only supported on macOS");
    ExitCode::from(2)
}

#[cfg(target_os = "macos")]
#[link(name = "sandbox")]
unsafe extern "C" {
    fn sandbox_check(pid: libc::pid_t, operation: *const c_char, r#type: c_int, ...) -> c_int;
}

#[cfg(target_os = "macos")]
const USAGE: &str = "usage: nd7-exec -c <command>

Runs <command> with /bin/zsh -c under the nd7 policy of the session or block
this process was started in. Pass the whole command as one argument, quoted, the
way you would to `zsh -c`. Claude Code's Bash tool adds this prefix through
the hook that `nd7 run` installs; the command is otherwise denied by the
outer sandbox.

exit status: the command's; 2 for a usage error; 126 if the command was not
run: no nd7 session, no policy, the policy could not be applied, or the shell
could not be executed.";

#[cfg(target_os = "macos")]
fn main() -> ExitCode {
    match parse_args(args().skip(1)) {
        Some(cmd) => run(&cmd),
        None => {
            eprintln!("{USAGE}");
            ExitCode::from(2)
        }
    }
}

#[cfg(target_os = "macos")]
/// Exactly `-c <command>`, and nothing else.
fn parse_args(mut args: impl Iterator<Item = String>) -> Option<String> {
    match args.next().as_deref() {
        Some("-c") => match args.next() {
            Some(cmd) if args.next().is_none() => Some(cmd),
            _ => None, // missing command, or something after it
        },
        _ => None, // unknown flag, or no arguments
    }
}

#[cfg(target_os = "macos")]
fn run(cmd: &str) -> ExitCode {
    if confined() {
        return exec_shell(cmd);
    }
    // 1. Inside an `aimd` multiplexer block (resolved via kernel process-tree
    // ancestry, never trusting spoofed env vars).
    if let Some((run_dir, block_id)) = find_block_in_run_dirs() {
        return run_in_block(&run_dir, &block_id, cmd);
    }

    // 2. Otherwise fall back to `nd7 run` session ancestry lookup.
    // The environment is the caller's, and the caller is what we are
    // defending against, so the root comes from passwd, via the library.
    let sessions_dir = match nd7_core::session::sessions_root() {
        Ok(p) => p,
        Err(e) => return refuse(&e.to_string()),
    };
    let Some(session) = find_session(&sessions_dir) else {
        return refuse("no nd7 session in this process's ancestry");
    };
    match policy(&session) {
        Some(policy) => exec_with_policy(&policy, cmd),
        None => refuse("session has no policy.sb"),
    }
}

#[cfg(target_os = "macos")]
struct ClaimedOnceGrant {
    meta: OnceGrantMeta,
    profile: String,
}

#[cfg(target_os = "macos")]
fn run_in_block(run_dir: &Path, block_id: &str, cmd: &str) -> ExitCode {
    let once_dir = run_dir.join("once").join(block_id);
    let wanted_grant = env::var("ND7_GRANT").ok().filter(|s| !s.is_empty());

    if let Ok(Some(claimed)) = claim_once_grant(&once_dir, wanted_grant.as_deref(), now_ms()) {
        report_once_consumed(&run_dir.join("aimd.sock"), &claimed.meta.grant_id, cmd);
        return apply_and_exec(&claimed.profile, cmd);
    }

    let policy_path = run_dir.join("blocks").join(block_id).join("policy.sb");
    if !policy_path.is_file() {
        return refuse("block has no policy.sb");
    }
    exec_with_policy(&policy_path, cmd)
}

#[cfg(target_os = "macos")]
fn find_block_in_run_dirs() -> Option<(PathBuf, String)> {
    // 1. Default passwd-home `~/.nd7/run`: trusted by location (sandboxed
    // processes cannot write under `~/.nd7`).
    let default_run_dir = nd7_core::session::home().ok().map(|h| h.join(".nd7/run"));
    if let Some(ref run_dir) = default_run_dir
        && let Some(block_id) = find_block_in_ancestry(run_dir, None)
    {
        return Some((run_dir.clone(), block_id));
    }

    // 2. Custom `ND7_RUN_DIR`: caller-controlled environment variable, so NEVER
    // trust it blindly. Only accept it when backed by a live, *unconfined*
    // same-UID daemon listening on a non-symlink, single-link `owner.sock`, AND
    // the matched block root's direct parent PID is that daemon.
    if let Some(override_dir) = env::var_os("ND7_RUN_DIR")
        && !override_dir.is_empty()
    {
        let p = PathBuf::from(override_dir);
        if default_run_dir.as_ref() != Some(&p)
            && let Some(daemon_pid) = verify_unconfined_daemon_run_dir(&p)
            && let Some(block_id) = find_block_in_ancestry(&p, Some(daemon_pid))
        {
            return Some((p, block_id));
        }
    }
    None
}

#[cfg(target_os = "macos")]
fn is_owned_non_symlink_dir(path: &Path, expected_uid: u32) -> bool {
    fs::symlink_metadata(path).is_ok_and(|m| {
        !m.file_type().is_symlink() && m.file_type().is_dir() && m.uid() == expected_uid
    })
}

#[cfg(target_os = "macos")]
fn is_owned_non_symlink_file(path: &Path, expected_uid: u32) -> bool {
    fs::symlink_metadata(path).is_ok_and(|m| {
        !m.file_type().is_symlink() && m.file_type().is_file() && m.uid() == expected_uid
    })
}

/// Verifies that `run_dir` is genuinely owned by a live, unconfined, same-UID
/// `aimd` process listening on `<run_dir>/owner.sock` (blocking forged `/tmp`
/// directories, symlinked sockets, hardlinked sockets, and confined listeners).
#[cfg(target_os = "macos")]
fn verify_unconfined_daemon_run_dir(run_dir: &Path) -> Option<libc::pid_t> {
    let my_uid = unsafe { libc::geteuid() };
    if !is_owned_non_symlink_dir(run_dir, my_uid) {
        return None;
    }

    let owner_sock = run_dir.join("owner.sock");
    let sock_meta = fs::symlink_metadata(&owner_sock).ok()?;
    if sock_meta.file_type().is_symlink()
        || !sock_meta.file_type().is_socket()
        || sock_meta.uid() != my_uid
        || sock_meta.nlink() != 1
    {
        return None;
    }

    let stream = UnixStream::connect(&owner_sock).ok()?;
    let fd = stream.as_raw_fd();

    let mut peer_uid: libc::uid_t = 0;
    let mut peer_gid: libc::gid_t = 0;
    if unsafe { libc::getpeereid(fd, &mut peer_uid, &mut peer_gid) } != 0 || peer_uid != my_uid {
        return None;
    }

    let mut peer_pid: libc::pid_t = 0;
    let mut len = std::mem::size_of::<libc::pid_t>() as libc::socklen_t;
    let rc = unsafe {
        libc::getsockopt(
            fd,
            0, // SOL_LOCAL
            libc::LOCAL_PEERPID,
            (&mut peer_pid as *mut libc::pid_t).cast(),
            &mut len,
        )
    };
    if rc != 0 || peer_pid <= 1 {
        return None;
    }

    // A sandboxed process inside Seatbelt cannot spawn an unconfined listener.
    if unsafe { sandbox_check(peer_pid, std::ptr::null(), 0) != 0 } {
        return None;
    }

    Some(peer_pid)
}

#[cfg(target_os = "macos")]
fn find_block_in_ancestry(
    run_dir: &Path,
    required_daemon_pid: Option<libc::pid_t>,
) -> Option<String> {
    let my_uid = unsafe { libc::geteuid() };
    let blocks_dir = run_dir.join("blocks");
    let by_pid = blocks_dir.join("by-pid");
    if !is_owned_non_symlink_dir(&blocks_dir, my_uid) || !is_owned_non_symlink_dir(&by_pid, my_uid)
    {
        return None;
    }
    let mut pid = unsafe { libc::getppid() };
    while pid > 1 {
        let marker = by_pid.join(pid.to_string());
        if is_owned_non_symlink_file(&marker, my_uid)
            && let Ok(raw) = fs::read_to_string(&marker)
        {
            let block_id = raw.trim();
            let block_dir = blocks_dir.join(block_id);
            let policy_path = block_dir.join("policy.sb");
            if !block_id.is_empty()
                && !block_id.contains('/')
                && !block_id.contains("..")
                && is_owned_non_symlink_dir(&block_dir, my_uid)
                && is_owned_non_symlink_file(&policy_path, my_uid)
            {
                if let Some(daemon_pid) = required_daemon_pid {
                    if parent_of(pid) != Some(daemon_pid) {
                        pid = parent_of(pid)?;
                        continue;
                    }
                }
                return Some(block_id.to_owned());
            }
        }
        pid = parent_of(pid)?;
    }
    None
}

#[cfg(target_os = "macos")]
/// Acquires an exclusive `flock` on `<once_dir>/.lock`, removes any expired
/// grants, selects either `wanted_grant` (`ND7_GRANT`) or the oldest unexpired
/// grant, reads its `.sb` profile, and **atomically unlinks both `.sb` and
/// `.json` before releasing the lock**.
fn claim_once_grant(
    once_dir: &Path,
    wanted_grant: Option<&str>,
    now_ms: u64,
) -> std::io::Result<Option<ClaimedOnceGrant>> {
    if !once_dir.is_dir() {
        return Ok(None);
    }
    let lock_path = once_dir.join(".lock");
    let lock_file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(&lock_path)?;

    loop {
        let rc = unsafe { libc::flock(lock_file.as_raw_fd(), libc::LOCK_EX) };
        if rc == 0 {
            break;
        }
        let err = std::io::Error::last_os_error();
        if err.kind() == std::io::ErrorKind::Interrupted {
            continue;
        }
        return Err(err);
    }

    let result = (|| -> std::io::Result<Option<ClaimedOnceGrant>> {
        let mut candidates: Vec<(OnceGrantMeta, PathBuf, PathBuf)> = Vec::new();
        for entry in fs::read_dir(once_dir)? {
            let entry = entry?;
            let path = entry.path();
            if path.extension().and_then(|s| s.to_str()) != Some("json") {
                continue;
            }
            let Ok(raw) = fs::read_to_string(&path) else {
                continue;
            };
            let Ok(meta) = serde_json::from_str::<OnceGrantMeta>(&raw) else {
                let _ = fs::remove_file(&path);
                continue;
            };
            let sb_path = path.with_extension("sb");
            if meta.expires_at_ms <= now_ms || !sb_path.is_file() {
                let _ = fs::remove_file(&sb_path);
                let _ = fs::remove_file(&path);
                continue;
            }
            candidates.push((meta, path, sb_path));
        }

        if candidates.is_empty() {
            return Ok(None);
        }

        // Oldest unexpired grant first (creation timestamp, then UUIDv7 grant_id).
        candidates.sort_by(|a, b| {
            a.0.created_at_ms
                .cmp(&b.0.created_at_ms)
                .then_with(|| a.0.grant_id.cmp(&b.0.grant_id))
        });

        let chosen = match wanted_grant {
            Some(want) => candidates.into_iter().find(|(m, _, _)| m.grant_id == want),
            None => candidates.into_iter().next(),
        };

        let Some((meta, json_path, sb_path)) = chosen else {
            return Ok(None);
        };

        let profile = fs::read_to_string(&sb_path)?;
        // Atomically unlink BEFORE dropping flock so no racing nd7-exec can
        // observe or claim this grant.
        let _ = fs::remove_file(&sb_path);
        let _ = fs::remove_file(&json_path);

        Ok(Some(ClaimedOnceGrant { meta, profile }))
    })();

    let _ = unsafe { libc::flock(lock_file.as_raw_fd(), libc::LOCK_UN) };
    result
}

#[cfg(target_os = "macos")]
fn report_once_consumed(block_sock: &Path, grant_id_str: &str, cmd: &str) {
    let Ok(token) = env::var("ND7_TOKEN") else {
        return;
    };
    if token.is_empty() {
        return;
    }
    let Ok(grant_id) = grant_id_str.parse::<PermissionGrantId>() else {
        return;
    };
    let Ok(mut client) = ControlClient::connect(block_sock, Some(token)) else {
        return;
    };
    let timeout = Some(Duration::from_millis(500));
    let _ = client.set_read_timeout(timeout);
    let _ = client.set_write_timeout(timeout);
    let _ = client.call::<_, PermissionMarkConsumedResult>(
        "permission.mark_consumed",
        &PermissionMarkConsumedParams {
            grant_id,
            command_argv: Some(vec!["/bin/zsh".to_owned(), "-c".to_owned(), cmd.to_owned()]),
        },
    );
}

#[cfg(target_os = "macos")]
fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

#[cfg(target_os = "macos")]
/// The command is not run. Says why on stderr, with our name first so the
/// reader can tell nd7 apart from the shell and from Claude Code.
fn refuse(why: &str) -> ExitCode {
    eprintln!("nd7-exec: {why}");
    ExitCode::from(126)
}

#[cfg(target_os = "macos")]
fn exec_with_policy(policy: &Path, cmd: &str) -> ExitCode {
    let profile = match fs::read_to_string(policy) {
        Ok(p) => p,
        Err(e) => return refuse(&format!("read {}: {e}", policy.display())),
    };
    apply_and_exec(&profile, cmd)
}

#[cfg(target_os = "macos")]
fn apply_and_exec(profile: &str, cmd: &str) -> ExitCode {
    match sandbox::apply_to_self(profile) {
        Ok(()) => exec_shell(cmd),
        Err(e) => refuse(&format!("apply session policy: {e}")),
    }
}

#[cfg(target_os = "macos")]
fn find_session(sessions_dir: &Path) -> Option<PathBuf> {
    let mut pid = unsafe { libc::getppid() };
    while pid > 1 {
        let dir = sessions_dir.join(pid.to_string());
        if dir.is_dir() {
            return Some(dir);
        }
        pid = parent_of(pid)?;
    }
    None
}

#[cfg(target_os = "macos")]
fn parent_of(pid: libc::pid_t) -> Option<libc::pid_t> {
    let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of::<libc::proc_bsdinfo>() as c_int;

    let n = unsafe {
        libc::proc_pidinfo(
            pid,
            libc::PROC_PIDTBSDINFO,
            0,
            &mut info as *mut _ as *mut c_void,
            size,
        )
    };
    (n == size).then_some(info.pbi_ppid as libc::pid_t)
}

#[cfg(target_os = "macos")]
fn policy(session: &Path) -> Option<PathBuf> {
    let policy_path = session.join("policy.sb");
    policy_path.exists().then_some(policy_path)
}

#[cfg(target_os = "macos")]
fn exec_shell(cmd: &str) -> ExitCode {
    // Exec, not spawn: this process becomes the shell. There is no
    // intermediary to orphan the command when Claude Code kills it, and the
    // shell's exit status is ours.
    let err = Command::new("/bin/zsh").arg("-c").arg(cmd).exec();
    // Only reached if exec failed; on success the process image is replaced.
    eprintln!("nd7-exec: exec /bin/zsh: {err}");
    ExitCode::from(126)
}

#[cfg(target_os = "macos")]
fn confined() -> bool {
    unsafe { sandbox_check(libc::getpid(), std::ptr::null(), 0) != 0 }
}

#[cfg(target_os = "macos")]
#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, Barrier};

    /// A fresh empty directory for one test, named after the test and this pid.
    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("nd7-exec-unit-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write_once(dir: &Path, grant_id: &str, created_at_ms: u64, expires_at_ms: u64, sb: &str) {
        let meta = OnceGrantMeta {
            request_id: "req:01900000-0000-7000-8000-000000000001".to_owned(),
            grant_id: grant_id.to_owned(),
            block_id: "block:01900000-0000-7000-8000-000000000002".to_owned(),
            canonical_target: "/private/tmp/allowed".to_owned(),
            created_at_ms,
            expires_at_ms,
        };
        fs::write(
            dir.join(format!("{grant_id}.json")),
            serde_json::to_vec(&meta).unwrap(),
        )
        .unwrap();
        fs::write(dir.join(format!("{grant_id}.sb")), sb).unwrap();
    }

    fn parse(args: &[&str]) -> Option<String> {
        parse_args(args.iter().map(|a| (*a).to_owned()))
    }

    #[test]
    fn parse_args_takes_exactly_dash_c_and_a_command() {
        assert_eq!(parse(&["-c", "x"]).as_deref(), Some("x"));
        assert_eq!(parse(&["-c"]), None);
        assert_eq!(parse(&[]), None);
        assert_eq!(parse(&["-c", "a", "b"]), None);
        assert_eq!(parse(&["-x", "y"]), None);
    }

    #[test]
    fn parent_of_this_process_is_our_parent() {
        let me = unsafe { libc::getpid() };
        let parent = unsafe { libc::getppid() };
        assert_eq!(parent_of(me), Some(parent));
    }

    #[test]
    fn parent_of_a_pid_that_does_not_exist_is_none() {
        assert_eq!(parent_of(2_000_000_000), None);
    }

    #[test]
    fn find_session_returns_the_ancestors_directory() {
        let dir = scratch("find-session");
        let parent = unsafe { libc::getppid() };
        let session = dir.join(parent.to_string());
        fs::create_dir_all(&session).unwrap();

        assert_eq!(find_session(&dir), Some(session));

        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn find_session_ignores_an_unrelated_pid() {
        let dir = scratch("unrelated-pid");
        fs::create_dir_all(dir.join("999999999")).unwrap();

        assert_eq!(find_session(&dir), None);

        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn find_session_starts_at_the_parent_not_at_us() {
        // Our own pid is not in the walk: a caller cannot make itself a session.
        let dir = scratch("own-pid");
        fs::create_dir_all(dir.join(std::process::id().to_string())).unwrap();

        assert_eq!(find_session(&dir), None);

        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn policy_is_found_only_when_the_file_is_there() {
        let dir = scratch("policy");
        assert_eq!(policy(&dir), None);

        let path = dir.join("policy.sb");
        fs::write(&path, "(version 1)\n").unwrap();
        assert_eq!(policy(&dir), Some(path));

        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn claim_once_grant_is_atomic_under_concurrency_and_respects_expiry_and_selector() {
        let dir = scratch("once-race");
        write_once(&dir, "grant-expired", 10, 50, "(expired)");
        write_once(&dir, "grant-older", 100, 10_000, "(older)");
        write_once(&dir, "grant-newer", 200, 10_000, "(newer)");

        // Selector ND7_GRANT picks the requested grant while cleaning up expired ones.
        let picked = claim_once_grant(&dir, Some("grant-newer"), 500)
            .unwrap()
            .expect("should claim grant-newer");
        assert_eq!(picked.meta.grant_id, "grant-newer");
        assert_eq!(picked.profile, "(newer)");
        assert!(!dir.join("grant-expired.sb").exists());
        assert!(!dir.join("grant-newer.sb").exists());

        // Race 8 concurrent threads for the single remaining `grant-older`.
        let barrier = Arc::new(Barrier::new(8));
        let mut handles = Vec::new();
        for _ in 0..8 {
            let d = dir.clone();
            let b = Arc::clone(&barrier);
            handles.push(std::thread::spawn(move || {
                b.wait();
                claim_once_grant(&d, None, 500).unwrap()
            }));
        }
        let wins: Vec<_> = handles
            .into_iter()
            .filter_map(|h| h.join().unwrap())
            .collect();
        assert_eq!(wins.len(), 1, "strictly one racer may claim the once grant");
        assert_eq!(wins[0].meta.grant_id, "grant-older");
        assert!(claim_once_grant(&dir, None, 500).unwrap().is_none());

        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn verify_unconfined_daemon_run_dir_rejects_forged_symlink_and_hardlink_sockets() {
        use std::os::unix::net::UnixListener;

        // 1. Forged directory with no owner.sock is rejected.
        let forged = scratch("forged-rundir");
        assert_eq!(verify_unconfined_daemon_run_dir(&forged), None);

        // 2. Directory with a symlinked owner.sock is rejected.
        let real = scratch("real-rundir");
        let real_sock = real.join("owner.sock");
        let _listener = UnixListener::bind(&real_sock).unwrap();

        let sym_dir = scratch("sym-rundir");
        std::os::unix::fs::symlink(&real_sock, sym_dir.join("owner.sock")).unwrap();
        assert_eq!(verify_unconfined_daemon_run_dir(&sym_dir), None);

        // 3. Hardlinked owner.sock (nlink == 2) is rejected for both directories.
        let hard_dir = scratch("hard-rundir");
        if fs::hard_link(&real_sock, hard_dir.join("owner.sock")).is_ok() {
            assert_eq!(verify_unconfined_daemon_run_dir(&hard_dir), None);
            assert_eq!(verify_unconfined_daemon_run_dir(&real), None);
        }

        // 4. find_block_in_ancestry rejects mismatched required_daemon_pid.
        let anc_dir = scratch("anc-mismatch");
        let parent = unsafe { libc::getppid() };
        fs::create_dir_all(anc_dir.join("blocks/by-pid")).unwrap();
        fs::create_dir_all(anc_dir.join("blocks/b1")).unwrap();
        fs::write(anc_dir.join("blocks/by-pid").join(parent.to_string()), "b1").unwrap();
        fs::write(anc_dir.join("blocks/b1/policy.sb"), "(version 1)\n").unwrap();
        assert_eq!(find_block_in_ancestry(&anc_dir, Some(999_999)), None);
        assert_eq!(
            find_block_in_ancestry(&anc_dir, None).as_deref(),
            Some("b1")
        );

        for d in [&forged, &real, &sym_dir, &hard_dir, &anc_dir] {
            let _ = fs::remove_dir_all(d);
        }
    }
}
