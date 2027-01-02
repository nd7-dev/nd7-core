//! nd7's hooks in an agent's own configuration, and the shell aliases that
//! start an agent under `nd7 run`.
//!
//! `nd7 run` can pass its `PreToolUse` hook per invocation, but Codex then
//! needs `--dangerously-bypass-hook-trust` and prints two advisories at every
//! start, because only a hook discovered from a configuration file carries the
//! trust hash it checks. Writing the hooks once — `nd7 init` — removes that,
//! registers the `record` hooks the log is made of at the same time, and
//! records the approval Codex would otherwise ask for at its next start.
//!
//! Everything here is idempotent: an install looks for a hook that is already
//! there before adding one, so running `nd7 init` twice writes nothing the
//! second time. Nothing in this module is macOS-specific.
//!
//! The aliases live in `~/.nd7/aliases.sh`, under the one directory every
//! nd7 policy denies writes to, so a sandboxed session cannot rewrite the
//! aliases that put the next session under the sandbox. The line that loads
//! them is the only line `nd7 init` adds to a shell rc.

use std::{
    collections::{BTreeMap, BTreeSet},
    fmt, fs,
    io::{self, Write},
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};

/// An agent nd7 knows how to configure.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Agent {
    Claude,
    Codex,
    Antigravity,
    OpenCode,
    Gemini,
}

impl Agent {
    /// Every agent `nd7 init` knows how to configure, in stable display order.
    pub const ALL: [Agent; 5] = [
        Agent::Claude,
        Agent::Codex,
        Agent::Antigravity,
        Agent::OpenCode,
        Agent::Gemini,
    ];

    /// The program's name, which is also the name the shell alias binds.
    pub fn name(self) -> &'static str {
        match self {
            Agent::Claude => "claude",
            Agent::Codex => "codex",
            Agent::Antigravity => "agy",
            Agent::OpenCode => "opencode",
            Agent::Gemini => "gemini",
        }
    }

    /// The global hook configuration file nd7 writes into under `root`
    /// (typically `$HOME`).
    pub fn config_path(self, root: &Path) -> PathBuf {
        self.config_path_for(root, false)
    }

    /// The hook configuration file under `root` for either global (`project == false`)
    /// or project-local (`project == true`) installation.
    pub fn config_path_for(self, root: &Path, project: bool) -> PathBuf {
        match (self, project) {
            (Agent::Claude, _) => root.join(".claude/settings.json"),
            (Agent::Codex, _) => root.join(".codex/config.toml"),
            (Agent::Antigravity, false) => root.join(".gemini/config/hooks.json"),
            (Agent::Antigravity, true) => root.join(".agents/hooks.json"),
            (Agent::OpenCode, false) => root.join(".config/opencode/plugins/nd7.js"),
            (Agent::OpenCode, true) => root.join(".opencode/plugins/nd7.js"),
            (Agent::Gemini, _) => root.join(".gemini/settings.json"),
        }
    }

    /// Separate MCP configuration file for agents whose MCP config lives
    /// outside their hook file (`agy` and `opencode`).
    pub fn mcp_config_path_for(self, root: &Path, project: bool) -> Option<PathBuf> {
        match (self, project) {
            (Agent::Antigravity, false) => Some(root.join(".gemini/config/mcp_config.json")),
            (Agent::Antigravity, true) => None,
            (Agent::OpenCode, false) => {
                let dir = root.join(".config/opencode");
                let jsonc = dir.join("opencode.jsonc");
                if jsonc.is_file() {
                    Some(jsonc)
                } else {
                    Some(dir.join("opencode.json"))
                }
            }
            (Agent::OpenCode, true) => {
                let jsonc = root.join("opencode.jsonc");
                if jsonc.is_file() {
                    Some(jsonc)
                } else {
                    Some(root.join("opencode.json"))
                }
            }
            (Agent::Claude | Agent::Codex | Agent::Gemini, _) => None,
        }
    }

    /// Parses a CLI agent name (`claude`, `codex`, `agy`/`antigravity`, `opencode`, `gemini`).
    pub fn parse(s: &str) -> Option<Self> {
        match s.to_ascii_lowercase().as_str() {
            "claude" => Some(Agent::Claude),
            "codex" => Some(Agent::Codex),
            "agy" | "antigravity" => Some(Agent::Antigravity),
            "opencode" => Some(Agent::OpenCode),
            "gemini" => Some(Agent::Gemini),
            _ => None,
        }
    }

    /// Directory (or file) whose existence indicates this agent has been
    /// configured on this machine for auto-detection in `nd7 init`.
    pub fn detect_path(self, home: &Path) -> PathBuf {
        match self {
            Agent::Claude => home.join(".claude"),
            Agent::Codex => home.join(".codex"),
            Agent::Antigravity => home.join(".gemini/config"),
            Agent::OpenCode => home.join(".config/opencode"),
            Agent::Gemini => home.join(".gemini/settings.json"),
        }
    }

    /// Path to the Aim agent skill file (`SKILL.md`) under `root` for either
    /// global (`project == false`) or project-local (`project == true`) install.
    pub fn skill_path_for(self, root: &Path, project: bool) -> PathBuf {
        match (self, project) {
            (Agent::Claude, _) => root.join(".claude/skills/aim/SKILL.md"),
            (Agent::Codex | Agent::OpenCode, _) => root.join(".agents/skills/aim/SKILL.md"),
            (Agent::Antigravity, false) => root.join(".gemini/skills/aim/SKILL.md"),
            (Agent::Antigravity, true) => root.join(".agents/skills/aim/SKILL.md"),
            (Agent::Gemini, _) => root.join(".gemini/skills/aim/SKILL.md"),
        }
    }

    /// Resolves the Aim skill path honoring `--config-dir` and `CLAUDE_CONFIG_DIR`
    /// for Claude Code.
    pub fn skill_path_with_config_dir(
        self,
        home: &Path,
        root: &Path,
        project: bool,
        config_dir: Option<&Path>,
    ) -> PathBuf {
        if self == Agent::Claude {
            if let Some(dir) = config_dir {
                return dir.join("skills/aim/SKILL.md");
            }
            if !project {
                return claude_config_dir(home).join("skills/aim/SKILL.md");
            }
        }
        self.skill_path_for(root, project)
    }
}

impl fmt::Display for Agent {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.name())
    }
}

/// Whether an install had anything to do.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Changed {
    Installed,
    AlreadyInstalled,
}

/// The events nd7 records for Claude Code, including permission/notification
/// events so Aim reflects `.blocked` state and surfaces native notifications.
const RECORD_EVENTS: [&str; 9] = [
    "SessionStart",
    "UserPromptSubmit",
    "PreToolUse",
    "PostToolUse",
    "PostToolUseFailure",
    "PermissionRequest",
    "Notification",
    "Stop",
    "SessionEnd",
];

/// The same for Codex, which has no `PostToolUseFailure` event.
const CODEX_RECORD_EVENTS: [&str; 6] = [
    "SessionStart",
    "UserPromptSubmit",
    "PreToolUse",
    "PostToolUse",
    "Stop",
    "SessionEnd",
];

/// Seconds a `record` hook is given. `SessionEnd` gets less, because all of
/// an agent's `SessionEnd` hooks share one budget.
const RECORD_TIMEOUT: u64 = 5;
const CLAUDE_SESSION_END_TIMEOUT: u64 = 1;
const CODEX_SESSION_END_TIMEOUT: u64 = 3;

/// The tail of the `PreToolUse` hook's command, whatever nd7 wrote it.
const PREFIX_TAIL: &str = " hook-prefix";
/// The same for a `record` hook written into a Codex configuration, where the
/// command is one string rather than a command and arguments.
const RECORD_TAIL: &str = "nd7 record";

/// Seconds Codex gives the `PreToolUse` hook. It is part of the trust hash,
/// so the installed table and the hook `nd7 run` passes must agree on it.
pub const CODEX_PREFIX_TIMEOUT: u64 = 30;

/// The command both agents run as their `PreToolUse` hook.
pub fn prefix_hook_command(nd7: &Path) -> String {
    format!("{}{PREFIX_TAIL}", nd7.display())
}

/// The Claude Code hook entry that runs it: the same JSON whether `nd7 init`
/// writes it into a settings file or `nd7 run` passes it in `--settings`.
pub fn claude_prefix_hook(nd7: &Path) -> Value {
    json!({
        "matcher": "Bash",
        "hooks": [ { "type": "command", "command": prefix_hook_command(nd7) } ]
    })
}

/// Puts nd7's hooks in a Claude Code settings file: the `PreToolUse` hook that
/// routes Bash through `nd7-exec`, and a `record` hook per recorded event. A
/// missing file is created, everything already in it is kept, and a hook nd7
/// already has there is not added twice.
pub fn install_claude(settings: &Path, nd7: &Path) -> io::Result<Changed> {
    let mut root = match read_json(settings)? {
        Value::Object(map) => map,
        other => {
            return Err(io::Error::other(format!(
                "{}: expected a JSON object, got {other}",
                settings.display()
            )));
        }
    };
    let hooks = match root
        .entry("hooks")
        .or_insert_with(|| Value::Object(Map::new()))
    {
        Value::Object(hooks) => hooks,
        other => return Err(io::Error::other(format!("hooks is not an object: {other}"))),
    };

    let mut changed = false;
    // Exec form, `command` plus `args`: no `sh -c` wrapper, and the recorded
    // parent pid is the agent itself.
    let record = nd7.display().to_string();
    for event in RECORD_EVENTS {
        let entries = entries_of(hooks, event)?;
        if entries.iter().any(has_record_hook) {
            continue;
        }
        let timeout = if event == "SessionEnd" {
            CLAUDE_SESSION_END_TIMEOUT
        } else {
            RECORD_TIMEOUT
        };
        entries.push(json!({
            "hooks": [ { "type": "command", "command": record, "args": ["record"], "timeout": timeout } ]
        }));
        changed = true;
    }

    // After the `record` entry for the same event, so the log sees the call
    // before the rewrite is decided.
    let pre_tool_use = entries_of(hooks, "PreToolUse")?;
    if !pre_tool_use.iter().any(has_prefix_hook) {
        pre_tool_use.push(claude_prefix_hook(nd7));
        changed = true;
    }

    // Register `nd7 mcp` idempotently under `mcpServers.nd7`.
    let mcp_servers = match root
        .entry("mcpServers")
        .or_insert_with(|| Value::Object(Map::new()))
    {
        Value::Object(servers) => servers,
        other => {
            return Err(io::Error::other(format!(
                "mcpServers is not an object: {other}"
            )));
        }
    };
    if !mcp_servers.contains_key("nd7") {
        mcp_servers.insert(
            "nd7".to_owned(),
            json!({
                "command": record,
                "args": ["mcp"],
            }),
        );
        changed = true;
    }

    if !changed {
        return Ok(Changed::AlreadyInstalled);
    }
    crate::session::write_atomic(
        settings,
        format!("{}\n", serde_json::to_string_pretty(&root)?).as_bytes(),
        0o666,
    )?;
    Ok(Changed::Installed)
}

/// Whether `settings` already runs *this* nd7 as its `PreToolUse` hook, which
/// is what lets `nd7 run` leave the hook out of the flags it passes. An
/// install is looser — any nd7 path counts, so a settings file written by
/// another checkout does not collect a second hook — but a hook naming another
/// binary is not this one's, so `nd7 run` still passes its own.
pub fn claude_has_hook(settings: &Path, nd7: &Path) -> bool {
    let want = prefix_hook_command(nd7);
    let Ok(Value::Object(root)) = read_json(settings) else {
        return false;
    };
    root.get("hooks")
        .and_then(|hooks| hooks.get("PreToolUse"))
        .and_then(Value::as_array)
        .is_some_and(|entries| {
            entries
                .iter()
                .flat_map(hooks_of)
                .any(|hook| command_of(hook) == Some(&*want))
        })
}

