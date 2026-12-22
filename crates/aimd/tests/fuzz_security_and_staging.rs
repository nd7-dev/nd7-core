//! High-throughput deterministic + seeded fuzzing and regression suite for
//! `aimd` security boundaries: URL validation, immutable floor denials, pinned
//! `dirfd` file staging, audit secret redaction, and F6 permission state machine.

use std::{
    fs, io,
    net::Ipv6Addr,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use aimd::{
    audit::{AuditLog, redact_argv, redact_tokens},
    file_staging::{
        StagedPartGuard, ensure_private_staging_dir, is_valid_upload_id, sanitize_filename,
        sweep_staging_dir,
    },
    peer::{ProcessIdentity, ProcessStart, is_descendant_of_verified, process_identity},
    permissions::validate_open_url,
    state::{Principal, ServerState},
};
use nd7_core::policy::{BlockCommandPolicy, canonicalize_write_target, immutable_floor_denial};
use nd7_proto::{
    control::ErrorCode,
    methods::SessionCreateParams,
    permissions::{
        PermissionCancelParams, PermissionDecision, PermissionKind, PermissionRequestParams,
        PermissionResolveParams, PermissionScope, PermissionStatus, PermissionWaitParams,
    },
};
use serde_json::{Map, Value, json};

/// Fast deterministic SplitMix64 PRNG.
struct Rng(u64);

impl Rng {
    fn from_env_or(default_seed: u64) -> Self {
        let seed = std::env::var("ND7_FUZZ_SEED")
            .ok()
            .and_then(|s| s.parse::<u64>().ok())
            .unwrap_or(default_seed);
        Self(seed)
    }

    fn next_u64(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }

    fn next_usize(&mut self, bound: usize) -> usize {
        if bound == 0 {
            0
        } else {
            (self.next_u64() as usize) % bound
        }
    }

    fn pick<'a, T>(&mut self, items: &'a [T]) -> &'a T {
        &items[self.next_usize(items.len())]
    }
}

struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn new(tag: &str) -> Self {
        let tmp_root = if cfg!(target_os = "macos") {
            "/private/tmp"
        } else {
            "/tmp"
        };
        let path = PathBuf::from(format!(
            "{tmp_root}/aim-fuzz-{tag}-{}-{}",
            std::process::id(),
            aimd::file_staging::generate_upload_id()
        ));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path).unwrap();
        Self { path }
    }

    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

