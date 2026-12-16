# Walkthrough: Skip agents marked by environment variables

The session hook now leaves alone any Claude whose environment has one of a configurable list of variables set. The default list is `BORG_AGENT`, which Borg sets on each agent it starts. The check runs before the hook reads its payload, calls `hc` or logs, on Windows and on Linux. On Windows, when Claude Code runs hooks with Git Bash, the installer also puts the check in the hook command, so PowerShell isn't started at all for a skipped agent.

Borg's agents were already never recorded: they run inside a Herdr pane, so they inherit `HC_TERMINAL_ID`, but the hook's root-shell check rejected them (22 `is not a child of root shell` lines in the installed `hook.log`). The cost was that check itself, about 4.8 s of each agent's start.

## What Was Implemented

### 1. Which shell runs hooks (TASK-1)
- A probe SessionStart hook, run by `claude -p` (Claude Code 2.1.348) with `BORG_AGENT` set, reported `$0` as `/usr/bin/bash` (bash 5.3) and saw `BORG_AGENT`.
- Claude Code's hooks reference (code.claude.com/docs/en/hooks) agrees: a command hook runs in Git Bash on Windows, or in PowerShell when Git Bash isn't installed. A per-hook `shell` field (`bash` or `powershell`) picks one explicitly, and hooks inherit Claude's environment.
- The PowerShell fallback meant TASK-5 needed a guard; see section 4.

### 2. The hooks (TASK-2, TASK-3)
- **`hc-claude-session.ps1`**:
  - `Get-HcSkipVariables` reads `skipVariables` from `config.json` beside the script. A missing file or key, or a file that can't be read, gives `BORG_AGENT`, so existing installs skip Borg's agents without a reinstall. An empty list turns the skip off, and names that aren't plain variable names are dropped.
  - `Test-HcSkippedAgent` checks for a variable that is set and not empty.
  - The main block exits right after the `HC_TERMINAL_ID` check, which stays.
- **`hc-claude-session.sh`**: the same rule, with `skip_variables` (through `jq`, defaulting to `BORG_AGENT` when the file, the key or `jq` is missing) and `is_skipped_agent`, checked in `main()` before the payload is read.

### 3. The installer (TASK-4)
- **`install.ps1 -SkipVariables`** replaces the list in `config.json`. Names can be given as a list or comma-separated, since `pwsh -File` passes `A,B` as one string. `''` writes an empty list.
- A name that isn't a plain variable name stops the install, naming it, before any file changes.
- A fresh `config.json` gets `skipVariables: ["BORG_AGENT"]`. The install output reports the list the hook will use, and where it's checked.

### 4. The check in the hook command (TASK-5)
- With a non-empty list, the command becomes `[ -n "${BORG_AGENT:-}" ] || pwsh -NoProfile -ExecutionPolicy Bypass -File "<script>"` (one `${NAME:-}` per name), and the entry sets `shell: bash`.
- **A guard beyond the plan's wording:** this is done only where `Test-HcGitBash` finds Git Bash the way Claude Code does (`CLAUDE_CODE_GIT_BASH_PATH`, else the Git install that `git.exe` comes from). Without Git Bash, Claude Code runs hooks in PowerShell, where the bash check would break the hook. There, and with the skip off, the command stays exactly as before, and the script's own check still skips.
- `config.json` is now updated before the hooks are written, so the command holds the list in effect. A rerun replaces the command, and `-Uninstall` still removes it, since the entry is still found by `hc-claude-session.ps1` in the command.

### 5. Docs (TASK-6, TASK-7)
- **`README.md`**:
  - "What gets resumed" lists orchestrator agents among the skipped cases.
  - "Settings" has the `skipVariables` row and a paragraph on the skip, including that a hand edit of `config.json` needs an installer rerun to reach the hook command.
  - The Linux install step covers `skipVariables`, and Troubleshooting says skipped agents leave no log line.
  - "Tests" lists the new script.
- **`CHANGELOG.md`**: one entry under `[Unreleased]` › Added.

## Verification & Test Results