/// The same two hook sets in Codex's configuration, which is TOML. The tables
/// are appended, never rewritten: nd7 does not own this file, and appending is
/// the one edit that cannot disturb what is already in it.
pub fn install_codex(config: &Path, nd7: &Path) -> io::Result<Changed> {
    let text = read_or_empty(config)?;
    let prefix = toml_string(&prefix_hook_command(nd7));
    let nd7 = nd7.display();
    let there = codex_hook_tables(&text);
    let installed_for = |event: &str, tail: &str| {
        there
            .iter()
            .any(|hook| hook.event == event && hook.command.ends_with(tail))
    };
    let mut add = String::new();

    if !installed_for("PreToolUse", PREFIX_TAIL) {
        add.push_str(&format!(
            "\n# nd7: routes every Bash command through nd7-exec. Installed by `nd7 init`.\n\
             [[hooks.PreToolUse]]\n\
             matcher = \"\"\n\
             \n\
             [[hooks.PreToolUse.hooks]]\n\
             type = \"command\"\n\
             command = {prefix}\n\
             timeout = {CODEX_PREFIX_TIMEOUT}\n",
        ));
    }

    // Codex sends Claude Code's hook payloads, so `nd7 record` reads them
    // unchanged.
    let record = toml_string(&format!("{nd7} record"));
    for event in CODEX_RECORD_EVENTS {
        if installed_for(event, RECORD_TAIL) {
            continue;
        }
        let timeout = if event == "SessionEnd" {
            CODEX_SESSION_END_TIMEOUT
        } else {
            RECORD_TIMEOUT
        };
        add.push_str(&format!(
            "\n# nd7: records this event in the session log. Installed by `nd7 init`.\n\
             [[hooks.{event}]]\n\
             \n\
             [[hooks.{event}.hooks]]\n\
             type = \"command\"\n\
             command = {record}\n\
             timeout = {timeout}\n",
        ));
    }

    // Register `nd7 mcp` idempotently under `[mcp_servers.nd7]`.
    if !codex_has_mcp_server(&text) {
        let nd7_bin = toml_string(&nd7.to_string());
        add.push_str(&format!(
            "\n# nd7: interactive permission request MCP server. Installed by `nd7 init`.\n\
             [mcp_servers.nd7]\n\
             command = {nd7_bin}\n\
             args = [\"mcp\"]\n"
        ));
    }

    // A table header must start a line, whatever the file ended with.
    let pad = if text.is_empty() || text.ends_with('\n') {
        ""
    } else {
        "\n"
    };
    add.push_str(&codex_trust_entries(
        config,
        &format!("{nd7} "),
        &format!("{text}{pad}{add}"),
    ));

    if add.is_empty() {
        return Ok(Changed::AlreadyInstalled);
    }
    if let Some(dir) = config.parent() {
        fs::create_dir_all(dir)?;
    }
    let mut file = fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(config)?;
    file.write_all(pad.as_bytes())?;
    file.write_all(add.as_bytes())?;
    Ok(Changed::Installed)
}

/// The `[hooks.state]` tables to append so that every nd7 hook in `text` is
/// one Codex already has an approval for. `ours` is the command prefix that
/// marks a hook as nd7's: the binary's path and a space.
///
/// Codex asks the user to approve every hook it discovers, and records the
/// approval as a hash of the hook under `[hooks.state]`. It records it by
/// rewriting `config.toml`, which `nd7 run` makes unwritable, so the approval
/// could never be given from a session nd7 started; `nd7 init` writes it for
/// the hooks it installed itself, and for no others.
fn codex_trust_entries(config: &Path, ours: &str, text: &str) -> String {
    let trusted = codex_trust_keys_present(text);
    let mut add = String::new();
    for hook in codex_hook_tables(text) {
        if !hook.command.starts_with(ours) {
            continue;
        }
        let key = codex_trust_key(config, &hook);
        if trusted.contains(&key) {
            continue;
        }
        add.push_str(&format!(
            "\n# nd7: approval Codex would otherwise ask for on first start. Installed by `nd7 init`.\n\
             [hooks.state.{key}]\n\
             trusted_hash = \"{hash}\"\n",
            key = toml_string(&key),
            hash = codex_trust_hash(
                &hook.event,
                hook.matcher.as_deref(),
                &hook.command,
                hook.timeout
            ),
        ));
    }
    add
}

/// Whether `config` already defines an `[mcp_servers.nd7]` table.
fn codex_has_mcp_server(text: &str) -> bool {
    text.lines().any(|line| {
        let t = line.trim();
        t == "[mcp_servers.nd7]" || t.starts_with("[mcp_servers.\"nd7\"]")
    })
}

/// Whether `config` already runs *this* nd7 as its `PreToolUse` hook. As for
/// Claude Code, the path must match, since that is the binary the hook runs.
pub fn codex_has_hook(config: &Path, nd7: &Path) -> bool {
    let want = prefix_hook_command(nd7);
    let Ok(text) = fs::read_to_string(config) else {
        return false;
    };
    codex_hook_tables(&text)
        .iter()
        .any(|hook| hook.event == "PreToolUse" && hook.command == want)
}

/// Whether every nd7 hook in a Codex config is one Codex has a `trusted_hash`
/// for. Codex approves hooks by rewriting `config.toml`, and under `nd7 run`
/// that file is deliberately unwritable, so approval cannot happen in a
/// session nd7 started; `nd7 init` writes it instead, and this stays false
/// only for a file edited afterwards. Until it is true, `nd7 run` passes
/// `--dangerously-bypass-hook-trust` and says so. False when the file has no
/// nd7 hook at all. The hash itself is not checked here; Codex does that.
pub fn codex_hooks_trusted(config: &Path, nd7: &Path) -> bool {
    let Ok(text) = fs::read_to_string(config) else {
        return false;
    };
    let trusted = codex_trust_keys_present(&text);
    let ours = format!("{} ", nd7.display());
    let mut found = false;
    for hook in codex_hook_tables(&text) {
        if !hook.command.starts_with(&ours) {
            continue;
        }
        if !trusted.contains(&codex_trust_key(config, &hook)) {
            return false;
        }
        found = true;
    }
    found
}

/// The `trusted_hash` Codex writes for an approved hook: `sha256:` and the hex
/// digest of the handler's canonical JSON, which is
/// `{"event_name":…,"hooks":[{"async":false,"command":…,"timeout":…,"type":"command"}]}`
/// — plus a top-level `"matcher"`, and only when the group table has a
/// `matcher` line at all — printed compactly with its keys sorted. `event` is
/// the CamelCase name; `timeout` is the effective one, in seconds. Reproduced
/// against the hashes Codex 0.155.1 wrote for all seven of nd7's hooks.
fn codex_trust_hash(event: &str, matcher: Option<&str>, command: &str, timeout: u64) -> String {
    // serde_json's map is a `BTreeMap` here, so this prints sorted already.
    let mut hook = json!({
        "event_name": codex_event_label(event),
        "hooks": [ { "async": false, "command": command, "timeout": timeout, "type": "command" } ],
    });
    if let Some(matcher) = matcher {
        hook["matcher"] = json!(matcher);
    }
    let json = serde_json::to_string(&hook).expect("a JSON object serialises");
    let mut out = String::from("sha256:");
    for byte in Sha256::digest(json.as_bytes()) {
        out.push_str(&format!("{byte:02x}"));
    }
    out
}

/// The keys of the `[hooks.state."…"]` tables in `text` that carry a
/// `trusted_hash`. A key is `<config path>:<event label>:<group>:<handler>`,
/// the path spelled as Codex opened the file.
fn codex_trust_keys_present(text: &str) -> BTreeSet<String> {
    let mut keys = BTreeSet::new();
    let mut key = None;
    for line in text.lines() {
        let line = line.trim();
        if let Some(header) = line.strip_prefix('[') {
            let header = header.trim_matches(['[', ']']).trim();
            key = header
                .strip_prefix("hooks.state.")
                .and_then(toml_unquote)
                .map(str::to_owned);
        } else if line.starts_with("trusted_hash")
            && let Some(key) = &key
        {
            keys.insert(key.clone());
        }
    }
    keys
}

/// The state key Codex records a hook's approval under.
fn codex_trust_key(config: &Path, hook: &CodexHook) -> String {
    format!(
        "{}:{}:{}:{}",
        config.display(),
        codex_event_label(&hook.event),
        hook.group,
        hook.handler
    )
}

/// Codex's name for an event, in a state key and in the hashed JSON:
/// `PreToolUse` becomes `pre_tool_use`.
fn codex_event_label(event: &str) -> String {
    let mut label = String::with_capacity(event.len() + 4);
    for (i, c) in event.char_indices() {
        if c.is_ascii_uppercase() {
            if i > 0 {
                label.push('_');
            }
            label.push(c.to_ascii_lowercase());
        } else {
            label.push(c);
        }
    }
    label
}

/// One `[[hooks.<Event>.hooks]]` table, placed the way Codex keys its trust
/// state: `group` is the index of its `[[hooks.<Event>]]` table among that
/// event's tables in file order, `handler` its own index within that group.
struct CodexHook {
    event: String,
    group: usize,
    handler: usize,
    matcher: Option<String>,
    command: String,
    timeout: u64,
}

/// Codex's default hook timeout, and so the one a table without a `timeout`
/// line is hashed with.
const CODEX_DEFAULT_TIMEOUT: u64 = 600;

/// The hook events Codex 0.155.1 knows. A table for any other event is
/// accepted by its parser and then ignored: it never runs and never gets a
/// trust entry, so it must not count for or against trust either.
const CODEX_EVENTS: [&str; 12] = [
    "PreToolUse",
    "PermissionRequest",
    "PostToolUse",
    "PreCompact",
    "PostCompact",
    "SessionStart",
    "SessionEnd",
    "UserPromptSubmit",
    "SubagentStart",
    "SubagentStop",
    "Stop",
    "Interrupt",
];

/// Every command handler in `text` for an event Codex knows, with its position
/// and the fields the trust hash is made of.
///
/// Line-based, so that installing hooks needs no TOML parser and no
/// dependency: a `[`-table header opens a section, and the `key = value` lines
/// until the next header belong to it. That reads what `nd7 init` writes and
/// what the documented configuration looks like; a hook given as an inline
/// array (`hooks.PreToolUse = [{…}]`, the shape `-c` takes) is not seen, and
/// would make `nd7 init` append a second one.
fn codex_hook_tables(text: &str) -> Vec<CodexHook> {
    let mut tables = Vec::new();
    // How many groups of each event the file has had so far, and the group the
    // handler tables that follow belong to: its event, index and matcher.
    let mut seen: BTreeMap<String, usize> = BTreeMap::new();
    let mut group: Option<(String, usize, Option<String>)> = None;
    // The handler table being read: its index in the group, and its fields.
    let mut open: Option<usize> = None;
    let mut handlers = 0;
    let mut command: Option<String> = None;
    let mut timeout: Option<u64> = None;
    let mut is_command = false;

    // The trailing header closes the last table.
    for line in text.lines().chain(std::iter::once("[")) {
        let line = line.trim();
        let Some(header) = line.strip_prefix('[') else {
            if open.is_some() {
                if let Some(value) = toml_value(line, "command") {
                    command = toml_unquote(value).map(str::to_owned);
                } else if let Some(value) = toml_value(line, "timeout") {
                    timeout = value.parse().ok();
                } else if let Some(value) = toml_value(line, "type") {
                    is_command = toml_unquote(value) == Some("command");
                }
            } else if let Some((_, _, matcher)) = group.as_mut()
                && let Some(value) = toml_value(line, "matcher")
            {
                *matcher = toml_unquote(value).map(str::to_owned);
            }
            continue;
        };

        if let Some(handler) = open
            && is_command
            && let Some(command) = command.take()
            && let Some((event, index, matcher)) = &group
            && CODEX_EVENTS.contains(&event.as_str())
        {
            tables.push(CodexHook {
                event: event.clone(),
                group: *index,
                handler,
                matcher: matcher.clone(),
                command,
                timeout: timeout.unwrap_or(CODEX_DEFAULT_TIMEOUT),
            });
        }
        open = None;
        command = None;
        timeout = None;
        is_command = false;

        let header = header.trim_matches(['[', ']']).trim();
        let Some(event) = header.strip_prefix("hooks.") else {
            group = None;
            continue;
        };
        match event.strip_suffix(".hooks") {
            // A handler of the group above it, and of nothing else.
            Some(event) if group.as_ref().is_some_and(|(open, ..)| open == event) => {
                open = Some(handlers);
                handlers += 1;
            }
            Some(_) => group = None,
            None => {
                let count = seen.entry(event.to_owned()).or_insert(0);
                group = Some((event.to_owned(), *count, None));
                *count += 1;
                handlers = 0;
            }
        }
    }
    tables
}

