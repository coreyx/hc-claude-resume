# Findings: Claude Code sessions are not resumed after herdr-core stop/start

## Problem

On Windows, using herdr-app 0.1.17 on herdr-core (`hc`) 0.1.22 with `HC_SESSION=default`, and only Claude Code as an agent:

- After `hc server stop` → `hc server start`, Spaces and tabs come back with a fresh PowerShell in each pane, but the Claude Code session that was running in each pane is not resumed.
- Earlier, after time away from the machine, everything was gone, Spaces included. That was before Herdr was reinstalled.

The goal: after a stop/start, a reboot or a herdr-core update, each pane comes back running the Claude Code session it had.

## Investigation

Source paths below (`herdr/…`, `herdr-app/…`, `herdr-core/…`) refer to local checkouts of the upstream repositories, at herdr-core v0.1.22 and herdr-app v0.1.17, with herdr at `main`, commit `e8d7d970`.

- **Which state files matter.** `%APPDATA%\herdr\session.json` and `session-snapshots\` belong to the standalone herdr TUI (0.9.5, `~/.herdr/packages/standalone`), not to herdr-app. Its server log shows it ran once from 11/21 to 11/22. Its only pane record holds a `cwd` and no agent session. herdr-app keeps its state in herdr-core's session folder, `%LOCALAPPDATA%\herdr-core\default\`:
  - `docs.json` holds herdr-app's Spaces/tabs layout, keyed to terminal addresses (`t1p`, `t1w`, `t1x`).
  - `terminals.json` holds the terminal registry. Every terminal's `argv` is `pwsh.exe -NoExit -Command <prompt hook>`, with `keep: true`. Nothing in it records that Claude ran there, or which Claude session it was.
- **What herdr-core does on stop/start.** `hc server stop` ends every program (`herdr-core/crates/herdr-core/src/runtime.rs:1016-1036`, `Runtime::shutdown`). The CLI help says "stop parks kept terminals; next core start gives them shells" (`herdr-core/docs/commands.md`). The README says a kept terminal's "Recovery starts a fresh shell, never reruns the task" (`herdr-core/README.md:55-56`). `terminals.json` shows exactly this: `t1p` and `t1w` kept their address and labels, and got a new pwsh (`restart_after_ms` set).
- **herdr-core is agent-neutral by policy.** "We don't add per-agent integrations or hooks. Agent status comes only from OSC 7501" (`herdr-core/CONTRIBUTING.md:5`, `herdr-core/AGENTS.md:34`). Searching `crates/herdr-core/src` for session-id or resume concepts found nothing beyond viewer and thread resume.
- **herdr-app has no agent-resume code.** Searching `herdr-app/src` and `defaults/` for resume or session-id handling found only status display. It learns the agent's name from OSC 7501 (`status.app = "claude-code"`) and nothing more (`herdr-app/src/model.rs:68`).
- **The native agent session restore in the docs is a herdr TUI feature.** It lives in `herdr/src/agent_resume.rs` and `herdr/src/app/agent_resume.rs`, and depends on the TUI's integration hooks reporting a session id over the TUI's socket.
- **The Claude integration installed is the TUI's.** `~/.claude/settings.json` registers a `SessionStart` hook: `powershell … ~/.claude/hooks/herdr-agent-state.ps1 session`. It is 2206 bytes, identical in size to `herdr/src/integration/assets/claude/herdr-agent-state.ps1` (integration version 11), and the TUI server log records `integration.action install target="claude"` on 11/21. That script:
  - exits at once unless `HERDR_ENV=1` and `HERDR_PANE_ID` are set (lines 10-11);
  - otherwise reports to the TUI with `herdr pane report-agent-session` (lines 33-48).
  Inside a herdr-app terminal the environment has only `HC_SCOPE`, `HC_TERMINAL_ID` and `HC_TERMINAL_SOCKET`. No `HERDR_*` variable is set, so the hook silently does nothing.
- **Checked that a fix can use terminal labels.** From inside this terminal, `hc label $env:HC_TERMINAL_ID herdr.probe=1` succeeded, `hc get` showed the label, and `herdr.probe=` removed it. The `t1p` record shows labels survive a stop/start recovery.

## Root Cause(s)

1. **Nothing records which Claude session a pane was running.** The installed hook only reports to the herdr TUI (`herdr/src/integration/assets/claude/herdr-agent-state.ps1:10-11`). In a herdr-app/herdr-core terminal it exits before doing anything, because no `HERDR_*` variable is set. herdr-core and herdr-app have no other channel for a session id.
2. **Nothing would resume a session even if one were recorded.** herdr-core recovers a kept terminal by design with "a fresh shell, never reruns the task" (`herdr-core/README.md:55-56`). It deliberately has no per-agent logic (`herdr-core/CONTRIBUTING.md:5`). herdr-app restores the layout from `docs.json` but has no resume step. The native agent session restore in the docs exists only in the herdr TUI (`herdr/src/app/agent_resume.rs`), a different product from the herdr-app/herdr-core pair in use.
3. **Contributing confusion.** The docs linked in the request (herdr.dev/tui/…), the `%APPDATA%\herdr` state files and the `herdr integration install claude` integration all describe the TUI. That makes it look as if restore is set up when, for herdr-app, it is not.

```mermaid
sequenceDiagram
    participant CC as Claude Code (in pwsh, terminal t1w)
    participant Hook as herdr-agent-state.ps1 (TUI integration)
    participant Core as herdr-core
    participant App as herdr-app
    CC->>Hook: SessionStart {session_id}
    Hook-->>Hook: HERDR_ENV / HERDR_PANE_ID unset → exit 0 (nothing recorded)
    Note over Core: hc server stop
    Core->>CC: kill every program (Runtime::shutdown)
    Note over Core: hc server start
    Core->>Core: kept terminal t1w → fresh pwsh, same address and labels
    App->>Core: read docs.json → Spaces/tabs restored, bound to t1w
    Note over App,Core: no session id anywhere and no resume step → pane shows a bare shell
