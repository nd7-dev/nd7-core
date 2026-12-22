//! Secure per-UID file staging for `file.upload` (remote drag-and-drop,
//! clipboard image paste, and `aim upload`).
//!
//! Security invariants:
//! - Staging root defaults to `/tmp/aim-paste-<uid>` and is pinned via
//!   `open(O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)`, verified via
//!   `fstat(dirfd)` to be a real directory owned by `geteuid()`, and locked to
//!   mode `0700` via `fchmod(dirfd, 0o700)`.
//! - All child operations (`openat`, `fstatat(..., AT_SYMLINK_NOFOLLOW)`,
//!   `renameat`, `unlinkat`) execute strictly relative to the pinned `dirfd`,
//!   eliminating parent-directory symlink TOCTOU races.
//! - Temporary `.part` files are created with `O_CREAT | O_EXCL | O_NOFOLLOW`
//!   at mode `0600` and automatically unlinked on drop unless committed.
//! - Filenames are stripped of path components and shell-unsafe characters while
//!   preserving extensions so coding agents (`agy`, Claude Code, Codex) still
//!   recognize image/PDF/document MIME types.
//! - Periodic TTL (24h) + LRU quota (512 MiB) eviction prevents unbounded disk
//!   use without evicting unexpired in-flight `.part` uploads.

use std::{
    env,
    ffi::{CStr, CString},
    fs,
    io::{self, Write},
    os::{
        fd::{AsRawFd, FromRawFd, OwnedFd, RawFd},
        unix::{ffi::OsStrExt, fs::DirBuilderExt},
    },
    path::{Path, PathBuf},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use rand_core::{OsRng, RngCore};

use crate::peer::current_uid;

/// Default maximum age for staged files before automatic sweep (24 hours).
pub const DEFAULT_STAGING_TTL: Duration = Duration::from_secs(24 * 60 * 60);
/// Default maximum age for abandoned `.part` files (1 hour).
pub const DEFAULT_PART_TTL: Duration = Duration::from_secs(60 * 60);
/// Default total byte quota for the staging directory (512 MiB).
pub const DEFAULT_STAGING_QUOTA_BYTES: u64 = 512 * 1024 * 1024;
/// Maximum byte length of the sanitized filename portion (excluding prefix).
const MAX_SANITIZED_FILENAME_LEN: usize = 100;

/// Resolves the private staging directory for the current UID (`/tmp/aim-paste-<uid>`),
/// honoring `AIM_PASTE_DIR` when explicitly set (primarily for tests).
pub fn default_staging_dir() -> PathBuf {
    if let Some(override_dir) = env::var_os("AIM_PASTE_DIR")
        && !override_dir.is_empty()
    {
        return PathBuf::from(override_dir);
    }
    PathBuf::from(format!("/tmp/aim-paste-{}", current_uid()))
}

fn path_to_cstring(path: &Path) -> io::Result<CString> {
    CString::new(path.as_os_str().as_bytes()).map_err(|_| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("path {} contains interior NUL byte", path.display()),
        )
    })
}

fn open_dir_nofollow(c_dir: &CStr, dir: &Path) -> io::Result<OwnedFd> {
    let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
    let fd = unsafe { libc::open(c_dir.as_ptr(), flags) };
    if fd < 0 {
        let err = io::Error::last_os_error();
        if matches!(err.raw_os_error(), Some(libc::ELOOP) | Some(libc::ENOTDIR)) {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                format!(
                    "staging path {} is not a real directory (refusing symlink/non-dir)",
                    dir.display()
                ),
            ));
        }
        return Err(err);
    }
    // SAFETY: `fd` was just returned >= 0 by `libc::open`.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

