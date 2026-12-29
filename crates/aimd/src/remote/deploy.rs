//! Remote `aimd` / `aim` deployment and upgrade over hardened SSH.
//!
//! Downloads and SHA-256-verifies release archives locally (caching them under
//! `~/.nd7/cache/releases/v<version>/`) using `ureq` + hybrid PQ `rustls`, then
//! streams the verified archive over `ssh -T` stdin to install atomically into
//! `~/.local/bin/` (Linux) or `/Applications/Aim.app` (writable macOS remotes).
//! Because download and verification happen locally, remote hosts do not need
//! outbound internet access.

use std::{
    cmp::Ordering,
    fs::{self, OpenOptions},
    io::{self, Read, Write},
    os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    process::Stdio,
    time::Duration,
};

use sha2::{Digest, Sha256};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWriteExt},
    process::Command,
};

use super::ssh_config::{preferred_pq_ssh_kex_option, validate_ssh_target};

pub const DEFAULT_RELEASE_BASE_URL: &str = "https://github.com/nd7-dev/aim/releases/download";
pub const DEFAULT_APPCAST_URL: &str = "https://nd7.dev/aim/appcast.xml";

const PROBE_PREFIX: &str = "AIM_PROBE_V1 ";
const DEPLOY_PREFIX: &str = "AIM_DEPLOY_V1 ";
const MAX_SSH_STREAM_BYTES: usize = 64 * 1024;
const MAX_SUMS_BYTES: usize = 64 * 1024;
const MAX_APPCAST_BYTES: usize = 256 * 1024;
const MAX_ARCHIVE_BYTES: usize = 128 * 1024 * 1024;
const PROBE_TIMEOUT: Duration = Duration::from_secs(15);
const DEPLOY_TIMEOUT: Duration = Duration::from_secs(120);
const STOP_TIMEOUT: Duration = Duration::from_secs(20);
const HTTP_TIMEOUT: Duration = Duration::from_secs(90);

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemotePlatformProbe {
    pub os: String,
    pub arch: String,
    pub previous_version: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteInstallOutput {
    pub install_path: String,
    pub installed_version: Option<String>,
}

/// Normalizes `uname -s` output to `"linux"` or `"macos"`.
pub fn normalize_os(raw: &str) -> Result<String, String> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "linux" => Ok("linux".to_owned()),
        "darwin" | "macos" => Ok("macos".to_owned()),
        other => Err(format!(
            "unsupported remote OS `{other}` (supported: Linux, macOS)"
        )),
    }
}

/// Normalizes `uname -m` output to `"x86_64"` or `"aarch64"`.
pub fn normalize_arch(raw: &str) -> Result<String, String> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "x86_64" | "amd64" => Ok("x86_64".to_owned()),
        "aarch64" | "arm64" => Ok("aarch64".to_owned()),
        other => Err(format!(
            "unsupported remote architecture `{other}` (supported: x86_64, aarch64)"
        )),
    }
}

/// Strips optional leading `"aimd "` / `"v"` prefixes from `aimd --version` output.
pub fn parse_aimd_version_line(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.eq_ignore_ascii_case("none") {
        return None;
    }
    let after_name = trimmed
        .strip_prefix("aimd ")
        .or_else(|| trimmed.strip_prefix("aim "))
        .unwrap_or(trimmed)
        .trim();
    let token = after_name.split_whitespace().next()?;
    let ver = token.strip_prefix('v').unwrap_or(token);
    if ver.is_empty() {
        None
    } else {
        Some(ver.to_owned())
    }
}

/// Validates and normalizes a release version string (stripping any leading `v`).
pub fn validate_release_version(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    let v = trimmed.strip_prefix('v').unwrap_or(trimmed);
    if v.is_empty() || v.len() > 64 {
        return Err(format!("invalid release version `{raw}`"));
    }
    if v.contains("..")
        || !v
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_'))
    {
        return Err(format!(
            "release version `{raw}` contains disallowed characters"
        ));
    }
    Ok(v.to_owned())
}

