# Walkthrough: Herdr restore fidelity

Restoring now works like a browser restoring its tabs. When you import into an open tab, its panes are matched one by one. Lost shells and blank Claude panes come back, and panes that are still open are never added twice. Restored panes go beside their old neighbors with their names, and restored tabs go back to their place. Open tabs are matched by the terminals they still show, so an unnamed tab is never mistaken for the one that moved into its place. Each pane is backed up with the folder its shell is in, not just the one it started in.

A Claude pane with nothing to resume comes back as a new Claude session, both after a herdr-core restart and on import. Snapshots are now also taken when a pane's shell starts and when you end a Claude session yourself.

## What Was Implemented

### 1. Snapshots
- **`hc-claude-snapshot.ps1`** (new): the snapshot code, loaded by the hook and the profile step.
  - `Start-HcAutoSnapshot` keeps the old checks: snapshots off, backup script missing, newest `auto-*.json` too recent.
  - It then claims `<backups>/.snapshot.lock` with `CreateNew`. A lock younger than 2 minutes means a snapshot is already starting. An older one is treated as stale and replaced.
  - It starts the export hidden and doesn't wait. Logging goes through a scriptblock, so the hook logs to `hook.log` and the profile step stays silent.
  - It passes its caller's `PATH` to the export as `-SearchPath` (fix `ca548bb`, found in manual step 2). A hidden `Start-Process` child of a Herdr pane's shell can get a `PATH` holding only the Store pwsh's own folders, so it couldn't find `hc`. Snapshots the hook started weren't affected.
- **`hc-claude-backup.ps1`**:
  - `-Export -Auto` removes the lock in a `finally` block, however the snapshot ends.
  - `-SearchPath` replaces the process's `PATH` before anything runs.
- **`hc-claude-session.ps1`**:
  - It uses the helper.
  - It also starts a snapshot after clearing the labels on a deliberate `SessionEnd` (`prompt_input_exit`, `logout`). It doesn't on `other`, which is what a herdr-core stop gives.
  - A missing helper is logged and the hook carries on.
- **`hc-claude-resume.ps1`**: `Start-HcPaneSnapshot` runs in every pane shell before the resume decision is acted on. It's skipped when `CLAUDECODE` is set, and it prints nothing and swallows every error.

### 2. A new Claude for a pane with nothing to resume
- **`hc-claude-resume.ps1`**:
  - When a recorded session has no transcript but `claude.cwd` exists, `Get-HcClaudeResumeDecision` no longer gives `clear`. It gives `resume` in `all` mode, or `ask` in `ask` mode, with `Fresh = $true`.
  - The prompt is `Start a new Claude session in <folder>? (session <id> had no conversation to resume) [Y/n]`. Yes runs `claude` with no `--resume` in that folder. `n` clears the record and leaves a shell.
  - `scratch/dry_run_resume.ps1` shows `(new session)` for these panes.
- **`hc-claude-backup.ps1`**:
  - The new pane action kind `new` types `Set-Location …; claude` into the pane. It uses the session's folder if that still exists, otherwise the pane's.
  - The import plan counts these separately from resumes.

### 3. Matching tabs and panes in an open Space
- **`Get-HcOpenTabMatches`** (revision 2) matches backed-up tabs to open tabs, each open tab once.
  - **First pass:** each backed-up tab, in order, takes the first match from these rules:
    1. by terminal: an open tab showing one of its panes' terminals, which started in that pane's starting folder;
    2. by name;
    3. by a running session.
  - **Second pass:** an unnamed tab still unmatched takes the unnamed open tab at its position.

  Before, an unnamed tab was matched by position first. So with the first tab closed, the backup's first tab matched the open tab that used to be second, and the lost tab never came back.