/// Installs nd7's Antigravity (`agy`) lifecycle hooks (`hooks.json`) and
/// optional global MCP server entry (`mcp_config.json`), preserving existing
/// hooks and servers idempotently.
pub fn install_antigravity(
    hooks_path: &Path,
    mcp_path: Option<&Path>,
    nd7: &Path,
) -> io::Result<Changed> {
    let mut root = match read_json(hooks_path)? {
        Value::Object(map) => map,
        other => {
            return Err(io::Error::other(format!(
                "{}: expected a JSON object, got {other}",
                hooks_path.display()
            )));
        }
    };

    let record_cmd = format!("{} record", nd7.display());
    let prefix_cmd = prefix_hook_command(nd7);
    let desired_entry = json!({
        "enabled": true,
        "SessionStart": [
            { "type": "command", "command": record_cmd, "timeout": RECORD_TIMEOUT }
        ],
        "PreInvocation": [
            { "type": "command", "command": record_cmd, "timeout": RECORD_TIMEOUT }
        ],
        "PreToolUse": [
            {
                "matcher": "*",
                "hooks": [
                    { "type": "command", "command": record_cmd, "timeout": RECORD_TIMEOUT }
                ]
            },
            {
                "matcher": "run_command",
                "hooks": [
                    { "type": "command", "command": prefix_cmd, "timeout": CODEX_PREFIX_TIMEOUT }
                ]
            }
        ],
        "PostToolUse": [
            {
                "matcher": "*",
                "hooks": [
                    { "type": "command", "command": record_cmd, "timeout": RECORD_TIMEOUT }
                ]
            }
        ],
        "Stop": [
            { "type": "command", "command": record_cmd, "timeout": RECORD_TIMEOUT }
        ]
    });

    let mut changed = false;
    if root.get("nd7") != Some(&desired_entry) {
        root.insert("nd7".to_owned(), desired_entry);
        crate::session::write_atomic(
            hooks_path,
            format!("{}\n", serde_json::to_string_pretty(&root)?).as_bytes(),
            0o666,
        )?;
        changed = true;
    }

    if let Some(mcp_path) = mcp_path
        && install_mcp_servers_json(mcp_path, nd7)? == Changed::Installed
    {
        changed = true;
    }

    Ok(if changed {
        Changed::Installed
    } else {
        Changed::AlreadyInstalled
    })
}

/// Whether an Antigravity `hooks.json` already routes `run_command` through
/// *this* `nd7 hook-prefix`.
pub fn antigravity_has_hook(hooks_path: &Path, nd7: &Path) -> bool {
    let want = prefix_hook_command(nd7);
    let Ok(Value::Object(root)) = read_json(hooks_path) else {
        return false;
    };
    root.values().any(|spec| {
        spec.get("enabled").and_then(Value::as_bool).unwrap_or(true)
            && spec
                .get("PreToolUse")
                .and_then(Value::as_array)
                .is_some_and(|entries| {
                    entries
                        .iter()
                        .flat_map(hooks_of)
                        .any(|hook| command_of(hook) == Some(&*want))
                })
    })
}

/// Installs nd7's OpenCode plugin (`plugins/nd7.js`) and registers `nd7 mcp`
/// in `opencode.json` or `opencode.jsonc` (preserving comments in `.jsonc`).
pub fn install_opencode(plugin_path: &Path, config_path: &Path, nd7: &Path) -> io::Result<Changed> {
    let mut changed = false;
    let desired_plugin = render_opencode_plugin(nd7);
    let existing_plugin = read_or_empty(plugin_path)?;
    if existing_plugin != desired_plugin {
        crate::session::write_atomic(plugin_path, desired_plugin.as_bytes(), 0o644)?;
        changed = true;
    }

    if install_opencode_mcp(config_path, nd7)? == Changed::Installed {
        changed = true;
    }

    Ok(if changed {
        Changed::Installed
    } else {
        Changed::AlreadyInstalled
    })
}

