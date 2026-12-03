# Walkthrough: Resume modes (off, ask, all)

A recovered pane now does what the resume mode says: `off` leaves it a plain shell, `ask` (the default) asks `[Y/n]` before resuming, and `all` resumes straight away, as before. The mode is kept in `config.json` beside the installed scripts and set with `install.ps1 -Mode`. Answering `n` makes the pane forget the session, and the prompt has no timeout.

**Related documents**
- [Implementation plan](implementation_plan.md)

## What Was Implemented

### 1. Resume step (`hc-claude-resume.ps1`)
- **`Get-HcClaudeResumeMode`** reads `mode` from `config.json`, ignoring case.
  - A missing file gives `ask`.
  - Invalid JSON, an unknown mode or an empty file gives `ask` with a warning string, which the caller prints.
- **`Get-HcClaudeResumeDecision`** takes a mandatory `-Mode`.
  - `off` returns `skip` ("resume mode is off"), right after the `HC_CLAUDE_RESUME=0` check.
  - In `ask` mode, a session that can be resumed returns the new `ask` action, with the same session, folder and transcript.
  - `clear` and the other `skip` reasons are decided first, so `ask` never offers a dead session.
- **`Read-HcClaudeResumeAnswer`** shows the prompt and reads single keys.
  - Enter, `y` and `Y` mean yes. `n`, `N`, Esc and Ctrl+C mean no. Other keys are ignored.
  - Ctrl+C is read as a key while the prompt is up.
  - It returns `$null` when input is redirected or pwsh runs with `-NonInteractive`.
- **`Format-HcClaudeAge`** is a small helper the plan didn't list. It formats the transcript's age as "5 min ago", "3 h ago" or "2 days ago".
- **`Invoke-HcClaudeResume`** reads the mode from `config.json` beside itself and prints any warning.
  - **Yes:** resumes as `all` does. The notice now ends `(herdr-core recovery, resume mode: <mode>)` and no longer mentions `HC_CLAUDE_RESUME`.
  - **No:** clears all three labels and prints `claude --resume <id>`.
  - **Nobody to answer:** keeps the record and says so.
- **The header comment** describes the modes.

### 2. Installer (`install.ps1`)
- **`-Mode off|ask|all`** (a `ValidateSet`) writes `config.json`.
  - Without `-Mode`, a fresh install writes `ask`, and a rerun keeps the existing mode.
  - It prints the mode in effect and whether it was set or kept. A broken file is reported, along with how to fix it.
- **`-Mode` with `-Uninstall`** is refused with an error. The plan didn't cover this combination.
- **`-Uninstall`** removes the file with the install folder, unchanged.

### 3. Tests and the dry run
- **`scratch/test_hc_claude_resume.ps1`** has 27 new checks, for 76 in all. The existing decision cases run under `all`.
- **The live checks** in the throwaway terminal write `config.json` beside the test copy of the script. The live `ask` and `off` checks went in with TASK-4's commit, as that item's verification. The others went in with TASK-6.
- **`scratch/dry_run_resume.ps1`** prints the installed mode first, then decides each pane under that mode.

### 4. Docs
- **`README.md`:** a "Resume modes" section replaces "Turning resume off".
  - It covers the three modes, the prompt and its keys, `-Mode`, the file, and why it's a file rather than an environment variable.
  - It says that `HC_CLAUDE_RESUME=0` still forces `off`.
  - The Install and Uninstall sections mention the mode.

### Behavior worth knowing
- **`off` does nothing at all.** It doesn't even clear a broken record, such as a malformed id. That follows the plan: `off` is checked before any record is read. A broken record is cleared at the first recovery under `ask` or `all`.
- **TASK-2's commit passed `-Mode 'all'`** from the profile step, so that commit kept today's behavior. TASK-4 replaced that with the mode from the file.

## Verification & Test Results

### Automated Tests
Ran `pwsh -NoProfile -File scratch/test_hc_claude_resume.ps1`. All 76 checks passed (exit 0).