/// Returns the expected release archive filename for `(os, arch, version)`.
pub fn release_archive_name(os: &str, arch: &str, version: &str) -> Result<String, String> {
    match (os, arch) {
        ("linux", "x86_64") => Ok(format!("aim-{version}-linux-x86_64.tar.gz")),
        ("linux", "aarch64") => Ok(format!("aim-{version}-linux-aarch64.tar.gz")),
        ("macos", "aarch64") => Ok(format!("Aim-{version}-arm64.zip")),
        _ => Err(format!(
            "no prebuilt Aim release archive for {os}/{arch} (supported: linux/x86_64, linux/aarch64, macos/aarch64)"
        )),
    }
}

/// Parses `<sparkle:shortVersionString>...</sparkle:shortVersionString>` from appcast XML.
pub fn parse_appcast_latest_version(xml: &str) -> Result<String, String> {
    let open = "<sparkle:shortVersionString>";
    let close = "</sparkle:shortVersionString>";
    let start = xml
        .find(open)
        .ok_or_else(|| "missing <sparkle:shortVersionString> in appcast.xml".to_owned())?
        + open.len();
    let rest = &xml[start..];
    let end = rest
        .find(close)
        .ok_or_else(|| "unterminated <sparkle:shortVersionString> in appcast.xml".to_owned())?;
    validate_release_version(&rest[..end])
}

/// Extracts the expected lowercase hex SHA-256 digest for `archive_name` from `SHA256SUMS.txt`.
pub fn parse_sha256_sums(sums_text: &str, archive_name: &str) -> Result<String, String> {
    for line in sums_text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let mut parts = trimmed.split_whitespace();
        let Some(hex) = parts.next() else { continue };
        let Some(file_raw) = parts.next() else {
            continue;
        };
        let file = file_raw.trim_start_matches('*');
        if file == archive_name {
            if hex.len() != 64 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
                return Err(format!(
                    "malformed SHA-256 digest for `{archive_name}` in SHA256SUMS.txt"
                ));
            }
            return Ok(hex.to_ascii_lowercase());
        }
    }
    Err(format!(
        "no SHA-256 entry for `{archive_name}` in SHA256SUMS.txt (was this release built with Linux binaries?)"
    ))
}

/// Computes lowercase hex SHA-256 of `bytes`.
pub fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

/// Parses `AIM_PROBE_V1 <os>|<arch>|<version>` ignoring any MOTD noise.
pub fn parse_probe_stdout(stdout: &str) -> Result<RemotePlatformProbe, String> {
    for line in stdout.lines() {
        if let Some(payload) = line.trim().strip_prefix(PROBE_PREFIX) {
            let mut parts = payload.splitn(3, '|');
            let raw_os = parts
                .next()
                .ok_or_else(|| "missing OS in remote probe output".to_owned())?;
            let raw_arch = parts
                .next()
                .ok_or_else(|| "missing arch in remote probe output".to_owned())?;
            let raw_ver = parts.next().unwrap_or("");
            return Ok(RemotePlatformProbe {
                os: normalize_os(raw_os)?,
                arch: normalize_arch(raw_arch)?,
                previous_version: parse_aimd_version_line(raw_ver),
            });
        }
    }
    Err("no `AIM_PROBE_V1` sentinel found in SSH probe output".to_owned())
}

/// Parses `AIM_DEPLOY_V1 <install_path>|<version>` ignoring any MOTD noise.
pub fn parse_deploy_stdout(stdout: &str) -> Result<RemoteInstallOutput, String> {
    for line in stdout.lines() {
        if let Some(payload) = line.trim().strip_prefix(DEPLOY_PREFIX) {
            let mut parts = payload.splitn(2, '|');
            let install_path = parts
                .next()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "missing install_path in deploy output".to_owned())?
                .to_owned();
            let raw_ver = parts.next().unwrap_or("");
            return Ok(RemoteInstallOutput {
                install_path,
                installed_version: parse_aimd_version_line(raw_ver),
            });
        }
    }
    Err("no `AIM_DEPLOY_V1` sentinel found in SSH deploy output".to_owned())
}