/// Whether OpenCode's `plugins/nd7.js` already references *this* `nd7` binary
/// using the OpenCode v2 plugin definition shape (`id` + `setup`).
pub fn opencode_has_hook(plugin_path: &Path, nd7: &Path) -> bool {
    let Ok(text) = fs::read_to_string(plugin_path) else {
        return false;
    };
    let needle = serde_json::to_string(&nd7.display().to_string()).unwrap_or_default();
    !needle.is_empty()
        && text.contains(&needle)
        && text.contains("hook-prefix")
        && text.contains(r#"id: "nd7""#)
        && text.contains("setup(")
}

/// Renders the zero-dependency OpenCode v2 ESM plugin that routes `bash`/`shell`
/// commands through `nd7 hook-prefix` inside nd7 sessions and reports lifecycle
/// events (`PreToolUse`, `PostToolUse`, `PermissionRequest`, `SessionStart`,
/// `UserPromptSubmit`, `Stop`) to `nd7 record`.
pub fn render_opencode_plugin(nd7: &Path) -> String {
    let nd7_json =
        serde_json::to_string(&nd7.display().to_string()).expect("path string serialises to JSON");
    format!(
        r#"// Installed by `nd7 init opencode`. Safe to regenerate with `nd7 init opencode`.
import {{ spawn, spawnSync }} from "node:child_process";

const ND7_BIN = {nd7_json};

function recordEvent(payload) {{
  try {{
    const child = spawn(ND7_BIN, ["record"], {{
      stdio: ["pipe", "ignore", "ignore"],
    }});
    child.on("error", () => {{}});
    child.stdin?.end(JSON.stringify(payload));
    child.unref();
  }} catch {{
    // Never block OpenCode if nd7 is unavailable.
  }}
}}

function resolveCwd(location) {{
  if (typeof location === "string" && location.length > 0) return location;
  if (location && typeof location.directory === "string" && location.directory.length > 0) {{
    return location.directory;
  }}
  return process.cwd();
}}

export default {{
  id: "nd7",
  async setup(ctx) {{
    const cwd = resolveCwd(ctx?.location);

    const beforeHook = await ctx.tool.hook("execute.before", (event) => {{
      const sessionId = event?.sessionID || process.env.ND7_SESSION || "opencode";
      const toolName = event?.tool || "unknown";
      const args = event?.input && typeof event.input === "object" ? event.input : {{}};

      recordEvent({{
        session_id: sessionId,
        cwd,
        agent_type: "opencode",
        hook_event_name: "PreToolUse",
        tool_name: toolName,
        tool_input: args,
        tool_use_id: event?.id || "",
      }});

      if (
        process.env.ND7_SESSION &&
        (toolName === "bash" || toolName === "Bash" || toolName === "shell") &&
        typeof args.command === "string"
      ) {{
        const res = spawnSync(ND7_BIN, ["hook-prefix"], {{
          input: JSON.stringify({{
            hook_event_name: "PreToolUse",
            tool_name: "Bash",
            tool_input: {{ command: args.command }},
          }}),
          encoding: "utf8",
          timeout: 5000,
        }});
        if (res.status === 0 && res.stdout && res.stdout.trim()) {{
          try {{
            const reply = JSON.parse(res.stdout);
            const updated = reply?.hookSpecificOutput?.updatedInput?.command;
            if (typeof updated === "string" && updated.length > 0) {{
              event.input = {{ ...args, command: updated }};
            }}
          }} catch {{
            // Fail open on parse error.
          }}
        }}
      }}
    }});

    const afterHook = await ctx.tool.hook("execute.after", (event) => {{
      const title =
        typeof event?.result?.metadata?.title === "string"
          ? event.result.metadata.title
          : "";
      recordEvent({{
        session_id: event?.sessionID || process.env.ND7_SESSION || "opencode",
        cwd,
        agent_type: "opencode",
        hook_event_name: "PostToolUse",
        tool_name: event?.tool || "unknown",
        tool_input: {{}},
        tool_use_id: event?.id || "",
        tool_response: {{ title }},
      }});
    }});

    const ac = new AbortController();
    const stream = ctx.event.subscribe({{
      types: [
        "session.created",
        "session.idle",
        "session.status",
        "permission.asked",
      ],
      signal: ac.signal,
    }});

    (async () => {{
      try {{
        for await (const event of stream) {{
          if (!event || typeof event.type !== "string") continue;
          const data = event.data || event.properties || {{}};
          const eventCwd = resolveCwd(event.location || data.location || ctx?.location);
          const sessionId =
            data.sessionID ||
            data.info?.id ||
            event.sessionID ||
            process.env.ND7_SESSION ||
            "opencode";

          if (event.type === "session.created") {{
            recordEvent({{
              session_id: sessionId,
              cwd: eventCwd,
              agent_type: "opencode",
              hook_event_name: "SessionStart",
              source: "startup",
            }});
          }} else if (event.type === "session.idle") {{
            recordEvent({{
              session_id: sessionId,
              cwd: eventCwd,
              agent_type: "opencode",
              hook_event_name: "Stop",
              stop_hook_active: false,
            }});
          }} else if (event.type === "permission.asked") {{
            recordEvent({{
              session_id: sessionId,
              cwd: eventCwd,
              agent_type: "opencode",
              hook_event_name: "PermissionRequest",
              permission: data.action || data.message || "permission",
            }});
          }} else if (event.type === "session.status") {{
            const status = data.status?.type || data.status;
            if (status === "busy" || status === "working" || status === "running") {{
              recordEvent({{
                session_id: sessionId,
                cwd: eventCwd,
                agent_type: "opencode",
                hook_event_name: "UserPromptSubmit",
                prompt: "",
              }});
            }}
          }}
        }}
      }} catch {{
        // Ignore abort or shutdown errors when OpenCode unloads the plugin.
      }}
    }})();

    return async () => {{
      ac.abort();
      await Promise.allSettled([beforeHook?.dispose?.(), afterHook?.dispose?.()]);
    }};
  }},
}};
"#
    )
}

/// Installs nd7's Gemini CLI lifecycle hooks (`BeforeTool`/`AfterTool`/etc.)
/// and `mcpServers.nd7` into `~/.gemini/settings.json` (or `.gemini/settings.json`).
pub fn install_gemini(settings: &Path, nd7: &Path) -> io::Result<Changed> {
    let mut root = match read_json(settings)? {
        Value::Object(map) => map,
        other => {
            return Err(io::Error::other(format!(
                "{}: expected a JSON object, got {other}",
                settings.display()
            )));
        }
    };
    let hooks = match root
        .entry("hooks")
        .or_insert_with(|| Value::Object(Map::new()))
    {
        Value::Object(hooks) => hooks,
        other => return Err(io::Error::other(format!("hooks is not an object: {other}"))),
    };

    let mut changed = false;
    let nd7_str = nd7.display().to_string();
    let record_cmd = format!("{nd7_str} record");
    let prefix_cmd = prefix_hook_command(nd7);

    let gemini_record_events: [(&str, Option<&str>); 7] = [
        ("SessionStart", None),
        ("BeforeAgent", None),
        ("BeforeTool", Some("*")),
        ("AfterTool", Some("*")),
        ("AfterAgent", None),
        ("Notification", None),
        ("SessionEnd", None),
    ];

    for (event, matcher) in gemini_record_events {
        let entries = entries_of(hooks, event)?;
        if entries.iter().any(has_command_record_hook) {
            continue;
        }
        let mut entry = Map::new();
        if let Some(m) = matcher {
            entry.insert("matcher".to_owned(), Value::String(m.to_owned()));
        }
        entry.insert(
            "hooks".to_owned(),
            json!([
                { "name": "nd7-record", "type": "command", "command": record_cmd }
            ]),
        );
        entries.push(Value::Object(entry));
        changed = true;
    }

    let before_tool = entries_of(hooks, "BeforeTool")?;
    if !before_tool.iter().any(has_prefix_hook) {
        before_tool.push(json!({
            "matcher": "run_shell_command",
            "hooks": [
                { "name": "nd7-hook-prefix", "type": "command", "command": prefix_cmd }
            ]
        }));
        changed = true;
    }

    let mcp_servers = match root
        .entry("mcpServers")
        .or_insert_with(|| Value::Object(Map::new()))
    {
        Value::Object(servers) => servers,
        other => {
            return Err(io::Error::other(format!(
                "mcpServers is not an object: {other}"
            )));
        }
    };
    if !mcp_servers.contains_key("nd7") {
        mcp_servers.insert(
            "nd7".to_owned(),
            json!({
                "command": nd7_str,
                "args": ["mcp"],
            }),
        );
        changed = true;
    }

    if !changed {
        return Ok(Changed::AlreadyInstalled);
    }
    crate::session::write_atomic(
        settings,
        format!("{}\n", serde_json::to_string_pretty(&root)?).as_bytes(),
        0o666,
    )?;
    Ok(Changed::Installed)
}

/// Whether a Gemini CLI `settings.json` already routes `run_shell_command`
/// through *this* `nd7 hook-prefix`.
pub fn gemini_has_hook(settings: &Path, nd7: &Path) -> bool {
    let want = prefix_hook_command(nd7);
    let Ok(Value::Object(root)) = read_json(settings) else {
        return false;
    };
    root.get("hooks")
        .and_then(|hooks| hooks.get("BeforeTool"))
        .and_then(Value::as_array)
        .is_some_and(|entries| {
            entries
                .iter()
                .flat_map(hooks_of)
                .any(|hook| command_of(hook) == Some(&*want))
        })
}

fn install_mcp_servers_json(path: &Path, nd7: &Path) -> io::Result<Changed> {
    let mut root = match read_json(path)? {
        Value::Object(map) => map,
        other => {
            return Err(io::Error::other(format!(
                "{}: expected a JSON object, got {other}",
                path.display()
            )));
        }
    };
    let servers = match root
        .entry("mcpServers")
        .or_insert_with(|| Value::Object(Map::new()))
    {
        Value::Object(servers) => servers,
        other => {
            return Err(io::Error::other(format!(
                "mcpServers is not an object: {other}"
            )));
        }
    };
    if servers.contains_key("nd7") {
        return Ok(Changed::AlreadyInstalled);
    }
    servers.insert(
        "nd7".to_owned(),
        json!({
            "command": nd7.display().to_string(),
            "args": ["mcp"],
        }),
    );
    crate::session::write_atomic(
        path,
        format!("{}\n", serde_json::to_string_pretty(&root)?).as_bytes(),
        0o666,
    )?;
    Ok(Changed::Installed)
}

fn install_opencode_mcp(path: &Path, nd7: &Path) -> io::Result<Changed> {
    let raw = read_or_empty(path)?;
    let nd7_str = nd7.display().to_string();
    let mcp_entry = json!({
        "type": "local",
        "command": [nd7_str, "mcp"],
        "enabled": true,
    });

    if raw.trim().is_empty() {
        let root = json!({
            "mcp": {
                "nd7": mcp_entry,
            }
        });
        crate::session::write_atomic(
            path,
            format!("{}\n", serde_json::to_string_pretty(&root)?).as_bytes(),
            0o666,
        )?;
        return Ok(Changed::Installed);
    }

    let stripped = strip_jsonc(&raw);
    let parsed: Value = serde_json::from_str(&stripped)
        .map_err(|e| io::Error::other(format!("{}: {e}", path.display())))?;
    let Some(root_obj) = parsed.as_object() else {
        return Err(io::Error::other(format!(
            "{}: expected a JSON object",
            path.display()
        )));
    };
    if root_obj
        .get("mcp")
        .and_then(Value::as_object)
        .is_some_and(|mcp| mcp.contains_key("nd7"))
    {
        return Ok(Changed::AlreadyInstalled);
    }

    // Plain JSON without comments: update cleanly via serde_json.
    if serde_json::from_str::<Value>(&raw).is_ok() {
        let mut map = root_obj.clone();
        let mcp = match map
            .entry("mcp")
            .or_insert_with(|| Value::Object(Map::new()))
        {
            Value::Object(m) => m,
            other => {
                return Err(io::Error::other(format!(
                    "{}: mcp is not an object: {other}",
                    path.display()
                )));
            }
        };
        mcp.insert("nd7".to_owned(), mcp_entry);
        crate::session::write_atomic(
            path,
            format!("{}\n", serde_json::to_string_pretty(&map)?).as_bytes(),
            0o666,
        )?;
        return Ok(Changed::Installed);
    }

    // Commented JSONC: insert surgically while preserving every user comment.
    let updated = insert_opencode_mcp_jsonc(&raw, &nd7_str, root_obj.contains_key("mcp"))
        .ok_or_else(|| {
            io::Error::other(format!(
                "{}: could not locate insertion point for mcp.nd7",
                path.display()
            ))
        })?;
    // Sanity-check that the modified JSONC still parses cleanly.
    let _: Value = serde_json::from_str(&strip_jsonc(&updated)).map_err(|e| {
        io::Error::other(format!(
            "{}: JSONC update failed validation: {e}",
            path.display()
        ))
    })?;
    crate::session::write_atomic(path, updated.as_bytes(), 0o666)?;
    Ok(Changed::Installed)
}

/// Strips `//` line comments, `/* ... */` block comments, and trailing commas
/// outside JSON string literals so JSONC configs parse with `serde_json`.
fn strip_jsonc(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut no_comments = Vec::with_capacity(bytes.len());
    let mut i = 0;
    let mut in_string = false;
    let mut escaped = false;

    while i < bytes.len() {
        let b = bytes[i];
        if in_string {
            no_comments.push(b);
            if escaped {
                escaped = false;
            } else if b == b'\\' {
                escaped = true;
            } else if b == b'"' {
                in_string = false;
            }
            i += 1;
            continue;
        }
        if b == b'"' {
            in_string = true;
            no_comments.push(b);
            i += 1;
            continue;
        }
        if b == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'/' {
            i += 2;
            while i < bytes.len() && bytes[i] != b'\n' {
                i += 1;
            }
            continue;
        }
        if b == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'*' {
            i += 2;
            while i + 1 < bytes.len() && !(bytes[i] == b'*' && bytes[i + 1] == b'/') {
                if bytes[i] == b'\n' {
                    no_comments.push(b'\n');
                }
                i += 1;
            }
            i = (i + 2).min(bytes.len());
            continue;
        }
        no_comments.push(b);
        i += 1;
    }

    // Strip trailing commas before `}` or `]` outside strings.
    let mut out = Vec::with_capacity(no_comments.len());
    let mut j = 0;
    in_string = false;
    escaped = false;
    while j < no_comments.len() {
        let b = no_comments[j];
        if in_string {
            out.push(b);
            if escaped {
                escaped = false;
            } else if b == b'\\' {
                escaped = true;
            } else if b == b'"' {
                in_string = false;
            }
            j += 1;
            continue;
        }
        if b == b'"' {
            in_string = true;
            out.push(b);
            j += 1;
            continue;
        }
        if b == b',' {
            let mut k = j + 1;
            while k < no_comments.len() && no_comments[k].is_ascii_whitespace() {
                k += 1;
            }
            if k < no_comments.len() && matches!(no_comments[k], b'}' | b']') {
                j += 1;
                continue;
            }
        }
        out.push(b);
        j += 1;
    }

    String::from_utf8_lossy(&out).into_owned()
}

fn insert_opencode_mcp_jsonc(raw: &str, nd7_str: &str, has_mcp_key: bool) -> Option<String> {
    let nd7_json = serde_json::to_string(nd7_str).ok()?;
    let target_close = if has_mcp_key {
        find_object_close_for_key(raw, "mcp")?
    } else {
        find_root_object_close(raw)?
    };
    let (prefix, suffix) = raw.split_at(target_close);
    let needs_comma = last_code_byte(prefix).is_some_and(|b| b != b'{' && b != b',');

    // Insert comma immediately after the last non-comment/non-whitespace token
    // so it doesn't land inside a trailing `//` comment line.
    let prefix_with_comma = if needs_comma {
        let insert_at = last_code_byte_index(prefix)? + 1;
        format!("{},{}", &prefix[..insert_at], &prefix[insert_at..])
    } else {
        prefix.to_owned()
    };

    let nl = if prefix_with_comma.ends_with('\n') {
        ""
    } else {
        "\n"
    };
    let snippet = if has_mcp_key {
        format!(
            "{nl}    // nd7: interactive permission request MCP server. Installed by `nd7 init`.\n\
             \x20   \"nd7\": {{\n\
             \x20     \"type\": \"local\",\n\
             \x20     \"command\": [{nd7_json}, \"mcp\"],\n\
             \x20     \"enabled\": true\n\
             \x20   }}\n  "
        )
    } else {
        format!(
            "{nl}\n  // nd7: interactive permission request MCP server. Installed by `nd7 init`.\n\
             \x20 \"mcp\": {{\n\
             \x20   \"nd7\": {{\n\
             \x20     \"type\": \"local\",\n\
             \x20     \"command\": [{nd7_json}, \"mcp\"],\n\
             \x20     \"enabled\": true\n\
             \x20   }}\n\
             \x20 }}\n"
        )
    };
    Some(format!("{prefix_with_comma}{snippet}{suffix}"))
}

fn find_root_object_close(raw: &str) -> Option<usize> {
    let bytes = raw.as_bytes();
    let mut i = 0;
    let mut depth = 0usize;
    let mut in_string = false;
    let mut escaped = false;
    let mut close = None;
    while i < bytes.len() {
        let b = bytes[i];
        if in_string {
            if escaped {
                escaped = false;
            } else if b == b'\\' {
                escaped = true;
            } else if b == b'"' {
                in_string = false;
            }
            i += 1;
            continue;
        }
        if b == b'"' {
            in_string = true;
            i += 1;
            continue;
        }
        if b == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'/' {
            i += 2;
            while i < bytes.len() && bytes[i] != b'\n' {
                i += 1;
            }
            continue;
        }
        if b == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'*' {
            i += 2;
            while i + 1 < bytes.len() && !(bytes[i] == b'*' && bytes[i + 1] == b'/') {
                i += 1;
            }
            i = (i + 2).min(bytes.len());
            continue;
        }
        if b == b'{' {
            depth += 1;
        } else if b == b'}' && depth > 0 {
            depth -= 1;
            if depth == 0 {
                close = Some(i);
            }
        }
        i += 1;
    }
    close
}

fn find_object_close_for_key(raw: &str, key: &str) -> Option<usize> {
    let bytes = raw.as_bytes();
    let needle = format!("\"{key}\"");
    let mut i = 0;
    let mut depth = 0usize;
    let mut in_string = false;
    let mut escaped = false;
    while i < bytes.len() {
        let b = bytes[i];
        if in_string {
            if escaped {
                escaped = false;
            } else if b == b'\\' {
                escaped = true;
            } else if b == b'"' {
                in_string = false;
            }
            i += 1;
            continue;
        }
        if b == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'/' {
            i += 2;
            while i < bytes.len() && bytes[i] != b'\n' {
                i += 1;
            }
            continue;
        }
        if b == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'*' {
            i += 2;
            while i + 1 < bytes.len() && !(bytes[i] == b'*' && bytes[i + 1] == b'/') {
                i += 1;
            }
            i = (i + 2).min(bytes.len());
            continue;
        }
        if b == b'{' {
            depth += 1;
            i += 1;
            continue;
        }
        if b == b'}' {
            depth = depth.saturating_sub(1);
            i += 1;
            continue;
        }
        if depth == 1 && raw[i..].starts_with(&needle) {
            let mut j = i + needle.len();
            while j < bytes.len() && bytes[j].is_ascii_whitespace() {
                j += 1;
            }
            if j < bytes.len() && bytes[j] == b':' {
                j += 1;
                while j < bytes.len() && bytes[j].is_ascii_whitespace() {
                    j += 1;
                }
                if j < bytes.len() && bytes[j] == b'{' {
                    let sub_close = find_root_object_close(&raw[j..])?;
                    return Some(j + sub_close);
                }
            }
        }
        if b == b'"' {
            in_string = true;
        }
        i += 1;
    }
    None
}

fn last_code_byte_index(prefix: &str) -> Option<usize> {
    let bytes = prefix.as_bytes();
    let mut i = 0;
    let mut in_string = false;
    let mut escaped = false;
    let mut last = None;
    while i < bytes.len() {
        let b = bytes[i];
        if in_string {
            last = Some(i);
            if escaped {
                escaped = false;
            } else if b == b'\\' {
                escaped = true;
            } else if b == b'"' {
                in_string = false;
            }
            i += 1;
            continue;
        }
        if b == b'"' {
            in_string = true;
            last = Some(i);
            i += 1;
            continue;
        }
        if b == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'/' {
            i += 2;
            while i < bytes.len() && bytes[i] != b'\n' {
                i += 1;
            }
            continue;
        }
        if b == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'*' {
            i += 2;
            while i + 1 < bytes.len() && !(bytes[i] == b'*' && bytes[i + 1] == b'/') {
                i += 1;
            }
            i = (i + 2).min(bytes.len());
            continue;
        }
        if !b.is_ascii_whitespace() {
            last = Some(i);
        }
        i += 1;
    }
    last
}

fn last_code_byte(prefix: &str) -> Option<u8> {
    last_code_byte_index(prefix).map(|idx| prefix.as_bytes()[idx])
}

/// Writes `~/.nd7/aliases.sh`, one `alias <agent>='nd7 run <agent>'` per
/// agent, and returns those lines. The alias names `nd7` rather than a path,
/// so reinstalling nd7 keeps it working, and it does not recurse: `nd7 run`
/// looks its program up on `PATH` itself, where the shell's aliases do not
/// reach.
pub fn install_aliases(home: &Path, agents: &[Agent]) -> io::Result<Vec<String>> {
    let dir = home.join(".nd7");
    fs::create_dir_all(&dir)?;
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o755))?;

    let lines: Vec<String> = agents
        .iter()
        .map(|agent| format!("alias {agent}='nd7 run {agent}'"))
        .collect();
    let mut text = String::from(
        "# Written by `nd7 init`. Each agent starts under nd7's sandbox. Remove the `source` line from your shell rc to disable.\n",
    );
    for line in &lines {
        text.push_str(line);
        text.push('\n');
    }

    let path = dir.join("aliases.sh");
    fs::write(&path, text)?;
    fs::set_permissions(&path, fs::Permissions::from_mode(0o644))?;
    Ok(lines)
}

