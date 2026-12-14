//! Unix-socket peer credential verification (`getpeereid`, peer PID, ancestry check).

use std::{io, os::unix::io::AsRawFd};

/// Kernel-verified identity of a Unix-socket peer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PeerCred {
    pub uid: u32,
    pub pid: Option<u32>,
}

/// Returns the current process's effective UID.
pub fn current_uid() -> u32 {
    unsafe { libc::geteuid() }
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

/// Returns whether `pid` is equal to `ancestor_pid` or descends from it.
pub fn is_descendant_of(pid: u32, ancestor_pid: u32) -> bool {
    if pid == 0 || ancestor_pid == 0 {
        return false;
    }
    let mut cur = pid as libc::pid_t;
    let target = ancestor_pid as libc::pid_t;
    // Bound walk depth to guard against malformed loops.
    for _ in 0..256 {
        if cur == target {
            return true;
        }
        if cur <= 1 {
            return false;
        }
        let Some(ppid) = parent_of(cur) else {
            return false;
        };
        if ppid == cur {
            return false;
        }
        cur = ppid;
    }
    false
}

#[cfg(target_os = "macos")]
fn parent_of(pid: libc::pid_t) -> Option<libc::pid_t> {
    let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
    let n = unsafe {
        libc::proc_pidinfo(
            pid,
            libc::PROC_PIDTBSDINFO,
            0,
            &mut info as *mut _ as *mut libc::c_void,
            size,
        )
    };
    (n == size).then_some(info.pbi_ppid as libc::pid_t)
}

#[cfg(target_os = "linux")]
fn parent_of(pid: libc::pid_t) -> Option<libc::pid_t> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    let after_comm = stat.rsplit_once(')')?.1;
    let mut fields = after_comm.split_whitespace();
    let _state = fields.next()?;
    fields.next()?.parse::<libc::pid_t>().ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn descendant_check_recognizes_self_parent_and_rejects_unrelated() {
        let me = std::process::id();
        let parent = unsafe { libc::getppid() } as u32;
        assert!(is_descendant_of(me, me));
        assert!(is_descendant_of(me, parent));
        assert!(!is_descendant_of(me, 2_000_000_000));
        assert!(!is_descendant_of(0, me));
    }
}