/// Opens and pins `dir` via `O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`,
/// creating it if `create_if_missing` is true, verifying `S_ISDIR` and
/// `st_uid == current_uid()` via `fstat(dirfd)`, and enforcing `0o700` via
/// `fchmod(dirfd, 0o700)`.
fn open_verified_staging_dir(dir: &Path, create_if_missing: bool) -> io::Result<OwnedFd> {
    let c_dir = path_to_cstring(dir)?;
    let dirfd = match open_dir_nofollow(&c_dir, dir) {
        Ok(fd) => fd,
        Err(e) if create_if_missing && e.kind() == io::ErrorKind::NotFound => {
            let mut builder = fs::DirBuilder::new();
            builder.recursive(true).mode(0o700);
            match builder.create(dir) {
                Ok(()) => {}
                Err(ce) if ce.kind() == io::ErrorKind::AlreadyExists => {}
                Err(ce) => return Err(ce),
            }
            open_dir_nofollow(&c_dir, dir)?
        }
        Err(e) => return Err(e),
    };

    let expected_uid = current_uid();
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { libc::fstat(dirfd.as_raw_fd(), &mut st) } != 0 {
        return Err(io::Error::last_os_error());
    }
    if (st.st_mode & libc::S_IFMT) != libc::S_IFDIR {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            format!("staging path {} is not a directory", dir.display()),
        ));
    }
    if st.st_uid != expected_uid {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            format!(
                "staging directory {} is owned by uid {} (expected {})",
                dir.display(),
                st.st_uid,
                expected_uid
            ),
        ));
    }
    if (st.st_mode & 0o777) != 0o700
        && unsafe { libc::fchmod(dirfd.as_raw_fd(), 0o700 as libc::mode_t) } != 0
    {
        return Err(io::Error::last_os_error());
    }

    Ok(dirfd)
}

/// Ensures `dir` exists as a real (non-symlink) directory owned by `current_uid()`
/// with owner-only `0700` permissions. Refuses symlinks or foreign-owned directories.
pub fn ensure_private_staging_dir(dir: &Path) -> io::Result<()> {
    open_verified_staging_dir(dir, true).map(|_| ())
}

/// Sanitizes an untrusted filename into a safe single path component while
/// preserving its file extension (up to 16 ASCII alphanumerics) so coding
/// agents can identify `.png`, `.pdf`, `.json`, `.csv`, etc.
pub fn sanitize_filename(raw: &str) -> String {
    // Strip both POSIX and Windows directory components.
    let base = raw
        .rsplit(['/', '\\'])
        .find(|seg| !seg.is_empty())
        .unwrap_or("");
    if base.is_empty() || base == "." || base == ".." {
        return "upload.bin".to_owned();
    }

    // Preserve a clean trailing extension (1..=16 ASCII alphanumerics).
    let (raw_stem, ext) = match base.rsplit_once('.') {
        Some((s, e))
            if !s.is_empty()
                && !e.is_empty()
                && e.len() <= 16
                && e.bytes().all(|b| b.is_ascii_alphanumeric()) =>
        {
            (s, Some(e.to_ascii_lowercase()))
        }
        _ => (base, None),
    };

    let mut clean_stem = String::with_capacity(raw_stem.len());
    let mut prev_dash = false;
    for ch in raw_stem.chars() {
        if ch == '-' {
            if !prev_dash {
                clean_stem.push('-');
                prev_dash = true;
            }
        } else if ch.is_ascii_alphanumeric() || matches!(ch, '_' | '.') {
            clean_stem.push(ch);
            prev_dash = false;
        } else if !prev_dash {
            clean_stem.push('-');
            prev_dash = true;
        }
    }
    let clean_stem = clean_stem.trim_matches(|c| c == '-' || c == '.');
    let clean_stem = if clean_stem.is_empty() {
        "upload"
    } else {
        clean_stem
    };

    match ext {
        Some(e) => {
            let max_stem = MAX_SANITIZED_FILENAME_LEN.saturating_sub(e.len() + 1);
            let stem_clipped: String = clean_stem.chars().take(max_stem.max(1)).collect();
            let stem_clipped = stem_clipped.trim_end_matches(['-', '.']);
            let stem_final = if stem_clipped.is_empty() {
                "upload"
            } else {
                stem_clipped
            };
            format!("{stem_final}.{e}")
        }
        None => clean_stem
            .chars()
            .take(MAX_SANITIZED_FILENAME_LEN)
            .collect(),
    }
}