fn parse_semver_parts(s: &str) -> (Vec<u64>, Option<&str>) {
    let s = s.trim().strip_prefix('v').unwrap_or(s.trim());
    let no_build = s.split('+').next().unwrap_or(s);
    let (core, pre) = match no_build.split_once('-') {
        Some((c, p)) => (c, Some(p)),
        None => (no_build, None),
    };
    let nums: Vec<u64> = core
        .split('.')
        .map(|seg| seg.parse::<u64>().unwrap_or(0))
        .collect();
    (nums, pre)
}

/// Semver comparison matching Aim's macOS `Nd7dLocator.isVersion(_:newerThan:)`:
/// compares numeric `major.minor.patch` first, then prerelease identifiers where
/// a stable release (`0.1.0`) is newer than a prerelease (`0.1.0-canary.19`), and
/// numeric prerelease segments compare numerically (`canary.20 > canary.9`).
pub fn compare_versions(a: &str, b: &str) -> Ordering {
    let (a_core, a_pre) = parse_semver_parts(a);
    let (b_core, b_pre) = parse_semver_parts(b);
    let max_len = a_core.len().max(b_core.len());
    for i in 0..max_len {
        let av = *a_core.get(i).unwrap_or(&0);
        let bv = *b_core.get(i).unwrap_or(&0);
        match av.cmp(&bv) {
            Ordering::Equal => {}
            ord => return ord,
        }
    }

    match (a_pre, b_pre) {
        (None, None) => Ordering::Equal,
        (None, Some(_)) => Ordering::Greater,
        (Some(_), None) => Ordering::Less,
        (Some(ap), Some(bp)) => {
            let a_parts: Vec<&str> = ap.split('.').collect();
            let b_parts: Vec<&str> = bp.split('.').collect();
            let len = a_parts.len().max(b_parts.len());
            for i in 0..len {
                match (a_parts.get(i), b_parts.get(i)) {
                    (None, None) => break,
                    (None, Some(_)) => return Ordering::Less,
                    (Some(_), None) => return Ordering::Greater,
                    (Some(x), Some(y)) => {
                        let ord = match (x.parse::<u64>(), y.parse::<u64>()) {
                            (Ok(xn), Ok(yn)) => xn.cmp(&yn),
                            (Ok(_), Err(_)) => Ordering::Less,
                            (Err(_), Ok(_)) => Ordering::Greater,
                            (Err(_), Err(_)) => x.cmp(y),
                        };
                        if ord != Ordering::Equal {
                            return ord;
                        }
                    }
                }
            }
            Ordering::Equal
        }
    }
}

/// Returns `true` when `candidate` is strictly newer than `current`.
pub fn is_version_newer(candidate: &str, current: &str) -> bool {
    compare_versions(candidate, current) == Ordering::Greater
}

fn http_agent() -> ureq::Agent {
    let tls_config = ureq::tls::TlsConfig::builder()
        .provider(ureq::tls::TlsProvider::Rustls)
        .unversioned_rustls_crypto_provider(nd7_core::pqc::crypto_provider())
        .build();
    ureq::Agent::new_with_config(
        ureq::Agent::config_builder()
            .tls_config(tls_config)
            .timeout_global(Some(HTTP_TIMEOUT))
            .build(),
    )
}

fn http_get_bytes(url: &str, max_bytes: usize) -> Result<Vec<u8>, String> {
    let agent = http_agent();
    let resp = agent
        .get(url)
        .header("User-Agent", concat!("aimd/", env!("CARGO_PKG_VERSION")))
        .call()
        .map_err(|e| format!("HTTP GET {url} failed: {e}"))?;
    let mut reader = resp.into_body().into_reader().take((max_bytes + 1) as u64);
    let mut buf = Vec::new();
    reader
        .read_to_end(&mut buf)
        .map_err(|e| format!("failed reading response body from {url}: {e}"))?;
    if buf.len() > max_bytes {
        return Err(format!(
            "response from {url} exceeded size limit ({max_bytes} bytes)"
        ));
    }
    Ok(buf)
}

fn release_cache_dir(version: &str) -> Option<PathBuf> {
    let home = std::env::var_os("HOME")?;
    Some(
        PathBuf::from(home)
            .join(".nd7")
            .join("cache")
            .join("releases")
            .join(format!("v{version}")),
    )
}

