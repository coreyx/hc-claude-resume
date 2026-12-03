---
status: approved
---

# Resume modes: off, ask, all

Today every recovered pane resumes its Claude session straight away. This adds three modes:

- **off**: Herdr's default behavior. Recovered panes are plain shells.
- **ask**: the new default. Each recovered pane asks `[Y/n]` before resuming.
- **all**: today's behavior.

The mode lives in a small file next to the installed scripts and is read when each shell starts. That way a change takes effect at the next recovery, unlike `setx`, which recovered shells don't see.

**Related documents**
- [Original resume spec](../claude-session-resume-after-core-restart/implementation_plan.md)
- [Session-folder fix](../claude-resume-follow-moved-session/implementation_plan.md)

## User Review Required

> [!IMPORTANT]
> **The default changes from resuming every pane to asking in each one.** After a herdr-core stop/start or a reboot, each pane with a recorded session waits at a prompt like this:
>
> ```
> Resume Claude session 1a2b3c4d in <folder>? (last active 2 h ago) [Y/n]
> ```
>
> - **Enter or `y`** resumes the session.
> - **`n`** gives a plain shell, and the pane forgets the session, so the next restart doesn't ask about it again. A dim line shows the `claude --resume <id>` command, in case you change your mind.
>
> The prompt has no timeout. Until you answer, that pane's shell isn't usable. To get today's behavior back, run `install.ps1 -Mode all`.

> [!NOTE]
> - **The mode file** is `config.json` in the install folder (`~/.claude/hooks/hc-claude-resume/`), containing `{ "mode": "ask" }`.
>   - Missing file: `ask`.
>   - Unreadable file or unknown value: `ask`, with a one-line warning.
>   - `install.ps1 -Uninstall` removes it with the folder.
> - **Setting the mode.**
>   - `install.ps1 -Mode off|ask|all` writes the file.
>   - Running `install.ps1` without `-Mode` creates the file with `ask` if it's missing, and otherwise leaves your mode alone.
>   - You can also edit the file by hand.
> - **`HC_CLAUDE_RESUME=0`** still forces `off`, so nothing that relies on it breaks. The README will recommend the mode file instead, because of the `setx` problem.
> - **The hook records sessions in every mode**, including `off`. Switching modes later works for sessions recorded while the mode was different.
> - **When the prompt doesn't appear.** It's shown only when there's someone to answer it: the shell is interactive and its input isn't redirected. Otherwise `ask` behaves like `off`, and the record is kept.
> - **What `n` means.** It only answers this pane. Other panes still ask.

## Open Questions

None at this time. The two earlier questions are settled:

1. **`n` clears the record.** The pane forgets the session. It can still be resumed by hand with `claude --resume <id>`.
2. **No timeout.** A pane you haven't looked at waits until you do, which is the point of asking.

## Proposed Changes

### Resume step

#### [MODIFY] `hc-claude-resume.ps1`
- [x] **TASK-1:** Add `Get-HcClaudeResumeMode -ConfigPath <file>`.
  - It reads `mode` from the JSON file and returns `'off'`, `'ask'` or `'all'`. The comparison ignores case.
  - With a missing file, it returns `ask`.
  - With invalid JSON or an unknown value, it returns `ask` and a `Warning` string. The caller prints the warning, so the function stays testable.
  - The config path is `Join-Path $PSScriptRoot 'config.json'`, so the file always sits beside the installed script.
- [x] **TASK-2:** Make `Get-HcClaudeResumeDecision` aware of the mode, using a new `-Mode` parameter.
  - `off` returns `skip` ("resume mode is off"). This check goes after the `HC_CLAUDE_RESUME=0` check, which still wins.
  - In `ask` mode, a record that would resume returns the new action `ask`, with the same `SessionId`, `Cwd` and `Transcript`.
  - In `all` mode, the decision is unchanged.
  - `clear` and the other `skip` reasons come first in every mode, so the prompt never offers a session that can't be resumed.
- [x] **TASK-3:** Add `Read-HcClaudeResumeAnswer -Decision <decision>`, which shows the prompt and returns `$true` to resume.
  - The prompt is `Resume Claude session <8 chars> in <folder>? (last active <age>) [Y/n] `.
  - `<age>` comes from the transcript's last write time, in minutes, hours or days.
  - Enter, `y` or `Y` means yes. `n`, `N`, Esc and Ctrl+C mean no. Other keys are ignored.
  - There is no timeout: it waits for an answer.
  - It reads with `[Console]::ReadKey($true)`, and treats Ctrl+C as a key rather than an exit for the duration of the prompt.
  - If `[Console]::IsInputRedirected` is true, or the session isn't interactive, it returns `$null`. That means nobody can answer, and the caller leaves the record alone.