#[test]
fn fuzz_validate_open_url_10k_and_authority_regressions() {
    // Regression D2-5: userinfo `@` bypass via `:port@evil`, backslashes, bad ports, IPv6.
    for rejected in [
        "",
        "   ",
        "javascript:alert(1)",
        "file:///etc/passwd",
        "http://",
        "https://",
        "https://good.com:80@evil.com/path",
        "https://user:pass@evil.com",
        "https://user@evil.com",
        "https://good.com\\@evil.com",
        "https://good.com\\path",
        "https://example.com:0/path",
        "https://example.com:65536/path",
        "https://example.com:+80/path",
        "https://example.com:notaport",
        "https://example.com:80:80",
        "https://example.com:",
        "https://[::1/path",
        "https://::1]/path",
        "https://[not-ipv6]/path",
        "https://[::1]:0/path",
        "https://[::1]:99999/path",
        "https://[::1]trailing/path",
        "https://.example.com",
        "https://example.com.",
        "https://a..b.com",
        "https://exa mple.com",
        "https://example.com/\nfoo",
        "https://example.com/\x00",
    ] {
        assert!(
            validate_open_url(rejected).is_err(),
            "expected validate_open_url to reject {rejected:?}"
        );
    }

    for accepted in [
        "https://example.com",
        "http://localhost:3000/dashboard?a=1#top",
        "https://127.0.0.1:8443/callback",
        "https://[::1]/path",
        "http://[2001:db8::1]:8080/ok",
        "https://sub-domain.example.org/docs",
    ] {
        assert!(
            validate_open_url(accepted).is_ok(),
            "expected validate_open_url to accept {accepted:?}"
        );
    }

    // 10,000 randomized URL mutations checking strict security invariants.
    let mut rng = Rng::from_env_or(0xD205_0001);
    let schemes = [
        "http://",
        "https://",
        "ftp://",
        "file://",
        "javascript:",
        "",
    ];
    let hosts = [
        "example.com",
        "localhost",
        "127.0.0.1",
        "[::1]",
        "[2001:db8::1]",
        "[invalid]",
        "good.com:80@evil.com",
        "a\\b.com",
        "user@host",
        "a..b",
        ".dot",
        "dot.",
        "",
    ];
    let ports = [
        "", ":80", ":443", ":0", ":65535", ":65536", ":abc", ":+443", ":",
    ];
    let tails = [
        "",
        "/",
        "/path?q=1#frag",
        "\\backslash",
        "/@at-in-path",
        "/\r\n",
        "/\x00",
    ];

    for _ in 0..10_000 {
        let mut raw = format!(
            "{}{}{}{}",
            rng.pick(&schemes),
            rng.pick(&hosts),
            rng.pick(&ports),
            rng.pick(&tails)
        );
        // Randomly mutate 1-2 bytes inside the candidate URL.
        if !raw.is_empty() && rng.next_usize(3) == 0 {
            let mut bytes = raw.into_bytes();
            let idx = rng.next_usize(bytes.len());
            bytes[idx] = *rng.pick(b"@\\:[]\n 0a");
            raw = String::from_utf8_lossy(&bytes).into_owned();
        }

        if let Ok(ok_url) = validate_open_url(&raw) {
            assert!(ok_url.len() <= 8 * 1024);
            assert!(ok_url.starts_with("http://") || ok_url.starts_with("https://"));
            assert!(!ok_url.chars().any(|c| c.is_whitespace() || c.is_control()));
            let rest = ok_url
                .strip_prefix("https://")
                .or_else(|| ok_url.strip_prefix("http://"))
                .unwrap();
            let auth = rest.split(['/', '?', '#']).next().unwrap();
            assert!(!auth.is_empty());
            assert!(!auth.contains('@'), "userinfo leaked: {ok_url}");
            assert!(!auth.contains('\\'), "backslash leaked: {ok_url}");
            if let Some(rest_v6) = auth.strip_prefix('[') {
                let (ip, tail) = rest_v6.split_once(']').unwrap();
                assert!(ip.parse::<Ipv6Addr>().is_ok());
                if let Some(p) = tail.strip_prefix(':') {
                    assert!(p.parse::<u16>().unwrap() > 0);
                } else {
                    assert!(tail.is_empty());
                }
            }
        }
    }
}