### Automated Tests
Ran `pwsh -NoProfile -File scratch/test_skip_agent_variables.ps1` (new): **All checks passed** (30).

1. **Hook, against a throwaway terminal:**
   - With `BORG_AGENT` set and no `config.json`, the hook writes no label, no `hook.log`, and makes no `hc` call. A stand-in `hc` first on `PATH` records calls, and a positive control shows it does.
   - With it unset or empty, the terminal is labeled as before.
   - A `config.json` without the key, and one that can't be read, both use the default.
   - `[]` turns the skip off.
   - A custom list skips on its own names and not on `BORG_AGENT`, and invalid names are dropped.
   - **Passed**.
2. **Timing:** a skipped run took 0.32–0.68 s, against 4.8–7.5 s for the full check, depending on machine load: **Passed**.
3. **Installer:**
   - A fresh install writes `["BORG_AGENT"]` and reports it.
   - `-SkipVariables X_ONE,X_TWO` replaces the list, and a rerun keeps it.
   - An invalid name fails, naming it, and changes neither file.
   - `''` empties the list and reports the skip off.
   - A `config.json` from before the setting reports the default and is left alone.
   - **Passed**.
4. **Hook command:**
   - With Git Bash, both hooks get the check and `shell: bash`.
   - Run through Git Bash with a stand-in `pwsh` on `PATH`, the command exits 0 without starting `pwsh` when `BORG_AGENT` is set, and starts it when the variable is unset or empty.
   - A two-name list is checked as one test, and its second name skips.
   - With the skip off, or with `CLAUDE_CODE_GIT_BASH_PATH` pointing at a missing file, the command is exactly as before, with no `shell` key.
   - `-Uninstall` removes the entries.
   - **Passed**.
   - The plan's "under 0.3 s" limit failed at first under load: bash's own start varied from 0.06 s to 1.08 s between runs. So the check compares with starting `pwsh` at the same moment instead. On the final run, the command skipped in 0.065 s, against 0.244 s for `pwsh` alone.

Ran `bash scratch/test_hc_claude_remote.sh` in WSL (extended with 12 skip checks): **All checks passed** (79). These are the same cases as item 1 for the Linux hook, plus the default list without `jq`, and no stdout and exit 0 on every run.

### Regression Testing
- `scratch/test_hc_claude_resume.ps1`: **All checks passed** (90).
- `scratch/test_hc_claude_backup.ps1`: **All checks passed** (193), after one change. Its four installer checks compare a fresh `config.json` with an exact list of keys, and now expect `skipVariables=BORG_AGENT` as well. The plan expected these suites to pass unchanged, but a fresh `config.json` gaining the key is what TASK-4 asks for.

## Manual Verification

1. **Update the real install.** From the repo, run `pwsh -NoProfile -File install.ps1`.
   - The output should end with `Skipped agents: the hook leaves alone a Claude with BORG_AGENT set` and `Checked in the hook command, before PowerShell starts`.
   - In `~/.claude/settings.json`, both hc-claude-resume hook commands should start with `[ -n "${BORG_AGENT:-}" ] ||` and have `"shell": "bash"`.
   - Until this is run, the installed hook is the old one, and Borg's agents still wait for the full check.
2. **A normal session still records.** In a Herdr pane, start `claude`. `~/.claude/hooks/hc-claude-resume/hook.log` gets a line ending `labeled (source=startup)`, and the pane resumes after a herdr-core restart, as before.
3. **Borg's agents start faster.** Have Borg start an agent from a Herdr pane. It should start in well under the 7.6 s Borg measured before, with no new `is not a child of root shell` line in `hook.log` for it.
4. **Linux machines** get the change with the next release, through infra's Ansible role. No change to the role's hook command is needed.

## Follow-ups
- The root-shell check (`Test-RootShellClaude`, about 4.8 s) still runs for every real session started in a pane. Making it faster would speed up every session start, and could be a spec of its own.
- None of this spec's commits are pushed yet.
- The Borg session should be told once the real install is updated (manual step 1). `BORG_AGENT` stays the convention, so nothing changes on its side.
