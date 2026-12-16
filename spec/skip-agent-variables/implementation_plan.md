---
status: approved
---

# Skip agents marked by environment variables in the session hook

Agent orchestrators such as Borg start Claude Code with `claude -p` inside Herdr panes. Those processes inherit `HC_TERMINAL_ID`, so the session hook runs its full check for them: `hc get` plus a walk of the process tree, about 4.8 s per agent start. The check rejects them anyway, because they aren't started by the pane's root shell. This adds a configurable list of environment variables, `BORG_AGENT` by default. When any of them is set, the hook exits at once. On Windows, if Claude Code runs hook commands through bash, the check also goes in the hook command itself, so PowerShell isn't started at all.

## User Review Required

> [!IMPORTANT]
> The skip is on by default, with `skipVariables: ["BORG_AGENT"]`, for every install, including ones whose `config.json` predates this key. A Claude with a skip variable set, and not empty, is never recorded or resumed, takes no snapshot, and leaves no line in `hook.log`. Logging each skip would cost time, and would fill the log's 200 lines with agent starts. `-SkipVariables ''` turns the skip off.

> [!NOTE]
> - `HC_TERMINAL_ID` stays required, as today. The hook still does nothing outside a herdr-core terminal. The skip list is checked after that, and before the payload is read.
> - If the hook command gets the bash check (TASK-5), the list is copied into `settings.json` when `install.ps1` runs. Editing `skipVariables` in `config.json` by hand changes the script's own check at once, but changes the command's only after the next `install.ps1` run. The README says so.
> - Linux machines get the skip in `hc-claude-session.sh` from the next release, through infra's Ansible role. The Linux hook command isn't changed: bash starts in a few milliseconds, so the check in the script is enough there.

## Open Questions

- Which shell does Claude Code run hook commands with on Windows? TASK-1 answers it. The hook command today is written to work under both cmd.exe and a POSIX shell. If hooks run under bash, TASK-5 adds the check to the command. If they don't, TASK-5 can't be done as written, and I'll stop and propose dropping it before going further.

## Proposed Changes

### Checking the hook shell

#### No file change
- [x] **TASK-1:** Find out which shell Claude Code runs a `command` hook with on Windows, and whether the hook sees the environment variables of the Claude process that runs it.
  - Read Claude Code's hooks documentation for Windows.
  - Confirm it with one run: `claude -p` with `--settings` pointing at a temp file whose SessionStart hook writes `$0`, `$BASH_VERSION` and `$BORG_AGENT` to a scratch file, started with `BORG_AGENT` set. The temp files live in the session scratchpad and are deleted afterwards.
  - Record the answer in the walkthrough. This decides TASK-5.

### Windows hook

#### [MODIFY] `hc-claude-session.ps1`
- [ ] **TASK-2:** Skip agents by environment variable, first thing after the `HC_TERMINAL_ID` check.
  - Add `Get-HcSkipVariables -ConfigPath <path>`. It returns `config.json`'s `skipVariables` as a string array.
    - When the file or the key is missing, or the file can't be read, it returns `@('BORG_AGENT')`.
    - An empty array means skip nothing.
    - Names that aren't valid variable names (`^[A-Za-z_][A-Za-z0-9_]*$`) are left out.
  - Add `Test-HcSkippedAgent -Names <string[]>`, true when any named environment variable is set and not empty.
  - In the main block, after the `HC_TERMINAL_ID` check and before `Read-HookPayload`, `exit 0` when `Test-HcSkippedAgent` is true. There's no log line, no `hc` call, and no snapshot.
  - Update the comment-based help: the skip, and the `skipVariables` key.

### Linux hook

#### [MODIFY] `hc-claude-session.sh`
- [ ] **TASK-3:** The same rule in `main()`, after the `HC_TERMINAL_ID` check and before the payload is read.
  - Add `skip_variables`, which prints the names from `config.json`'s `skipVariables` beside the script, one per line, using `jq`.
    - When the file or the key is missing, the file can't be read, or `jq` isn't installed, it prints `BORG_AGENT`.
    - Invalid names are left out, with the same pattern as on Windows.
  - Return 0 when any named variable is set and not empty, using `${!name:-}`.
  - Update the header comment.

### Installer

#### [MODIFY] `install.ps1`
- [ ] **TASK-4:** Add the `-SkipVariables <string[]>` setting.
  - Add it to `$script:SettingFlags`, and add `skipVariables = @('BORG_AGENT')` to `$script:ConfigDefaults`, so a fresh `config.json` gets it.
  - Given, it replaces the list in `config.json`. `-SkipVariables ''` writes an empty list. A name that isn't a valid variable name stops the install with an error, before anything is changed.
  - After the install, print the list in effect, for example `Skipped agents: when BORG_AGENT is set (change with -SkipVariables)`, or say the skip is off. A `config.json` without the key reports the default.
  - Add `-SkipVariables` to the comment-based help, with an example.
