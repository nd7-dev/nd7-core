//! `aim doctor` / `nd7 doctor`: environment, daemon, sandbox, and AI agent
//! integration diagnostics.
//!
//! Designed to be fast, side-effect-free (read-only), and scriptable (`--json`)
//! so both users and Aim's first-run onboarding can inspect workspace readiness.

use std::{
    env, fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::ExitCode,
};

use nd7_core::{
    agent_config::{self, Agent},
    session,
};
use nd7_proto::{
    client::ControlClient,
    methods::{EmptyParams, ServerVersionResult},
};
use serde::Serialize;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Status {
    Pass,
    Warn,
    Fail,
    Info,
}

#[derive(Debug, Clone, Serialize)]
pub struct CheckResult {
    pub id: String,
    pub label: String,
    pub status: Status,
    pub detail: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fix: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct AgentCheck {
    pub agent: String,
    pub display_name: String,
    pub installed: bool,
    pub binary_path: Option<String>,
    pub hooks_wired: bool,
    pub mcp_wired: bool,
    pub skill_wired: bool,
    pub status: Status,
    pub detail: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fix: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct DoctorSummary {
    pub pass: usize,
    pub warn: usize,
    pub fail: usize,
    pub info: usize,
    pub detected_agents: usize,
    pub connected_agents: usize,
}

#[derive(Debug, Clone, Serialize)]
pub struct DoctorReport {
    pub version: String,
    pub checks: Vec<CheckResult>,
    pub agents: Vec<AgentCheck>,
    pub summary: DoctorSummary,
}

pub struct DoctorEnv {
    pub home: PathBuf,
    pub run_dir: Option<PathBuf>,
    pub path_env: String,
    pub app_bundle: PathBuf,
    pub config_path: PathBuf,
    pub cli_version: String,
    pub probe_daemon: bool,
}

impl DoctorEnv {
    pub fn from_system() -> Self {
        let home = env::var_os("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("/"));
        let config_path = home.join(".config/aim/config.toml");
        Self {
            home,
            run_dir: session::run_dir().ok(),
            path_env: env::var("PATH").unwrap_or_default(),
            app_bundle: PathBuf::from("/Applications/Aim.app"),
            config_path,
            cli_version: env!("CARGO_PKG_VERSION").to_string(),
            probe_daemon: true,
        }
    }
}

pub fn cmd_doctor(args: impl Iterator<Item = String>) -> ExitCode {
    let mut json_mode = false;
    let mut strict = false;

    for arg in args {
        match arg.as_str() {
            "--json" => json_mode = true,
            "--strict" => strict = true,
            "-h" | "--help" => {
                println!(
                    "usage: aim doctor [--json] [--strict]\n\n\
                     Diagnose Aim daemon health, socket permissions, macOS sandbox, CLI PATH,\n\
                     config.toml, and AI coding agent hooks + MCP integration.\n\n\
                     options:\n\
                       --json     emit structured JSON report\n\
                       --strict   exit non-zero on warnings as well as failures"
                );
                return ExitCode::SUCCESS;
            }
            other => {
                eprintln!("aim doctor: unknown option `{other}`");
                return ExitCode::from(2);
            }
        }
    }

    let report = run_doctor(&DoctorEnv::from_system());

    if json_mode {
        match serde_json::to_string_pretty(&report) {
            Ok(out) => println!("{out}"),
            Err(e) => {
                eprintln!("aim doctor: failed to serialize JSON: {e}");
                return ExitCode::from(1);
            }
        }
    } else {
        print_human_report(&report);
    }

    if report.summary.fail > 0 || (strict && report.summary.warn > 0) {
        ExitCode::from(1)
    } else {
        ExitCode::SUCCESS
    }
}

pub fn run_doctor(env_cfg: &DoctorEnv) -> DoctorReport {
    let checks = vec![
        check_daemon(env_cfg),
        check_sockets(env_cfg),
        check_sandbox(),
        check_app_and_path(env_cfg),
        check_config(&env_cfg.config_path),
    ];

    let agents: Vec<AgentCheck> = Agent::ALL
        .iter()
        .map(|&agent| check_agent(agent, env_cfg))
        .collect();

    let mut pass = 0;
    let mut warn = 0;
    let mut fail = 0;
    let mut info = 0;

    for c in &checks {
        match c.status {
            Status::Pass => pass += 1,
            Status::Warn => warn += 1,
            Status::Fail => fail += 1,
            Status::Info => info += 1,
        }
    }
    let mut detected_agents = 0;
    let mut connected_agents = 0;
    for a in &agents {
        if a.installed {
            detected_agents += 1;
            if a.hooks_wired && a.mcp_wired && a.skill_wired {
                connected_agents += 1;
            }
        }
        match a.status {
            Status::Pass => pass += 1,
            Status::Warn => warn += 1,
            Status::Fail => fail += 1,
            Status::Info => info += 1,
        }
    }

    DoctorReport {
        version: env_cfg.cli_version.clone(),
        checks,
        agents,
        summary: DoctorSummary {
            pass,
            warn,
            fail,
            info,
            detected_agents,
            connected_agents,
        },
    }
}

fn check_daemon(env_cfg: &DoctorEnv) -> CheckResult {
    let Some(run_dir) = &env_cfg.run_dir else {
        return CheckResult {
            id: "daemon".into(),
            label: "aimd daemon".into(),
            status: Status::Fail,
            detail: "cannot resolve runtime directory".into(),
            fix: Some("Ensure HOME or XDG_RUNTIME_DIR is set.".into()),
        };
    };

    let owner_sock = run_dir.join("owner.sock");
    if !owner_sock.exists() {
        return CheckResult {
            id: "daemon".into(),
            label: "aimd daemon".into(),
            status: Status::Warn,
            detail: format!("not running (no socket at {})", owner_sock.display()),
            fix: Some("Run `aim server start` or launch Aim.app.".into()),
        };
    }

    if !env_cfg.probe_daemon {
        return CheckResult {
            id: "daemon".into(),
            label: "aimd daemon".into(),
            status: Status::Pass,
            detail: format!("socket present at {}", owner_sock.display()),
            fix: None,
        };
    }

    match ControlClient::connect(&owner_sock, None) {
        Ok(mut client) => {
            match client.call::<_, ServerVersionResult>("server.version", &EmptyParams {}) {
                Ok(ver) => {
                    if ver.version == env_cfg.cli_version {
                        CheckResult {
                            id: "daemon".into(),
                            label: "aimd daemon".into(),
                            status: Status::Pass,
                            detail: format!(
                                "running v{} (protocol v{})",
                                ver.version, ver.protocol_version
                            ),
                            fix: None,
                        }
                    } else {
                        CheckResult {
                            id: "daemon".into(),
                            label: "aimd daemon".into(),
                            status: Status::Warn,
                            detail: format!(
                                "running v{}, CLI is v{} (version mismatch)",
                                ver.version, env_cfg.cli_version
                            ),
                            fix: Some(
                                "Run `aim server restart` to upgrade aimd (sessions are preserved automatically).".into(),
                            ),
                        }
                    }
                }
                Err(e) => CheckResult {
                    id: "daemon".into(),
                    label: "aimd daemon".into(),
                    status: Status::Warn,
                    detail: format!("connected but server.version failed: {e}"),
                    fix: Some("Restart aimd with `aim server restart` (sessions are preserved automatically).".into()),
                },
            }
        }
        Err(e) => CheckResult {
            id: "daemon".into(),
            label: "aimd daemon".into(),
            status: Status::Warn,
            detail: format!(
                "socket exists at {} but refused connection ({e})",
                owner_sock.display()
            ),
            fix: Some("Run `aim server start` to start a fresh daemon.".into()),
        },
    }
}

fn check_sockets(env_cfg: &DoctorEnv) -> CheckResult {
    let Some(run_dir) = &env_cfg.run_dir else {
        return CheckResult {
            id: "sockets".into(),
            label: "Socket permissions".into(),
            status: Status::Warn,
            detail: "runtime directory unavailable".into(),
            fix: None,
        };
    };

    if !run_dir.exists() {
        return CheckResult {
            id: "sockets".into(),
            label: "Socket permissions".into(),
            status: Status::Info,
            detail: format!(
                "{} not created yet (created on first launch)",
                run_dir.display()
            ),
            fix: None,
        };
    }

    let mut issues = Vec::new();
    if let Ok(meta) = fs::metadata(run_dir) {
        let mode = meta.permissions().mode() & 0o777;
        if mode & 0o077 != 0 {
            issues.push(format!(
                "{} is {:04o} (expected 0700)",
                run_dir.display(),
                mode
            ));
        }
    }

    for name in ["owner.sock", "aimd.sock"] {
        let p = run_dir.join(name);
        if let Ok(meta) = fs::metadata(&p) {
            let mode = meta.permissions().mode() & 0o777;
            if mode & 0o077 != 0 {
                issues.push(format!("{name} is {:04o} (expected 0600)", mode));
            }
        }
    }

    if issues.is_empty() {
        CheckResult {
            id: "sockets".into(),
            label: "Socket permissions".into(),
            status: Status::Pass,
            detail: format!("owner-only permissions in {}", run_dir.display()),
            fix: None,
        }
    } else {
        CheckResult {
            id: "sockets".into(),
            label: "Socket permissions".into(),
            status: Status::Fail,
            detail: issues.join("; "),
            fix: Some(format!(
                "Run `chmod 700 {}` and restart aimd.",
                run_dir.display()
            )),
        }
    }
}

fn check_sandbox() -> CheckResult {
    #[cfg(target_os = "macos")]
    {
        let p = Path::new("/usr/bin/sandbox-exec");
        if is_executable(p) {
            CheckResult {
                id: "sandbox".into(),
                label: "macOS Seatbelt".into(),
                status: Status::Pass,
                detail: "/usr/bin/sandbox-exec available".into(),
                fix: None,
            }
        } else {
            CheckResult {
                id: "sandbox".into(),
                label: "macOS Seatbelt".into(),
                status: Status::Fail,
                detail: "/usr/bin/sandbox-exec missing or not executable".into(),
                fix: Some("Seatbelt is required for nd7 kernel sandboxing on macOS.".into()),
            }
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        CheckResult {
            id: "sandbox".into(),
            label: "Sandbox backend".into(),
            status: Status::Info,
            detail: "macOS Seatbelt check skipped on non-macOS host".into(),
            fix: None,
        }
    }
}

fn check_app_and_path(env_cfg: &DoctorEnv) -> CheckResult {
    let app_exists = env_cfg.app_bundle.is_dir();
    let app_ver = read_bundle_short_version(&env_cfg.app_bundle);
    let aim_on_path = find_in_path("aim", &env_cfg.path_env);
    let nd7_on_path = find_in_path("nd7", &env_cfg.path_env);

    let mut parts = Vec::new();
    if app_exists {
        if let Some(v) = &app_ver {
            parts.push(format!("Aim.app v{v}"));
        } else {
            parts.push(format!("Aim.app at {}", env_cfg.app_bundle.display()));
        }
    } else {
        parts.push("Aim.app not in /Applications".to_string());
    }

    if let Some(p) = &aim_on_path {
        parts.push(format!("aim={}", p.display()));
    } else {
        parts.push("aim not on PATH".to_string());
    }

    if let Some(p) = &nd7_on_path {
        parts.push(format!("nd7={}", p.display()));
    } else {
        parts.push("nd7 not on PATH".to_string());
    }

    if aim_on_path.is_some() && nd7_on_path.is_some() {
        CheckResult {
            id: "app_cli".into(),
            label: "Aim.app & CLI".into(),
            status: Status::Pass,
            detail: parts.join(" · "),
            fix: None,
        }
    } else {
        CheckResult {
            id: "app_cli".into(),
            label: "Aim.app & CLI".into(),
            status: Status::Warn,
            detail: parts.join(" · "),
            fix: Some(
                "ln -sf /Applications/Aim.app/Contents/Resources/bin/aim ~/.local/bin/aim && ln -sf /Applications/Aim.app/Contents/MacOS/nd7 ~/.local/bin/nd7".into(),
            ),
        }
    }
}

fn check_config(config_path: &Path) -> CheckResult {
    if !config_path.exists() {
        return CheckResult {
            id: "config".into(),
            label: "Configuration".into(),
            status: Status::Info,
            detail: format!(
                "{} not created yet (using built-in defaults)",
                config_path.display()
            ),
            fix: None,
        };
    }

    match fs::read_to_string(config_path) {
        Ok(contents) => {
            if let Some(err) = quick_toml_sanity_check(&contents) {
                CheckResult {
                    id: "config".into(),
                    label: "Configuration".into(),
                    status: Status::Fail,
                    detail: format!("{} has a syntax issue: {err}", config_path.display()),
                    fix: Some(format!(
                        "Inspect {} (or press ⇧⌘, in Aim).",
                        config_path.display()
                    )),
                }
            } else {
                let lines = contents.lines().count();
                CheckResult {
                    id: "config".into(),
                    label: "Configuration".into(),
                    status: Status::Pass,
                    detail: format!("{} ({lines} lines)", config_path.display()),
                    fix: None,
                }
            }
        }
        Err(e) => CheckResult {
            id: "config".into(),
            label: "Configuration".into(),
            status: Status::Fail,
            detail: format!("cannot read {}: {e}", config_path.display()),
            fix: None,
        },
    }
}

fn check_agent(agent: Agent, env_cfg: &DoctorEnv) -> AgentCheck {
    let display_name = match agent {
        Agent::Claude => "Claude Code",
        Agent::Codex => "OpenAI Codex CLI",
        Agent::Antigravity => "Antigravity (agy)",
        Agent::OpenCode => "OpenCode",
        Agent::Gemini => "Gemini CLI",
    }
    .to_string();

    let bin = find_in_path(agent.name(), &env_cfg.path_env);
    let detect_dir_exists = agent.detect_path(&env_cfg.home).exists();
    let installed = bin.is_some() || detect_dir_exists;

    if !installed {
        return AgentCheck {
            agent: agent.name().to_string(),
            display_name,
            installed: false,
            binary_path: None,
            hooks_wired: false,
            mcp_wired: false,
            skill_wired: false,
            status: Status::Info,
            detail: "not detected on this machine".into(),
            fix: None,
        };
    }

    let hook_file = agent.config_path(&env_cfg.home);
    let hook_text = fs::read_to_string(&hook_file).unwrap_or_default();
    let hooks_wired = detect_hooks_wired(agent, &hook_file, &hook_text);

    let mcp_file = agent
        .mcp_config_path_for(&env_cfg.home, false)
        .unwrap_or_else(|| hook_file.clone());
    let mcp_text = if mcp_file == hook_file {
        hook_text.clone()
    } else {
        fs::read_to_string(&mcp_file).unwrap_or_default()
    };
    let mcp_wired = detect_mcp_wired(agent, &mcp_text);

    let skill_file = agent.skill_path_for(&env_cfg.home, false);
    let skill_wired = agent_config::inspect_aim_skill(&skill_file).is_installed_managed();

    let mut wired = Vec::new();
    let mut missing = Vec::new();
    if hooks_wired {
        wired.push("hooks");
    } else {
        missing.push("hooks");
    }
    if mcp_wired {
        wired.push("nd7 MCP");
    } else {
        missing.push("nd7 MCP");
    }
    if skill_wired {
        wired.push("Aim skill");
    } else {
        missing.push("Aim skill");
    }

    let (status, detail, fix) = if missing.is_empty() {
        (
            Status::Pass,
            "detected · hooks + nd7 MCP + Aim skill wired".into(),
            None,
        )
    } else if wired.is_empty() {
        (
            Status::Warn,
            "detected · hooks, nd7 MCP, and Aim skill not wired".into(),
            Some(format!("nd7 init {} --no-alias", agent.name())),
        )
    } else {
        (
            Status::Warn,
            format!(
                "detected · {} wired, {} missing",
                wired.join(" + "),
                missing.join(" + ")
            ),
            Some(format!("nd7 init {} --no-alias", agent.name())),
        )
    };

    AgentCheck {
        agent: agent.name().to_string(),
        display_name,
        installed: true,
        binary_path: bin.map(|p| p.display().to_string()),
        hooks_wired,
        mcp_wired,
        skill_wired,
        status,
        detail,
        fix,
    }
}

fn detect_hooks_wired(agent: Agent, hook_file: &Path, text: &str) -> bool {
    if text.is_empty() {
        return false;
    }
    match agent {
        Agent::OpenCode => {
            hook_file.is_file()
                && text.contains(r#"id: "nd7""#)
                && text.contains("setup(")
                && text.contains("hook-prefix")
        }
        Agent::Claude | Agent::Codex | Agent::Antigravity | Agent::Gemini => {
            text.contains("nd7-exec")
                || text.contains("nd7 record")
                || text.contains("nd7 hook-prefix")
                || text.contains("hook-prefix")
        }
    }
}

fn detect_mcp_wired(agent: Agent, text: &str) -> bool {
    if text.is_empty() {
        return false;
    }
    match agent {
        Agent::Codex => text.contains("[mcp_servers.nd7]") && text.contains("mcp"),
        Agent::Claude | Agent::Antigravity | Agent::OpenCode | Agent::Gemini => {
            text.contains("\"nd7\"") && text.contains("mcp")
        }
    }
}

fn quick_toml_sanity_check(contents: &str) -> Option<String> {
    for (idx, raw_line) in contents.lines().enumerate() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if line.starts_with('[') && !line.contains(']') {
            return Some(format!("unclosed section header on line {}", idx + 1));
        }
    }
    None
}

fn read_bundle_short_version(bundle: &Path) -> Option<String> {
    let plist = fs::read_to_string(bundle.join("Contents/Info.plist")).ok()?;
    let marker = "<key>CFBundleShortVersionString</key>";
    let rest = plist.split_once(marker)?.1;
    let start = rest.find("<string>")? + "<string>".len();
    let end = rest[start..].find("</string>")?;
    Some(rest[start..start + end].trim().to_string())
}

fn find_in_path(program: &str, path_env: &str) -> Option<PathBuf> {
    for dir in env::split_paths(path_env) {
        let candidate = dir.join(program);
        if is_executable(&candidate) {
            return Some(candidate);
        }
    }
    None
}

fn is_executable(path: &Path) -> bool {
    fs::metadata(path)
        .map(|m| m.is_file() && (m.permissions().mode() & 0o111 != 0))
        .unwrap_or(false)
}

fn icon_for(status: Status) -> &'static str {
    match status {
        Status::Pass => "✓",
        Status::Warn => "!",
        Status::Fail => "✗",
        Status::Info => "·",
    }
}

fn print_human_report(report: &DoctorReport) {
    println!("Aim Doctor (v{})\n", report.version);

    println!("Environment:");
    for check in &report.checks {
        println!(
            "  {} {:<20} {}",
            icon_for(check.status),
            check.label,
            check.detail
        );
    }

    println!("\nAI Coding Agents:");
    for agent in &report.agents {
        println!(
            "  {} {:<20} {}",
            icon_for(agent.status),
            agent.display_name,
            agent.detail
        );
    }

    let mut fixes: Vec<&str> = Vec::new();
    for check in &report.checks {
        if let Some(fix) = &check.fix {
            fixes.push(fix.as_str());
        }
    }
    let unwired_agents: Vec<&str> = report
        .agents
        .iter()
        .filter(|a| a.installed && (!a.hooks_wired || !a.mcp_wired || !a.skill_wired))
        .map(|a| a.agent.as_str())
        .collect();

    if !fixes.is_empty() || !unwired_agents.is_empty() {
        println!("\nSuggested fixes:");
        for fix in fixes {
            println!("  • {fix}");
        }
        if !unwired_agents.is_empty() {
            println!(
                "  • Connect detected agents: nd7 init {} --no-alias",
                unwired_agents.join(" ")
            );
        }
    }

    println!(
        "\nSummary: {} passed, {} warnings, {} failed ({}/{} detected agents connected)",
        report.summary.pass,
        report.summary.warn,
        report.summary.fail,
        report.summary.connected_agents,
        report.summary.detected_agents
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mk_temp_dir(name: &str) -> PathBuf {
        let dir = env::temp_dir().join(format!(
            "aim-doctor-test-{name}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn make_exec(path: &Path) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, "#!/bin/sh\nexit 0\n").unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
    }

    #[test]
    fn doctor_reports_wired_and_unwired_agents() {
        let root = mk_temp_dir("agents");
        let bin_dir = root.join("bin");
        let run_dir = root.join("run");
        fs::create_dir_all(&run_dir).unwrap();
        fs::set_permissions(&run_dir, fs::Permissions::from_mode(0o700)).unwrap();

        make_exec(&bin_dir.join("aim"));
        make_exec(&bin_dir.join("nd7"));
        make_exec(&bin_dir.join("claude"));
        make_exec(&bin_dir.join("codex"));

        // Wire claude hooks + MCP + Aim skill cleanly.
        let claude_cfg = root.join(".claude/settings.json");
        fs::create_dir_all(claude_cfg.parent().unwrap()).unwrap();
        fs::write(
            &claude_cfg,
            r#"{"hooks":{"PreToolUse":[{"command":"nd7 hook-prefix"}]},"mcpServers":{"nd7":{"command":"nd7","args":["mcp"]}}}"#,
        )
        .unwrap();
        let claude_skill = Agent::Claude.skill_path_for(&root, false);
        agent_config::install_aim_skill(&claude_skill, false).unwrap();

        // Leave codex unwired.
        fs::create_dir_all(root.join(".codex")).unwrap();

        let cfg = root.join(".config/aim/config.toml");
        fs::create_dir_all(cfg.parent().unwrap()).unwrap();
        fs::write(&cfg, "[colors]\npreset = \"aim-dark\"\n").unwrap();

        let env_cfg = DoctorEnv {
            home: root.clone(),
            run_dir: Some(run_dir),
            path_env: bin_dir.display().to_string(),
            app_bundle: root.join("Aim.app"),
            config_path: cfg,
            cli_version: "0.1.0-canary.7".into(),
            probe_daemon: false,
        };

        let report = run_doctor(&env_cfg);
        assert_eq!(report.summary.detected_agents, 2);
        assert_eq!(report.summary.connected_agents, 1);

        let claude = report.agents.iter().find(|a| a.agent == "claude").unwrap();
        assert!(claude.installed && claude.hooks_wired && claude.mcp_wired && claude.skill_wired);
        assert_eq!(claude.status, Status::Pass);

        let codex = report.agents.iter().find(|a| a.agent == "codex").unwrap();
        assert!(codex.installed && !codex.hooks_wired && !codex.mcp_wired && !codex.skill_wired);
        assert_eq!(codex.status, Status::Warn);
        assert!(codex.fix.as_deref().unwrap().contains("nd7 init codex"));

        let gemini = report.agents.iter().find(|a| a.agent == "gemini").unwrap();
        assert!(!gemini.installed);
        assert_eq!(gemini.status, Status::Info);

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn doctor_flags_world_readable_run_dir_and_bad_toml() {
        let root = mk_temp_dir("perms");
        let run_dir = root.join("run");
        fs::create_dir_all(&run_dir).unwrap();
        fs::set_permissions(&run_dir, fs::Permissions::from_mode(0o755)).unwrap();

        let cfg = root.join("config.toml");
        fs::write(&cfg, "[colors\npreset = \"aim-dark\"\n").unwrap();

        let env_cfg = DoctorEnv {
            home: root.clone(),
            run_dir: Some(run_dir),
            path_env: String::new(),
            app_bundle: root.join("Aim.app"),
            config_path: cfg,
            cli_version: "0.1.0-canary.7".into(),
            probe_daemon: false,
        };

        let report = run_doctor(&env_cfg);
        let sock = report.checks.iter().find(|c| c.id == "sockets").unwrap();
        assert_eq!(sock.status, Status::Fail);
        let config_chk = report.checks.iter().find(|c| c.id == "config").unwrap();
        assert_eq!(config_chk.status, Status::Fail);

        let _ = fs::remove_dir_all(&root);
    }
}