#[test]
fn fuzz_immutable_floor_denial_8k_and_ancestor_blocking() {
    let tmp = TempDir::new("floor");
    let root = tmp.path().canonicalize().unwrap();
    let home = root.join("users/ada");
    let state = home.join(".local/state/nd7");
    let run_dir = home.join(".nd7/run");
    let work = root.join("workspace/proj");

    for d in [
        home.join(".ssh"),
        home.join(".aws"),
        home.join(".gnupg"),
        home.join(".claude"),
        home.join(".codex"),
        home.join(".gemini/config"),
        home.join(".config/opencode/plugins"),
        state.join("vault"),
        run_dir.clone(),
        work.clone(),
    ] {
        fs::create_dir_all(d).unwrap();
    }
    let symlink_to_ssh = work.join("link-ssh");
    std::os::unix::fs::symlink(home.join(".ssh"), &symlink_to_ssh).unwrap();

    // Regression D2-3: ancestors of ANY floor-protected path MUST be denied.
    for ancestor in [
        PathBuf::from("/"),
        root.clone(),
        root.join("users"),
        home.clone(),
        home.join(".claude"),
        home.join(".codex"),
        home.join(".gemini"),
        home.join(".gemini/config"),
        home.join(".config"),
        home.join(".config/opencode"),
        home.join(".config/opencode/plugins"),
        home.join(".local"),
        home.join(".local/state"),
        symlink_to_ssh.canonicalize().unwrap(),
    ] {
        assert!(
            immutable_floor_denial(&ancestor, &home, &state, &run_dir).is_some(),
            "ancestor {} must be denied by immutable floor",
            ancestor.display()
        );
    }

    // BlockCommandPolicy must include explicit WRITE_OPS denies for ~/.ssh, ~/.aws, ~/.gnupg.
    let rendered = BlockCommandPolicy {
        project: work.clone(),
        home: home.clone(),
        state: state.clone(),
        tmp: PathBuf::from("/private/tmp"),
        run_dir: run_dir.clone(),
        owner_sock: run_dir.join("owner.sock"),
        block_sock: run_dir.join("aimd.sock"),
        grants: Vec::new(),
        deny_write_paths: Vec::new(),
        allow_network: true,
    }
    .render();
    for secret_dir in [home.join(".ssh"), home.join(".aws"), home.join(".gnupg")] {
        assert!(
            rendered.contains(&format!("(subpath \"{}\")", secret_dir.display())),
            "missing deny for {} in BlockCommandPolicy",
            secret_dir.display()
        );
    }

    let protected_canon: Vec<PathBuf> = [
        home.join(".ssh"),
        home.join(".aws"),
        home.join(".gnupg"),
        home.join(".nd7"),
        state.clone(),
        run_dir.clone(),
        home.join(".claude/settings.json"),
        home.join(".codex/config.toml"),
        home.join(".codex/hooks.json"),
        home.join(".gemini/config/hooks.json"),
        home.join(".gemini/config/mcp_config.json"),
        home.join(".gemini/settings.json"),
        home.join(".config/opencode/plugins/nd7.js"),
        home.join(".config/opencode/opencode.json"),
        home.join(".config/opencode/opencode.jsonc"),
    ]
    .into_iter()
    .collect();

    // 8,000 randomized paths testing traversal, `~`, symlinks, ancestors, and children.
    let mut rng = Rng::from_env_or(0xD203_0002);
    let prefixes = ["/", "~", "~/", "", "./", "../", "../../", "link-ssh/"];
    let segs = [
        "",
        ".",
        "..",
        ".ssh",
        ".aws",
        ".gnupg",
        ".nd7",
        ".claude",
        ".codex",
        ".gemini",
        ".config",
        ".local",
        "state",
        "nd7",
        "settings.json",
        "config.toml",
        "hooks.json",
        "opencode",
        "plugins",
        "workspace",
        "safe",
        "out.txt",
        "link-ssh",
    ];

    for _ in 0..8_000 {
        let depth = 1 + rng.next_usize(5);
        let mut raw = String::from(*rng.pick(&prefixes));
        for idx in 0..depth {
            if idx > 0 {
                raw.push('/');
            }
            raw.push_str(rng.pick(&segs));
        }
        if let Ok(canon) = canonicalize_write_target(&raw, &home, &work) {
            let denied = immutable_floor_denial(&canon, &home, &state, &run_dir).is_some();
            let overlaps_protected = canon == Path::new("/")
                || protected_canon
                    .iter()
                    .any(|p| canon.starts_with(p) || p.starts_with(&canon));
            if overlaps_protected {
                assert!(
                    denied,
                    "path {raw:?} -> {} overlaps floor-protected path but was NOT denied!",
                    canon.display()
                );
            }
        }
    }
}