/// The one line `nd7 init` adds to a shell rc.
const SOURCE_LINE: &str =
    r#"[ -f "$HOME/.nd7/aliases.sh" ] && source "$HOME/.nd7/aliases.sh"  # nd7"#;

/// Appends that line to `rc`, unless a line there already mentions the
/// aliases file; returns whether it was added. The file is only ever appended
/// to, and is created if it does not exist.
pub fn source_aliases(rc: &Path) -> io::Result<bool> {
    let text = read_or_empty(rc)?;
    if text.lines().any(|line| line.contains(".nd7/aliases.sh")) {
        return Ok(false);
    }
    let mut file = fs::OpenOptions::new().create(true).append(true).open(rc)?;
    if !text.is_empty() && !text.ends_with('\n') {
        file.write_all(b"\n")?;
    }
    writeln!(file, "{SOURCE_LINE}")?;
    Ok(true)
}

/// `program` resolved the way `Command` will resolve it — as a path when it
/// contains a `/`, on `PATH` otherwise — and then canonicalized, because an
/// installed agent is often a chain of symlinks (`~/.local/bin/codex` is two
/// hops from the real file).
pub fn resolve(program: &str) -> Option<PathBuf> {
    if program.contains('/') {
        Path::new(program).canonicalize().ok()
    } else {
        let path = std::env::var_os("PATH").unwrap_or_default();
        std::env::split_paths(&path).find_map(|dir| dir.join(program).canonicalize().ok())
    }
}

/// Which agent `program` names, if it names one. A shim under another name is
/// common, so the resolved file's name decides; if nothing resolves, the name
/// as given is all there is to go on.
pub fn agent_of(program: &str) -> Option<Agent> {
    let resolved = resolve(program);
    let name = resolved.as_deref().unwrap_or(Path::new(program));
    match name.file_name()?.to_str()? {
        "claude" => Some(Agent::Claude),
        "codex" => Some(Agent::Codex),
        "agy" | "antigravity" => Some(Agent::Antigravity),
        "opencode" => Some(Agent::OpenCode),
        "gemini" => Some(Agent::Gemini),
        _ => None,
    }
}

/// Resolves the Claude Code configuration directory under `home`, honoring
/// `CLAUDE_CONFIG_DIR` when set (e.g. `CLAUDE_CONFIG_DIR=~/.claude-p` for
/// `claudep`), and falling back to `<home>/.claude`.
pub fn claude_config_dir(home: &Path) -> PathBuf {
    match std::env::var_os("CLAUDE_CONFIG_DIR") {
        Some(raw) if !raw.is_empty() => expand_tilde(&PathBuf::from(raw), home),
        _ => home.join(".claude"),
    }
}

/// Expands a leading `~` or `~/` path against `home`.
pub fn expand_tilde(path: &Path, home: &Path) -> PathBuf {
    let s = path.to_string_lossy();
    if s == "~" {
        home.to_path_buf()
    } else if let Some(rest) = s.strip_prefix("~/") {
        home.join(rest)
    } else {
        path.to_path_buf()
    }
}

/// Whether this agent's own configuration already runs this nd7 as its
/// `PreToolUse` / `BeforeTool` hook, in which case per-invocation flags leave
/// the hook out.
pub fn installed(agent: Agent, home: &Path, nd7: &Path) -> bool {
    match agent {
        Agent::Claude => claude_has_hook(&claude_config_dir(home).join("settings.json"), nd7),
        Agent::Codex => codex_has_hook(&agent.config_path(home), nd7),
        Agent::Antigravity => antigravity_has_hook(&agent.config_path(home), nd7),
        Agent::OpenCode => opencode_has_hook(&agent.config_path(home), nd7),
        Agent::Gemini => gemini_has_hook(&agent.config_path(home), nd7),
    }
}

/// The note both agents get: a denial under nd7 is the policy, not the
/// agent's own permission rules, and `nd7 allow` is how it is widened.
pub const SYSTEM_PROMPT: &str = "This session runs under nd7's kernel sandbox. Bash commands are \
routed through nd7-exec by a hook and run under the session's policy: the project directory is \
writable, most of the rest of the filesystem is not, and only HTTPS egress is open. An \
'operation not permitted' error is that policy, not the agent's own permission rules. Do not try \
to route around it; tell the user what was denied. `nd7 allow <path>` widens the policy for \
Bash commands from the next call on; file-editing tools (Write, Edit, apply_patch) and Read see \
only the fixed policy, so for those the user must restart under a wider one.";

/// What `claude` needs to work with nd7's sandbox: its own sandbox off, since
/// Seatbelt refuses any nested profile anyway; the hook that routes Bash
/// commands through `nd7-exec`, unless `nd7 init` has already put it in the
/// settings; and one line in the system prompt so a denial is read as nd7's.
pub fn claude_flags(home: &Path, nd7: &Path) -> Vec<String> {
    let mut settings = json!({ "sandbox": { "enabled": false } });
    if !installed(Agent::Claude, home, nd7) {
        settings["hooks"] = json!({
            "PreToolUse": [ claude_prefix_hook(nd7) ]
        });
    }
    vec![
        "--settings".to_owned(),
        settings.to_string(),
        "--append-system-prompt".to_owned(),
        SYSTEM_PROMPT.to_owned(),
    ]
}

/// The same three things for `codex`, in its own spelling.
pub fn codex_flags(home: &Path, nd7: &Path) -> Vec<String> {
    let mut flags = vec!["-s".to_owned(), "danger-full-access".to_owned()];
    let config = Agent::Codex.config_path(home);
    if !installed(Agent::Codex, home, nd7) {
        let hook = toml_string(&prefix_hook_command(nd7));
        let timeout = CODEX_PREFIX_TIMEOUT;
        flags.push("--dangerously-bypass-hook-trust".to_owned());
        flags.push("-c".to_owned());
        flags.push(format!(
            r#"hooks.PreToolUse=[{{matcher="", hooks=[{{type="command", command={hook}, timeout={timeout}}}]}}]"#
        ));
    } else if !codex_hooks_trusted(&config, nd7) {
        flags.push("--dangerously-bypass-hook-trust".to_owned());
    }
    flags.push("-c".to_owned());
    flags.push(format!(
        "developer_instructions={}",
        toml_string(SYSTEM_PROMPT)
    ));
    flags
}

/// Builds the full argument vector for an agent invocation, placing Codex's
/// `-c` overrides after `exec`/`e`/`resume` when those subcommands are used.
pub fn apply_agent_args(agent: Agent, home: &Path, nd7: &Path, args: &[String]) -> Vec<String> {
    match agent {
        Agent::Claude => {
            let mut out = claude_flags(home, nd7);
            out.extend_from_slice(args);
            out
        }
        Agent::Codex => {
            let (sub, rest) = match args.first().map(String::as_str) {
                Some("exec" | "e" | "resume") => (&args[..1], &args[1..]),
                _ => (&args[..0], args),
            };
            let mut out = Vec::with_capacity(args.len() + 8);
            out.extend_from_slice(sub);
            out.extend(codex_flags(home, nd7));
            out.extend_from_slice(rest);
            out
        }
        Agent::Antigravity | Agent::OpenCode | Agent::Gemini => args.to_vec(),
    }
}

