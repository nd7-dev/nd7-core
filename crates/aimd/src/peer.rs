//! Unix-socket peer credential verification (`getpeereid`, `LOCAL_PEERPID`,
//! and process-start-time-verified ancestry walk).

use std::{io, os::unix::io::AsRawFd};

/// Kernel-verified identity of a Unix-socket peer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PeerCred {
    pub uid: u32,
    pub pid: Option<u32>,
}

/// Process creation timestamp used to defeat PID-reuse spoofing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub struct ProcessStart {
    pub sec: u64,
    pub usec: u64,
}

/// A live process anchored by both PID and kernel start time.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ProcessIdentity {
    pub pid: u32,
    pub start: Option<ProcessStart>,
}

/// Returns the current process's effective UID.
pub fn current_uid() -> u32 {
    unsafe { libc::geteuid() }
}

/// Captures `(pid, start_time)` for a newly spawned or running process.
pub fn process_identity(pid: u32) -> ProcessIdentity {
    ProcessIdentity {
        pid,
        start: process_info(pid).map(|(_, start)| start),
    }
}

/// Reads the kernel peer UID (via `getpeereid` on macOS, `SO_PEERCRED` on Linux)
/// and peer PID (`LOCAL_PEERPID` on macOS, `SO_PEERCRED` on Linux).
pub fn peer_cred(stream: &tokio::net::UnixStream) -> io::Result<PeerCred> {
    let fd = stream.as_raw_fd();
    peer_cred_fd(fd)
}

#[cfg(target_os = "macos")]
fn peer_cred_fd(fd: std::os::unix::io::RawFd) -> io::Result<PeerCred> {
    let mut euid: libc::uid_t = 0;
    let mut egid: libc::gid_t = 0;
    let rc = unsafe { libc::getpeereid(fd, &mut euid, &mut egid) };
    if rc != 0 {
        return Err(io::Error::last_os_error());
    }

    let mut pid: libc::pid_t = 0;
    let mut len: libc::socklen_t = std::mem::size_of::<libc::pid_t>() as libc::socklen_t;
    let pid_rc = unsafe {
        libc::getsockopt(
            fd,
            libc::SOL_LOCAL,
            libc::LOCAL_PEERPID,
            &mut pid as *mut _ as *mut libc::c_void,
            &mut len,
        )
    };
    let pid = if pid_rc == 0 && pid > 0 {
        Some(pid as u32)
    } else {
        None
    };

    Ok(PeerCred { uid: euid, pid })
}

#[cfg(target_os = "linux")]
fn peer_cred_fd(fd: std::os::unix::io::RawFd) -> io::Result<PeerCred> {
    let mut cred = libc::ucred {
        pid: 0,
        uid: 0,
        gid: 0,
    };
    let mut len = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
    let rc = unsafe {
        libc::getsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_PEERCRED,
            &mut cred as *mut _ as *mut libc::c_void,
            &mut len,
        )
    };
    if rc != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(PeerCred {
        uid: cred.uid,
        pid: (cred.pid > 0).then_some(cred.pid as u32),
    })
}

/// Returns whether `peer_pid` is equal to `ancestor.pid` or descends from it,
/// verifying the ancestor's exact kernel process start time so recycled PIDs
/// cannot spoof a dead block's token.
pub fn is_descendant_of_verified(peer_pid: u32, ancestor: ProcessIdentity) -> bool {
    if peer_pid == 0 || ancestor.pid == 0 {
        return false;
    }
    // Fail closed if we failed to record the ancestor's start time at spawn.
    let Some(anc_start) = ancestor.start else {
        return false;
    };
    // On Linux `/proc/<pid>/stat` starttime is monotonic ticks since boot, so a
    // descendant cannot precede its ancestor. On macOS `pbi_start_tvsec` is wall-clock
    // time and can move backward across NTP steps, so we rely on the exact
    // `cur_start == anc_start` match when the ancestry walk reaches `ancestor.pid`.
    #[cfg(target_os = "linux")]
    {
        let Some((_, peer_start)) = process_info(peer_pid) else {
            return false;
        };
        if peer_start < anc_start {
            return false;
        }
    }

    let mut cur = peer_pid;
    // Bound walk depth to guard against malformed loops.
    for _ in 0..256 {
        let Some((ppid, cur_start)) = process_info(cur) else {
            return false;
        };
        if cur == ancestor.pid {
            return cur_start == anc_start;
        }
        if cur <= 1 || ppid == cur {
            return false;
        }
        cur = ppid;
    }
    false
}

/// Returns `(ppid, start_time)` for `pid` from the kernel process table.
#[cfg(target_os = "macos")]
pub fn process_info(pid: u32) -> Option<(u32, ProcessStart)> {
    let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
    let n = unsafe {
        libc::proc_pidinfo(
            pid as libc::pid_t,
            libc::PROC_PIDTBSDINFO,
            0,
            &mut info as *mut _ as *mut libc::c_void,
            size,
        )
    };
    if n != size {
        return None;
    }
    Some((
        info.pbi_ppid,
        ProcessStart {
            sec: info.pbi_start_tvsec,
            usec: info.pbi_start_tvusec,
        },
    ))
}

#[cfg(target_os = "linux")]
pub fn process_info(pid: u32) -> Option<(u32, ProcessStart)> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    let after_comm = stat.rsplit_once(')')?.1;
    let fields: Vec<&str> = after_comm.split_whitespace().collect();
    // fields[0] = state, fields[1] = ppid, fields[19] = starttime (field 22 overall).
    let ppid = fields.get(1)?.parse::<u32>().ok()?;
    let starttime = fields.get(19)?.parse::<u64>().ok()?;
    Some((
        ppid,
        ProcessStart {
            sec: starttime,
            usec: 0,
        },
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn verified_descendant_check_accepts_self_and_parent_and_rejects_recycled_start_time() {
        let me = std::process::id();
        let parent = unsafe { libc::getppid() } as u32;

        let me_id = process_identity(me);
        let parent_id = process_identity(parent);
        assert!(me_id.start.is_some());
        assert!(parent_id.start.is_some());

        assert!(is_descendant_of_verified(me, me_id));
        assert!(is_descendant_of_verified(me, parent_id));

        // Same PID with a forged/recycled start time must be rejected.
        let recycled_me = ProcessIdentity {
            pid: me,
            start: me_id.start.map(|s| ProcessStart {
                sec: s.sec.saturating_sub(5),
                usec: s.usec,
            }),
        };
        assert!(!is_descendant_of_verified(me, recycled_me));

        let recycled_parent = ProcessIdentity {
            pid: parent,
            start: parent_id.start.map(|s| ProcessStart {
                sec: s.sec.saturating_sub(5),
                usec: s.usec,
            }),
        };
        assert!(!is_descendant_of_verified(me, recycled_parent));

        // Missing start time fails closed.
        assert!(!is_descendant_of_verified(
            me,
            ProcessIdentity {
                pid: me,
                start: None
            }
        ));

        // Unrelated PID is rejected.
        assert!(!is_descendant_of_verified(
            me,
            ProcessIdentity {
                pid: 2_000_000_000,
                start: me_id.start,
            }
        ));
    }
}