- [ ] **TASK-5:** Only if TASK-1 shows hooks run through bash: put the check in the hook command.
  - `Add-HcHookEntries` gets `-SkipVariables`. With a non-empty list, the command becomes `[ -n "${A:-}${B:-}" ] || pwsh -NoProfile -ExecutionPolicy Bypass -File "<script>"`. With an empty list, it stays as today.
  - `Install-HcClaudeResume` updates `config.json` before writing the hooks, so the command uses the list in effect.
  - The names were validated in TASK-4, so nothing but `[A-Za-z0-9_]` reaches the command.
  - `Remove-HcHookEntries` still finds the entry by `hc-claude-session.ps1` in the command. A rerun replaces the command, and `-Uninstall` removes it, as today.
  - Update the `Add-HcHookEntries` help, which says the command works under both cmd.exe and a POSIX shell.

### Docs

#### [MODIFY] `README.md`
- [ ] **TASK-6:** Document the skip.
  - **Settings:** `-SkipVariables` and the `skipVariables` key, with the default, how to turn it off, and that skipped agents leave no line in `hook.log`. If TASK-5 was done, say that a hand edit of `config.json` reaches the hook command only after rerunning `install.ps1`.
  - **What gets resumed:** a Claude started by an agent orchestrator that sets one of these variables is never recorded.
  - **Linux, step 4:** `skipVariables` applies there too, in the same `config.json`.

#### [MODIFY] `CHANGELOG.md`
- [ ] **TASK-7:** Under `[Unreleased]`, Added: the session hook skips Claude processes with any of the `skipVariables` set (default `BORG_AGENT`), on Windows and Linux, set with `install.ps1 -SkipVariables`. If TASK-5 was done, add that on Windows the check runs before PowerShell starts.

## Verification Plan

### Automated Tests

**`scratch/test_skip_agent_variables.ps1`** (new):
1. `Get-HcSkipVariables`: a missing file, a file without the key, and an unreadable file all give `BORG_AGENT`. An empty list gives none. A list of two names gives both. Invalid names are left out.
2. The hook, run with `-SkipAncestryCheck` against a throwaway herdr-core terminal:
   - With `BORG_AGENT` set, a SessionStart writes no labels and adds no line to `hook.log`.
   - With it unset, the same payload labels the terminal, as today.
   - With `BORG_AGENT` set to an empty string, the terminal is labeled.
   - With `skipVariables: []`, the terminal is labeled even with `BORG_AGENT` set.
   - With a custom variable in the list, setting that variable skips.
3. The skipped run takes well under the full check: it returns before `hc` is called, so it takes about as long as starting PowerShell.
4. `install.ps1` on temp files:
   - A fresh install writes `skipVariables: ["BORG_AGENT"]`.
   - `-SkipVariables X_ONE,X_TWO` replaces it, and `-SkipVariables ''` empties it.
   - An invalid name fails and changes no file.
   - A rerun without the flag keeps the list.
   - The install output names the list.
5. If TASK-5 was done:
   - The command in `settings.json` starts with the bash check for the list in effect.
   - Run through Git Bash with `BORG_AGENT` set, it exits 0 without starting `pwsh`, in under 0.3 s.
   - With it unset, it runs the hook.
   - With an empty list, the command is exactly today's.
   - `-Uninstall` removes it.

**`scratch/test_hc_claude_remote.sh`** (extended, run in WSL): the Linux hook skips with `BORG_AGENT` set, and with a custom name from `config.json`. It labels with the variable empty, with `skipVariables: []`, and with no `config.json`. It doesn't skip when `config.json` can't be read. No `hc` call is made for a skipped run.

**Regression:** `scratch/test_hc_claude_resume.ps1` and `scratch/test_hc_claude_backup.ps1` pass unchanged. Their installer and hook sections cover a run with no skip variable set.

### Manual Verification

1. Rerun `pwsh -NoProfile -File install.ps1` from the repo. The output should name `BORG_AGENT`. If TASK-5 was done, the hook command in `~/.claude/settings.json` should start with `[ -n "${BORG_AGENT:-}" ] ||`.
2. In a Herdr pane, start `claude` as usual. `hook.log` gets a `labeled` line, and the pane resumes after a herdr-core restart, as before.
3. Ask Borg to start an agent from a Herdr pane. It should start in well under the 7.6 s measured before, with no new `hook.log` line for it.