- [x] **TASK-4:** Update `Invoke-HcClaudeResume`.
  - Read the mode with `Get-HcClaudeResumeMode` and print its warning if there is one. Pass the mode to the decision.
  - Handle the `ask` action:
    - **Yes:** resume, exactly as `resume` does today.
    - **No:** clear the record, the same way `clear` does (blank `claude.session`, `claude.cwd` and `claude.transcript`). Print one dim line with the `claude --resume <id>` command.
    - **`$null`** (nobody to answer): print one dim line, and keep the record.
  - The `resume` notice drops "Set HC_CLAUDE_RESUME=0 to disable" and names the mode: `… (resume mode: all)`.
  - Update the header comment to describe the modes.

### Installer

#### [MODIFY] `install.ps1`
- [x] **TASK-5:** Add `-Mode` (`off`, `ask` or `all`, using `ValidateSet`).
  - When `-Mode` is given, write `config.json` in the install folder as `{ "mode": "<mode>" }`.
  - When it's omitted, create the file with `ask` only if it doesn't exist.
  - Print the mode in effect.
  - Reruns must never overwrite an existing mode unless `-Mode` is passed.
  - `-Uninstall` already removes the install folder and needs no change. Update the script's help.

### Tests

#### [MODIFY] `scratch/test_hc_claude_resume.ps1`
- [x] **TASK-6:** Add the cases under Verification Plan, and pass `-Mode` in the existing decision cases. The existing cases use `all`, so they keep testing today's path.

#### [MODIFY] `scratch/dry_run_resume.ps1`
- [ ] **TASK-7:** Read the installed mode and pass it to the decision, so the dry run shows `ask`, `resume` or `skip` the way a real recovery would. Print the mode once at the top.

### Docs

#### [MODIFY] `README.md`
- [ ] **TASK-8:** Replace "Turning resume off" with a "Resume modes" section.
  - Cover the three modes, the prompt and its keys, `install.ps1 -Mode`, and the file.
  - Say why it's a file and not an environment variable.
  - Note that `HC_CLAUDE_RESUME=0` still forces `off`.
  - Update the Install section for `-Mode`.

## Verification Plan

### Automated Tests
Extend `scratch/test_hc_claude_resume.ps1` and run it with `pwsh -NoProfile -File scratch/test_hc_claude_resume.ps1`. Every existing check must still pass, plus:

1. **Reading the mode.**
   - A missing file gives `ask` with no warning.
   - Each of `off`, `ask` and `all` is read back, and `"ALL"` gives `all`.
   - Invalid JSON gives `ask` with a warning, and so does `"sometimes"`.
2. **The decision under each mode.**
   - `off` skips a resumable record.
   - `ask` returns `ask` for it.
   - `all` returns `resume`.
   - `HC_CLAUDE_RESUME=0` skips even under `all` and `ask`.
3. **`ask` never offers a dead session.**
   - A malformed id still clears under `ask`.
   - A session whose transcript can't be found anywhere still clears under `ask`.
4. **Live prompt in the throwaway terminal,** with a stand-in `claude` and a `config.json` set to `ask`:
   - Enter resumes. The stand-in runs `--resume <id>` in the session folder.
   - `y` resumes.
   - `n` doesn't resume, the record is cleared, and the dim line names `claude --resume <id>`.
   - The prompt text names the session and folder.
5. **Live under `off`.** No prompt, no stand-in run, and the record is kept.
6. **Installer.**
   - `-Mode all` writes `all`.
   - A rerun without `-Mode` keeps `all`.
   - A fresh install without `-Mode` writes `ask`.
   - `-Uninstall` removes the file with the folder.

### Manual Verification
1. **Reinstall.** Run `pwsh -NoProfile -File install.ps1`. It should report mode `ask`.
2. **Dry run.** `pwsh -NoProfile -File scratch/dry_run_resume.ps1` should show mode `ask`, and `ask` for each recorded pane.
3. **Stop/start under `ask`.** This is the test deferred from the first spec.
   1. From a shell outside Herdr, such as Windows Terminal, run `hc server stop`, then `hc server start`, then open Herdr.
   2. Each Claude pane should show the prompt. Answer Enter in one, `n` in one and `y` in one.
   3. Check that the Enter and `y` panes resume in the right folders, including one that used `/cd` beforehand. The `n` pane should be a plain shell, and the dry run should no longer list it.
4. **Stop/start under `off`.** Run `install.ps1 -Mode off` and repeat the stop/start. Every pane should be a plain shell with no prompt, and the dry run should still list the panes' records.
5. **Back to your choice.** Run `install.ps1 -Mode ask`, or `-Mode all`.