/// Validates that `s` is a 64-character lowercase hexadecimal SHA-256 digest.
pub fn is_valid_sha256_hex(s: &str) -> bool {
    s.len() == 64
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// Generates a short random hex upload ID (16 hex chars = 64 bits of entropy).
pub fn generate_upload_id() -> String {
    let mut bytes = [0u8; 8];
    OsRng.fill_bytes(&mut bytes);
    let mut out = String::with_capacity(16);
    for b in bytes {
        use std::fmt::Write as _;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

/// Validates an upload ID: 1..=64 ASCII hexadecimal characters.
pub fn is_valid_upload_id(upload_id: &str) -> bool {
    !upload_id.is_empty()
        && upload_id.len() <= 64
        && upload_id.bytes().all(|b| b.is_ascii_hexdigit())
}

/// RAII staging handle for an in-flight upload.
///
/// Pins the verified staging directory FD at creation and performs all child
/// file operations (`openat`, `renameat`, `unlinkat`) strictly relative to that
/// pinned `dirfd`. Writes to a `0600` `.part` file created with
/// `O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC` and atomically renames it into
/// `final_path` on [`commit`]. Dropping without committing deletes the `.part`
/// file automatically.
pub struct StagedPartGuard {
    dirfd: OwnedFd,
    file: Option<fs::File>,
    part_name: CString,
    final_name: CString,
    final_path: PathBuf,
    committed: bool,
}

impl StagedPartGuard {
    pub fn create(dir: &Path, upload_id: &str, raw_filename: &str) -> io::Result<Self> {
        if !is_valid_upload_id(upload_id) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "upload_id must be 1..=64 ASCII hex characters",
            ));
        }

        let dirfd = open_verified_staging_dir(dir, true)?;
        let sanitized = sanitize_filename(raw_filename);
        let ts = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs();
        let short_id = &upload_id[..upload_id.len().min(8)];
        let final_name_str = format!("{ts}-{short_id}-{sanitized}");
        let part_name_str = format!(".{upload_id}.part");

        let part_name = CString::new(part_name_str.as_bytes()).map_err(|_| {
            io::Error::new(io::ErrorKind::InvalidInput, "invalid staging part filename")
        })?;
        let final_name = CString::new(final_name_str.as_bytes()).map_err(|_| {
            io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid staging final filename",
            )
        })?;

        let flags =
            libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW | libc::O_CLOEXEC;
        let fd = unsafe {
            libc::openat(
                dirfd.as_raw_fd(),
                part_name.as_ptr(),
                flags,
                0o600 as libc::c_uint,
            )
        };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: `fd` was just returned >= 0 by `libc::openat`.
        let file = unsafe { fs::File::from_raw_fd(fd) };

        let final_path = dir.join(&final_name_str);

        Ok(Self {
            dirfd,
            file: Some(file),
            part_name,
            final_name,
            final_path,
            committed: false,
        })
    }

    pub fn write_all(&mut self, bytes: &[u8]) -> io::Result<()> {
        let file = self
            .file
            .as_mut()
            .ok_or_else(|| io::Error::other("staged upload file already closed"))?;
        file.write_all(bytes)
    }

    pub fn commit(mut self) -> io::Result<PathBuf> {
        if let Some(file) = self.file.take() {
            file.sync_data()?;
        }
        let rc = unsafe {
            libc::renameat(
                self.dirfd.as_raw_fd(),
                self.part_name.as_ptr(),
                self.dirfd.as_raw_fd(),
                self.final_name.as_ptr(),
            )
        };
        if rc != 0 {
            return Err(io::Error::last_os_error());
        }
        self.committed = true;
        Ok(self.final_path.clone())
    }

    /// Commits the staged file atomically via `renameat` on the pinned `dirfd`,
    /// then enforces TTL and LRU byte quota on the same pinned `dirfd`.
    pub fn commit_and_sweep(
        mut self,
        max_age: Duration,
        max_total_bytes: u64,
    ) -> io::Result<PathBuf> {
        if let Some(file) = self.file.take() {
            file.sync_data()?;
        }
        let rc = unsafe {
            libc::renameat(
                self.dirfd.as_raw_fd(),
                self.part_name.as_ptr(),
                self.dirfd.as_raw_fd(),
                self.final_name.as_ptr(),
            )
        };
        if rc != 0 {
            return Err(io::Error::last_os_error());
        }
        self.committed = true;
        let _ = sweep_staging_dirfd(self.dirfd.as_raw_fd(), max_age, max_total_bytes);
        Ok(self.final_path.clone())
    }
}