fn write_private_atomic(path: &Path, bytes: &[u8]) -> io::Result<()> {
    if let Some(parent) = path.parent() {
        let mut builder = fs::DirBuilder::new();
        builder.recursive(true).mode(0o700);
        builder.create(parent)?;
    }
    let tmp = path.with_extension(format!("tmp.{}", std::process::id()));
    let mut f = OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .mode(0o600)
        .open(&tmp)?;
    f.write_all(bytes)?;
    f.sync_all()?;
    drop(f);
    fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600))?;
    fs::rename(&tmp, path)?;
    Ok(())
}

/// Resolves `"latest"` against `nd7.dev/aim/appcast.xml`, or validates an explicit version.
pub async fn resolve_target_version(requested: Option<&str>) -> Result<String, String> {
    match requested.map(str::trim).filter(|s| !s.is_empty()) {
        None => validate_release_version(env!("CARGO_PKG_VERSION")),
        Some(v) if v.eq_ignore_ascii_case("latest") => {
            let url =
                std::env::var("AIM_APPCAST_URL").unwrap_or_else(|_| DEFAULT_APPCAST_URL.to_owned());
            tokio::task::spawn_blocking(move || {
                let bytes = http_get_bytes(&url, MAX_APPCAST_BYTES)?;
                let xml = String::from_utf8(bytes)
                    .map_err(|e| format!("appcast.xml is not valid UTF-8: {e}"))?;
                parse_appcast_latest_version(&xml)
            })
            .await
            .map_err(|e| format!("appcast fetch task failed: {e}"))?
        }
        Some(v) => validate_release_version(v),
    }
}

/// Loads a release archive either from an explicit local `archive_path` override or
/// from GitHub Releases (with SHA-256 verification and local caching).
pub async fn fetch_verified_archive(
    os: &str,
    arch: &str,
    version: &str,
    archive_path: Option<&str>,
) -> Result<Vec<u8>, String> {
    if let Some(local_path) = archive_path {
        let p = PathBuf::from(local_path);
        return tokio::task::spawn_blocking(move || {
            let meta = fs::metadata(&p)
                .map_err(|e| format!("failed to stat local archive `{}`: {e}", p.display()))?;
            if meta.len() as usize > MAX_ARCHIVE_BYTES {
                return Err(format!(
                    "local archive `{}` exceeds maximum size ({MAX_ARCHIVE_BYTES} bytes)",
                    p.display()
                ));
            }
            fs::read(&p).map_err(|e| format!("failed to read `{}`: {e}", p.display()))
        })
        .await
        .map_err(|e| format!("local archive read task failed: {e}"))?;
    }

    let archive_name = release_archive_name(os, arch, version)?;
    let version_owned = version.to_owned();
    let release_base = std::env::var("AIM_RELEASE_BASE_URL")
        .unwrap_or_else(|_| DEFAULT_RELEASE_BASE_URL.to_owned());

    tokio::task::spawn_blocking(move || {
        let base = release_base.trim_end_matches('/');
        let sums_url = format!("{base}/v{version_owned}/SHA256SUMS.txt");
        let archive_url = format!("{base}/v{version_owned}/{archive_name}");
        let cache_dir = release_cache_dir(&version_owned);
        let cached_archive = cache_dir.as_ref().map(|d| d.join(&archive_name));
        let cached_sums = cache_dir.as_ref().map(|d| d.join("SHA256SUMS.txt"));

        // Fetch SHA256SUMS.txt (falling back to cached copy only if offline and cache exists).
        let sums_text = match http_get_bytes(&sums_url, MAX_SUMS_BYTES) {
            Ok(bytes) => {
                let text = String::from_utf8(bytes)
                    .map_err(|e| format!("SHA256SUMS.txt is not valid UTF-8: {e}"))?;
                if let Some(ref p) = cached_sums {
                    let _ = write_private_atomic(p, text.as_bytes());
                }
                text
            }
            Err(fetch_err) => {
                if let Some(ref p) = cached_sums
                    && let Ok(text) = fs::read_to_string(p)
                {
                    text
                } else {
                    return Err(fetch_err);
                }
            }
        };

        let expected_sha = parse_sha256_sums(&sums_text, &archive_name)?;

        // Reuse cached archive if its SHA-256 matches the authoritative checksum.
        if let Some(ref p) = cached_archive
            && let Ok(bytes) = fs::read(p)
            && sha256_hex(&bytes) == expected_sha
        {
            return Ok(bytes);
        }

        let bytes = http_get_bytes(&archive_url, MAX_ARCHIVE_BYTES)?;
        let actual_sha = sha256_hex(&bytes);
        if actual_sha != expected_sha {
            return Err(format!(
                "SHA-256 mismatch for {archive_name}: expected {expected_sha}, got {actual_sha}"
            ));
        }

        if let Some(ref p) = cached_archive {
            let _ = write_private_atomic(p, &bytes);
        }
        Ok(bytes)
    })
    .await
    .map_err(|e| format!("release download task failed: {e}"))?
}