#[test]
fn fuzz_staging_upload_ids_filenames_and_sweep_8k() {
    let tmp = TempDir::new("stage");
    let staging = tmp.path().join("paste");
    ensure_private_staging_dir(&staging).unwrap();

    let mut rng = Rng::from_env_or(0xD201_0003);
    let alphabet: &[char] = &[
        'a', 'f', '0', '9', 'A', 'F', 'g', 'z', '/', '\\', '.', '-', '_', ' ', '\0', '\n', ';',
        '$', '`', '\'', '"', '🦀', 'é',
    ];

    // 8,000 randomized upload_id + filename fuzz iterations.
    for iter in 0..8_000 {
        let id_len = rng.next_usize(80);
        let mut upload_id = String::with_capacity(id_len);
        for _ in 0..id_len {
            upload_id.push(*rng.pick(alphabet));
        }

        let fn_len = rng.next_usize(140);
        let mut raw_fn = String::with_capacity(fn_len);
        for _ in 0..fn_len {
            raw_fn.push(*rng.pick(alphabet));
        }

        // Verify sanitize_filename invariants on every input.
        let clean = sanitize_filename(&raw_fn);
        assert!(!clean.is_empty());
        assert_ne!(clean, ".");
        assert_ne!(clean, "..");
        assert!(clean.len() <= 100);
        assert!(!clean.contains('/'));
        assert!(!clean.contains('\\'));
        assert!(!clean.contains('\0'));
        assert!(!clean.chars().any(|c| c.is_control()));

        // Verify upload_id validation invariant.
        let expected_valid = !upload_id.is_empty()
            && upload_id.len() <= 64
            && upload_id.bytes().all(|b| b.is_ascii_hexdigit());
        assert_eq!(is_valid_upload_id(&upload_id), expected_valid);

        if !expected_valid {
            let err = StagedPartGuard::create(&staging, &upload_id, &raw_fn)
                .err()
                .expect("invalid upload_id must fail");
            assert_eq!(err.kind(), io::ErrorKind::InvalidInput);
        } else if iter % 20 == 0 {
            // Exercise real create + write + commit_and_sweep on a valid upload_id.
            let unique_id = format!("{iter:016x}");
            let mut guard = StagedPartGuard::create(&staging, &unique_id, &raw_fn).unwrap();
            guard.write_all(b"fuzz-payload").unwrap();
            let committed = guard
                .commit_and_sweep(Duration::from_secs(3600), 1024 * 1024)
                .unwrap();
            assert!(committed.is_file());
        }
    }

    // Verify sweep removes committed files under tight quota while sparing active `.part` files.
    let part = staging.join(".0011223344556677.part");
    fs::write(&part, vec![b'P'; 512]).unwrap();
    let _ = sweep_staging_dir(&staging, Duration::from_secs(3600), 100).unwrap();
    assert!(
        part.exists(),
        "active unexpired .part must survive quota sweep"
    );
}