impl Drop for StagedPartGuard {
    fn drop(&mut self) {
        if !self.committed {
            self.file.take();
            unsafe {
                libc::unlinkat(self.dirfd.as_raw_fd(), self.part_name.as_ptr(), 0);
            }
        }
    }
}

struct DirStream(*mut libc::DIR);

impl Drop for DirStream {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe {
                libc::closedir(self.0);
            }
        }
    }
}

fn sweep_staging_dirfd(dirfd: RawFd, max_age: Duration, max_total_bytes: u64) -> io::Result<usize> {
    let dup_fd = unsafe { libc::fcntl(dirfd, libc::F_DUPFD_CLOEXEC, 0) };
    if dup_fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let dirp = unsafe { libc::fdopendir(dup_fd) };
    if dirp.is_null() {
        let err = io::Error::last_os_error();
        unsafe {
            libc::close(dup_fd);
        }
        return Err(err);
    }
    let dir_stream = DirStream(dirp);

    let now = SystemTime::now();
    let mut removed = 0usize;
    // Only committed (non-`.part`) regular files are eligible for LRU quota eviction,
    // so active in-flight `.part` uploads are never deleted mid-stream.
    let mut evictable: Vec<(CString, SystemTime, u64)> = Vec::new();
    let mut total_bytes: u64 = 0;

    loop {
        let entry = unsafe { libc::readdir(dir_stream.0) };
        if entry.is_null() {
            break;
        }
        let name_cstr = unsafe { CStr::from_ptr((*entry).d_name.as_ptr()) };
        let name_bytes = name_cstr.to_bytes();
        if name_bytes == b"." || name_bytes == b".." {
            continue;
        }

        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        if unsafe {
            libc::fstatat(
                dirfd,
                name_cstr.as_ptr(),
                &mut st,
                libc::AT_SYMLINK_NOFOLLOW,
            )
        } != 0
        {
            continue;
        }
        if (st.st_mode & libc::S_IFMT) != libc::S_IFREG {
            continue;
        }

        let mtime = UNIX_EPOCH
            + Duration::new(
                st.st_mtime.max(0) as u64,
                st.st_mtime_nsec.clamp(0, 999_999_999) as u32,
            );
        let age = now.duration_since(mtime).unwrap_or_default();
        let is_part = name_bytes.ends_with(b".part");

        let expired = if is_part {
            age > DEFAULT_PART_TTL.min(max_age)
        } else {
            age > max_age
        };
        if expired {
            if unsafe { libc::unlinkat(dirfd, name_cstr.as_ptr(), 0) } == 0 {
                removed += 1;
            }
            continue;
        }

        let len = st.st_size.max(0) as u64;
        total_bytes = total_bytes.saturating_add(len);
        if !is_part {
            evictable.push((name_cstr.to_owned(), mtime, len));
        }
    }

    if total_bytes > max_total_bytes {
        // Evict oldest committed files first (LRU by mtime), leaving unexpired `.part` files intact.
        evictable.sort_by_key(|(_, mtime, _)| *mtime);
        for (name, _, len) in evictable {
            if total_bytes <= max_total_bytes {
                break;
            }
            if unsafe { libc::unlinkat(dirfd, name.as_ptr(), 0) } == 0 {
                total_bytes = total_bytes.saturating_sub(len);
                removed += 1;
            }
        }
    }

    Ok(removed)
}