async fn read_bounded_and_drain<R: AsyncRead + Unpin>(
    mut reader: R,
    limit: usize,
) -> io::Result<Vec<u8>> {
    let mut captured = Vec::new();
    let mut chunk = [0u8; 4096];
    loop {
        let n = reader.read(&mut chunk).await?;
        if n == 0 {
            break;
        }
        if captured.len() < limit {
            let take = n.min(limit - captured.len());
            captured.extend_from_slice(&chunk[..take]);
        }
    }
    Ok(captured)
}

fn build_hardened_ssh_command(target: &str, remote_cmd: &str) -> Command {
    let mut cmd = Command::new("ssh");
    cmd.args([
        "-T",
        "-e",
        "none",
        "-o",
        "BatchMode=yes",
        "-o",
        "ConnectTimeout=8",
    ]);
    if let Some(kex_opt) = preferred_pq_ssh_kex_option() {
        cmd.args(["-o", kex_opt]);
    }
    cmd.args(["--", target, remote_cmd])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    cmd
}

async fn run_ssh_command(
    ssh_target: &str,
    remote_cmd: &str,
    stdin_payload: Option<&[u8]>,
    timeout: Duration,
    op_label: &str,
) -> Result<(String, String), String> {
    let target = validate_ssh_target(ssh_target)?;
    let mut cmd = build_hardened_ssh_command(&target, remote_cmd);
    if stdin_payload.is_some() {
        cmd.stdin(Stdio::piped());
    } else {
        cmd.stdin(Stdio::null());
    }

    let mut child = cmd
        .spawn()
        .map_err(|e| format!("failed to spawn ssh ({op_label}) for {target}: {e}"))?;
    let mut stdin_pipe = child.stdin.take();
    let stdout_pipe = child
        .stdout
        .take()
        .ok_or_else(|| format!("missing ssh stdout ({op_label})"))?;
    let stderr_pipe = child
        .stderr
        .take()
        .ok_or_else(|| format!("missing ssh stderr ({op_label})"))?;

    let io_and_wait = async {
        let write_fut = async {
            if let (Some(mut pipe), Some(bytes)) = (stdin_pipe.take(), stdin_payload) {
                let res = pipe.write_all(bytes).await;
                let _ = pipe.shutdown().await;
                res
            } else {
                Ok(())
            }
        };
        let (write_res, out_res, err_res, status_res) = tokio::join!(
            write_fut,
            read_bounded_and_drain(stdout_pipe, MAX_SSH_STREAM_BYTES),
            read_bounded_and_drain(stderr_pipe, MAX_SSH_STREAM_BYTES),
            child.wait()
        );
        let status = status_res?;
        Ok::<_, io::Error>((
            write_res,
            out_res.unwrap_or_default(),
            err_res.unwrap_or_default(),
            status,
        ))
    };

    let (write_res, stdout_bytes, stderr_bytes, status) =
        match tokio::time::timeout(timeout, io_and_wait).await {
            Ok(Ok(ok)) => ok,
            Ok(Err(e)) => return Err(format!("SSH {op_label} wait failed for {target}: {e}")),
            Err(_) => {
                let _ = child.kill().await;
                let _ = child.wait().await;
                return Err(format!("SSH {op_label} timed out for {target}"));
            }
        };

    let stdout = String::from_utf8_lossy(&stdout_bytes).into_owned();
    let stderr = String::from_utf8_lossy(&stderr_bytes).into_owned();

    if !status.success() {
        let code = status.code().unwrap_or(-1);
        let detail = stderr.trim();
        let write_detail = write_res
            .err()
            .map(|e| format!("; stdin: {e}"))
            .unwrap_or_default();
        return Err(format!(
            "SSH {op_label} failed for {target} (exit {code}){}{write_detail}",
            if detail.is_empty() {
                String::new()
            } else {
                format!(": {detail}")
            }
        ));
    }
    if let Err(e) = write_res {
        return Err(format!(
            "SSH {op_label} stdin write failed for {target}: {e}"
        ));
    }

    Ok((stdout, stderr))
}