/// `s` as a TOML basic string: wrapped in `"`, with `\` and `"` escaped and
/// every control character written as an escape. Codex parses its
/// configuration and each `-c` override as TOML, so this is the one place a
/// value nd7 gives it is quoted.
pub fn toml_string(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for c in s.chars() {
        match c {
            '\\' => out.push_str(r"\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str(r"\n"),
            '\r' => out.push_str(r"\r"),
            '\t' => out.push_str(r"\t"),
            '\u{8}' => out.push_str(r"\b"),
            '\u{c}' => out.push_str(r"\f"),
            c if c.is_control() => out.push_str(&format!("\\u{:04X}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

/// A file's contents, or the empty string if it does not exist.
fn read_or_empty(path: &Path) -> io::Result<String> {
    match fs::read_to_string(path) {
        Ok(text) => Ok(text),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(String::new()),
        Err(e) => Err(e),
    }
}

fn read_json(path: &Path) -> io::Result<Value> {
    let text = read_or_empty(path)?;
    if text.trim().is_empty() {
        return Ok(Value::Object(Map::new()));
    }
    serde_json::from_str(&text).map_err(|e| io::Error::other(format!("{}: {e}", path.display())))
}

/// The array of hook entries registered for `event`, created if absent.
fn entries_of<'a>(
    hooks: &'a mut Map<String, Value>,
    event: &str,
) -> io::Result<&'a mut Vec<Value>> {
    match hooks
        .entry(event)
        .or_insert_with(|| Value::Array(Vec::new()))
    {
        Value::Array(entries) => Ok(entries),
        other => Err(io::Error::other(format!(
            "hooks.{event} is not an array: {other}"
        ))),
    }
}

/// The hooks of one registration entry.
fn hooks_of(entry: &Value) -> std::slice::Iter<'_, Value> {
    entry
        .get("hooks")
        .and_then(Value::as_array)
        .map_or(&[][..], Vec::as_slice)
        .iter()
}

fn command_of(hook: &Value) -> Option<&str> {
    hook.get("command").and_then(Value::as_str)
}

/// Does this entry run nd7 as a `record` hook? Any nd7 path counts: a second
/// hook running another checkout's nd7 would record every event twice.
fn has_record_hook(entry: &Value) -> bool {
    hooks_of(entry).any(|hook| {
        command_of(hook).is_some_and(|command| command.ends_with("nd7"))
            && hook.get("args").and_then(Value::as_array) == Some(&vec![json!("record")])
    })
}

/// Same as [`has_record_hook`] for agents (Gemini CLI, Antigravity) whose hook
/// command is one shell string (`"<nd7> record"`).
fn has_command_record_hook(entry: &Value) -> bool {
    hooks_of(entry)
        .any(|hook| command_of(hook).is_some_and(|command| command.ends_with(RECORD_TAIL)))
}

fn has_prefix_hook(entry: &Value) -> bool {
    hooks_of(entry)
        .any(|hook| command_of(hook).is_some_and(|command| command.ends_with(PREFIX_TAIL)))
}

/// The right-hand side of a `<key> = <value>` line, if that is what this line
/// is.
fn toml_value<'a>(line: &'a str, key: &str) -> Option<&'a str> {
    let rest = line.strip_prefix(key)?.trim_start();
    Some(rest.strip_prefix('=')?.trim_start())
}

/// The contents of a TOML basic string, up to its closing quote.
fn toml_unquote(value: &str) -> Option<&str> {
    let value = value.strip_prefix('"')?;
    value.get(..value.find('"')?)
}

/// Marker prefix embedded in Aim-managed `SKILL.md` files so upgrades and
/// removal never clobber user-authored skills.
pub const AIM_SKILL_MARKER_PREFIX: &str = "<!-- aim-managed-skill:";

/// Current Aim-managed skill stub marker.
pub const AIM_SKILL_MARKER: &str = "<!-- aim-managed-skill:v1 -->";

/// Compact progressive-disclosure `SKILL.md` stub installed into coding agents.
/// Delegates full command documentation to `aim skill show` so upgrading Aim
/// updates the agent guide automatically.
pub const AIM_SKILL_STUB: &str = r#"---
name: aim
description: Control Aim terminal multiplexer sessions, windows (tabs), split panes, background processes, and Aim Roam remote hosts using the `aim` CLI and `nd7` permission MCP. Use when the user asks to open, split, focus, zoom, resize, swap, rename, inspect, read, send input to, wait on, or close terminal sessions, tabs, or panes.
---
<!-- aim-managed-skill:v1 -->
# Aim Terminal Multiplexer

Run `aim skill show` before your first Aim command in a session to load the version-matched command guide, targeting rules, and security/permission workflow.

Quick reminders:
- Inside an Aim pane, `aim` uses `$ND7_BLOCK` and `$ND7_TOKEN` automatically — you have full access to your own pane and every session, window, and pane you create.
- Use `--json` when creating panes/sessions so you capture exact IDs, and `--focus=false` for background panes.
- If `aim` returns `permission_denied` on another pane you did not create, call `request_block_access` on the `nd7` MCP server to ask the user for approval.
"#;

/// Full version-matched guide printed by `aim skill show`.
pub const AIM_SKILL_GUIDE: &str = r#"# Aim CLI Guide for Coding Agents

Aim (`aim`) is a terminal multiplexer and workspace controller backed by `aimd`.
Every terminal pane is a **block** (`block:<uuid>`) inside a **window** (tab, `window:<uuid>`) inside a **session** (`session:<uuid>`).

## Environment & Targeting

Inside an Aim pane, these variables are set automatically:
- `ND7_BLOCK` — your own block ID (`block:<uuid>`).
- `ND7_TOKEN` — your per-block capability token (used automatically by `aim` against `aimd.sock`).
- `ND7_SERVER` — socket path for the local `aimd` daemon.

Targeting flags supported by most commands:
- `-s, --session <TARGET>` — session ID, label (case-insensitive), 1-based index, `>=4`-hex suffix, or a full `block:<uuid>` (resolves to that block's session).
- `-w, --window <TARGET>` — window ID, label, 1-based tab index, or `>=4`-hex suffix.
- `-b, --block <TARGET>` — block ID, label, 1-based pane index, or `>=4`-hex suffix.
- Omitting targets defaults to `$ND7_BLOCK` (your own pane/session) when inside Aim, or the focused pane otherwise.
- Pass `--json` to get stable machine-readable output with full IDs; `-q` prints IDs only.

## Creating & Modifying Sessions, Windows, and Panes

### Inspect & list
- `aim ls [--json]` — list visible sessions.
- `aim ls -s <SESSION> [--json]` — list windows and blocks in a session.
- `aim session inspect [SESSION] [--json]` — full session layout tree and blocks.
- `aim window ls [-s SESSION] [--json]` / `aim window inspect [WINDOW] [--json]`.
- `aim block ls [-s SESSION] [-w WINDOW] [--json]` / `aim block inspect [BLOCK] [--json]`.

### Create sessions, tabs, and splits
- `aim new [LABEL] [-c DIR] [--json] [-- CMD...]` — create a new session.
- `aim spawn [-s SESSION] [-c DIR] [-l LABEL] [--focus=false] [--wait] [--json] -- CMD...` — run a command in a new window (tab), or add `--split right|left|down|up [--ratio 0.5]` to open a split pane instead.
- `aim split [--split right|left|down|up] [--ratio 0.5] [-b BLOCK] [-c DIR] [-l LABEL] [--focus=false] [--wait] [--json] [-- CMD...]` — split a pane (defaults to splitting your current pane to the right).
- `aim window new [LABEL] [-s SESSION] [-c DIR] [--focus=false] [--json] [-- CMD...]` — open a new tab in a session.

### Modify layout & labels
- `aim focus <TARGET|left|right|up|down> [-s SESSION] [-w WINDOW] [--json]` — focus a pane by target or direction.
- `aim zoom [BLOCK] [--on|--off] [-s SESSION] [-w WINDOW] [--json]` — toggle, enable, or disable zoom on a pane.
- `aim resize [BLOCK|SPLIT] [--ratio 0.1..0.9 | --delta FLOAT] [-s SESSION] [-w WINDOW] [--json]` — resize a pane's enclosing split (or explicit `--split split:<uuid>`).
- `aim swap <BLOCK_A> <BLOCK_B> [-s SESSION] [-w WINDOW] [--json]` — swap two panes in the same window (`aim swap <OTHER>` swaps your current pane with `<OTHER>`).
- `aim session rename [SESSION] <LABEL>` — rename a session.
- `aim window rename [WINDOW] <LABEL> [-s SESSION]` — rename a tab.
- `aim block rename [BLOCK] <LABEL>` — rename/label a pane (alias: `aim block label`).

### Drive, read, wait, and close panes
- `aim send [--submit] [-b BLOCK] [TEXT]` — send text (or stdin) to a pane. Prefer `--submit` to paste and press Enter atomically (safe for coding-agent TUIs and shells).
- `aim send-key [-b BLOCK] <KEY...>` — send named keys (`Enter`, `Tab`, `Escape`, `C-c`, `C-d`, `Up`, `Down`, `Left`, `Right`, `F1`, ...).
- `aim capture [-b BLOCK] [--format text|vt|unwrapped] [--trim] [--json]` — read a pane's visible screen and scrollback.
- `aim wait [--for DURATION] [BLOCK] [--json]` — wait for a pane's process to exit (returns its exit code).
- `aim block respawn [BLOCK] [-c DIR] [-- CMD...]` — restart a pane's command.
- `aim block close [BLOCK]` / `aim window close [WINDOW]` / `aim kill <SESSION...>` — close panes, tabs, or sessions.
- `aim events [-s SESSION] [--all] --json` — stream server events as flushed NDJSON.
- `aim api list` / `aim api describe <METHOD>` / `aim api call <METHOD> '<JSON>'` — inspect or invoke any `aimd` RPC directly.

### Aim Roam (Remote Hosts)
Prefix any command with `@<host>` or `--host <host>` to route it to a remote `aimd`:
- `aim host ls [--json]` — list configured remote hosts and connection state.
- `aim @all ls [--json]` / `aim @tag:<tag> ls [--json]` — instant fleet-wide Shadow Cache query (works offline).
- `aim @<host> spawn -- ...`, `aim @<host> capture -b <BLOCK> --trim`, etc.

## Security & Permission Escalation (F4 + F6)

Aim enforces strict per-block capability isolation:
- You automatically hold `read`, `input`, and `lifecycle` capabilities on **your own block (`$ND7_BLOCK`) and every session, window, and pane you create** (plus their descendants).
- You do **not** have ambient access to sibling panes or other sessions created by the user.
- If `aim` fails with `permission_denied` on another block, **request approval via the `nd7` MCP server**:
  - Call `request_block_access` with `target_block` (`block:<uuid>`), `capabilities` (`["read"]`, `["input"]`, `["lifecycle"]`, or a subset), `reason`, and `scope` (`"once"`, `"ttl"`, or `"session"`).
  - The user sees a native Aim approval prompt; once approved, retry the `aim` command.
- If a sandboxed Bash command needs filesystem write access outside the workspace, call `request_write_access` on the `nd7` MCP server (applies to Bash commands executed via `nd7-exec`).
- Call `my_permissions` on the `nd7` MCP server to inspect your active grants and pending requests.

## Best Practices

1. **Track IDs & labels:** Capture IDs via `--json` (e.g. `jq -r '.block_id'`) or pass `-l <label>` when spawning/splitting so follow-up commands target the exact pane.
2. **Don't steal focus for background work:** Pass `--focus=false` when starting servers, watchers, or log tailers.
3. **Prefer `aim send --submit`:** Atomic paste + Enter avoids dropped newlines in interactive shells and TUIs.
4. **Clean up only what you created:** Never close or kill user panes/sessions unless the user explicitly asks you to.
5. **Targeting conventions:** "here" / "beside me" means your `$ND7_BLOCK` session (use `aim split`); explicit names/IDs always win.
"#;

/// Installation state of an Aim skill file at one agent path.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SkillStatus {
    Current,
    Outdated,
    Missing,
    Foreign,
    Unreadable,
}

impl SkillStatus {
    pub const fn as_str(self) -> &'static str {
        match self {
            SkillStatus::Current => "current",
            SkillStatus::Outdated => "outdated",
            SkillStatus::Missing => "missing",
            SkillStatus::Foreign => "foreign",
            SkillStatus::Unreadable => "unreadable",
        }
    }

    pub const fn is_installed_managed(self) -> bool {
        matches!(self, SkillStatus::Current | SkillStatus::Outdated)
    }
}

/// Outcome of installing or updating the Aim skill stub.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SkillInstallOutcome {
    Installed,
    Updated,
    AlreadyCurrent,
    SkippedForeign,
}

/// Outcome of removing an Aim skill stub.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SkillRemoveOutcome {
    Removed,
    NotFound,
    SkippedForeign,
}

/// Classifies the current state of an Aim `SKILL.md` file on disk.
pub fn inspect_aim_skill(path: &Path) -> SkillStatus {
    if !path.exists() {
        return SkillStatus::Missing;
    }
    let Ok(text) = fs::read_to_string(path) else {
        return SkillStatus::Unreadable;
    };
    if text == AIM_SKILL_STUB {
        SkillStatus::Current
    } else if text.contains(AIM_SKILL_MARKER_PREFIX) {
        SkillStatus::Outdated
    } else {
        SkillStatus::Foreign
    }
}

/// Idempotently installs or updates the Aim `SKILL.md` stub at `path`.
/// Never overwrites a foreign (user-authored) skill unless `force` is true.
pub fn install_aim_skill(path: &Path, force: bool) -> io::Result<SkillInstallOutcome> {
    match inspect_aim_skill(path) {
        SkillStatus::Current => Ok(SkillInstallOutcome::AlreadyCurrent),
        SkillStatus::Missing => {
            crate::session::write_atomic(path, AIM_SKILL_STUB.as_bytes(), 0o644)?;
            Ok(SkillInstallOutcome::Installed)
        }
        SkillStatus::Outdated => {
            crate::session::write_atomic(path, AIM_SKILL_STUB.as_bytes(), 0o644)?;
            Ok(SkillInstallOutcome::Updated)
        }
        SkillStatus::Foreign | SkillStatus::Unreadable if force => {
            crate::session::write_atomic(path, AIM_SKILL_STUB.as_bytes(), 0o644)?;
            Ok(SkillInstallOutcome::Updated)
        }
        SkillStatus::Foreign | SkillStatus::Unreadable => Ok(SkillInstallOutcome::SkippedForeign),
    }
}