```

**Restart vs. stop, and Windows "live handoff".** herdr-core runs each terminal's programs in a separate holder process, so that "a core restart or update can leave programs running" (`herdr-core/docs/security.md:11`). `hc server restart` and `hc update` set a restart flag that makes the core "hand over instead of ending programs" (`herdr-core/crates/herdr-core/src/runtime.rs:28`), and that code path is not gated on platform. Only `hc server stop` ends programs. The "Live server handoff: unsupported" row in the Windows beta docs (`herdr/docs/next/website/src/content/docs/windows-beta.mdx:136`) is about the standalone herdr TUI's server, not herdr-core. So that limitation does not explain what was observed in the stop/start test. Programs surviving a restart or update on Windows has not been tested here.

**Not determined: the earlier "everything was gone" incident.** The user believes Herdr had updated and restarted herdr-core, and notes that `%APPDATA%\herdr` holds no snapshot from that time. That folder belongs to the TUI, though, so herdr-app would never have saved anything there. herdr-app's layout lives in herdr-core's `docs.json`. The state and logs from before the reinstall no longer exist, and `core.log` and `holder.log` are both empty. The current build does bring kept terminals and Spaces back after a stop or reboot (fixed in herdr-core 0.1.15, "Kept terminals and their spaces come back after a reboot or shutdown"). If it happens again, copy `%LOCALAPPDATA%\herdr-core\default\` before reinstalling anything.

## Recommended Fix

The fix needs two halves, and both can be built on the user's side without changing herdr-core or herdr-app:

1. **Capture.** Add a user-owned Claude Code hook, separate from the TUI-managed file, which the TUI integration overwrites on update. On `SessionStart`, when `HC_TERMINAL_ID` is set, it records the session on the terminal: `hc label $env:HC_TERMINAL_ID claude.session=<session_id> claude.cwd=<cwd>`. On a deliberate `SessionEnd` (the user exited Claude), it clears the labels, so a session the user ended is never brought back.
2. **Resume.** When a recovered pwsh starts in a herdr-core terminal that still carries `claude.session`, it runs `claude --resume <id>` in `claude.cwd`. This would be a guarded block in the PowerShell profile, run only when `HC_TERMINAL_ID` is set, once per terminal, and only if the transcript exists. The alternative is a herdr-app mod that watches `hc events` for `restarted` and runs `hc send`.

`hc update` and `hc server restart` hand programs over without ending them, according to the herdr-core docs. That was not tested here, because stopping the core would end this session. If it holds, only stop/start and reboot need the resume half. Longer term, this could be proposed to herdr-app as built-in agent restore. herdr-core itself won't take it, by policy.