/// Probes remote OS, architecture, and currently installed `aimd` version over SSH.
pub async fn probe_remote_platform(ssh_target: &str) -> Result<RemotePlatformProbe, String> {
    let remote_cmd = concat!(
        "sh -c '",
        "PATH=\"$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:/Applications/Aim.app/Contents/MacOS:$PATH\"; ",
        "v=\"$(aimd --version 2>/dev/null | head -n 1 || true)\"; ",
        "printf \"AIM_PROBE_V1 %s|%s|%s\\n\" \"$(uname -s)\" \"$(uname -m)\" \"$v\"'"
    );
    let (stdout, stderr) = run_ssh_command(
        ssh_target,
        remote_cmd,
        None,
        PROBE_TIMEOUT,
        "platform probe",
    )
    .await?;
    parse_probe_stdout(&stdout).map_err(|e| {
        if stderr.trim().is_empty() {
            format!("{e} on {ssh_target}")
        } else {
            format!("{e} on {ssh_target} (stderr: {})", stderr.trim())
        }
    })
}

/// Streams a verified release archive over `ssh -T` stdin and installs `aimd` + `aim`
/// atomically on the remote Linux or macOS host.
pub async fn stream_install_archive(
    ssh_target: &str,
    os: &str,
    archive_bytes: &[u8],
) -> Result<RemoteInstallOutput, String> {
    let remote_cmd = match os {
        "linux" => concat!(
            "sh -c 'set -eu; ",
            "d=\"$(mktemp -d \"${TMPDIR:-/tmp}/aim-deploy.XXXXXX\")\"; ",
            "trap \"rm -rf \\\"$d\\\"\" EXIT INT TERM; ",
            "tar -xzf - -C \"$d\"; ",
            "test -f \"$d/aimd\" && test -f \"$d/aim\"; ",
            "mkdir -p \"$HOME/.local/bin\"; ",
            "cp \"$d/aimd\" \"$HOME/.local/bin/.aimd.tmp.$$\"; ",
            "chmod 0755 \"$HOME/.local/bin/.aimd.tmp.$$\"; ",
            "mv -f \"$HOME/.local/bin/.aimd.tmp.$$\" \"$HOME/.local/bin/aimd\"; ",
            "cp \"$d/aim\" \"$HOME/.local/bin/.aim.tmp.$$\"; ",
            "chmod 0755 \"$HOME/.local/bin/.aim.tmp.$$\"; ",
            "mv -f \"$HOME/.local/bin/.aim.tmp.$$\" \"$HOME/.local/bin/aim\"; ",
            "ver=\"$(\"$HOME/.local/bin/aimd\" --version 2>/dev/null | head -n 1 || true)\"; ",
            "printf \"AIM_DEPLOY_V1 %s|%s\\n\" \"$HOME/.local/bin/aimd\" \"$ver\"'"
        ),
        "macos" => concat!(
            "sh -c 'set -eu; ",
            "d=\"$(mktemp -d \"${TMPDIR:-/tmp}/aim-deploy.XXXXXX\")\"; ",
            "trap \"rm -rf \\\"$d\\\"\" EXIT INT TERM; ",
            "cat > \"$d/Aim.zip\"; ",
            "ditto -x -k \"$d/Aim.zip\" \"$d/extract\"; ",
            "test -d \"$d/extract/Aim.app\"; ",
            "mkdir -p \"$HOME/.local/bin\"; ",
            "if [ -w /Applications ] && { [ ! -e /Applications/Aim.app ] || [ -w /Applications/Aim.app ]; }; then ",
            "rm -rf /Applications/Aim.app; ",
            "ditto \"$d/extract/Aim.app\" /Applications/Aim.app; ",
            "xattr -dr com.apple.quarantine /Applications/Aim.app 2>/dev/null || true; ",
            "ln -sf /Applications/Aim.app/Contents/Resources/bin/aim \"$HOME/.local/bin/aim\"; ",
            "ln -sf /Applications/Aim.app/Contents/MacOS/aimd \"$HOME/.local/bin/aimd\"; ",
            "ln -sf /Applications/Aim.app/Contents/MacOS/nd7 \"$HOME/.local/bin/nd7\"; ",
            "ln -sf /Applications/Aim.app/Contents/MacOS/nd7-exec \"$HOME/.local/bin/nd7-exec\"; ",
            "inst=\"/Applications/Aim.app/Contents/MacOS/aimd\"; ",
            "else ",
            "cp \"$d/extract/Aim.app/Contents/MacOS/aimd\" \"$HOME/.local/bin/.aimd.tmp.$$\"; ",
            "chmod 0755 \"$HOME/.local/bin/.aimd.tmp.$$\"; ",
            "mv -f \"$HOME/.local/bin/.aimd.tmp.$$\" \"$HOME/.local/bin/aimd\"; ",
            "cp \"$d/extract/Aim.app/Contents/Resources/bin/aim\" \"$HOME/.local/bin/.aim.tmp.$$\"; ",
            "chmod 0755 \"$HOME/.local/bin/.aim.tmp.$$\"; ",
            "mv -f \"$HOME/.local/bin/.aim.tmp.$$\" \"$HOME/.local/bin/aim\"; ",
            "inst=\"$HOME/.local/bin/aimd\"; ",
            "fi; ",
            "ver=\"$(\"$inst\" --version 2>/dev/null | head -n 1 || true)\"; ",
            "printf \"AIM_DEPLOY_V1 %s|%s\\n\" \"$inst\" \"$ver\"'"
        ),
        other => {
            return Err(format!("unsupported remote OS `{other}` for install"));
        }
    };

    let (stdout, stderr) = run_ssh_command(
        ssh_target,
        remote_cmd,
        Some(archive_bytes),
        DEPLOY_TIMEOUT,
        "archive deploy",
    )
    .await?;

    parse_deploy_stdout(&stdout).map_err(|e| {
        if stderr.trim().is_empty() {
            format!("{e} on {ssh_target}")
        } else {
            format!("{e} on {ssh_target} (stderr: {})", stderr.trim())
        }
    })
}

