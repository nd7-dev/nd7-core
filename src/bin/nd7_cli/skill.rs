//! `aim skill <show|setup|status|remove>`: manage the Aim agent skill stub
//! across supported AI coding agents (Claude Code, Codex, Antigravity,
//! OpenCode, Gemini CLI).

use std::{
    collections::HashMap,
    env,
    path::{Path, PathBuf},
    process::ExitCode,
};

use nd7_core::{
    agent_config::{
        self, AIM_SKILL_GUIDE, Agent, SkillInstallOutcome, SkillRemoveOutcome, SkillStatus,
    },
    session,
};
use serde::Serialize;

const USAGE: &str = "usage: aim skill <show|setup|status|remove> [OPTIONS]

subcommands:
  show                                        print the full version-matched Aim guide for agents
  setup  [AGENTS...] [OPTIONS]                install or update Aim's SKILL.md stub idempotently
  status [AGENTS...] [OPTIONS]                check Aim skill installation status per agent
  remove [AGENTS...] [OPTIONS]                remove Aim-managed SKILL.md stubs

options:
  --agent <NAME>      target agent (repeatable: claude, codex, agy, opencode, gemini)
  --global            install under $HOME (default)
  --project           install under the current project directory
  --config-dir <DIR>  alternate Claude config directory (also honors CLAUDE_CONFIG_DIR)
  --force             overwrite or remove a foreign (non-Aim-managed) aim/SKILL.md
  --dry-run           preview changes without modifying files
  --json              emit structured JSON output";

#[derive(Debug, Default)]
struct SkillOpts {
    agents: Vec<Agent>,
    project: bool,
    config_dir: Option<PathBuf>,
    force: bool,
    dry_run: bool,
    json: bool,
}

#[derive(Debug, Serialize)]
struct SkillEntryReport {
    agent: String,
    path: String,
    detected: bool,
    status: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    action: Option<String>,
}

pub fn cmd_skill(mut args: impl Iterator<Item = String>) -> ExitCode {
    match args.next().as_deref() {
        Some("show") => cmd_show(args),
        Some("setup") => cmd_setup(args),
        Some("status") => cmd_status(args),
        Some("remove") => cmd_remove(args),
        Some("-h" | "--help") => {
            println!("{USAGE}");
            ExitCode::SUCCESS
        }
        Some(other) => {
            eprintln!("aim skill: unknown subcommand `{other}`\n{USAGE}");
            ExitCode::from(2)
        }
        None => {
            eprintln!("{USAGE}");
            ExitCode::from(2)
        }
    }
}

fn cmd_show(mut args: impl Iterator<Item = String>) -> ExitCode {
    if let Some(arg) = args.next() {
        match arg.as_str() {
            "-h" | "--help" => {
                println!(
                    "usage: aim skill show\n\nPrints the full Aim CLI guide for AI coding agents."
                );
                return ExitCode::SUCCESS;
            }
            other => {
                eprintln!("aim skill show: unexpected argument `{other}`");
                return ExitCode::from(2);
            }
        }
    }
    print!("{AIM_SKILL_GUIDE}");
    ExitCode::SUCCESS
}

fn parse_opts(
    subcmd: &str,
    mut args: impl Iterator<Item = String>,
) -> Result<Option<SkillOpts>, String> {
    let mut opts = SkillOpts::default();
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-h" | "--help" => {
                println!("{USAGE}");
                return Ok(None);
            }
            "--global" => opts.project = false,
            "--project" => opts.project = true,
            "--force" => opts.force = true,
            "--dry-run" => opts.dry_run = true,
            "--json" => opts.json = true,
            "--agent" => {
                let Some(val) = args.next() else {
                    return Err(format!("{subcmd}: --agent requires an agent name"));
                };
                let Some(agent) = Agent::parse(&val) else {
                    return Err(format!(
                        "{subcmd}: unknown agent `{val}` (expected claude, codex, agy, opencode, or gemini)"
                    ));
                };
                if !opts.agents.contains(&agent) {
                    opts.agents.push(agent);
                }
            }
            "--config-dir" => {
                let Some(dir) = args.next() else {
                    return Err(format!("{subcmd}: --config-dir requires a directory path"));
                };
                opts.config_dir = Some(PathBuf::from(dir));
            }
            s if s.starts_with('-') => {
                return Err(format!("{subcmd}: unknown flag `{s}`"));
            }
            pos => {
                let Some(agent) = Agent::parse(pos) else {
                    return Err(format!(
                        "{subcmd}: unknown agent `{pos}` (expected claude, codex, agy, opencode, or gemini)"
                    ));
                };
                if !opts.agents.contains(&agent) {
                    opts.agents.push(agent);
                }
            }
        }
    }
    Ok(Some(opts))
}

fn agent_detected(agent: Agent, home: &Path, config_dir: Option<&Path>) -> bool {
    let marker = if agent == Agent::Claude {
        config_dir
            .map(Path::to_path_buf)
            .unwrap_or_else(|| agent_config::claude_config_dir(home))
    } else {
        agent.detect_path(home)
    };
    marker.exists() || agent_config::resolve(agent.name()).is_some()
}