- **`Get-HcTabRestorePlan`** replaces the old fill, which only looked at sessions:
  - A backed-up pane whose session is running claims the open pane carrying it.
  - **Content panes** (a session with a transcript, or any remote session) that aren't running are restored.
  - **Shape panes** (shells, and Claude panes with no transcript) are matched to the open panes left over, first by terminal, then by name, then by folder, then by order. Only unmatched ones are restored.
  - **Terminal check:** a terminal match also needs the open terminal's starting folder to equal the backed-up starting folder. So a terminal address that now belongs to a different terminal can't match.
  - **Folder rule:** it compares where the open pane's shell is now.
  - **Anchor:** each restored pane goes beside its nearest single-pane sibling that is already matched or restored, preceding siblings first. That's right of it in a row and below it in a column. `Before` is set when the neighbor came after it. With no such sibling, it goes right of the tab's last pane.
- **`New-HcRestoredPanes`** splits each anchor, and runs `pane.swap --target` when `Before` is set. A failed swap is reported and the import carries on.
- **`Move-HcRestoredTabs`** moves each tab created in an open Space to just after the nearest backed-up tab before it, using `tab.move`. Open tabs that aren't in the backup keep their place, and a tab already in place isn't moved.
- The plan lines now say where each pane goes, for example `add shell 'logs' in <folder>, right of <folder>`.