/// Removes an Aim-managed `SKILL.md` at `path` (and its empty `aim/` parent
/// directory). Refuses to delete a foreign skill unless `force` is true.
pub fn remove_aim_skill(path: &Path, force: bool) -> io::Result<SkillRemoveOutcome> {
    match inspect_aim_skill(path) {
        SkillStatus::Missing => Ok(SkillRemoveOutcome::NotFound),
        SkillStatus::Current | SkillStatus::Outdated => {
            fs::remove_file(path)?;
            if let Some(parent) = path.parent() {
                let _ = fs::remove_dir(parent);
            }
            Ok(SkillRemoveOutcome::Removed)
        }
        SkillStatus::Foreign | SkillStatus::Unreadable if force => {
            fs::remove_file(path)?;
            if let Some(parent) = path.parent() {
                let _ = fs::remove_dir(parent);
            }
            Ok(SkillRemoveOutcome::Removed)
        }
        SkillStatus::Foreign | SkillStatus::Unreadable => Ok(SkillRemoveOutcome::SkippedForeign),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ND7: &str = "/usr/local/bin/nd7";

    fn scratch(name: &str) -> PathBuf {
        let dir =
            std::env::temp_dir().join(format!("nd7-agent-config-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn claude_install_is_idempotent() {
        let dir = scratch("claude-twice");
        let settings = dir.join("settings.json");

        assert_eq!(
            install_claude(&settings, Path::new(ND7)).unwrap(),
            Changed::Installed
        );
        let first = fs::read_to_string(&settings).unwrap();
        assert_eq!(
            install_claude(&settings, Path::new(ND7)).unwrap(),
            Changed::AlreadyInstalled
        );
        assert_eq!(fs::read_to_string(&settings).unwrap(), first);

        let root: Value = serde_json::from_str(&first).unwrap();
        let hooks = &root["hooks"];
        for event in RECORD_EVENTS {
            let entry = &hooks[event][0]["hooks"][0];
            assert_eq!(entry["command"], ND7);
            assert_eq!(entry["args"], json!(["record"]));
        }
        assert_eq!(hooks["SessionEnd"][0]["hooks"][0]["timeout"], 1);
        assert_eq!(hooks["Stop"][0]["hooks"][0]["timeout"], 5);
        // The record entry stays first; the prefix follows it, matching Bash.
        assert_eq!(hooks["PreToolUse"].as_array().unwrap().len(), 2);
        assert_eq!(hooks["PreToolUse"][1]["matcher"], "Bash");
        assert_eq!(
            hooks["PreToolUse"][1]["hooks"][0]["command"],
            format!("{ND7} hook-prefix")
        );
        assert_eq!(root["mcpServers"]["nd7"]["command"], ND7);
        assert_eq!(root["mcpServers"]["nd7"]["args"], json!(["mcp"]));

        assert!(claude_has_hook(&settings, Path::new(ND7)));
        assert!(!claude_has_hook(&settings, Path::new("/opt/nd7")));
        assert!(!claude_has_hook(&dir.join("absent.json"), Path::new(ND7)));
    }

    #[test]
    fn claude_install_keeps_what_is_already_there() {
        let dir = scratch("claude-merge");
        let settings = dir.join("settings.json");
        fs::write(
            &settings,
            r#"{
              "model": "opus",
              "hooks": {
                "PreToolUse": [
                  { "matcher": "Write", "hooks": [ { "type": "command", "command": "/usr/bin/audit" } ] }
                ],
                "Stop": [
                  { "hooks": [ { "type": "command", "command": "/opt/other/nd7", "args": ["record"], "timeout": 5 } ] }
                ]
              }
            }"#,
        )
        .unwrap();

        assert_eq!(
            install_claude(&settings, Path::new(ND7)).unwrap(),
            Changed::Installed
        );
        let root: Value = serde_json::from_str(&fs::read_to_string(&settings).unwrap()).unwrap();
        assert_eq!(root["model"], "opus");

        let pre = root["hooks"]["PreToolUse"].as_array().unwrap();
        assert_eq!(pre.len(), 3);
        assert_eq!(pre[0]["hooks"][0]["command"], "/usr/bin/audit");
        assert_eq!(pre[1]["hooks"][0]["args"], json!(["record"]));
        assert_eq!(pre[2]["matcher"], "Bash");

        // A record hook running another nd7 is already a record hook.
        let stop = root["hooks"]["Stop"].as_array().unwrap();
        assert_eq!(stop.len(), 1);
        assert_eq!(stop[0]["hooks"][0]["command"], "/opt/other/nd7");
    }

    #[test]
    fn claude_refuses_a_settings_file_that_is_not_an_object() {
        let dir = scratch("claude-bad");
        let settings = dir.join("settings.json");
        fs::write(&settings, "[1, 2]").unwrap();
        assert!(install_claude(&settings, Path::new(ND7)).is_err());
    }

    #[test]
    fn codex_install_is_idempotent() {
        let dir = scratch("codex-twice");
        let config = dir.join("config.toml");
        fs::write(&config, "model = \"gpt-5\"\n").unwrap();

        assert_eq!(
            install_codex(&config, Path::new(ND7)).unwrap(),
            Changed::Installed
        );
        let first = fs::read_to_string(&config).unwrap();
        assert!(first.starts_with("model = \"gpt-5\"\n"));
        assert!(first.contains(&format!("command = \"{ND7} hook-prefix\"")));
        assert!(first.contains("[[hooks.SessionEnd.hooks]]"));
        assert!(first.contains("timeout = 3"));
        assert!(first.contains("[mcp_servers.nd7]"));
        assert!(first.contains(&format!("command = \"{ND7}\"\nargs = [\"mcp\"]")));

        assert_eq!(
            install_codex(&config, Path::new(ND7)).unwrap(),
            Changed::AlreadyInstalled
        );
        assert_eq!(fs::read_to_string(&config).unwrap(), first);

        assert!(codex_has_hook(&config, Path::new(ND7)));
        assert!(!codex_has_hook(&config, Path::new("/opt/nd7")));
        assert!(!codex_has_hook(&dir.join("absent.toml"), Path::new(ND7)));
    }

    /// A hook another nd7 installed counts, and a hook under another event
    /// does not: the guard is per event.
    #[test]
    fn codex_install_sees_hooks_per_event() {
        let dir = scratch("codex-partial");
        let config = dir.join("config.toml");
        fs::write(
            &config,
            "[[hooks.Stop]]\n\n[[hooks.Stop.hooks]]\ntype = \"command\"\ncommand = \"/opt/other/nd7 record\"\ntimeout = 5\n",
        )
        .unwrap();

        install_codex(&config, Path::new(ND7)).unwrap();
        let text = fs::read_to_string(&config).unwrap();
        assert_eq!(text.matches("[[hooks.Stop]]").count(), 1);
        assert_eq!(text.matches("[[hooks.SessionStart]]").count(), 1);
        assert!(text.contains(&format!("command = \"{ND7} hook-prefix\"")));
    }

    #[test]
    fn aliases_and_the_rc_line_are_written_once() {
        let home = scratch("aliases");
        let lines = install_aliases(&home, &[Agent::Claude, Agent::Codex]).unwrap();
        assert_eq!(
            lines,
            [
                "alias claude='nd7 run claude'",
                "alias codex='nd7 run codex'"
            ]
        );
        let path = home.join(".nd7/aliases.sh");
        let first = fs::read_to_string(&path).unwrap();
        assert!(first.starts_with("# Written by `nd7 init`."));
        assert_eq!(
            fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o644
        );
        install_aliases(&home, &[Agent::Claude, Agent::Codex]).unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), first);

        let rc = home.join(".zshrc");
        fs::write(&rc, "export EDITOR=vi").unwrap();
        assert!(source_aliases(&rc).unwrap());
        assert_eq!(
            fs::read_to_string(&rc).unwrap(),
            format!("export EDITOR=vi\n{SOURCE_LINE}\n")
        );
        assert!(!source_aliases(&rc).unwrap());
        assert_eq!(
            fs::read_to_string(&rc).unwrap(),
            format!("export EDITOR=vi\n{SOURCE_LINE}\n")
        );

        let missing = home.join(".bashrc");
        assert!(source_aliases(&missing).unwrap());
        assert_eq!(
            fs::read_to_string(&missing).unwrap(),
            format!("{SOURCE_LINE}\n")
        );
    }

    #[test]
    fn codex_tables_for_events_codex_does_not_know_are_ignored() {
        let text = "[[hooks.PostToolUseFailure]]\n\n[[hooks.PostToolUseFailure.hooks]]\ntype = \"command\"\ncommand = \"/opt/nd7 record\"\ntimeout = 5\n\n[[hooks.Stop]]\n\n[[hooks.Stop.hooks]]\ntype = \"command\"\ncommand = \"/opt/nd7 record\"\ntimeout = 5\n";
        let tables = codex_hook_tables(text);
        let events: Vec<&str> = tables.iter().map(|h| h.event.as_str()).collect();
        assert_eq!(events, ["Stop"]);
    }

    /// The hashes Codex 0.155.1 wrote for nd7's own seven hooks, which is the
    /// whole of what makes the approval `nd7 init` writes an approval.
    #[test]
    fn codex_trust_hashes_match_what_codex_wrote() {
        // The recipe hashes the compact JSON with its keys sorted, which is
        // what `json!` prints only because serde_json's map is a `BTreeMap`.
        assert_eq!(json!({ "b": 1, "a": 0 }).to_string(), r#"{"a":0,"b":1}"#);

        // The vectors below were captured with Codex running this exact path,
        // and the path is part of what is hashed: do not change it.
        const BIN: &str = "/Users/ahmedabouzied/code/work/nd7/nd7-core/target/debug/nd7";
        let record = format!("{BIN} record");
        assert_eq!(
            codex_trust_hash("PreToolUse", Some(""), &format!("{BIN} hook-prefix"), 30),
            "sha256:f9cbd7b6646c3a4b20eb1bb2451eb42e878f8dea1806bd797a4ab352b49a66c3"
        );
        for (event, timeout, hash) in [
            (
                "PreToolUse",
                5,
                "sha256:cabe9c60eb00ed439de3b0b8de1042fe963862bada93934e23bfa33f365a1743",
            ),
            (
                "PostToolUse",
                5,
                "sha256:c030f1fab807ae5792b048059214fb6a5d97ec6cce3d88ac106b9d133a67114d",
            ),
            (
                "SessionStart",
                5,
                "sha256:046fda48a39155761ff4bc80d8d9476b51be21b3f8d28c4414707aee0d3368a7",
            ),
            (
                "SessionEnd",
                3,
                "sha256:a6cfa7762b2e64ff2742a9ab7e0076b490c14dd15838fcde8faa197c85349eec",
            ),
            (
                "UserPromptSubmit",
                5,
                "sha256:dbc9e1486d479ad2c9184b01810a67bf8717b68c0c402b3a67cbdecfa657c5aa",
            ),
            (
                "Stop",
                5,
                "sha256:7f875b333a36a1a74f4a222c9198f7b57d3205f82068546c73ddd5267348a362",
            ),
        ] {
            assert_eq!(
                codex_trust_hash(event, None, &record, timeout),
                hash,
                "{event}"
            );
        }
    }

    /// `nd7 init` writes the approval, so the hooks are trusted as soon as
    /// they are installed, and stay so when it runs again.
    #[test]
    fn codex_install_writes_the_trust_codex_would_ask_for() {
        let dir = scratch("codex-trust");
        let config = dir.join("config.toml");
        let nd7 = Path::new(ND7);
        assert!(!codex_hooks_trusted(&config, nd7), "no file");

        install_codex(&config, nd7).unwrap();
        let text = fs::read_to_string(&config).unwrap();
        assert!(codex_hooks_trusted(&config, nd7));
        assert!(text.contains(&format!(
            "[hooks.state.\"{}:pre_tool_use:0:0\"]\ntrusted_hash = \"{}\"\n",
            config.display(),
            codex_trust_hash("PreToolUse", Some(""), &format!("{ND7} hook-prefix"), 30)
        )));
        assert_eq!(
            codex_trust_keys_present(&text).len(),
            7,
            "the prefix hook and six record hooks"
        );
        assert_eq!(
            install_codex(&config, nd7).unwrap(),
            Changed::AlreadyInstalled
        );
        assert_eq!(fs::read_to_string(&config).unwrap(), text);

        // Only a later edit can take the trust away again.
        let edited = text.replacen("trusted_hash", "was_trusted_hash", 1);
        fs::write(&config, edited).unwrap();
        assert!(!codex_hooks_trusted(&config, nd7));
        fs::remove_dir_all(&dir).unwrap();
    }

    /// The layout Codex keys its state by: a foreign `PreToolUse` group first
    /// puts nd7's at index 1, and the state table Codex writes for it is the
    /// one that counts — another config's is not.
    #[test]
    fn codex_trust_reads_the_state_codex_writes() {
        let dir = scratch("codex-state");
        let config = dir.join("config.toml");
        let nd7 = Path::new(ND7);
        let hooks = format!(
            "[[hooks.PreToolUse]]\n\
             matcher = \"Bash\"\n\
             \n\
             [[hooks.PreToolUse.hooks]]\n\
             type = \"command\"\n\
             command = \"/usr/bin/audit\"\n\
             timeout = 10\n\
             \n\
             [[hooks.PreToolUse]]\n\
             matcher = \"\"\n\
             \n\
             [[hooks.PreToolUse.hooks]]\n\
             type = \"command\"\n\
             command = \"{ND7} hook-prefix\"\n\
             timeout = 30\n"
        );
        let ours = &codex_hook_tables(&hooks)[1];
        assert_eq!((ours.group, ours.handler), (1, 0));
        assert_eq!(ours.matcher.as_deref(), Some(""));
        assert_eq!(ours.timeout, 30);

        let unrelated = "\n[hooks.state.\"/x:stop:0:0\"]\n\
                         trusted_hash = \"sha256:00\"\n";
        fs::write(&config, format!("{hooks}{unrelated}")).unwrap();
        assert!(!codex_hooks_trusted(&config, nd7));

        fs::write(
            &config,
            format!(
                "{hooks}{unrelated}\n[hooks.state.\"{}:pre_tool_use:1:0\"]\ntrusted_hash = \"{}\"\n",
                config.display(),
                codex_trust_hash("PreToolUse", Some(""), &format!("{ND7} hook-prefix"), 30)
            ),
        )
        .unwrap();
        assert!(codex_hooks_trusted(&config, nd7));
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn toml_strings_are_quoted_and_escaped() {
        assert_eq!(toml_string("plain"), r#""plain""#);
        assert_eq!(toml_string(r#"a "b" c"#), r#""a \"b\" c""#);
        assert_eq!(toml_string(r"back\slash"), r#""back\\slash""#);
        assert_eq!(toml_string("one\ntwo\ttab"), r#""one\ntwo\ttab""#);
        assert_eq!(toml_string("\u{1}"), r#""\u0001""#);
    }

    #[test]
    fn antigravity_install_writes_hooks_and_mcp_idempotently() {
        let dir = scratch("agy-install");
        let hooks = dir.join(".gemini/config/hooks.json");
        let mcp = dir.join(".gemini/config/mcp_config.json");
        fs::create_dir_all(hooks.parent().unwrap()).unwrap();
        // Existing unrelated hook + empty 0-byte mcp_config.json (matching real ~/.gemini/config/).
        fs::write(&hooks, r#"{ "existing": { "Stop": [] } }"#).unwrap();
        fs::write(&mcp, "").unwrap();

        assert_eq!(
            install_antigravity(&hooks, Some(&mcp), Path::new(ND7)).unwrap(),
            Changed::Installed
        );
        let first_hooks = fs::read_to_string(&hooks).unwrap();
        let first_mcp = fs::read_to_string(&mcp).unwrap();

        assert_eq!(
            install_antigravity(&hooks, Some(&mcp), Path::new(ND7)).unwrap(),
            Changed::AlreadyInstalled
        );
        assert_eq!(fs::read_to_string(&hooks).unwrap(), first_hooks);
        assert_eq!(fs::read_to_string(&mcp).unwrap(), first_mcp);

        let parsed_hooks: Value = serde_json::from_str(&first_hooks).unwrap();
        assert!(parsed_hooks.get("existing").is_some());
        assert_eq!(parsed_hooks["nd7"]["enabled"], true);
        assert_eq!(
            parsed_hooks["nd7"]["PreToolUse"][1]["matcher"],
            "run_command"
        );
        assert_eq!(
            parsed_hooks["nd7"]["PreToolUse"][1]["hooks"][0]["command"],
            format!("{ND7} hook-prefix")
        );
        assert!(antigravity_has_hook(&hooks, Path::new(ND7)));
        assert!(!antigravity_has_hook(&hooks, Path::new("/other/nd7")));

        let parsed_mcp: Value = serde_json::from_str(&first_mcp).unwrap();
        assert_eq!(parsed_mcp["mcpServers"]["nd7"]["command"], ND7);
        assert_eq!(parsed_mcp["mcpServers"]["nd7"]["args"], json!(["mcp"]));
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn opencode_install_writes_plugin_and_preserves_jsonc_comments() {
        let dir = scratch("opencode-jsonc");
        let plugin = dir.join(".config/opencode/plugins/nd7.js");
        let jsonc = dir.join(".config/opencode/opencode.jsonc");
        fs::create_dir_all(jsonc.parent().unwrap()).unwrap();
        fs::write(
            &jsonc,
            r#"{
  "$schema": "https://opencode.ai/config.json",
  // User comment that must be preserved verbatim.
  "model": "google-ai-plan/gemini-4-neon",
  "agents": {
    "build": { "mode": "primary" }
  }
}
"#,
        )
        .unwrap();

        assert_eq!(
            install_opencode(&plugin, &jsonc, Path::new(ND7)).unwrap(),
            Changed::Installed
        );
        let updated = fs::read_to_string(&jsonc).unwrap();
        assert!(updated.contains("// User comment that must be preserved verbatim."));
        let parsed: Value = serde_json::from_str(&strip_jsonc(&updated)).unwrap();
        assert_eq!(parsed["mcp"]["nd7"]["type"], "local");
        assert_eq!(parsed["mcp"]["nd7"]["command"], json!([ND7, "mcp"]));
        assert_eq!(parsed["mcp"]["nd7"]["enabled"], true);
        assert!(opencode_has_hook(&plugin, Path::new(ND7)));
        let rendered = fs::read_to_string(&plugin).unwrap();
        assert!(rendered.contains(r#"id: "nd7""#));
        assert!(rendered.contains("async setup(ctx)"));
        assert!(rendered.contains(r#"ctx.tool.hook("execute.before""#));
        assert!(rendered.contains(r#"ctx.tool.hook("execute.after""#));
        assert!(rendered.contains("ctx.event.subscribe("));

        // Re-running is a complete no-op.
        assert_eq!(
            install_opencode(&plugin, &jsonc, Path::new(ND7)).unwrap(),
            Changed::AlreadyInstalled
        );
        assert_eq!(fs::read_to_string(&jsonc).unwrap(), updated);

        // A legacy OpenCode v1 bare-function plugin must be flagged as stale
        // and upgraded in place.
        fs::write(
            &plugin,
            format!(
                r#"const ND7_BIN = "{ND7}";
export default async function nd7Plugin() {{ return {{ "tool.execute.before": () => "hook-prefix" }}; }}
"#
            ),
        )
        .unwrap();
        assert!(!opencode_has_hook(&plugin, Path::new(ND7)));
        assert_eq!(
            install_opencode(&plugin, &jsonc, Path::new(ND7)).unwrap(),
            Changed::Installed
        );
        assert!(opencode_has_hook(&plugin, Path::new(ND7)));

        // Also test inserting into an existing `"mcp"` object inside a `.jsonc`.
        let jsonc2 = dir.join("existing-mcp.jsonc");
        fs::write(
            &jsonc2,
            r#"{
  // Keep me!
  "mcp": {
    "other": { "type": "local", "command": ["foo"] }
  }
}
"#,
        )
        .unwrap();
        assert_eq!(
            install_opencode(&plugin, &jsonc2, Path::new(ND7)).unwrap(),
            Changed::Installed
        );
        let updated2 = fs::read_to_string(&jsonc2).unwrap();
        assert!(updated2.contains("// Keep me!"));
        let parsed2: Value = serde_json::from_str(&strip_jsonc(&updated2)).unwrap();
        assert_eq!(parsed2["mcp"]["other"]["command"], json!(["foo"]));
        assert_eq!(parsed2["mcp"]["nd7"]["command"], json!([ND7, "mcp"]));
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn gemini_install_is_idempotent_and_preserves_existing_settings() {
        let dir = scratch("gemini-install");
        let settings = dir.join(".gemini/settings.json");
        fs::create_dir_all(settings.parent().unwrap()).unwrap();
        fs::write(&settings, r#"{ "ui": { "theme": "Dracula" } }"#).unwrap();

        assert_eq!(
            install_gemini(&settings, Path::new(ND7)).unwrap(),
            Changed::Installed
        );
        let first = fs::read_to_string(&settings).unwrap();
        assert_eq!(
            install_gemini(&settings, Path::new(ND7)).unwrap(),
            Changed::AlreadyInstalled
        );
        assert_eq!(fs::read_to_string(&settings).unwrap(), first);

        let parsed: Value = serde_json::from_str(&first).unwrap();
        assert_eq!(parsed["ui"]["theme"], "Dracula");
        assert_eq!(parsed["mcpServers"]["nd7"]["command"], ND7);
        assert_eq!(parsed["mcpServers"]["nd7"]["args"], json!(["mcp"]));
        assert_eq!(
            parsed["hooks"]["BeforeTool"][1]["matcher"],
            "run_shell_command"
        );
        assert!(gemini_has_hook(&settings, Path::new(ND7)));
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn expand_tilde_handles_custom_claude_profile_dir() {
        let home = Path::new("/Users/ada");
        assert_eq!(
            expand_tilde(Path::new("~"), home),
            PathBuf::from("/Users/ada")
        );
        assert_eq!(
            expand_tilde(Path::new("~/.claude-p"), home),
            PathBuf::from("/Users/ada/.claude-p")
        );
        assert_eq!(
            expand_tilde(Path::new("/tmp/custom-claude"), home),
            PathBuf::from("/tmp/custom-claude")
        );
    }

    #[test]
    fn aim_skill_paths_match_agent_conventions() {
        let home = Path::new("/Users/ada");
        let repo = Path::new("/Users/ada/work/app");

        assert_eq!(
            Agent::Claude.skill_path_for(home, false),
            PathBuf::from("/Users/ada/.claude/skills/aim/SKILL.md")
        );
        assert_eq!(
            Agent::Codex.skill_path_for(home, false),
            PathBuf::from("/Users/ada/.agents/skills/aim/SKILL.md")
        );
        assert_eq!(
            Agent::OpenCode.skill_path_for(home, false),
            PathBuf::from("/Users/ada/.agents/skills/aim/SKILL.md")
        );
        assert_eq!(
            Agent::Antigravity.skill_path_for(home, false),
            PathBuf::from("/Users/ada/.gemini/skills/aim/SKILL.md")
        );
        assert_eq!(
            Agent::Gemini.skill_path_for(home, false),
            PathBuf::from("/Users/ada/.gemini/skills/aim/SKILL.md")
        );

        assert_eq!(
            Agent::Claude.skill_path_for(repo, true),
            PathBuf::from("/Users/ada/work/app/.claude/skills/aim/SKILL.md")
        );
        assert_eq!(
            Agent::Antigravity.skill_path_for(repo, true),
            PathBuf::from("/Users/ada/work/app/.agents/skills/aim/SKILL.md")
        );
        assert_eq!(
            Agent::Claude.skill_path_with_config_dir(
                home,
                home,
                false,
                Some(Path::new("/Users/ada/.claude-p")),
            ),
            PathBuf::from("/Users/ada/.claude-p/skills/aim/SKILL.md")
        );
    }

    #[test]
    fn aim_skill_install_update_remove_and_foreign_protection() {
        let dir = scratch("aim-skill");
        let path = dir.join(".claude/skills/aim/SKILL.md");

        assert_eq!(inspect_aim_skill(&path), SkillStatus::Missing);
        assert_eq!(
            install_aim_skill(&path, false).unwrap(),
            SkillInstallOutcome::Installed
        );
        assert_eq!(inspect_aim_skill(&path), SkillStatus::Current);
        assert_eq!(
            install_aim_skill(&path, false).unwrap(),
            SkillInstallOutcome::AlreadyCurrent
        );

        // Outdated managed skill gets upgraded in place.
        fs::write(&path, "<!-- aim-managed-skill:v0 -->\nold\n").unwrap();
        assert_eq!(inspect_aim_skill(&path), SkillStatus::Outdated);
        assert_eq!(
            install_aim_skill(&path, false).unwrap(),
            SkillInstallOutcome::Updated
        );
        assert_eq!(inspect_aim_skill(&path), SkillStatus::Current);

        // Foreign skill is never overwritten or removed without force.
        fs::write(&path, "# My custom aim skill\n").unwrap();
        assert_eq!(inspect_aim_skill(&path), SkillStatus::Foreign);
        assert_eq!(
            install_aim_skill(&path, false).unwrap(),
            SkillInstallOutcome::SkippedForeign
        );
        assert_eq!(
            remove_aim_skill(&path, false).unwrap(),
            SkillRemoveOutcome::SkippedForeign
        );
        assert!(path.exists());

        // With force, install overwrites and remove deletes the file and empty aim/ dir.
        assert_eq!(
            install_aim_skill(&path, true).unwrap(),
            SkillInstallOutcome::Updated
        );
        assert_eq!(inspect_aim_skill(&path), SkillStatus::Current);
        assert_eq!(
            remove_aim_skill(&path, false).unwrap(),
            SkillRemoveOutcome::Removed
        );
        assert!(!path.exists());
        assert!(!path.parent().unwrap().exists());
        assert_eq!(
            remove_aim_skill(&path, false).unwrap(),
            SkillRemoveOutcome::NotFound
        );

        fs::remove_dir_all(&dir).unwrap();
    }
}