fn resolve_roots(opts: &SkillOpts) -> Result<(PathBuf, PathBuf, Option<PathBuf>), String> {
    let home = session::home().map_err(|e| format!("failed to resolve HOME: {e}"))?;
    let config_dir = opts
        .config_dir
        .as_deref()
        .map(|d| agent_config::expand_tilde(d, &home));
    let root = if opts.project {
        env::current_dir().map_err(|e| format!("failed to resolve current directory: {e}"))?
    } else {
        home.clone()
    };
    Ok((home, root, config_dir))
}

fn cmd_status(args: impl Iterator<Item = String>) -> ExitCode {
    let opts = match parse_opts("status", args) {
        Ok(Some(o)) => o,
        Ok(None) => return ExitCode::SUCCESS,
        Err(msg) => {
            eprintln!("aim skill {msg}");
            return ExitCode::from(2);
        }
    };
    let (home, root, config_dir) = match resolve_roots(&opts) {
        Ok(v) => v,
        Err(msg) => {
            eprintln!("aim skill status: {msg}");
            return ExitCode::from(1);
        }
    };

    let targets: Vec<Agent> = if opts.agents.is_empty() {
        Agent::ALL.to_vec()
    } else {
        opts.agents.clone()
    };

    let mut reports = Vec::with_capacity(targets.len());
    for agent in targets {
        let detected = agent_detected(agent, &home, config_dir.as_deref());
        let path =
            agent.skill_path_with_config_dir(&home, &root, opts.project, config_dir.as_deref());
        let status = agent_config::inspect_aim_skill(&path);
        reports.push(SkillEntryReport {
            agent: agent.name().to_owned(),
            path: path.display().to_string(),
            detected,
            status: status.as_str().to_owned(),
            action: None,
        });
    }

    if opts.json {
        println!(
            "{}",
            serde_json::to_string_pretty(&reports).unwrap_or_else(|_| "[]".to_owned())
        );
    } else {
        for r in &reports {
            let det = if r.detected {
                "detected"
            } else {
                "not detected"
            };
            println!("{:<10} {:<10} ({det})  {}", r.agent, r.status, r.path);
        }
    }
    ExitCode::SUCCESS
}

fn cmd_setup(args: impl Iterator<Item = String>) -> ExitCode {
    let opts = match parse_opts("setup", args) {
        Ok(Some(o)) => o,
        Ok(None) => return ExitCode::SUCCESS,
        Err(msg) => {
            eprintln!("aim skill {msg}");
            return ExitCode::from(2);
        }
    };
    let (home, root, config_dir) = match resolve_roots(&opts) {
        Ok(v) => v,
        Err(msg) => {
            eprintln!("aim skill setup: {msg}");
            return ExitCode::from(1);
        }
    };

    let targets: Vec<Agent> = if !opts.agents.is_empty() {
        opts.agents.clone()
    } else if opts.project {
        // Project-local install without explicit agents writes the standard
        // Claude + cross-agent `.agents` + Gemini skill stubs.
        Agent::ALL.to_vec()
    } else {
        Agent::ALL
            .iter()
            .copied()
            .filter(|&a| agent_detected(a, &home, config_dir.as_deref()))
            .collect()
    };

    if targets.is_empty() {
        if opts.json {
            println!("[]");
        } else {
            println!("no supported coding agents detected (pass e.g. `aim skill setup claude`)");
        }
        return ExitCode::SUCCESS;
    }

    let mut path_outcomes: HashMap<PathBuf, SkillInstallOutcome> = HashMap::new();
    let mut reports = Vec::with_capacity(targets.len());
    let mut had_error = false;

    for agent in targets {
        let detected = agent_detected(agent, &home, config_dir.as_deref());
        let path =
            agent.skill_path_with_config_dir(&home, &root, opts.project, config_dir.as_deref());

        let outcome = if let Some(&cached) = path_outcomes.get(&path) {
            cached
        } else if opts.dry_run {
            let simulated = match agent_config::inspect_aim_skill(&path) {
                SkillStatus::Current => SkillInstallOutcome::AlreadyCurrent,
                SkillStatus::Missing => SkillInstallOutcome::Installed,
                SkillStatus::Outdated => SkillInstallOutcome::Updated,
                SkillStatus::Foreign | SkillStatus::Unreadable if opts.force => {
                    SkillInstallOutcome::Updated
                }
                SkillStatus::Foreign | SkillStatus::Unreadable => {
                    SkillInstallOutcome::SkippedForeign
                }
            };
            path_outcomes.insert(path.clone(), simulated);
            simulated
        } else {
            match agent_config::install_aim_skill(&path, opts.force) {
                Ok(o) => {
                    path_outcomes.insert(path.clone(), o);
                    o
                }
                Err(e) => {
                    had_error = true;
                    eprintln!("aim skill setup: {}: {e}", path.display());
                    continue;
                }
            }
        };

        let action = match outcome {
            SkillInstallOutcome::Installed if opts.dry_run => "would_install",
            SkillInstallOutcome::Updated if opts.dry_run => "would_update",
            SkillInstallOutcome::Installed => "installed",
            SkillInstallOutcome::Updated => "updated",
            SkillInstallOutcome::AlreadyCurrent => "already_current",
            SkillInstallOutcome::SkippedForeign => "skipped_foreign",
        };
        let status = if opts.dry_run {
            agent_config::inspect_aim_skill(&path)
        } else {
            match outcome {
                SkillInstallOutcome::Installed
                | SkillInstallOutcome::Updated
                | SkillInstallOutcome::AlreadyCurrent => SkillStatus::Current,
                SkillInstallOutcome::SkippedForeign => agent_config::inspect_aim_skill(&path),
            }
        };

        reports.push(SkillEntryReport {
            agent: agent.name().to_owned(),
            path: path.display().to_string(),
            detected,
            status: status.as_str().to_owned(),
            action: Some(action.to_owned()),
        });
    }

    if opts.json {
        println!(
            "{}",
            serde_json::to_string_pretty(&reports).unwrap_or_else(|_| "[]".to_owned())
        );
    } else {
        for r in &reports {
            let act = r.action.as_deref().unwrap_or("");
            if act == "skipped_foreign" {
                println!(
                    "{}: skipped foreign skill at {} (use --force to overwrite)",
                    r.agent, r.path
                );
            } else {
                println!("{}: {} ({})", r.agent, act.replace('_', " "), r.path);
            }
        }
    }

    if had_error {
        ExitCode::from(1)
    } else {
        ExitCode::SUCCESS
    }
}