/// Sweeps expired files (`> max_age`) and enforces an LRU byte quota
/// (`max_total_bytes`) inside `dir` via a pinned `dirfd`. Returns the number
/// of removed files.
pub fn sweep_staging_dir(dir: &Path, max_age: Duration, max_total_bytes: u64) -> io::Result<usize> {
    let dirfd = match open_verified_staging_dir(dir, false) {
        Ok(fd) => fd,
        Err(e)
            if matches!(
                e.kind(),
                io::ErrorKind::NotFound | io::ErrorKind::PermissionDenied
            ) =>
        {
            return Ok(0);
        }
        Err(e) => return Err(e),
    };
    sweep_staging_dirfd(dirfd.as_raw_fd(), max_age, max_total_bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::MetadataExt;

    fn scratch(name: &str) -> PathBuf {
        let tmp_root = if cfg!(target_os = "macos") {
            "/private/tmp"
        } else {
            "/tmp"
        };
        let dir = PathBuf::from(format!(
            "{tmp_root}/aim-staging-test-{name}-{}-{}",
            std::process::id(),
            generate_upload_id()
        ));
        let _ = fs::remove_dir_all(&dir);
        dir
    }

    #[test]
    fn sanitize_filename_strips_traversal_controls_and_preserves_extension() {
        assert_eq!(sanitize_filename("../../etc/passwd"), "passwd");
        assert_eq!(
            sanitize_filename(r"C:\Users\ada\My Shot (1).PNG"),
            "My-Shot-1.png"
        );
        assert_eq!(sanitize_filename(".."), "upload.bin");
        assert_eq!(sanitize_filename(""), "upload.bin");
        assert_eq!(sanitize_filename(".hidden.txt"), "hidden.txt");
        assert_eq!(
            sanitize_filename("foo\nbar\x00baz;rm -rf.json"),
            "foo-bar-baz-rm-rf.json"
        );
        assert_eq!(sanitize_filename("dir/.json"), "json");
        let long = format!("{}.png", "a".repeat(200));
        let sanitized = sanitize_filename(&long);
        assert!(sanitized.ends_with(".png"));
        assert!(sanitized.len() <= MAX_SANITIZED_FILENAME_LEN);
    }

    #[test]
    fn ensure_private_staging_dir_refuses_symlinks_and_sets_0700() {
        let dir = scratch("dir");
        ensure_private_staging_dir(&dir).unwrap();
        let meta = fs::symlink_metadata(&dir).unwrap();
        assert_eq!(meta.mode() & 0o777, 0o700);

        let target = scratch("target");
        fs::create_dir_all(&target).unwrap();
        let link = scratch("link");
        std::os::unix::fs::symlink(&target, &link).unwrap();
        let err = ensure_private_staging_dir(&link).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::PermissionDenied);

        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&target);
        let _ = fs::remove_file(&link);
    }

    #[test]
    fn staged_part_guard_cleans_up_on_drop_and_commits_atomically() {
        let dir = scratch("guard");

        // Dropped without commit -> `.part` is removed.
        let part_path = dir.join(".deadbeef00001111.part");
        {
            let mut g = StagedPartGuard::create(&dir, "deadbeef00001111", "shot.png").unwrap();
            g.write_all(b"partial").unwrap();
            assert!(part_path.exists());
        }
        assert!(!part_path.exists());

        // Committed -> final path exists at mode 0600, `.part` gone.
        let mut g = StagedPartGuard::create(&dir, "cafe0000babe1111", "shot.png").unwrap();
        g.write_all(b"hello png").unwrap();
        let final_path = g.commit().unwrap();
        assert!(final_path.is_file());
        assert!(
            final_path
                .file_name()
                .unwrap()
                .to_str()
                .unwrap()
                .ends_with("-shot.png")
        );
        assert_eq!(fs::read(&final_path).unwrap(), b"hello png");
        assert_eq!(
            fs::symlink_metadata(&final_path).unwrap().mode() & 0o777,
            0o600
        );

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn sweep_enforces_quota_evicting_oldest_files() {
        let dir = scratch("sweep");
        ensure_private_staging_dir(&dir).unwrap();

        let p1 = dir.join("1-a.bin");
        let p2 = dir.join("2-b.bin");
        let p3 = dir.join("3-c.bin");
        fs::write(&p1, vec![1u8; 100]).unwrap();
        std::thread::sleep(Duration::from_millis(20));
        fs::write(&p2, vec![2u8; 100]).unwrap();
        std::thread::sleep(Duration::from_millis(20));
        fs::write(&p3, vec![3u8; 100]).unwrap();

        let removed = sweep_staging_dir(&dir, Duration::from_secs(3600), 150).unwrap();
        assert_eq!(removed, 2);
        assert!(!p1.exists());
        assert!(!p2.exists());
        assert!(p3.exists());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn upload_id_validation_rejects_traversal_non_hex_and_utf8() {
        let dir = scratch("bad-id");
        for bad in [
            "",
            "../escape",
            "a/b",
            "deadbeef\0",
            "zzzz1234",
            "🦀🦀🦀🦀",
            &"a".repeat(65),
        ] {
            let err = StagedPartGuard::create(&dir, bad, "shot.png")
                .err()
                .expect("expected InvalidInput");
            assert_eq!(err.kind(), io::ErrorKind::InvalidInput, "id={bad:?}");
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn pinned_dirfd_defeats_parent_directory_symlink_swap_on_commit_and_drop() {
        let dir = scratch("swap-dir");
        let moved = scratch("swap-moved");
        let victim = scratch("swap-victim");
        fs::create_dir_all(&victim).unwrap();

        // 1. Commit case: swap `dir` -> symlink to `victim` BEFORE `commit()`.
        let mut g = StagedPartGuard::create(&dir, "0123456789abcdef", "payload.txt").unwrap();
        g.write_all(b"secret").unwrap();
        fs::rename(&dir, &moved).unwrap();
        std::os::unix::fs::symlink(&victim, &dir).unwrap();
        let committed_path = g.commit().unwrap();
        // Victim directory MUST remain completely untouched!
        assert_eq!(fs::read_dir(&victim).unwrap().count(), 0);
        // The file landed in the original pinned inode (`moved`), not `victim`.
        let file_name = committed_path.file_name().unwrap();
        assert_eq!(fs::read(moved.join(file_name)).unwrap(), b"secret");

        let _ = fs::remove_file(&dir);
        let _ = fs::remove_dir_all(&moved);

        // 2. Drop case: place a decoy `.part` file in `victim`, swap `dir` -> symlink
        // to `victim` BEFORE Drop, verify Drop unlinks ONLY in the pinned dir!
        let decoy = victim.join(".fedcba9876543210.part");
        fs::write(&decoy, b"do-not-delete").unwrap();
        {
            let mut g2 = StagedPartGuard::create(&dir, "fedcba9876543210", "drop.txt").unwrap();
            g2.write_all(b"partial").unwrap();
            fs::rename(&dir, &moved).unwrap();
            std::os::unix::fs::symlink(&victim, &dir).unwrap();
        }
        assert!(
            decoy.exists(),
            "Drop must NOT unlink files in symlink target"
        );
        assert!(!moved.join(".fedcba9876543210.part").exists());

        let _ = fs::remove_file(&dir);
        let _ = fs::remove_dir_all(&moved);
        let _ = fs::remove_dir_all(&victim);
    }

    #[test]
    fn sweep_excludes_unexpired_part_files_from_lru_quota_eviction() {
        let dir = scratch("part-lru");
        ensure_private_staging_dir(&dir).unwrap();

        let active_part = dir.join(".0123456789abcdef.part");
        let committed_old = dir.join("1-old.bin");
        let committed_new = dir.join("2-new.bin");

        // Write active `.part` FIRST (oldest mtime!) so naive LRU would evict it first.
        fs::write(&active_part, vec![9u8; 200]).unwrap();
        std::thread::sleep(Duration::from_millis(20));
        fs::write(&committed_old, vec![1u8; 100]).unwrap();
        std::thread::sleep(Duration::from_millis(20));
        fs::write(&committed_new, vec![2u8; 100]).unwrap();

        let removed = sweep_staging_dir(&dir, Duration::from_secs(3600), 250).unwrap();
        assert_eq!(removed, 2, "only committed files should be evicted");
        assert!(
            active_part.exists(),
            "unexpired in-flight .part upload must not be evicted by quota"
        );
        assert!(!committed_old.exists());
        assert!(!committed_new.exists());

        let _ = fs::remove_dir_all(&dir);
    }
}
