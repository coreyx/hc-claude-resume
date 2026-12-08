# Walkthrough: Herdr restore fidelity

Restoring now works like a browser restoring its tabs. Importing into an open tab matches its panes one by one, so lost shells and blank Claude panes come back and panes that are still open are never added twice. Restored panes go beside their old neighbors with their names, and restored tabs go back to their place. A Claude pane with nothing to resume comes back as a new Claude session, both after a herdr-core restart and on import. Snapshots are now also taken when a pane's shell starts and when you end a Claude session yourself.

## What Was Implemented

### 1. Snapshots
- **`hc-claude-snapshot.ps1`** (new): the snapshot code, loaded by the hook and the profile step.
  - `Start-HcAutoSnapshot` keeps the old checks: snapshots off, backup script missing, newest `auto-*.json` too recent.
  - It then claims `<backups>/.snapshot.lock` with `CreateNew`. A lock younger than 2 minutes means a snapshot is already starting, and an older one is treated as stale and replaced.
  - It starts the export hidden and doesn't wait. Logging goes through a scriptblock, so the hook logs to `hook.log` and the profile step stays silent.
- **`hc-claude-backup.ps1`**: `-Export -Auto` removes the lock in a `finally` block, however the snapshot ends.
- **`hc-claude-session.ps1`**: uses the helper. It also starts a snapshot after clearing the labels on a deliberate `SessionEnd` (`prompt_input_exit`, `logout`), but not on `other`, which is what a herdr-core stop gives. A missing helper is logged and the hook carries on.
- **`hc-claude-resume.ps1`**: `Start-HcPaneSnapshot` runs in every pane shell before the resume decision is acted on. It's skipped when `CLAUDECODE` is set, and it prints nothing and swallows every error.

### 2. A new Claude for a pane with nothing to resume
- **`hc-claude-resume.ps1`**:
  - When a recorded session has no transcript but `claude.cwd` exists, `Get-HcClaudeResumeDecision` now gives `resume` (in `all` mode) or `ask` (in `ask` mode) with `Fresh = $true`, instead of `clear`.
  - The prompt is `Start a new Claude session in <folder>? (session <id> had no conversation to resume) [Y/n]`. Yes runs `claude` with no `--resume` in that folder, and `n` clears the record and leaves a shell.
  - `scratch/dry_run_resume.ps1` shows `(new session)` for these panes.
- **`hc-claude-backup.ps1`**: the new pane action kind `new` types `Set-Location …; claude` into the pane, in the session's folder if it still exists, otherwise the pane's. The import plan counts these separately from resumes.

### 3. Matching panes in open tabs
- **`Get-HcTabRestorePlan`** replaces the old session-only fill:
  - A backed-up pane whose session is running claims the open pane carrying it.
  - **Content panes** (a session with a transcript, or any remote session) that aren't running are restored.
  - **Shape panes** (shells, and Claude panes with no transcript) are matched to the open panes left over: by terminal, then by name, then by folder, then by order. Only unmatched ones are restored.
  - A terminal match also needs the open terminal's starting folder to equal the backed-up folder, so an address given to a different terminal can't match.
  - Each restored pane gets an anchor: its nearest single-pane sibling that is already matched or restored, preceding siblings first. It goes right of it in a row and below it in a column, with `Before` set when the neighbor came after it. With no such sibling, it goes right of the tab's last pane.
- **`New-HcRestoredPanes`** splits each anchor, and runs `pane.swap --target` when `Before` is set. A failed swap is reported and the import carries on.
- **`Move-HcRestoredTabs`** moves each tab created in an open Space to just after the nearest backed-up tab before it, using `tab.move`. Open tabs that aren't in the backup keep their place, and a tab already in place isn't moved.
- The plan lines now say where each pane goes, for example `add shell 'logs' in <folder>, right of <folder>`.