/// Gracefully stops any running `aimd` on the remote host (preserving its session
/// snapshot so the next `aimd remote-accept` restores all sessions on the new binary).
pub async fn stop_remote_aimd_gracefully(ssh_target: &str) -> Result<(), String> {
    let remote_cmd = concat!(
        "sh -c '",
        "PATH=\"$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:/Applications/Aim.app/Contents/MacOS:$PATH\"; ",
        "aim server stop >/dev/null 2>&1 || true'"
    );
    let _ = run_ssh_command(ssh_target, remote_cmd, None, STOP_TIMEOUT, "daemon stop").await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_os_arch_and_archive_names() {
        assert_eq!(normalize_os("Linux\n").unwrap(), "linux");
        assert_eq!(normalize_os("Darwin").unwrap(), "macos");
        assert!(normalize_os("FreeBSD").is_err());

        assert_eq!(normalize_arch("x86_64").unwrap(), "x86_64");
        assert_eq!(normalize_arch("amd64").unwrap(), "x86_64");
        assert_eq!(normalize_arch("aarch64").unwrap(), "aarch64");
        assert_eq!(normalize_arch("arm64").unwrap(), "aarch64");
        assert!(normalize_arch("riscv64").is_err());

        assert_eq!(
            release_archive_name("linux", "x86_64", "0.1.0-canary.19").unwrap(),
            "aim-0.1.0-canary.19-linux-x86_64.tar.gz"
        );
        assert_eq!(
            release_archive_name("linux", "aarch64", "0.1.0-canary.19").unwrap(),
            "aim-0.1.0-canary.19-linux-aarch64.tar.gz"
        );
        assert_eq!(
            release_archive_name("macos", "aarch64", "0.1.0-canary.19").unwrap(),
            "Aim-0.1.0-canary.19-arm64.zip"
        );
        assert!(release_archive_name("macos", "x86_64", "0.1.0-canary.19").is_err());
    }

    #[test]
    fn validates_versions_and_rejects_traversal() {
        assert_eq!(
            validate_release_version("v0.1.0-canary.19").unwrap(),
            "0.1.0-canary.19"
        );
        assert_eq!(
            validate_release_version("0.1.0-canary.20").unwrap(),
            "0.1.0-canary.20"
        );
        assert!(validate_release_version("").is_err());
        assert!(validate_release_version("../evil").is_err());
        assert!(validate_release_version("0.1.0;rm -rf /").is_err());
    }

    #[test]
    fn parses_appcast_and_sha256sums() {
        let xml = r#"<item><sparkle:shortVersionString>0.1.0-canary.19</sparkle:shortVersionString></item>"#;
        assert_eq!(
            parse_appcast_latest_version(xml).unwrap(),
            "0.1.0-canary.19"
        );

        let digest = "a".repeat(64);
        let sums = format!(
            "# comment\n{digest}  aim-0.1.0-canary.19-linux-x86_64.tar.gz\n{} *Aim-0.1.0-canary.19-arm64.zip\n",
            "b".repeat(64)
        );
        assert_eq!(
            parse_sha256_sums(&sums, "aim-0.1.0-canary.19-linux-x86_64.tar.gz").unwrap(),
            digest
        );
        assert_eq!(
            parse_sha256_sums(&sums, "Aim-0.1.0-canary.19-arm64.zip").unwrap(),
            "b".repeat(64)
        );
        assert!(parse_sha256_sums(&sums, "missing.tar.gz").is_err());
    }

    #[test]
    fn parses_probe_and_deploy_sentinels_ignoring_motd() {
        let probe_out = "Welcome to Ubuntu!\nAIM_PROBE_V1 Linux|x86_64|aimd 0.1.0-canary.18\n";
        let probe = parse_probe_stdout(probe_out).unwrap();
        assert_eq!(probe.os, "linux");
        assert_eq!(probe.arch, "x86_64");
        assert_eq!(probe.previous_version.as_deref(), Some("0.1.0-canary.18"));

        let fresh = parse_probe_stdout("AIM_PROBE_V1 Linux|aarch64|\n").unwrap();
        assert_eq!(fresh.os, "linux");
        assert_eq!(fresh.arch, "aarch64");
        assert_eq!(fresh.previous_version, None);

        let deploy = parse_deploy_stdout(
            "motd line\nAIM_DEPLOY_V1 /home/ubuntu/.local/bin/aimd|aimd 0.1.0-canary.19\n",
        )
        .unwrap();
        assert_eq!(deploy.install_path, "/home/ubuntu/.local/bin/aimd");
        assert_eq!(deploy.installed_version.as_deref(), Some("0.1.0-canary.19"));
    }

    #[test]
    fn compares_canary_and_stable_semver_versions() {
        assert!(is_version_newer("0.1.0-canary.19", "0.1.0-canary.18"));
        assert!(is_version_newer("0.1.0-canary.20", "0.1.0-canary.9"));
        assert!(is_version_newer("0.1.0", "0.1.0-canary.19"));
        assert!(!is_version_newer("0.1.0-canary.19", "0.1.0-canary.19"));
        assert!(!is_version_newer("0.1.0-canary.18", "0.1.0-canary.19"));
        assert!(!is_version_newer("0.1.0-canary.19", "0.1.0"));
    }
}
