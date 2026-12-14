# Rex Lua and Configuration

Source: Rex docs (`https://www.superlogical.com/rex/docs/reference/lua`, `https://www.superlogical.com/rex/docs/automate/lua-scripts`, `https://www.superlogical.com/rex/docs/automate/lua-events`, `https://www.superlogical.com/rex/docs/reference/events`, `https://www.superlogical.com/rex/docs/customize/*`) as read on 2026-12-12 (Rex server build 2275 installed locally); facts may have changed.

## Where Lua runs, lifecycle, and limits

Lua runs in two places — **clients never run Lua**:

| Context | Runs on | API calls target |
| --- | --- | --- |
| Config file (`init.lua`) | Machine of the **server** that loaded it | Server owning the action's session |
| Script (`rex do`) | Machine where the `rex` **CLI** runs | Server `rex do` connects to |

- On Mac and Windows, the bundled local server runs every config action locally even when the focused session lives on a remote host (so a remote server's `init.lua` cannot run code on your Mac). On iOS (no bundled server), actions run on the session's server from that server's `init.lua`.
- The server evaluates `init.lua`, builds the merged keymap, pushes it to clients (`keymap_changed {generation, hash}`), and clients forward matching keys/actions back to the server to run (inferred).

### Config location and reload

- macOS/Linux: `$XDG_CONFIG_HOME/rex/init.lua` (fallback `~/.config/rex/init.lua`). Windows: `%AppData%\rex\init.lua`. Override via `REX_CONFIG` in the server's environment. `require("keys")` loads sibling `keys.lua`.
- Runs top to bottom at load time to register bindings, actions, settings, and hosts. API calls against sessions/windows do not work at load time (no client context) and emit warnings.
- **Explicit reload only** (no file watching): `rex config reload` (local socket only; refused remotely). `rex config check [path]` validates offline and exits 1 on errors; `rex keymap` prints the merged keymap with `file:line` sources.
- **Partial-failure resilience:** invalid `rex.*` calls are skipped with warnings; a fatal/syntax Lua error fails the load, and on reload the server retains the last good bindings and actions.

### VM, sandboxing, and limits

- **Lua 5.1** with the **full standard library** (`io`, `os`, `require`, etc.). Only `io.popen` and `os.execute` raise errors (replaced by `rex.exec`). There is effectively **no sandbox**: file I/O, environment reading, `require`, and arbitrary process execution via `rex.exec` are all allowed.
- **Limits:** config action `run`: **30 s** (wait time on `rex.ui` prompts excluded); key handler: **5 s**; script load: **5 s**; `rex.invoke` nesting: **16**; timers per script: **1,024** (exceeding kills the script with exit 1, even inside `pcall`); `rex.ui.pick`: **2,000** items; `rex.ui` timeout: default **300 s**, max **3,600 s**.
- **Concurrency:** while an action waits on `rex.exec` or `rex.ui`, the server keeps handling other keys/actions (coroutine-style yielding — inferred). `rex.ui` prompts fail inside `pcall`/`xpcall`, `rex.invoke`, and C callbacks like `table.sort` (consistent with Lua 5.1's C-call-boundary yield restriction — inferred). Scripts are single-threaded; handlers and timers never overlap, and a busy `rex.every` drops missed ticks.

## Availability matrix

| API | Config load | Config callback | Script load | Script callback |
| --- | --- | --- | --- | --- |
| `rex.bind` / `unbind` | Yes | Functions only | No effect | No effect |
| `rex.mode` / `bindings` / `modes` | Yes | Error | No effect | Error |
| `rex.action` | Yes | Error | Yes | Error |
| `rex.host` / `rex.set` | Yes | Error | No effect | Error |
| `rex.match.*` / `rex.layout.*` / `rex.json.*` | Yes | Yes | Yes | Yes |
| `rex.on` | Warning | Error | Yes | Error |
| `rex.call` / `rex.session.*` / `rex.block*` / `rex.client.*` | Fails | Yes | Yes | Yes |
| `rex.invoke` | Warning | Yes | Yes | Yes |
| `rex.client.queue` | Error | Actions only | Yes | Yes |
| `rex.ui.*` | Fails | Actions only | No effect (`nil, "unsupported"`) | No effect |
| `rex.exec` / `rex.exec.start` | Yes | Yes | Yes | Yes |
| `rex.exec.session` | Fails | Yes | Yes | Yes |
| `rex.log` | No effect | No effect | Yes | Yes |
| `rex.sleep` / `wait` / `stop` / `after` / `every` / `args` / `*_id` | `nil` | `nil` | Yes | Yes |

## `rex.*` API surface

All RPC calls return `result` or `nil, err` without raising unless noted.

### Key bindings and modes
- `rex.bind(key, action[, args])` / `rex.bind(key, fn)` — `key` is a single key, sequence joined with `>`, or `mode/key`. `fn(ctx, ev)` returns `true` if handled (not allowed in modes).
- `rex.unbind(key[, target])` — removes config bindings and client defaults; `rex.unbind("mode/key")` also blocks the key in that mode. Also accepts `{mode = name}` or a binding table from `rex.bindings()`.
- `rex.mode(name[, {exclusive = bool}])` — declare a mode (`exclusive` defaults to `false`).
- `rex.bindings([filter])` / `rex.modes()` — introspect bindings (`key, mode, action, fn, args, source`) and modes.

### Actions and client queueing
- `rex.action{name, title, run, description?, category?, keywords?, args?, repeats?}` — `name` matches `[a-z0-9_]` (no dot; dotted names are reserved for clients/blocks). `args` is a shorthand type map (`string|number|integer|boolean|object|array|any`, optional `?`) or a JSON Schema table. `run(ctx, args)` receives `ctx {session_id, block_id, client_id, origin, server?}`.
- `rex.invoke(name[, args])` — invoke an action (in config, own actions only; in scripts, falls back to server actions).
- `rex.client.queue(name[, args])` — queue a client action (runs in order after `run` returns, discarded on error; runs immediately in scripts; raises if no client).

### Custom UI (command palette prompts)
- `rex.ui.input{title, placeholder?, value?, confirm?, timeout?}` → `text | nil, reason, detail`.
- `rex.ui.pick{title, items, multiple?, allow_other?, placeholder?, value?, confirm?, timeout?}` → `id | ids | {text} | nil, reason, detail`. Items are strings or `{id, title?, subtitle?, icon?, detail?, selected?}`. Fixed 16-icon vocabulary (`document`, `folder`, `branch`, `terminal`, `code`, `server`, `database`, `package`, `globe`, `link`, `person`, `tag`, `clock`, `star`, `gear`, `plus`).
- Reasons: `cancelled | timeout | no_client | unsupported | busy | failed`. Prompts are broadcast to every connected app; first answer wins, cancelling on one cancels on all.

### Server, session, block, and client calls
- `rex.call(method[, args])` — call any server method by full name with no ID fill-in.
- `rex.session.<method>(args)` — auto-fills `session_id`; covers every `session.*` method that acts on a session (`view`, `new_split`, `new_window`, `focus_*`, `move_*`, `swap_blocks`, `own_block`, `set_*_label`, etc.). Unknown names raise with a "Did you mean" hint.
- `rex.client.<method>(args)` — auto-fills `client_id` (e.g. `perform`, `inspect`, `set_label`, `undo_close`).
- `rex.block.call(creator, method[, args])` — invokes a block method on the current block.
- `rex.block([target[, creator]])` — resolves a handle once (`b:method(args)`, `b:close()`, `b:event(ev)`, `b:call(name, args)`, `b.id`, `b.session_id`); handles are accepted wherever `block_id` is expected.
- `rex.layout.block{flavor, options}`, `rex.layout.horizontal(ratio, a, b)`, `rex.layout.vertical(ratio, a, b)` — pure layout-tree builders.

### Events, timers, and script globals (scripts only)
- `rex.on(event, fn(ctx, ev))` — top-level only; subscribes to session/server event names, `terminal.<name>`, or `block_event`. Event names are **not validated** (typos silently match nothing).
- `rex.wait(event[, filter][, timeout])` → `ev, ctx | nil, "timeout"`.
- `rex.after(s, fn)` / `rex.every(s, fn)` → timer with `t:cancel()`, `t:active()`.
- `rex.sleep(s)`, `rex.stop([code])`, `rex.log([level,] msg)`.
- Globals: `rex.args`, `rex.session_id`, `rex.block_id`, `rex.client_id`.

### Hosts, settings, and matchers
- `rex.host{label, endpoints | endpoint, id?, icon?}` — declare a host in `init.lua`.
- `rex.servers()` → host labels; `rex.server(label)` → `{session, block, call}` scoped to that server.
- `rex.set(dotted_key, value)` — load-time settings (currently used for `resume.*` trust rules; `false` removes a named item; unknown keys warn).
- `rex.match.uuid`, `rex.match.id`, `rex.match.name`, `rex.match.under(dir)`, `rex.match.any` (`detect` rules only) — argument matchers for resume rules.

### Process execution and JSON
- `rex.exec(argv[, opts])` — run a command on Lua's machine with no shell (`cwd`, `env`, `clear_env`, `stdin`, `timeout` with SIGTERM → 2 s → SIGKILL, `stdout`/`stderr`, `text`) → `{code, signal, stdout, stderr, timed_out, ok}`.
- `rex.exec.start(argv[, opts])` — streaming process handle (`wait`, `write`, `close_stdin`, `kill`, `running`, `pid`, optional `detach=true`). Non-detached children are killed when the enclosing action/handler/script exits.
- `rex.exec.session(argv[, opts])` — run a command on the **session's host** (potentially remote) in a hidden unplaced terminal block (~70 ms locally; `PAGER`/`GIT_PAGER=cat`; closes afterwards).
- `rex.json.encode(v[, {indent=true}])`, `rex.json.decode(text)`.

## Config model

- **Actions:** built-ins are dotted (`pane.split`, `client.tab.new`, `session.switch`, `client.mode.enter`); user actions have no dot and appear in the command palette, keybindings, and `rex do`.
- **Key syntax:** `mod+mod+key` (`cmd`/`command`/`super`/`meta`/`win`, `ctrl`, `alt`/`opt`, `shift`; physical keys as `[KeyA]` per W3C `KeyboardEvent.code`; always write the unshifted key). Precedence (low → high): client defaults < `init.lua` < GUI "Change Shortcut…".
- **Sequences:** `ctrl+b>c`, arbitrary length, `Escape` cancels. A key either fires immediately or starts a sequence, never both (newest wins). Pass-through idiom: `pane.send_key{key = "ctrl+b"}`.
- **Modes:** `mode/key`, stacked via `client.mode.enter{name, once?}`, `Escape` exits. Non-exclusive modes fall through; `exclusive = true` swallows unbound keys; `rex.unbind("mode/key")` blocks a key. Modes bind actions only, never raw functions.
- **Custom UI:** limited to command-palette `input` and `pick` prompts. No custom panels, widgets, or status bars exist in Lua.

## Security observations

- **Unsandboxed Lua VM:** full `io`/`os` (presumably including `os.remove`/`rename` and `package.loadlib` — inferred) plus `rex.exec` (including `detach = true`) mean `init.lua` runs with the server account's full privileges, and `rex do` scripts run with the CLI user's full privileges. Blocking `io.popen`/`os.execute` is ergonomic, not a security boundary.
- **Full client power for scripts:** any `rex do` script can read screens (`format`), inject input (`write`/`input`/`block.event`), read the clipboard (`clipboard_read`), transfer files, and run remote commands via `rex.exec.session`.
- **Hidden-terminal risk:** the docs note that `rex.exec.session`'s hidden terminal can be manipulated by another client while it is running.
- **Event exposure:** while `program_resume_changed` strips commands to protect secrets, `selection_copied` and `clipboard_written` broadcast text to every listener.
- **Positive patterns worth keeping:** local-only `config reload`, local execution of config actions on Mac/Windows even for remote sessions, `rex.exec` taking argv without a shell, scope-bound child process lifetimes, partial-failure config loading with last-good fallback, and `rex.match.any` restricted to `detect` rules.