| Plan item | What was verified | Result |
|---|---|---|
| 1 | Reading the mode: a missing file gives `ask` with no warning. `off`, `ask`, `all` and `ALL` are read correctly. Invalid JSON and `"sometimes"` give `ask` with a warning. | **Passed** |
| 2 | The decision per mode: `off` skips, `ask` asks, `all` resumes. `HC_CLAUDE_RESUME=0` skips under `ask` and under `all`. `ask` carries the session, folder and transcript. | **Passed** |
| 3 | `ask` never offers a dead session: a malformed id and a missing transcript still clear | **Passed** |
| 4 | Live under `ask`: the prompt names the session, folder and age. Enter and `y` run the stand-in `claude --resume <id>` in the session folder, with "resume mode: ask". `n` doesn't resume, prints the command and clears the record. | **Passed** |
| 5 | Live under `off`: no prompt, no stand-in run, and the record is kept | **Passed** |
| 6 | Installer: a fresh install writes `ask`, `-Mode all` writes `all`, a rerun keeps `all`, and `-Uninstall` removes the file with the folder | **Passed** |

One run failed along the way. The malformed-record live check ran while the test's mode file still said `off`, so the record was skipped, not cleared. That's the intended behavior of `off`, so the test now switches back to `all` before that check.

These were checked by hand during implementation and aren't in the script:
- **Every prompt key** in a throwaway terminal: `x` was ignored, then Enter meant yes. `Y` meant yes. `n`, Esc, Ctrl+C and `N` meant no.
- **Nobody to answer:** redirected input and `-NonInteractive` both return `$null`.
- **The installer's messages:** an unreadable mode file is reported, and `-Mode sometimes` is rejected.

### Regression Testing
All 49 earlier checks still pass. The only change to them is that the decision cases now pass `-Mode all`. There are no other `scratch/test_*` scripts.

### Dry run against real panes
The dry run was checked against the repo copy, not the installed one, because the installed copy predates this spec. With no `config.json`, it reported `Resume mode: ask` and `ask, folder from transcript` for the recorded panes.

## Manual Verification
1. **Reinstall.** Run `pwsh -NoProfile -File install.ps1` from the repo. It should end with `Resume mode: ask (set in …)`. Running panes keep working: the hook didn't change, and the profile step applies at the next recovery.
2. **Dry run.** Run `pwsh -NoProfile -File scratch/dry_run_resume.ps1`. It should print `Resume mode: ask`, then `ask` and `folder from transcript` for each recorded pane.
3. **Stop/start under `ask`.** This is the test deferred from the first spec, and it includes step 4 of the [session-folder fix walkthrough](../claude-resume-follow-moved-session/walkthrough.md).
   1. From a shell outside Herdr, such as Windows Terminal, run `hc server stop`, then `hc server start`, then open Herdr.
   2. Each Claude pane should show the prompt. Answer Enter in one, `n` in one and `y` in one.
   3. The Enter and `y` panes should resume in the right folders, including:
      - a pane moved with `/cd` beforehand, which should come back in its new folder;
      - a pane whose Claude only `cd`'d into a subfolder, which should come back in the session folder.
   4. The `n` pane should be a plain shell, showing `claude --resume <id>`. A new dry run should no longer list it.
4. **Stop/start under `off`.**
   1. Run `pwsh -NoProfile -File install.ps1 -Mode off`.
   2. Repeat the stop/start. Every pane should be a plain shell with no prompt.
   3. The dry run should show `Resume mode: off`, still list the panes' records, and show `skip` for each.
5. **Back to your choice.** Run `install.ps1 -Mode ask`, or `-Mode all`.

## Follow-ups
- **Answering several panes at once.** Under `ask`, each pane must be answered on its own. A "resume all remaining" key could follow if this gets tedious with many panes.
- **`off` leaves broken records in place.** They're cleared at the first recovery under `ask` or `all`, but they stay in the dry run's list until then.
