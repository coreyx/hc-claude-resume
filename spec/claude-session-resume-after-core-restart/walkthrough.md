# Walkthrough: Claude session resume after a herdr-core restart

hc-claude-resume records each Herdr pane's Claude Code session as labels on its herdr-core terminal, and resumes that session when herdr-core recovers the terminal with a fresh shell after a stop/start or a reboot. It's installed with one script and changes nothing in Herdr. The herdr TUI's own Claude and Hermes integrations were removed.

**Related documents**
- [Implementation plan](implementation_plan.md)
- [Investigation findings](../../investigations/claude-sessions-not-restored-after-core-restart/findings.md)

## What Was Implemented

### 1. Recording the session
- **`hc-claude-session.ps1`**: a Claude Code hook for `SessionStart` and `SessionEnd`.
  - On `SessionStart`, it writes `claude.session`, `claude.cwd` and `claude.transcript` on the terminal named by `HC_TERMINAL_ID`.
  - It records a session only when Claude is a direct child of the terminal's root shell and isn't in print mode. To check, it walks up the process tree.
  - This rule is stricter than the plan's literal wording, but it matches the plan's own note that nested shells are skipped. Without it, a Claude started in a nested pwsh would have been recorded.
  - On `SessionEnd`, it clears the labels only for `/exit`, Ctrl+D or logout (`prompt_input_exit` or `logout`), and only when the labels still name that session. A herdr-core stop reports `other`, so the labels survive it.
  - It skips subagents and malformed ids, never writes to stdout, and always exits 0. Each decision goes to `hook.log`, which keeps its last 200 lines.

### 2. Resuming the session
- **`hc-claude-resume.ps1`**: dot-sourced from the PowerShell profile.
  - `Get-HcClaudeResumeDecision` is a pure function that returns resume, skip or clear.
  - It skips when `HC_CLAUDE_RESUME=0` is set, when `CLAUDECODE` is set, when the shell isn't the terminal's root shell, or when no session is recorded.
  - It clears the record when the id is malformed, or when the folder or transcript is gone.
  - `Invoke-HcClaudeResume` acts on that decision once per shell. To resume, it prints a dim notice, changes to the session's folder and runs `claude --resume <id>`. Errors are caught and printed on one line.

### 3. Installing
- **`install.ps1`**:
  - copies both scripts to `~/.claude/hooks/hc-claude-resume/`;
  - backs up `settings.json`, then adds the two hooks;
  - adds a marked block to `$PROFILE.CurrentUserAllHosts`. The block finds the script through `$HOME`, so no absolute path is written into the profile.
- **Reruns:** running it again replaces its own entries. They're matched by the hook script's file name, not the folder. Matching by folder created duplicate entries when the tool was installed to a different folder, and the test run caught that.
- **`-Uninstall`:** reverses all of it. It deletes the profile if nothing else is left in it, and deletes the install folder only if the hook script is inside.

### 4. Documentation
- **`README.md`** covers:
  - what the tool does, and installing and uninstalling it;
  - the `HC_CLAUDE_RESUME=0` switch;
  - what is resumed and what is skipped;
  - the labels;
  - matching a terminal address to a pane (added after the plan was implemented);
  - `hook.log`;
  - how to run the tests.

### 5. This machine
- Installed with `install.ps1`.
- `herdr integration uninstall claude` and `herdr integration uninstall hermes` were run, which removed the TUI hook and the Hermes plugin. Only the hc-claude-resume hooks remain.

## Verification & Test Results

### Automated Tests
Ran `pwsh -NoProfile -File scratch/test_hc_claude_resume.ps1`: 37 checks, all passed, exit 0. They cover:
- **Decisions:** no label, the kill switch, `CLAUDECODE`, a pid mismatch, a malformed id, a missing folder, a missing transcript, and resume. **Passed.**
- **The hook, against a throwaway `hcr-test` terminal:**
  - `SessionStart` labels the terminal;
  - `SessionEnd` keeps the labels for `other`, and for a different session id;
  - it clears them when the id matches.

  **Passed.**
- **Bad input:** empty stdin, invalid JSON, an `agent_id` payload, and no `HC_TERMINAL_ID`. In each case the hook exits 0 with no output. **Passed.**
- **The resume step in a real terminal**, using a stand-in `claude` function: it changes to the recorded folder and runs `--resume <id>`. **Passed.**
- **The installer, on temp copies:** two installs leave one hook entry per event and one profile block. `-Uninstall` restores the original hook arrays and profile text, and removes the scripts. **Passed.**
- **Cleanup:** the throwaway terminal is removed. **Passed.**

### Regression Testing
There were no earlier `scratch/test_*` scripts to re-run.

### Live checks on this machine
- **Recorded sessions:**
  - The installed hook recorded every Claude pane that started or compacted after the install.
  - Two panes, t25 and t2c, had started before the install. They were recorded after `/exit` and `claude --resume`.
  - All 15 Claude panes in herdr-core are now labeled. `hook.log` has a "labeled" line for each.
- **`/exit` clears the labels:** in t2j, `/exit` cleared them, and resuming labeled the pane again.
- **The live test with a real Claude was cut short.** It stopped at Claude's folder-trust prompt, which was declined rather than accepted on your behalf. The real panes being recorded served as evidence instead.
- **Not yet run:** the herdr-core stop/start test.

## Manual Verification
Run the `hc server …` commands from a shell outside Herdr, such as Windows Terminal. Stopping the core ends every shell inside it.

1. **Stop/start.** Run `hc server stop`, then `hc server start`, and open Herdr. Every Claude pane should print "Resuming Claude session …" and reopen its conversation in the same folder.
2. **Deliberate exit.** Quit one pane's Claude with `/exit`, then stop and start again. That pane should come back as a plain shell, while the others resume.
3. **New tab.** A new tab should open as a plain shell, with no resume line.
4. **Nested shell.** In a resumed session, have Claude run a PowerShell command such as `Get-Location`. No second Claude should start, and `hook.log` should have no entry for that shell.
5. **Restart handover.** Run `hc server restart`. Claude should keep running, with no resume line. If it doesn't, the stop/start path should still bring it back.
6. **Update.** On the next herdr-core release, run `hc update` and check the same thing as in step 5.
7. **Reboot.** Reboot with Claude running in two panes. The result should match step 1.
8. **Kill switch.** Run `setx HC_CLAUDE_RESUME 0`, restart Herdr, and repeat step 1. Panes should come back as plain shells, and the labels should remain. Then remove the variable.
9. **Uninstall.** Run `install.ps1 -Uninstall`. `settings.json` and the profile should match how they were before, apart from formatting.

Steps 1 and 7 resume every pane at once. These checks are on hold until the follow-up below makes case-by-case resume the default.

## Follow-ups
- **Resume modes**, to be planned as their own spec:
  - **off** is Herdr's default behavior;
  - **ask** prompts in each recovered pane before resuming, and is the default;
  - **all** is today's behavior.

  The mode will live in a settings file read when each shell starts. `setx` only reaches processes started after it, and recovered shells inherit herdr-core's environment from when herdr-core started.
- **Kill switch:** `HC_CLAUDE_RESUME=0` has the same `setx` problem. It may not apply until herdr-core restarts from a fresh environment.
- **Launch flags** such as `--model` or a permission mode aren't replayed. This was decided earlier and is documented in the README.