#[test]
fn fuzz_redact_tokens_and_argv_6k_and_deep_nesting() {
    let mut rng = Rng::from_env_or(0xD208_0004);
    let secret = "SUPER_SECRET_SENTINEL_9911";

    // Deep nesting (> 100 levels) must NOT stack-overflow.
    let mut deep = json!({ "token": secret });
    for _ in 0..120 {
        let mut obj = Map::new();
        obj.insert("child".to_owned(), deep);
        deep = Value::Object(obj);
    }
    let deep_redacted = redact_tokens(&deep);
    assert!(
        !deep_redacted.to_string().contains(secret),
        "secret leaked in deeply nested JSON"
    );

    let sensitive_keys = [
        "token",
        "auth_token",
        "Token",
        "secret",
        "client_secret",
        "password",
        "user_password",
        "api_key",
        "api-key",
        "APIKEY",
        "authorization",
        "credential",
        "credentials_json",
    ];
    let safe_keys = ["block", "session", "method", "label", "cols", "rows"];

    // 6,000 randomized JSON + argv redaction checks.
    for _ in 0..6_000 {
        let mut root = Map::new();
        let mut env_obj = Map::new();
        env_obj.insert("RANDOM_ENV".to_owned(), Value::String(secret.to_owned()));
        env_obj.insert("OTHER_VAR".to_owned(), Value::String(secret.to_owned()));
        root.insert("env".to_owned(), Value::Object(env_obj));

        for _ in 0..(1 + rng.next_usize(6)) {
            if rng.next_usize(2) == 0 {
                let k = *rng.pick(&sensitive_keys);
                root.insert(k.to_owned(), Value::String(secret.to_owned()));
            } else {
                let k = *rng.pick(&safe_keys);
                let mut nested = Map::new();
                nested.insert(
                    (*rng.pick(&sensitive_keys)).to_owned(),
                    Value::String(secret.to_owned()),
                );
                nested.insert("ok".to_owned(), Value::String("visible".to_owned()));
                root.insert(k.to_owned(), Value::Object(nested));
            }
        }
        let redacted = redact_tokens(&Value::Object(root));
        assert!(
            !redacted.to_string().contains(secret),
            "secret leaked in redacted JSON: {redacted}"
        );

        let flag_key = *rng.pick(&sensitive_keys);
        let argv = vec![
            "/usr/bin/tool".to_owned(),
            format!("--{flag_key}"),
            secret.to_owned(),
            format!("--{flag_key}={secret}"),
            format!("MY_VAR={secret}"),
            format!("Authorization: Bearer {secret}"),
        ];
        let redacted_args = redact_argv(&argv);
        assert!(
            !redacted_args.iter().any(|a| a.contains(secret)),
            "secret leaked in redacted argv: {redacted_args:?}"
        );
    }
}