### 4. What a backup records for each pane
- **Terminal and name:** each pane records its `terminal` address and, if it has one, its `name` (the layout block's `title`).
- **Folder** (revision 2): `folder` is where the pane's shell is now, which is `hc get`'s `foreground.cwd`. It falls back to `cwd`, the folder the terminal started in. When the two differ, the pane also gets `startFolder`. `Get-HcTerminalFolder` reads the current folder, and `Get-HcPaneStartFolder` gives `startFolder`, else `folder`. A session's `sessionFolder` is unchanged.
- **Fingerprint:** all of these count, so a rename, a new terminal or a `Set-Location` makes the next snapshot a change.
- **Format:** it stays version 1, and older backups still import.
- **`Set-HcPaneName`** runs `pane.rename` on:
  - every created pane that had a name;
  - matched open panes with no name.

  A pane you've renamed since keeps its name. A failed rename is reported, not thrown.

### 5. Installer and docs
- **`install.ps1`** copies `hc-claude-snapshot.ps1` with the other three scripts.
- **`README.md`** covers:
  - the fresh-Claude prompt and fallback;
  - what a backup holds, including the shell's current folder and how to name a pane;
  - the new snapshot triggers, and why a herdr-core stop doesn't trigger one;
  - tab matching by terminal, pane-by-pane matching, placement and names;
  - tab order;
  - the test Spaces.
- The help headers of the changed scripts are updated.

### 6. Changes to the plan during implementation
- **TASK-17:** tests showed that panes split in one tab usually start in the same folder. Folder and order alone restored the wrong pane when the middle one of three was closed. You approved matching shape panes by terminal first, and the plan was re-approved before work went on.
- **Revision 2:** manual step 4 found the tab-matching bug described above. The import's preview would have recreated the second tab in full and lost the first. Nothing was imported. You approved reopening the plan for two changes:
  - **TASK-18:** match tabs by terminal.
  - **TASK-19:** record the shell's current folder.

  TASK-19 corrects a finding from the first round. `hc get`'s `cwd` doesn't follow `Set-Location`, but `foreground.cwd` does, so the starting-folder follow-up is gone.

## Verification & Test Results

### Automated Tests
Ran `pwsh -NoProfile -File scratch/test_hc_claude_backup.ps1`: **123 checks, all passed**, up from 63 before this spec.
- **Snapshot helper** (10 checks), all **Passed**:
  - it starts a snapshot and claims the lock;
  - a fresh lock blocks a second one, and a lock older than 2 minutes is replaced;
  - a recent snapshot blocks one, and `snapshotMinutes` 0 means none;
  - a bad `snapshotMinutes` is logged and 5 is used;
  - the export removes the lock both when it writes and when it fails;
  - the caller's `PATH` is passed as `-SearchPath`, and the backup script uses it.
- **Hook triggers**, all **Passed**:
  - `SessionEnd` with `other` starts no snapshot, and with `prompt_input_exit` it starts one.
  - The hook passes `-SearchPath`.
  - With the helper missing, the hook logs it and still exits 0 with no output.
- **Conversion**, all **Passed**:
  - names are kept, and an unnamed pane has none;
  - each pane keeps its terminal, a closed one's included;
  - renaming a pane, or a new terminal, changes the fingerprint;
  - no layout ids are kept.
- **Current folders** (revision 2, 7 synthetic checks), all **Passed**:
  - A shell that moved is saved where it is, with `startFolder` right after `folder`.
  - A shell still in its starting folder (case and trailing slash ignored), or a record with no `foreground`, gets no `startFolder`.
  - A session pane with no folder label keeps its starting folder as `sessionFolder`.
  - The terminal rule compares `startFolder`, so a pane that moved after the backup still matches its terminal.
  - The folder rule compares where an open shell is now.
  - A plan line names the neighbor's current folder.
- **Tab matching** (revision 2, 6 checks), all **Passed**:
  - **The step 4 case:** two unnamed tabs. With the first tab and the second tab's middle pane closed, the first tab is created and placed first, and the open tab gets back only `middle`.
  - Position doesn't take an open tab that a later tab matches by terminal.
  - A terminal from another folder isn't a match, so position decides.
  - Two backed-up tabs with the same name don't both match one open tab.
  - A backup without terminals still matches by position, name and session.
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
- **Tab order**, **Passed**:
  - a restored middle tab moves to position 2;
  - a restored first tab moves to position 1;
  - a tab already in place after an unrelated open tab isn't moved.
- **Names**, **Passed**: `pane.rename --pane p-1 --name logs` is sent, an empty name sends nothing, and a failure is reported.
- **New session**, **Passed**: a `new` pane gets `Set-Location -LiteralPath 'C:\it''s'; claude`.
- **Live import into an open Space**, all **Passed**:
  - **Setup:** the test creates a throwaway Space with two **unnamed** tabs, a one-pane tab and a three-pane tab, all in one folder. The three-pane tab's middle pane is named `middle`, and it gets its name.
  - **Loss:** the Space is backed up with its real terminals. Then the middle pane and the first tab are closed, and the import runs.
  - **Result:** checked by terminals, since the tabs have no names. The first tab comes back first, with one new terminal. The middle pane comes back between the original two panes, on a new terminal, named `middle`.
  - A second `-WhatIf` import skips the Space.
  - **Current folder** (revision 2): a shell that ran `Set-Location` is exported with that folder, and its starting folder as `startFolder`.
  - The Space is closed afterwards and its terminals are gone.
- **Installer**, **Passed**: it copies the backup and snapshot scripts.

Ran `pwsh -NoProfile -File scratch/test_hc_claude_resume.ps1`: **90 checks, all passed**, up from 76 before.
- **Decisions**, all **Passed**:
  - no transcript, with `claude.cwd` present: `resume` with `Fresh` in `all` mode, `ask` with `Fresh` in `ask` mode;
  - no transcript and `claude.cwd` gone or missing: `clear`;
  - a session with a transcript is never `Fresh`.
- **Pane snapshot**, all **Passed**:
  - in-process: it starts one, starts none with `CLAUDECODE` set, and does nothing with no helper;
  - in the throwaway terminal, with `HOME` pointed at a temp folder: the resume step starts one, and doesn't when `CLAUDECODE` is set;
  - the snapshot it starts from a pane's shell is given a `PATH` that has `hc` on it.
- **New session in the terminal**, all **Passed**:
  - In `all` mode, the stand-in `claude` runs with no `--resume`, in the folder.
  - In `ask` mode, the prompt names the folder and the reason. Enter starts it, and `n` starts nothing and clears the record.
- **Installer**, **Passed**: it copies all four scripts.

Problems found and fixed while testing:
- **Matching panes by folder wasn't enough**, as described above. TASK-17 added terminal matching.
- **Matching tabs by position was wrong for unnamed tabs.** Manual step 4 found it, and TASK-18 fixed it. The live test had named its tabs, which is why it missed this, so it now uses unnamed ones.
- **Snapshots started from a pane's shell couldn't find `hc`.** Manual step 2 found it, and `ca548bb` fixed it.
- **Fill checks** that expected shells never to be added were updated, since restoring lost shells is now the intended behavior.
- **A possible flaky check** in the resume tests: the previous step's snapshot could land after the marker was cleared. The test now waits for it first.
- **Wrong argument positions** in a test's recording runner for `tab.move` were fixed.

### Regression Testing
Every check that existed before this spec still passes in both scripts. That covers conversion, settings, export and retention, the split sequence, remote shells, the earlier live import, hook labeling, resume modes and the installer.

## Manual Verification
Steps 1–4 and 6 were run in the live Herdr window, after reinstalling, in a throwaway Space that was closed afterwards. Step 5 was run in Windows Sandbox and on a Linux server, so that the workstation's herdr-core kept running.

1. **Reinstall.** Run `pwsh -NoProfile -File install.ps1` from this folder. `~/.claude/hooks/hc-claude-resume/` should now also hold `hc-claude-snapshot.ps1`.
   **Passed.** A second run kept the settings and added no second hook or profile step.
2. **New pane trigger.** Wait until the newest `auto-*.json` in `~/.hc-claude-resume/backups/` is more than 5 minutes old, then open a new tab. Within a few seconds, a new `auto-*.json` should appear that includes the new tab.
   **Failed at first**, because the snapshot couldn't find `hc`. **Passed after `ca548bb`.** One retry found nothing written, because a lock left by a test run was still under 2 minutes old. That's the lock working as intended.
3. **Session end trigger.** In a pane, start `claude`, wait 5 minutes, then quit with `/exit`. Check the end of `hook.log`:

   ```powershell
   Get-Content ~/.claude/hooks/hc-claude-resume/hook.log -Tail 10
   ```

   You should see the `SessionEnd … cleared labels` line, followed by `snapshot started`.
   **Passed.** A snapshot was written straight after.
4. **Restore a lost pane and tab.** In a throwaway Space with two **unnamed** tabs, split the second tab into three panes. Right-click the middle pane, choose Rename, and call it `middle`. Then take a manual backup:

   ```powershell
   pwsh -NoProfile -File ~/.claude/hooks/hc-claude-resume/hc-claude-backup.ps1 -Export -Path ~/.hc-claude-resume/backups/fidelity-test.json
   ```

   Close the middle pane and the first tab, then preview and run the import:

   ```powershell
   pwsh -NoProfile -File ~/.claude/hooks/hc-claude-resume/hc-claude-backup.ps1 -Import ~/.hc-claude-resume/backups/fidelity-test.json -WhatIf
   pwsh -NoProfile -File ~/.claude/hooks/hc-claude-resume/hc-claude-backup.ps1 -Import ~/.hc-claude-resume/backups/fidelity-test.json
   ```

   - The preview should show the tab to create and `add shell 'middle' in <folder>, right of <folder>`.
   - After the import, the first tab should be first again, with the pane named `middle` between the other two.
   - Running the import again should change nothing.
   - Close the throwaway Space and delete `fidelity-test.json` when you're done.

   **Failed at first.** The preview recreated the second tab in full and left the first tab lost, so the import wasn't run. **Passed after TASK-18**, with the same backup and the same Space:
   - The preview listed exactly the tab to create and `add shell 'middle' …`. Every other Space showed nothing to do.
   - After the import, the new tab was first. The open tab's panes were the original two with a new terminal between them, named `middle`.
   - A second preview changed nothing.
5. **New Claude session** (during the deferred stop/start test). In a pane, start `claude` and type nothing. Stop and start herdr-core. In `ask` mode, that pane should ask `Start a new Claude session in <folder>?`, and pressing Enter should start a new Claude there. During the same test, check whether the panes kept their terminal addresses (`$env:HC_TERMINAL_ID` in a pane, before and after).
   **Passed on Windows**, in Windows Sandbox with the kit in `scratch/sandbox/`. Herdr, herdr-core 0.1.22, PowerShell 7, Git and Claude Code were installed there, and so was this repo, in `ask` mode. One Space had two tabs:
   - pane t1: `claude` with nothing typed;
   - pane t2: `claude` with a one-line prompt and its answer;
   - pane t3, to the right of t2: a shell moved to another folder.

   A manual backup was taken, then `hc server stop` was run with the app open, and the app started the core again. Results:
   - t1 asked `Start a new Claude session in <folder>? (session … had no conversation to resume)`. Enter started a new Claude there, with a new session id.
   - t2 asked `Resume Claude session … in <folder>?`. Enter resumed it, with the earlier prompt and answer shown.
   - t3 came back as a shell in the folder it had moved to.
   - All three terminals kept their addresses, and the Space, tab and pane ids were unchanged.

   Step 4 was then repeated in the Sandbox with the same backup: pane t3 and the first tab were closed, and the import was previewed and run.
   - The preview listed the tab to create, with `new Claude session in <folder> (session … had no conversation to resume)`, and `add shell in <moved folder>, right of <folder>`.
   - After the import, the new tab was first again. The shell was to the right of t2, in the moved folder.
   - A second preview found nothing to do.

   The first try hit a missing Visual C++ runtime in the fresh Sandbox, which stopped herdr-app with a system error dialog. The kit now installs the runtime (`ee23e11`). Herdr on a normal desktop already has it.

   **The herdr-core part also passed on Linux**, on a server that Herdr has as a second machine, so the workstation's core wasn't touched. herdr-core was 0.1.22, the same version as on the workstation. A throwaway Space had two tabs and three shells: one named, one moved to `/tmp`, all with Claude-style labels. There were also two `sleep` terminals, one with `--keep` and one without. herdr-core was stopped over SSH. Results:
   - Terminal addresses were kept, so terminal matching works across a restart.
   - Labels were kept, `claude.session` and `claude.cwd` included.
   - Each kept terminal got a fresh shell in the folder its shell was last in (`/tmp` for the moved one).
   - The terminal without `--keep` ended, with reason `server_stop`.
   - The Space, its tabs, its pane ids and the pane's name were kept in the app.
   - Screen contents were lost, as expected.
   - While the Herdr app is connected, it restarts a stopped core within seconds. To keep a core stopped, close the app first.
6. **Current folder** (revision 2). In a pane, `Set-Location` to another folder, then take a manual backup. That pane's `folder` in the file should be the new folder, with its starting folder as `startFolder`.
   **Passed.** A shell moved to the repo's `spec` folder was saved there, with the repo as `startFolder`. The panes that hadn't moved got no `startFolder`.

## Follow-ups
- **Terminal addresses across a herdr-core restart** were kept on both Windows and Linux (manual step 5). Only a restart with the app open was tested. A restart with the app closed first wasn't tested.
- **Remote Spaces aren't backed up.** Found in manual step 5: each machine's herdr-core holds the layout of its own Spaces, in its own `herdr-app` document, and the export reads only this computer's core. So a Space on another machine is in no backup, although the import can create one. The fix belongs in the planned remote-machine spec.
- **Pane sizes are recorded after all.** Found in manual step 5: once a pane has been resized, its layout block has `size.weight`, and herdr-app has a `layout.resize --id --weight` command. The plan's finding that sizes can't be read is wrong. Restoring them is worth its own spec.
- **Test runs start real snapshots.** The test scripts open real terminals, which load your profile, so each one can start a snapshot. If a test closes its terminal mid-snapshot, the lock can block snapshots for up to 2 minutes. That's harmless, but a test-only profile or `HOME` would avoid it.
- **Recently closed list.** The backup tests' throwaway Spaces show up in Herdr's recently closed Spaces.
- **Remote machines** stay with the planned remote-machine spec: a bash hook, and `install.ps1 -Machine`.