### 4. Pane names and terminals in backups
- Each pane in a backup records its `terminal` address and, when it has one, its `name` (the layout block's `title`). Both count toward the fingerprint, so renaming a pane, or a pane moving to a new terminal, makes the next snapshot a change. The format stays version 1, and older backups still import.
- **`Set-HcPaneName`** runs `pane.rename` on:
  - every created pane that had a name;
  - matched open panes with no name.

  A pane you've renamed since keeps its name. A failed rename is reported, not thrown.

### 5. Installer and docs
- **`install.ps1`** copies `hc-claude-snapshot.ps1` with the other three scripts.
- **`README.md`** covers:
  - the fresh-Claude prompt and fallback;
  - what a backup holds, including how to name a pane;
  - the new snapshot triggers, and why a herdr-core stop doesn't trigger one;
  - pane-by-pane matching, placement and names;
  - tab order;
  - the test Spaces.
- The help headers of the changed scripts are updated.

### 6. A change to the plan during implementation
Testing showed that `hc get` reports the folder a terminal *started* in, not where its shell is now: a `Set-Location` isn't seen, with or without the profile. Panes split in one tab usually start in the same folder, so folder and order alone restored the wrong pane when the middle one of three was closed. You approved adding TASK-17, matching by terminal first, and the plan was re-approved before work went on.

## Verification & Test Results

### Automated Tests
Ran `pwsh -NoProfile -File scratch/test_hc_claude_backup.ps1`: **107 checks, all passed** (63 before this spec).
- **Snapshot helper** (8 checks), all **Passed**:
  - it starts a snapshot and claims the lock;
  - a fresh lock blocks a second one, and a lock older than 2 minutes is replaced;
  - a recent snapshot blocks one, and `snapshotMinutes` 0 means none;
  - a bad `snapshotMinutes` is logged and 5 is used;
  - the export removes the lock both when it writes and when it fails.
- **Hook triggers**, all **Passed**:
  - `SessionEnd` with `other` starts no snapshot, and with `prompt_input_exit` it starts one.
  - With the helper missing, the hook logs it and still exits 0 with no output.
- **Conversion**, all **Passed**:
  - names are kept, and an unnamed pane has none;
  - each pane keeps its terminal, a closed one's included;
  - renaming a pane, or a new terminal, changes the fingerprint;
  - no layout ids are kept.
- **Pane matching** (13 cases), all **Passed**:
  - Claude sat unused in one folder and the pane is now a shell in another: nothing is restored.
  - A tab that lost one of three shells gets exactly that one back, right of its neighbor.
  - A pane whose neighbor came after it goes above it, with `Before`, and its plan line says `above <folder>`.
  - A missing session with a transcript is restored, even with a shell in its folder.
  - A running session claims its own pane, wherever it is in the tab.
  - With no neighbor in its column, a pane goes right of the tab's last pane, and the next one goes below it.
  - A lost blank Claude pane comes back as `new`.
  - Name beats folder.
  - Three panes that started in the same folder, with the middle one closed: the middle one comes back between the other two.
  - Terminal beats name and folder, and a terminal address that now belongs to a terminal from another folder isn't matched.
  - Renames go only to unnamed matched panes, and a restored pane carries its name.
- **Import plan**, all **Passed**:
  - The fill checks were updated to the new behavior: a lost shell is now restored too.
  - A tab matched after a rename gets back only its lost shell.
  - A Space whose only loss is a pane name is filled to name the pane.
- **Placement**, **Passed**: a recording runner shows `split right>p-open, split down>n1, split right>p-first, swap n3<>p-first, …`. A refused swap is reported, and the pane is kept.
- **Tab order**, **Passed**: a restored middle tab moves to position 2, a restored first tab moves to position 1, and a tab already in place after an unrelated open tab isn't moved.
- **Names**, **Passed**: `pane.rename --pane p-1 --name logs` is sent, an empty name sends nothing, and a failure is reported.
- **New session**, **Passed**: a `new` pane gets `Set-Location -LiteralPath 'C:\it''s'; claude`.
- **Live import into an open Space**, all **Passed**:
  - A throwaway Space with a one-pane tab, and a three-pane tab whose middle pane is named `middle`, all in one folder, is created; the middle pane gets its name.
  - It's backed up with its real terminals. Then the middle pane and the first tab are closed, and the import is run.
  - The first tab comes back first. The middle pane comes back between the original two panes, on a new terminal, named `middle`.
  - A second `-WhatIf` import skips the Space.
  - The Space is closed afterwards and its terminals are gone.
- **Installer**, **Passed**: it copies the backup and snapshot scripts.

Ran `pwsh -NoProfile -File scratch/test_hc_claude_resume.ps1`: **89 checks, all passed** (76 before).
- **Decisions**, all **Passed**:
  - no transcript, with `claude.cwd` present: `resume` with `Fresh` in `all` mode, `ask` with `Fresh` in `ask` mode;
  - no transcript and `claude.cwd` gone or missing: `clear`;
  - a session with a transcript is never `Fresh`.
- **Pane snapshot**, all **Passed**:
  - in-process: it starts one, starts none with `CLAUDECODE` set, and does nothing with no helper;
  - in the throwaway terminal, with `HOME` pointed at a temp folder: the resume step starts one, and doesn't when `CLAUDECODE` is set.
- **New session in the terminal**, all **Passed**:
  - In `all` mode, the stand-in `claude` runs with no `--resume`, in the folder.
  - In `ask` mode, the prompt names the folder and the reason, Enter starts it, and `n` starts nothing and clears the record.
- **Installer**, **Passed**: it copies all four scripts.

Problems found and fixed while testing:
- **Matching by folder wasn't enough**, as described above. TASK-17 added terminal matching.
- **Fill checks** that expected shells never to be added were updated, since restoring lost shells is now the intended behavior.
- **A possible flaky check** in the resume tests: the previous step's snapshot could land after the marker was cleared. The test now waits for it first.
- **Wrong argument positions** in a test's recording runner for `tab.move` were fixed.

### Regression Testing
Every check that existed before this spec still passes in both scripts. That covers conversion, settings, export and retention, the split sequence, remote shells, the earlier live import, hook labeling, resume modes and the installer.

## Manual Verification
1. **Reinstall.** Run `pwsh -NoProfile -File install.ps1` from this folder. `~/.claude/hooks/hc-claude-resume/` should now also hold `hc-claude-snapshot.ps1`.
2. **New pane trigger.** Wait until the newest `auto-*.json` in `~/.hc-claude-resume/backups/` is more than 5 minutes old, then open a new tab. Within a few seconds, a new `auto-*.json` should appear that includes the new tab.
3. **Session end trigger.** In a pane, start `claude`, wait 5 minutes, then quit with `/exit`. Check the end of `hook.log`:

   ```powershell
   Get-Content ~/.claude/hooks/hc-claude-resume/hook.log -Tail 10
   ```

   You should see the `SessionEnd … cleared labels` line, followed by `snapshot started`.
4. **Restore a lost pane and tab.** In a throwaway Space with two tabs, split the second tab into three panes. Right-click the middle pane, choose Rename, and call it `middle`. Then take a manual backup:

   ```powershell
   pwsh -NoProfile -File ~/.claude/hooks/hc-claude-resume/hc-claude-backup.ps1 -Export -Path ~/.hc-claude-resume/backups/fidelity-test.json
   ```

   Close the middle pane and the first tab, then preview and run the import:

   ```powershell
   pwsh -NoProfile -File ~/.claude/hooks/hc-claude-resume/hc-claude-backup.ps1 -Import ~/.hc-claude-resume/backups/fidelity-test.json -WhatIf
   pwsh -NoProfile -File ~/.claude/hooks/hc-claude-resume/hc-claude-backup.ps1 -Import ~/.hc-claude-resume/backups/fidelity-test.json
   ```

   The preview should show the tab to create and `add shell 'middle' in <folder>, right of <folder>`. After the import, the first tab should be first again, with the pane named `middle` between the other two. Running the import again should change nothing. Close the throwaway Space when you're done.
5. **New Claude session** (during the deferred stop/start test). In a pane, start `claude` and type nothing. Stop and start herdr-core. In `ask` mode, that pane should ask `Start a new Claude session in <folder>?`, and pressing Enter should start a new Claude there. During the same test, check whether the panes kept their terminal addresses (`$env:HC_TERMINAL_ID` in a pane, before and after).

## Follow-ups
- **Terminal addresses across a herdr-core restart** are unverified (manual step 5). If herdr-core assigns new ones, matching falls back to name, folder and order until the next snapshot records the new addresses.
- **Backups record a pane's starting folder, not where its shell is now**, because `hc get` doesn't see a shell's `Set-Location`.
  - A pane made by an import starts in Herdr's default folder and is then sent to its own folder, so a later backup records the default folder for it.
  - A fix might be a label the import writes with the pane's folder, or a shell prompt that reports its folder to Herdr, if Herdr supports that.
- **Recently closed list.** The backup tests' throwaway Spaces show up in Herdr's recently closed Spaces.
- **Remote machines** stay with the planned remote-machine spec: a bash hook, and `install.ps1 -Machine`.