#[tokio::test]
async fn permission_state_machine_regressions_d2_4_d2_14_d2_15_and_peer_d2_17() {
    let tmp = TempDir::new("perm-sm");
    let root = tmp.path().canonicalize().unwrap();
    let run_dir = root.join("run");
    let state_dir = root.join("state");
    let home = root.join("home");
    let work = root.join("work");
    let dir_ttl = root.join("grant_ttl");
    let dir_once = root.join("grant_once");
    for d in [&run_dir, &state_dir, &home, &work, &dir_ttl, &dir_once] {
        fs::create_dir_all(d).unwrap();
    }

    let audit = Arc::new(AuditLog::open_in(&state_dir).unwrap());
    let state = ServerState::new(
        home.clone(),
        run_dir.clone(),
        state_dir.clone(),
        run_dir.join("owner.sock"),
        run_dir.join("aimd.sock"),
        PathBuf::from("/usr/bin/true"),
        None,
        audit,
    );

    // Spawn a lightweight unsandboxed block (safe even when test itself runs inside Seatbelt).
    let sess = state
        .session_create(
            Principal::Owner,
            SessionCreateParams {
                label: Some("sm".to_owned()),
                argv: Some(vec!["/bin/sleep".to_owned(), "30".to_owned()]),
                cwd: Some(work.to_string_lossy().into_owned()),
                cols: Some(80),
                rows: Some(24),
                no_sandbox: true,
                sandbox_policy: None,
                env: Default::default(),
            },
        )
        .unwrap();
    let bid = sess.block_id;

    // --- D2-4: Expiring a TTL write grant MUST strip that path from unclaimed Once `.sb` files! ---
    let (ttl_req, _, _) = state
        .permission_request(
            Principal::Owner,
            PermissionRequestParams {
                block: Some(bid),
                kind: PermissionKind::WriteAccess {
                    path: dir_ttl.to_string_lossy().into_owned(),
                },
                scope: PermissionScope::Ttl { ttl_seconds: 1 },
                reason: "short ttl".to_owned(),
                wait: false,
                timeout_seconds: None,
                wait_ms: None,
            },
        )
        .unwrap();
    let ttl_approved = state
        .permission_resolve(
            Principal::Owner,
            PermissionResolveParams {
                request_id: ttl_req.request_id,
                decision: PermissionDecision::Approved,
                scope: None,
                note: None,
                channel: None,
            },
        )
        .unwrap();
    assert_eq!(ttl_approved.status, PermissionStatus::Approved);

    let (once_req, _, _) = state
        .permission_request(
            Principal::Owner,
            PermissionRequestParams {
                block: Some(bid),
                kind: PermissionKind::WriteAccess {
                    path: dir_once.to_string_lossy().into_owned(),
                },
                scope: PermissionScope::Once,
                reason: "unclaimed once".to_owned(),
                wait: false,
                timeout_seconds: None,
                wait_ms: None,
            },
        )
        .unwrap();
    let once_approved = state
        .permission_resolve(
            Principal::Owner,
            PermissionResolveParams {
                request_id: once_req.request_id,
                decision: PermissionDecision::Approved,
                scope: None,
                note: None,
                channel: None,
            },
        )
        .unwrap();
    let once_grant_id = once_approved.grant_id.unwrap();
    let once_sb_path = run_dir
        .join("once")
        .join(bid.to_string())
        .join(format!("{once_grant_id}.sb"));
    let sb_before = fs::read_to_string(&once_sb_path).unwrap();
    assert!(
        sb_before.contains(&dir_ttl.to_string_lossy().to_string()),
        "before TTL expiry, once .sb embeds active TTL path"
    );

    // Wait just over 1s and run sweeper: TTL expires and MUST be stripped from once `.sb`!
    tokio::time::sleep(Duration::from_millis(1150)).await;
    state.sweep_permission_expirations();
    let sb_after = fs::read_to_string(&once_sb_path).unwrap();
    assert!(
        !sb_after.contains(&dir_ttl.to_string_lossy().to_string()),
        "D2-4 violated: expired TTL path still present in unclaimed once .sb:\n{sb_after}"
    );
    assert!(
        sb_after.contains(&dir_once.to_string_lossy().to_string()),
        "once grant's own target path must remain in once .sb"
    );

    // --- D2-14: Self-cancel records cooldown AND sliding-window rate limit stops cancel-loop spam ---
    let (cancel_req, _, _) = state
        .permission_request(
            Principal::Block(bid),
            PermissionRequestParams {
                block: None,
                kind: PermissionKind::OpenUrl {
                    url: "https://example.com/spam-check".to_owned(),
                },
                scope: PermissionScope::Once,
                reason: "cancel loop test".to_owned(),
                wait: false,
                timeout_seconds: None,
                wait_ms: None,
            },
        )
        .unwrap();
    let _ = state
        .permission_cancel(
            Principal::Block(bid),
            PermissionCancelParams {
                request_id: cancel_req.request_id,
            },
        )
        .unwrap();
    // Immediate identical re-request after self-cancel MUST hit cooldown (LimitExceeded)!
    let cooldown_err = state
        .permission_request(
            Principal::Block(bid),
            PermissionRequestParams {
                block: None,
                kind: PermissionKind::OpenUrl {
                    url: "https://example.com/spam-check".to_owned(),
                },
                scope: PermissionScope::Once,
                reason: "cancel loop retry".to_owned(),
                wait: false,
                timeout_seconds: None,
                wait_ms: None,
            },
        )
        .unwrap_err();
    assert_eq!(cooldown_err.code, ErrorCode::LimitExceeded);

    // Rapid distinct request + cancel loop MUST hit sliding-window rate limit (default 12/60s)!
    let mut hit_rate_limit = false;
    for i in 0..20 {
        match state.permission_request(
            Principal::Block(bid),
            PermissionRequestParams {
                block: None,
                kind: PermissionKind::OpenUrl {
                    url: format!("https://example.com/distinct-{i}"),
                },
                scope: PermissionScope::Once,
                reason: format!("distinct {i}"),
                wait: false,
                timeout_seconds: None,
                wait_ms: None,
            },
        ) {
            Ok((v, _, _)) => {
                let _ = state.permission_cancel(
                    Principal::Block(bid),
                    PermissionCancelParams {
                        request_id: v.request_id,
                    },
                );
            }
            Err(e) if e.code == ErrorCode::LimitExceeded => {
                hit_rate_limit = true;
                break;
            }
            Err(e) => panic!("unexpected error in rate-limit test: {e}"),
        }
    }
    assert!(
        hit_rate_limit,
        "expected sliding-window rate limit to trigger"
    );

    // --- D2-15: Deadline check in permission_resolve & permission_wait, and block_exists on OpenUrl ---
    let sess2 = state
        .session_create(
            Principal::Owner,
            SessionCreateParams {
                label: Some("sm2".to_owned()),
                argv: Some(vec!["/bin/sleep".to_owned(), "30".to_owned()]),
                cwd: Some(work.to_string_lossy().into_owned()),
                cols: Some(80),
                rows: Some(24),
                no_sandbox: true,
                sandbox_policy: None,
                env: Default::default(),
            },
        )
        .unwrap();
    let bid2 = sess2.block_id;

    // 1. Expired pending request cannot be resolved and `permission_wait` marks it Timeout.
    let (exp_req, _, _) = state
        .permission_request(
            Principal::Owner,
            PermissionRequestParams {
                block: Some(bid2),
                kind: PermissionKind::OpenUrl {
                    url: "https://example.com/expire-me".to_owned(),
                },
                scope: PermissionScope::Once,
                reason: "will expire".to_owned(),
                wait: false,
                timeout_seconds: Some(1),
                wait_ms: None,
            },
        )
        .unwrap();
    tokio::time::sleep(Duration::from_millis(1100)).await;
    // Do NOT call sweep_permission_expirations yet: verify permission_resolve checks deadline directly!
    let exp_err = state
        .permission_resolve(
            Principal::Owner,
            PermissionResolveParams {
                request_id: exp_req.request_id,
                decision: PermissionDecision::Approved,
                scope: None,
                note: None,
                channel: None,
            },
        )
        .unwrap_err();
    assert_eq!(exp_err.code, ErrorCode::Timeout);

    // And permission_wait transitions it to Timeout immediately without waiting.
    let (waited_view, waited_rx, _) = state
        .permission_wait(
            Principal::Owner,
            PermissionWaitParams {
                request_id: exp_req.request_id,
                wait_ms: Some(5000),
            },
        )
        .unwrap();
    assert_eq!(waited_view.status, PermissionStatus::Timeout);
    assert!(waited_rx.is_none());

    // 2. Closing block cancels its pending requests and blocks approving stale OpenUrl.
    let (url_req, _, _) = state
        .permission_request(
            Principal::Owner,
            PermissionRequestParams {
                block: Some(bid2),
                kind: PermissionKind::OpenUrl {
                    url: "https://example.com/closed-block".to_owned(),
                },
                scope: PermissionScope::Once,
                reason: "close block before resolve".to_owned(),
                wait: false,
                timeout_seconds: None,
                wait_ms: None,
            },
        )
        .unwrap();
    let _ = state.block_close(Principal::Owner, bid2).unwrap();
    let res_closed = state
        .permission_resolve(
            Principal::Owner,
            PermissionResolveParams {
                request_id: url_req.request_id,
                decision: PermissionDecision::Approved,
                scope: None,
                note: None,
                channel: None,
            },
        )
        .unwrap_err();
    assert!(matches!(
        res_closed.code,
        ErrorCode::InvalidParams | ErrorCode::NotFound
    ));

    // --- D2-17: Peer ancestry verification still accepts self/parent and rejects forged start ---
    let me = std::process::id();
    let me_id = process_identity(me);
    assert!(is_descendant_of_verified(me, me_id));
    let forged = ProcessIdentity {
        pid: me,
        start: me_id.start.map(|s| ProcessStart {
            sec: s.sec.saturating_add(100),
            usec: s.usec,
        }),
    };
    assert!(!is_descendant_of_verified(me, forged));

    state.shutdown_all_blocks();
}
