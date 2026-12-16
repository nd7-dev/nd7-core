//! Secure per-UID file staging for `file.upload` (remote drag-and-drop,
//! clipboard image paste, and `aim upload`).
//!
//! Security invariants:
//! - Staging root defaults to `/tmp/aim-paste-<uid>` (mode `0700`, verified via
//!   `symlink_metadata` to be a real directory owned by `geteuid()`).
//! - Temporary `.part` files are created with `O_CREAT | O_EXCL | O_NOFOLLOW`
//!   at mode `0600` and automatically unlinked on drop unless committed.
//! - Filenames are stripped of path components and shell-unsafe characters while
//!   preserving extensions so coding agents (`agy`, Claude Code, Codex) still
//!   recognize image/PDF/document MIME types.
//! - Periodic TTL (24h) + LRU quota (512 MiB) eviction prevents unbounded disk use.

use std::{
    env, fs,
    io::{self, Write},
    os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt},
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

/// Ensures `dir` exists as a real (non-symlink) directory owned by `current_uid()`
/// with owner-only `0700` permissions. Refuses symlinks or foreign-owned directories.
pub fn ensure_private_staging_dir(dir: &Path) -> io::Result<()> {
    let expected_uid = current_uid();
    match fs::symlink_metadata(dir) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.is_dir() {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    format!(
                        "staging path {} is not a real directory (refusing symlink/non-dir)",
                        dir.display()
                    ),
                ));
            }
            if meta.uid() != expected_uid {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    format!(
                        "staging directory {} is owned by uid {} (expected {})",
                        dir.display(),
                        meta.uid(),
                        expected_uid
                    ),
                ));
            }
            if (meta.mode() & 0o077) != 0 {
                fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
            }
            Ok(())
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => {
            let mut builder = fs::DirBuilder::new();
            builder.recursive(true).mode(0o700);
            builder.create(dir)?;
            // Re-verify after creation in case of a TOCTOU race in shared `/tmp`.
            let meta = fs::symlink_metadata(dir)?;
            if meta.file_type().is_symlink() || !meta.is_dir() || meta.uid() != expected_uid {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    format!("staging directory {} failed ownership check", dir.display()),
                ));
            }
            fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
            Ok(())
        }
        Err(e) => Err(e),
    }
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

/// RAII staging handle for an in-flight upload.
///
/// Writes to a `0600` `.part` file created with `O_CREAT | O_EXCL | O_NOFOLLOW`
/// and atomically renames it into `final_path` on [`commit`]. Dropping without
/// committing deletes the `.part` file automatically.
pub struct StagedPartGuard {
    file: Option<fs::File>,
    part_path: PathBuf,
    final_path: PathBuf,
    committed: bool,
}

impl StagedPartGuard {
    pub fn create(dir: &Path, upload_id: &str, raw_filename: &str) -> io::Result<Self> {
        ensure_private_staging_dir(dir)?;
        let sanitized = sanitize_filename(raw_filename);
        let ts = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs();
        let short_id = &upload_id[..upload_id.len().min(8)];
        let final_name = format!("{ts}-{short_id}-{sanitized}");
        let part_name = format!(".{upload_id}.part");

        let part_path = dir.join(part_name);
        let final_path = dir.join(final_name);

        let file = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&part_path)?;

        Ok(Self {
            file: Some(file),
            part_path,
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
        fs::rename(&self.part_path, &self.final_path)?;
        self.committed = true;
        Ok(self.final_path.clone())
    }
}

impl Drop for StagedPartGuard {
    fn drop(&mut self) {
        if !self.committed {
            self.file.take();
            let _ = fs::remove_file(&self.part_path);
        }
    }
}

/// Sweeps expired files (`> max_age`) and enforces an LRU byte quota
/// (`max_total_bytes`) inside `dir`. Returns the number of removed files.
pub fn sweep_staging_dir(dir: &Path, max_age: Duration, max_total_bytes: u64) -> io::Result<usize> {
    let meta = match fs::symlink_metadata(dir) {
        Ok(m) => m,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(0),
        Err(e) => return Err(e),
    };
    if meta.file_type().is_symlink() || !meta.is_dir() || meta.uid() != current_uid() {
        return Ok(0);
    }

    let now = SystemTime::now();
    let mut removed = 0usize;
    let mut kept: Vec<(PathBuf, SystemTime, u64)> = Vec::new();
    let mut total_bytes: u64 = 0;

    for entry in fs::read_dir(dir)? {
        let entry = match entry {
            Ok(e) => e,
            Err(_) => continue,
        };
        let path = entry.path();
        let Ok(fmeta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if !fmeta.file_type().is_file() {
            continue;
        }
        let mtime = fmeta.modified().unwrap_or(UNIX_EPOCH);
        let age = now.duration_since(mtime).unwrap_or_default();
        let is_part = path
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|n| n.ends_with(".part"));

        let expired = if is_part {
            age > DEFAULT_PART_TTL.min(max_age)
        } else {
            age > max_age
        };
        if expired {
            if fs::remove_file(&path).is_ok() {
                removed += 1;
            }
            continue;
        }
        let len = fmeta.len();
        total_bytes = total_bytes.saturating_add(len);
        kept.push((path, mtime, len));
    }

    if total_bytes > max_total_bytes {
        // Evict oldest files first (LRU by mtime).
        kept.sort_by_key(|(_, mtime, _)| *mtime);
        for (path, _, len) in kept {
            if total_bytes <= max_total_bytes {
                break;
            }
            if fs::remove_file(&path).is_ok() {
                total_bytes = total_bytes.saturating_sub(len);
                removed += 1;
            }
        }
    }

    Ok(removed)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(name: &str) -> PathBuf {
        let dir = PathBuf::from(format!(
            "/private/tmp/aim-staging-test-{name}-{}-{}",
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
        let part_path = {
            let mut g = StagedPartGuard::create(&dir, "deadbeef00001111", "shot.png").unwrap();
            g.write_all(b"partial").unwrap();
            assert!(g.part_path.exists());
            g.part_path.clone()
        };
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
}
