---
status: approved
---

# Resume Claude Code sessions in herdr-core terminals after a core stop/start or reboot

When herdr-core is stopped or the machine reboots, each kept terminal comes back with a fresh PowerShell, and the Claude Code session that was running in it is gone. herdr-core does this by design, and nothing in herdr-app or the installed integration records or resumes the session. This change adds two user-side pieces, so that each Herdr pane picks up the Claude session it had without changing herdr-core or herdr-app:

- a Claude Code hook that records the session on its herdr-core terminal as labels;
- a guarded PowerShell profile step that runs `claude --resume <id>` in the recovered shell.

**Related documents**
- [Investigation findings](../../investigations/claude-sessions-not-restored-after-core-restart/findings.md)

## User Review Required

> [!IMPORTANT]
> **This edits two of your user-level config files.**
> - It adds a `SessionStart` and a `SessionEnd` hook to `~/.claude/settings.json`. The file is backed up first. TASK-10 removes the herdr TUI's Claude hook and its Hermes integration. Re-serializing the JSON may change its whitespace and key formatting.
> - It creates `$PROFILE.CurrentUserAllHosts` (`~/Documents/PowerShell/profile.ps1`, which doesn't exist yet) with a single marked line that dot-sources the resume script. Every pwsh you start loads it. Outside a herdr-core terminal, the step returns at once.
>
> `install.ps1 -Uninstall` reverses both changes.

> [!IMPORTANT]
> **A recovered pane will start Claude on its own.** After a stop/start or reboot, every pane whose Claude session wasn't deliberately ended resumes it right away, before you look at the pane. It resumes with plain `claude --resume <id>`. Flags from the original launch (model, permission mode, `--dangerously-skip-permissions`, …) are not replayed. To turn this off, set the user environment variable `HC_CLAUDE_RESUME=0`.

> [!NOTE]
> **Which sessions are recorded.** Only a Claude started directly in the pane's own shell is recorded and resumed. These are skipped on purpose:
> - Claude started inside a nested shell (you typed `pwsh` and then `claude`);
> - a Claude started by another Claude (for example a tool running `claude -p`);
> - print mode (`-p`/`--print`).
>
> Subagents are skipped too, because the hook ignores payloads with `agent_id`.

> [!NOTE]
> **Restart and update shouldn't need any of this.** According to the herdr-core docs, `hc server restart` and `hc update` hand running programs over without ending them, so Claude should simply keep running. The resume step only fires when a terminal actually comes back with a new shell. Manual verification checks both cases on Windows.

> [!NOTE]
> **Labels used.** The hook writes `claude.session`, `claude.cwd` and `claude.transcript` on the terminal. It never touches the `herdr.*` labels, which herdr-app owns. herdr-core keeps labels across recovery: the investigation saw `t1p` keep its labels after a stop/start.

## Open Questions

None at this time. Decisions made during review:

1. **Where the code lives.** In this repository (`hc-claude-resume`), at the repository root. `implement-tasks` commits here, one commit per task.
2. **Launch flags are not replayed.** Resume runs plain `claude --resume <id>`, and Claude's own settings apply. No `claude.args` label is recorded.
3. **The herdr TUI integration is removed** (TASK-10).

## Proposed Changes

### Claude Code hook

#### [NEW] `hc-claude-session.ps1`
- [x] **TASK-1:** Handle `SessionStart`, so the terminal's labels always name the session currently running in its root shell.
  - Read the hook payload from stdin as UTF-8 bytes, as the herdr TUI hook does.
  - Exit 0 without doing anything if any of these hold: `$env:HC_TERMINAL_ID` is empty; `agent_id` is set; `session_id` doesn't match `^[0-9a-fA-F-]{36}$`.
  - Find the root shell with `hc get $env:HC_TERMINAL_ID --json` and its `pid`.
  - Walk the process tree up from `$PID` using `Win32_Process.ParentProcessId`, for at most 8 levels. The first `claude.exe` found is this session. Continue only while no second `claude.exe` appears. Label only if that walk reaches the terminal's `pid`, and only if this `claude.exe`'s `CommandLine` contains neither `-p` nor `--print`.
  - Then run `hc label $env:HC_TERMINAL_ID claude.session=<session_id> claude.cwd=<cwd> claude.transcript=<transcript_path>`.
  - Always exit 0. Append one line per decision or error to `hook.log` beside the script, trimmed to its last 200 lines.
- [x] **TASK-2:** Handle `SessionEnd`, so a session you ended yourself is never brought back.
  - Clear the labels with `hc label $env:HC_TERMINAL_ID claude.session= claude.cwd= claude.transcript=` only when `reason` is `prompt_input_exit` or `logout`, and the terminal's current `claude.session` equals this payload's `session_id`.
  - Leave the labels alone for `clear`, because the `SessionStart` that follows overwrites them, and for `other` or anything unknown, because the core killing Claude must not count as an exit.

### Resume on recovered shell

#### [NEW] `hc-claude-resume.ps1`
- [ ] **TASK-3:** Add `Get-HcClaudeResumeDecision -Terminal <record> -ProcessId <int> -Environment <hashtable>`. It is a pure function with no `hc` calls or side effects, so it can be tested without launching Claude. It returns `@{ Action = 'resume' | 'skip' | 'clear'; Reason; SessionId; Cwd }`:
  - **skip** when any of these hold: `HC_CLAUDE_RESUME` is `0`; `CLAUDECODE` is set (a shell spawned by Claude); `Terminal.pid` isn't `ProcessId` (a nested shell); there's no `claude.session` label.
  - **clear** when the session id is malformed, or when `claude.cwd` or `claude.transcript` no longer exists.
  - **resume** otherwise.
- [ ] **TASK-4:** Add `Invoke-HcClaudeResume`, and call it at the end of the script. When `$env:HC_TERMINAL_ID` is set, it:
  - reads the record with `hc get $env:HC_TERMINAL_ID --json`;
  - passes the record, `$PID` and the relevant environment values to `Get-HcClaudeResumeDecision`;
  - on **resume**: prints one dim line, `Resuming Claude session <first 8 chars> (herdr-core recovery). Set HC_CLAUDE_RESUME=0 to disable.`, then runs `Set-Location $Cwd` and `& claude --resume $SessionId`;
  - on **clear**: removes the three labels and prints why;
  - wraps everything in `try/catch`, so a failure prints one line and never breaks the shell.

### Installer

#### [NEW] `install.ps1`
- [ ] **TASK-5:** Install, idempotently.
  - Copy both scripts to `~/.claude/hooks/hc-claude-resume/`.
  - Back up `~/.claude/settings.json` to `settings.json.bak-<yyyyMMddHHmmss>`.
  - Add, unless already present, a `SessionStart` entry and a `SessionEnd` entry. Both run `pwsh -NoProfile -ExecutionPolicy Bypass -File "<hooks>/hc-claude-resume/hc-claude-session.ps1"` with `timeout: 10`. `-NoProfile` keeps the hook from loading the resume step.
  - Create or append to `$PROFILE.CurrentUserAllHosts` a block between `# >>> hc-claude-resume >>>` and `# <<< hc-claude-resume <<<` markers that dot-sources the installed `hc-claude-resume.ps1` when the file exists.
  - Build every path from `$HOME`/`$PROFILE`, never hardcoded.
- [ ] **TASK-6:** Add `-Uninstall`. It removes the two hook entries, matched by the `hc-claude-resume` path, the profile marker block, and the installed folder. It backs up `settings.json` first and leaves everything else in either file untouched.

#### [NEW] `README.md`
- [ ] **TASK-7:** Document the tool: what it does, install and uninstall, the `HC_CLAUDE_RESUME=0` switch, which sessions are skipped, the labels it uses, where `hook.log` is, and why it exists (link the investigation findings).

### Tests and rollout

#### [NEW] `scratch/test_hc_claude_resume.ps1`
- [ ] **TASK-8:** Write the regression script described under Verification Plan → Automated Tests. It prints PASS/FAIL per check, exits non-zero on any failure, and always cleans up its throwaway terminal.

#### [MODIFY] `~/.claude/settings.json`, `$PROFILE.CurrentUserAllHosts` (via the installer)
- [ ] **TASK-9:** Run `install.ps1` on this machine. Confirm both hook entries and the profile block are present. Open a new Herdr tab, start `claude`, and check that `hc get <t> --json` shows `claude.session`, `claude.cwd` and `claude.transcript`.

#### [MODIFY] herdr TUI integration (`~/.claude/hooks/herdr-agent-state.ps1` and its `settings.json` entry)
- [ ] **TASK-10:** Run `herdr integration uninstall claude` and `herdr integration uninstall hermes`. Confirm the TUI's `SessionStart` entry is gone and the `hc-claude-resume` entries remain.

## Verification Plan

### Automated Tests
`scratch/test_hc_claude_resume.ps1`, run with `pwsh -NoProfile -File scratch/test_hc_claude_resume.ps1`, checks:
1. `Get-HcClaudeResumeDecision` returns the expected action for each case: no label; `HC_CLAUDE_RESUME=0`; `CLAUDECODE=1`; pid mismatch; malformed id; missing cwd; missing transcript; valid → resume. The inputs are synthetic records, with a made-up session id and temp-folder paths.
2. Against a throwaway terminal (`hc run --bg --keep --name hcr-test -- pwsh -NoProfile -NoExit`):
   - a `SessionStart` payload labels it, run with the hook's process-tree check stubbed through a `-SkipAncestryCheck` test switch;
   - `SessionEnd` with `reason: other` keeps the labels;
   - `SessionEnd` with `reason: prompt_input_exit` and a *different* session id keeps them;
   - with the matching id, it clears them.
3. The hook exits 0, with nothing on stdout, for: empty stdin; invalid JSON; a payload with `agent_id`; no `HC_TERMINAL_ID`.
4. On temp copies of `settings.json` and a profile:
   - running the installer twice leaves exactly one of each hook entry and one marker block;
   - `-Uninstall` restores the original hook arrays and profile text.
5. Cleanup: `hc kill hcr-test` and `hc rm hcr-test` run even when a check fails.

There are no existing `scratch/test_*` scripts to re-run.

### Manual Verification
Run the `hc server …` commands from Windows Terminal outside Herdr, because stopping the core ends any shell inside it.

1. **Stop/start.**
   - In Herdr, open two Spaces with a Claude session in each, and send each one a recognizable message.
   - Run `hc server stop`, then `hc server start`, and open Herdr.
   - Expected: each pane shows the "Resuming Claude session …" line, and Claude reopens with that conversation in the same folder.
2. **Deliberate exit.** In one pane, quit Claude with `/exit`, then repeat the stop/start. Expected: that pane comes back as a plain shell; the other pane resumes.
3. **New tab.** Open a new tab. Expected: a plain shell, with no resume line.
4. **Nested shell.** In a resumed session, have Claude run a PowerShell command, for example `Get-Location`. Expected: no nested Claude starts, and `hook.log` shows nothing for that pwsh.
5. **Restart handover.**
   - Run `hc server restart`.
   - Expected: Claude keeps running in its pane, with no resume line.
   - If it doesn't, record that in the walkthrough. Resume should still bring it back.
6. **Update.** On the next herdr-core release, run `hc update` and check the same thing as in step 5.
7. **Reboot.** Reboot with Claude running in two panes. Expected: the same result as step 1 once Herdr opens.
8. **Kill switch.** Run `setx HC_CLAUDE_RESUME 0`, restart Herdr, and repeat step 1. Expected: plain shells, and the labels are kept. Then remove the variable.
9. **Uninstall.** Run `install.ps1 -Uninstall`. Confirm `settings.json` and the profile are back to how they were before, apart from formatting.