fn cmd_remove(args: impl Iterator<Item = String>) -> ExitCode {
    let opts = match parse_opts("remove", args) {
        Ok(Some(o)) => o,
        Ok(None) => return ExitCode::SUCCESS,
        Err(msg) => {
            eprintln!("aim skill {msg}");
            return ExitCode::from(2);
        }
    };
    let (home, root, config_dir) = match resolve_roots(&opts) {
        Ok(v) => v,
        Err(msg) => {
            eprintln!("aim skill remove: {msg}");
            return ExitCode::from(1);
        }
    };

    let targets: Vec<Agent> = if opts.agents.is_empty() {
        Agent::ALL.to_vec()
    } else {
        opts.agents.clone()
    };

    let mut path_outcomes: HashMap<PathBuf, SkillRemoveOutcome> = HashMap::new();
    let mut reports = Vec::with_capacity(targets.len());
    let mut had_error = false;

    for agent in targets {
        let detected = agent_detected(agent, &home, config_dir.as_deref());
        let path =
            agent.skill_path_with_config_dir(&home, &root, opts.project, config_dir.as_deref());

        let outcome = if let Some(&cached) = path_outcomes.get(&path) {
            cached
        } else if opts.dry_run {
            let simulated = match agent_config::inspect_aim_skill(&path) {
                SkillStatus::Missing => SkillRemoveOutcome::NotFound,
                SkillStatus::Current | SkillStatus::Outdated => SkillRemoveOutcome::Removed,
                SkillStatus::Foreign | SkillStatus::Unreadable if opts.force => {
                    SkillRemoveOutcome::Removed
                }
                SkillStatus::Foreign | SkillStatus::Unreadable => {
                    SkillRemoveOutcome::SkippedForeign
                }
            };
            path_outcomes.insert(path.clone(), simulated);
            simulated
        } else {
            match agent_config::remove_aim_skill(&path, opts.force) {
                Ok(o) => {
                    path_outcomes.insert(path.clone(), o);
                    o
                }
                Err(e) => {
                    had_error = true;
                    eprintln!("aim skill remove: {}: {e}", path.display());
                    continue;
                }
            }
        };

        let action = match outcome {
            SkillRemoveOutcome::Removed if opts.dry_run => "would_remove",
            SkillRemoveOutcome::Removed => "removed",
            SkillRemoveOutcome::NotFound => "not_found",
            SkillRemoveOutcome::SkippedForeign => "skipped_foreign",
        };
        let status = agent_config::inspect_aim_skill(&path);

        reports.push(SkillEntryReport {
            agent: agent.name().to_owned(),
            path: path.display().to_string(),
            detected,
            status: status.as_str().to_owned(),
            action: Some(action.to_owned()),
        });
    }

    if opts.json {
        println!(
            "{}",
            serde_json::to_string_pretty(&reports).unwrap_or_else(|_| "[]".to_owned())
        );
    } else {
        for r in &reports {
            let act = r.action.as_deref().unwrap_or("");
            if act == "skipped_foreign" {
                println!(
                    "{}: skipped foreign skill at {} (use --force to remove)",
                    r.agent, r.path
                );
            } else {
                println!("{}: {} ({})", r.agent, act.replace('_', " "), r.path);
            }
        }
    }

    if had_error {
        ExitCode::from(1)
    } else {
        ExitCode::SUCCESS
    }
}
