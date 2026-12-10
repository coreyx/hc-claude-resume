---
status: approved
---

# Restore every tab and pane as close to how it was as possible

This makes restoring work like a browser restoring its tabs. A backup restores everything it holds, each pane as close to its last state as Herdr allows, and anything that can't be restored exactly falls back to the next best thing. Four changes do it:
- The import matches the panes of open tabs one by one, so it restores lost shells and blank Claude panes without ever duplicating a pane that's still open.
- A Claude pane with nothing to resume comes back with a fresh Claude, not a bare shell.
- Restored tabs go back to their place in the Space, and panes get their names back.
- Snapshots are taken whenever a pane opens and whenever you end a Claude session, not only when a session starts.

**Related documents**
- [Layout backup plan](../herdr-layout-backup/implementation_plan.md)
- [Layout backup walkthrough](../herdr-layout-backup/walkthrough.md)

## User Review Required

> [!IMPORTANT]
> **Panes in an open tab are matched one by one.** Today, filling an open tab only looks at sessions: a missing session gets a new pane, and plain shells are never added. After this change:
> - **Panes with a conversation** (a session with a transcript, or any remote session) work as now. If no live terminal carries the session, it gets a new pane that resumes it, even when you ended it on purpose after the backup was taken: a restore is a restore.
> - **Shape panes** (plain shells, and Claude panes with no conversation yet) are matched to the tab's open panes that no session claimed: first by terminal (the pane still shows the terminal it showed when the backup was taken), then by name, then by folder, then by order. Only the shape panes left without a match are restored.
>
> So a tab that lost a shell gets it back, and a tab whose panes are all still there gets nothing added, even if a pane has since moved to another folder. This also fixes the bug in the previous spec, where a session that couldn't be resumed added an empty shell pane to an open tab.

> [!IMPORTANT]
> **Open tabs are matched by their terminals first** (added in revision 2, after manual step 4 found the bug). Most tabs have no name, and an unnamed tab was matched by its position. So after the first tab was closed, the backup's first tab matched the open tab that used to be second, and the import recreated that tab in full (duplicating its panes) while the lost first tab stayed lost. After this change, a backed-up tab is matched to the open tab holding one of its panes' terminals, then by name, then by a running session, and only then by position. Each open tab is matched at most once, and position is tried only after every other rule has had its turn for every tab, so it can't take a tab that a later tab matches by terminal.

> [!IMPORTANT]
> **A Claude pane with nothing to resume starts a fresh Claude.** When a pane's recorded session has no transcript, it can't be resumed. That happens when Claude was open but nothing had been typed yet, not even a local command. Today such a pane becomes a plain shell and its record is cleared. After this change it starts a new `claude` in the session's folder:
> - **Automatic resume:** `all` mode starts it straight away. `ask` mode asks `Start a new Claude session in <folder>? (session 1a2b3c4d had no conversation to resume) [Y/n]`, and answering `n` leaves a shell and forgets the session. `off` does nothing, as now.
> - **Import:** the restored pane runs `claude` in that folder.
>
> Claude Code deletes old transcripts after a while (30 days by default), so a session recorded that long ago without being used also comes back as a fresh Claude. A pane where you ended Claude with `/exit` was never recorded as a Claude pane, so it stays a shell.

> [!NOTE]
> **New snapshot triggers.** Besides a session start, a snapshot is now started:
> - when a pane's shell starts: a new tab, a new split, or a recovered pane. This runs in the profile step, which every pane shell loads. It's skipped in shells Claude starts for its own commands.
> - when you end a Claude session with `/exit`, Ctrl+D or by logging out.
>
> A session ended by a herdr-core stop does **not** trigger one. During a stop, terminals are ending and the snapshot could record panes as shells that still had sessions, which would make the newest backup worse than the one before.
>
> Every trigger goes through the same check, so there's still at most one snapshot per `snapshotMinutes`, and a change made within that window is saved at the next trigger after it. After a herdr-core restart, every recovered pane's shell starts at once. A lock file lets only one of them start the snapshot.

> [!NOTE]
> **Backups record each pane's current folder** (added in revision 2). `hc get` reports two folders for a terminal: `cwd`, the folder it *started* in, and `foreground.cwd`, the folder of the program in front, which follows a shell's `Set-Location` (checked live). Until now backups saved `cwd`, so a pane restored to a shell's starting folder, not to where it was. After this change a pane's `folder` is `foreground.cwd` when Herdr reports one, otherwise `cwd`. When the two differ, the pane also gets an optional `startFolder` with `cwd`, which the terminal match below compares (a terminal's starting folder never changes). Folder matching compares against an open pane's current folder too. The format stays version 1: older backups have no `startFolder`, and their `folder` is the starting folder, as before.

> [!NOTE]
> **Backups record each pane's terminal.** Panes split in one tab usually start in the same folder. So folder and order alone can't tell which of several panes was closed. Each pane in a backup now gets an optional `terminal` field, its terminal address (such as `t1x`), and matching checks it first. While Herdr keeps running, that identifies every pane exactly. It isn't verified yet whether herdr-core keeps terminal addresses across a stop and start. In case an address is ever given to a different terminal, a terminal match also needs the open terminal's starting folder to equal the pane's backed-up starting folder (`startFolder`, else `folder`), which is always true of the same terminal. Without a terminal match, matching falls back to name, folder and order. The format stays version 1.

> [!NOTE]
> **The snapshot code moves into its own small script,** `hc-claude-snapshot.ps1`, which both the hook and the profile step load. The hook can't load the backup script, because that would run the resume step. The installer copies it with the other three.

> [!NOTE]
> **Placement is best effort.** A restored pane goes beside its nearest neighbor from the backup that's already in the tab, split the same way: right in a row, down in a column. If that neighbor came after it in the backup, the two are swapped so the order matches. With no neighbor in the same row or column, it goes at the right of the tab's last pane. Pane sizes can't be restored: Herdr doesn't record them anywhere a backup can read, so new panes take Herdr's default size.

> [!NOTE]
> **Still not possible, so the fallback applies:** screen contents and scrollback, and programs other than Claude that ran in a pane (Herdr knows only the pane's shell). These panes come back as shells in their folder. Remote sessions are unchanged and stay with the planned remote-machine spec.

> [!NOTE]
> **Pane names are kept.** You name a pane by right-clicking it and choosing Rename. Herdr stores the name in the layout document, as the pane's `title`, so every snapshot can save it, whether or not the window is open.
> - A restored pane gets its name back. A matched open pane with no name gets the backup's name. A matched pane with a different name keeps the name it has.
> - A name is also the strongest clue for matching a shape pane, ahead of its folder.
> - Backups gain an optional `name` on each pane. The format stays version 1, since older backups without names still read the same way.

## Open Questions

None at this time.

## Proposed Changes

### Snapshots

#### [NEW] `hc-claude-snapshot.ps1`
- [x] **TASK-1:** Move the hook's snapshot code here, with no side effects when loaded, so both the hook and the profile step can use it.
  - `Get-HcSnapshotMinutes -ConfigPath -Log` is the hook's current `Get-SnapshotMinutes`: default 5, a bad value logged and replaced by 5.
  - `Start-HcAutoSnapshot -ScriptRoot -BackupDir -Log` keeps today's checks: off at 0, backup script missing, newest `auto-*.json` younger than `snapshotMinutes`.
  - It then claims `<BackupDir>/.snapshot.lock` with `FileMode.CreateNew`. If the lock exists and is less than 2 minutes old, it returns without starting anything. An older lock is stale: it's removed and claimed once more.
  - It starts `hc-claude-backup.ps1 -Export -Auto -BackupDir <dir>` hidden, without waiting, and returns `$true` if it started one.
  - `-Log` is a scriptblock, so each caller logs its own way: the hook to `hook.log`, the profile step nowhere.

#### [MODIFY] `hc-claude-backup.ps1`
- [x] **TASK-2:** In `Invoke-HcClaudeBackupExport -Auto`, remove `.snapshot.lock` in a `finally` block once the snapshot is done, whether it was written, skipped or failed.

#### [MODIFY] `hc-claude-session.ps1`
- [x] **TASK-3:** Load `hc-claude-snapshot.ps1` from beside the hook, and replace `Start-AutoSnapshot` and `Get-SnapshotMinutes` with `Start-HcAutoSnapshot`.
  - Start a snapshot after labeling on `SessionStart`, as now.
  - Also start one after clearing the labels on a deliberate `SessionEnd` (`prompt_input_exit`, `logout`). No other end reason starts one.
  - If the helper script is missing, log it and carry on. The hook still exits 0 with no output.

#### [MODIFY] `hc-claude-resume.ps1`
- [x] **TASK-4:** In `Invoke-HcClaudeResume`, start a snapshot for every pane shell, before acting on the decision (a resume blocks the shell until Claude exits).
  - Only in Herdr panes, which the existing `HC_TERMINAL_ID` check ensures, and never when `CLAUDECODE` is set.
  - Load `hc-claude-snapshot.ps1` from `$PSScriptRoot`, and skip quietly if it's missing.
  - It prints nothing. Any error is swallowed, so the shell is never affected.

### Fresh Claude for a pane with nothing to resume

#### [MODIFY] `hc-claude-resume.ps1`
- [x] **TASK-5:** In `Get-HcClaudeResumeDecision`, when no transcript is found, return a decision with `Fresh = $true` instead of `clear`.
  - Use the `resume` action in `all` mode and `ask` in `ask` mode, with `Cwd` = `claude.cwd`.
  - If `claude.cwd` is empty or doesn't exist, still `clear`, with the reason.
  - Add `Fresh = $false` to every other decision.
- [x] **TASK-6:** Act on `Fresh` in `Read-HcClaudeResumeAnswer` and `Invoke-HcClaudeResume`.
  - **Prompt:** `Start a new Claude session in <folder>? (session <8 chars> had no conversation to resume) [Y/n]`.
  - **Yes, or `all` mode:** print `Starting a new Claude session in <folder> (herdr-core recovery, resume mode: <mode>); session <8 chars> had no conversation to resume.`, then `Set-Location` and run `claude` with no `--resume`. The new session's `SessionStart` relabels the pane.
  - **No:** clear the record and print that a shell was left.
  - **Nobody to answer:** keep the record, as now.
  - Update the dry run (`scratch/dry_run_resume.ps1`) to show `new session` for these panes.

#### [MODIFY] `hc-claude-backup.ps1`
- [x] **TASK-7:** Add a pane action kind `new` for a local session whose transcript is missing (today: `shell` with "transcript not found").
  - In `Get-HcPaneAction`, the folder is `sessionFolder` if it exists, else the pane's folder, and the note is "no conversation to resume; starting a new session".
  - In `Initialize-HcPane`, send `Set-Location -LiteralPath '<folder>'; <ClaudeCommand>`.
  - In `Format-HcPaneAction`, print `new Claude session in <folder> (session <8 chars> had no conversation to resume)`.
  - In the import summary, count these separately from resumes.

### Matching panes in open tabs

#### [MODIFY] `hc-claude-backup.ps1`
- [x] **TASK-8:** Replace the session-only fill in `Get-HcClaudeImportPlan` with per-pane matching, in a new function: `Get-HcTabRestorePlan -BackupTab -OpenTab -Live -Present -Machine -ProjectsRoot`.
  - **Open panes** are the open tab's blocks: the pane id, its `title`, its terminal, and from `-Live` its `cwd` and `claude.session`.
  - **Content panes** are backup panes with a session that has a transcript, or any session on a remote Space.
    - A content pane whose session is present claims the open pane that carries it.
    - A content pane whose session is missing is restored, with the action from `Get-HcPaneAction`.
  - **Shape panes** are backup panes with no session, or with a local session that has no transcript.
    - They're matched to unclaimed open panes: first by terminal (TASK-17), then by name (a non-empty backup `name` equal to the open pane's `title`), then by folder (`Test-HcSameFolder` of the backup `folder` against the open pane's `cwd`), then the rest by order in the tree.
    - A shape pane left unmatched is restored: `shell` or `new`.
  - **Output:** the panes to restore, in backup tree order. Each records its action and an anchor:
    - `Anchor`: the open pane id, or the index of an earlier restored pane;
    - `Direction`: `right` or `down`;
    - `Before`: `$true` when the anchor came after it in the backup.

    The anchor is the nearest sibling in the same `row` or `column` that is a single pane and is already matched or restored. Preceding siblings are tried first, then following ones. Without one, the anchor is the tab's last open pane, going `right`.
  - A tab matched to an open tab (by TASK-18's rules) uses this. A tab with no match is still created whole.
  - `Fills` entries change from `{OpenTab, Panes}` to `{OpenTab, Restore}`. `Format-HcClaudeImportPlan` lists each restored pane with where it goes, e.g. `shell in <folder>, right of <neighbor's folder>`.
- [x] **TASK-17:** Match shape panes by terminal first.
  - In `ConvertTo-HcBackupNode`, write each pane's terminal address as `terminal`. Remove "terminal addresses are not kept" from its help.
  - In `Get-HcTabRestorePlan`, before the name rule, match a shape pane to the unclaimed open pane whose terminal equals its `terminal` and whose `cwd` is the pane's backed-up `folder` (a terminal's starting folder never changes, so this only rules out a reused address). Content panes are unchanged: a missing session still gets a new pane.
  - Keep `terminal` in `Get-HcBackupFingerprint`, so when panes get new addresses (for example after a herdr-core restart, if it assigns new ones), the next snapshot records them and a stale address can't match a different pane.
- [x] **TASK-18:** Match open tabs by their terminals first, in `Get-HcClaudeImportPlan`, replacing today's name-then-position-then-session order.
  - Pass 1, for each backed-up tab in order, takes the first rule that finds an open tab no earlier tab has claimed:
    1. **Terminal:** an open tab holding the terminal of one of the tab's panes, where that live terminal's `cwd` equals the pane's `startFolder` (else `folder`), the same check as TASK-17.
    2. **Name:** a non-empty tab name equal to the open tab's name.
    3. **Running session:** an open tab holding a terminal that carries one of the tab's present sessions, as today.
  - Pass 2, for each tab still unmatched: the open tab at the same position, if it has no name and is unclaimed, as today.
  - A tab unmatched after both passes is created whole, and `Order` keeps the backup's tab order, so TASK-10 moves it to its place.
  - Tests (`scratch/test_hc_claude_backup.ps1`):
    - Synthetic: two unnamed tabs, the second with three shells. With the first tab and the second tab's middle pane closed, the plan creates the first tab and adds only the middle pane to the open tab.
    - Synthetic: position never takes an open tab that a later backed-up tab matches by terminal, and two backed-up tabs with the same name don't both match one open tab.
    - Synthetic: a backup without `terminal` fields still matches by name, session and position, as before.
    - Live (section 6b): the throwaway Space's tabs are left unnamed, so the import has to match them by terminal; tab order is checked by terminals instead of names.

#### [MODIFY] `hc-claude-backup.ps1` (current folders)
- [x] **TASK-19:** Record each pane's current folder, and match on it.
  - In `ConvertTo-HcBackupNode`, set the pane's `folder` to the terminal record's `foreground.cwd` when it's non-empty, otherwise `cwd`, as now. When `foreground.cwd` is used and differs from `cwd` (`Test-HcSameFolder`), also write `startFolder` = `cwd`, right after `folder`. A pane whose two folders agree gets no `startFolder`, so its shape doesn't change.
  - A Claude pane's session folders are unchanged: `sessionFolder` still comes from the transcript or the `claude.cwd` label.
  - In `Get-HcTabRestorePlan`, open panes also carry their current folder (`foreground.cwd`, else `cwd`):
    - The terminal rule (TASK-17) compares the open terminal's `cwd` against the pane's `startFolder`, else its `folder`.
    - The folder rule compares the backed-up `folder` against the open pane's current folder.
    - The placement line's neighbor folder is the neighbor's current folder.
  - Panes created by an import still start in Herdr's default folder and are sent to their folder with `Set-Location`. Since the next snapshot reads `foreground.cwd`, it now records that folder, not the default one.
  - Tests (`scratch/test_hc_claude_backup.ps1`):
    - Synthetic: a record whose `foreground.cwd` differs gives that `folder` and a `startFolder`; one where they agree, or with no `foreground`, gives no `startFolder`.
    - Synthetic: the terminal rule uses `startFolder`; a pane that moved after the backup still matches its terminal; the folder rule uses the open pane's current folder.
    - Live: in the throwaway Space, a pane whose shell ran `Set-Location` is exported with that folder and the starting one as `startFolder`.
- [x] **TASK-9:** Place restored panes in `Import-HcClaudeBackup`.
  - Split each anchor with `pane.split --direction <d> --pane <anchor>`.
  - When `Before` is set, run `pane.swap --pane <new> --target <anchor>`, so the new pane sits before its neighbor.
  - A failed swap is reported in the summary and the import carries on, since the pane exists either way.
  - Re-check running sessions just before starting each Space's panes, as now. A session started meanwhile turns its pane into a shell.

### Tab order

#### [MODIFY] `hc-claude-backup.ps1`
- [x] **TASK-10:** After a fill creates tabs in an open Space, move each one to its place with `tab.move --id <tab> --index <n>`.
  - `<n>` is one more than the number of tabs before it in the backup that are open or were just restored.
  - Look up the new tab's id with `herdr-app ls`, via the tab holding its first terminal.
  - Open tabs that aren't in the backup keep their place.
  - A failed move is reported in the summary, and the tab stays last.

### Pane names

#### [MODIFY] `hc-claude-backup.ps1`
- [x] **TASK-11:** Save pane names.
  - In `ConvertTo-HcBackupNode`, write a block's non-empty `title` as the pane's `name`.
  - Leave `name` out when the pane has none, so a backup without names keeps today's shape.
  - Names count in `Get-HcBackupFingerprint`, so renaming a pane makes the next automatic snapshot a change.
- [x] **TASK-12:** Restore pane names.
  - After a pane is created, whether in a new Space, a new tab or a fill, run `pane.rename --pane <id> --name <name>` if the backup pane has a name.
  - For a matched open pane with an empty `title`, set the backup's name. A pane that already has a different name is left alone.
  - The plan lines show names, e.g. `shell 'logs' in <folder>`.
  - A failed rename is reported in the summary, and the import carries on.

### Installer

#### [MODIFY] `install.ps1`
- [x] **TASK-13:** Copy `hc-claude-snapshot.ps1` with the other scripts, and add it to the help text's list.

### Tests

#### [MODIFY] `scratch/test_hc_claude_backup.ps1`
- [x] **TASK-14:** Add the cases under Verification Plan, and update the fill checks that change meaning.

#### [MODIFY] `scratch/test_hc_claude_resume.ps1`
- [x] **TASK-15:** Add the fresh-Claude decision and prompt cases, and the profile step's snapshot trigger.

### Docs

#### [MODIFY] `README.md`
- [x] **TASK-16:** Update "Backup and restore", "What gets resumed" and "Resume modes":
  - how panes in open tabs are matched and placed, and that sizes aren't kept;
  - the fresh-Claude fallback and its prompt;
  - tab order and pane names, with how to name a pane (right-click it, then Rename);
  - the new snapshot triggers, and why a herdr-core stop doesn't trigger one;
  - the new script in the install list.

  Also update the help headers of the changed scripts.
- [x] **TASK-20:** Update `README.md`, the help headers and the walkthrough for revision 2:
  - "Backup and restore": tabs are matched by their terminals first, and panes are restored to the folder their shell was in, not the one it started in;
  - `hc-claude-backup.ps1`'s help: the same, plus `startFolder`;
  - `walkthrough.md`: the revision's tasks, the `-SearchPath` fix (`ca548bb`), the manual steps already run and their results, and the starting-folder follow-up removed.

## Verification Plan

### Automated Tests
`scratch/test_hc_claude_backup.ps1` and `scratch/test_hc_claude_resume.ps1`, run with `pwsh -NoProfile -File`. They use synthetic layouts, labels and transcripts, temp folders, and at most one throwaway Space, created with `--focus false` and always closed afterwards.

1. **Snapshot helper.**
   - With no snapshot yet, it starts one and claims the lock.
   - A second call while the lock is fresh starts nothing, and neither does a call while the newest snapshot is recent.
   - A lock older than 2 minutes is replaced.
   - With `snapshotMinutes` 0, it never starts one.
   - The export removes the lock when it's done, including when it fails.
2. **Hook triggers.**
   - `SessionStart` starts a snapshot, as now.
   - `SessionEnd` with `prompt_input_exit` starts one; `SessionEnd` with `other` doesn't.
   - The hook still exits 0 with no output.
3. **Profile-step trigger.** The profile step in a throwaway terminal starts a snapshot. With `CLAUDECODE` set, it doesn't.
4. **Fresh-Claude decision.** For a recorded session with no transcript and an existing `claude.cwd`:
   - `all` gives `resume` with `Fresh`, and `ask` gives `ask` with `Fresh`.
   - With `claude.cwd` missing, it gives `clear`.
   - A session with a transcript is unchanged.
   - Live, in `all` mode, a stand-in `claude` runs with no `--resume`, in the folder.
5. **Pane matching** (`Get-HcTabRestorePlan`), with synthetic tabs:
   - **Today's case:** a backup pane with a blank session in folder A, and the tab's only open pane, a shell now in folder B. Nothing is restored.
   - A tab that lost one of three shells gets exactly one shell back, beside the right neighbor, in the right direction.
   - A missing session with a transcript is restored even when a shell sits in its folder.
   - A present session claims its own pane, wherever it is in the tab.
   - A restored pane whose neighbor came after it gets `Before`.
   - With no neighbor in its row or column, it goes right of the tab's last pane.
   - A blank-session pane that's restored gets `new`.
   - **Same folder:** a tab of three shells that all started in one folder, with the middle one closed, gets the middle one back, matched by terminal, between the other two.
   - A pane whose terminal is still open is matched to it ahead of name and folder, but not when that terminal's folder differs from the backed-up one. A backup without `terminal` fields still matches by name, folder and order.
6. **Placement** with a recording runner: the expected `pane.split` calls, and `pane.swap --target` for `Before`.
7. **Tab order** with a recording runner: a missing middle tab gets `tab.move` to index 2, and a missing first tab to index 1.
8. **Pane names.**
   - A block `title` becomes the backup pane's `name`. A block without one gets no `name`.
   - Each pane records its `terminal`, and a change of terminal changes the fingerprint.
   - Renaming a pane changes the fingerprint.
   - A shape pane is matched by name ahead of folder.
   - With a recording runner, restored panes get `pane.rename`. A matched pane with an empty title gets it too, and one with a different title doesn't.
9. **Live import into an open Space** (the throwaway Space, two tabs, one pane named):
   - Close the named pane of a three-pane tab, and close one whole tab, then import.
   - The pane comes back in the same tab with its name, and the tab comes back in its position.
   - A second import adds nothing.
   - The Space is closed afterwards, and its terminals are gone.
10. **Installer.** It copies `hc-claude-snapshot.ps1`, and uninstall removes it with the rest.
11. **Regression:** every existing check in both scripts still passes, with the fill checks updated to the new shape.
12. **Tab matching** (TASK-18): the cases listed under the task, synthetic and live. The live import of item 9 uses unnamed tabs.
13. **Current folders** (TASK-19): the cases listed under the task, synthetic and live.

### Manual Verification
1. **Reinstall.** Run `pwsh -NoProfile -File install.ps1`. `~/.claude/hooks/hc-claude-resume/` should now hold `hc-claude-snapshot.ps1`.
2. **New pane trigger.** Wait until the newest `auto-*.json` in `~/.hc-claude-resume/backups/` is more than 5 minutes old, then open a new tab. Within a few seconds, a new `auto-*.json` should appear, and it should include the new tab.
3. **Session end trigger.** In a pane, start `claude`, wait 5 minutes, then quit with `/exit`. `~/.claude/hooks/hc-claude-resume/hook.log` should show the `SessionEnd … cleared labels` line, followed by `snapshot started`.
4. **Restore a lost pane and tab.** In a throwaway Space with two tabs, split the first tab into three panes. Right-click the middle pane, choose Rename, and call it `middle`. Then take a manual backup:

   ```powershell
   pwsh -NoProfile -File ~/.claude/hooks/hc-claude-resume/hc-claude-backup.ps1 -Export -Path ~/.hc-claude-resume/backups/fidelity-test.json
   ```

   Close the middle pane and the first tab, then preview and run the import:

   ```powershell
   pwsh -NoProfile -File ~/.claude/hooks/hc-claude-resume/hc-claude-backup.ps1 -Import ~/.hc-claude-resume/backups/fidelity-test.json -WhatIf
   pwsh -NoProfile -File ~/.claude/hooks/hc-claude-resume/hc-claude-backup.ps1 -Import ~/.hc-claude-resume/backups/fidelity-test.json
   ```

   The first tab should come back as the first tab, with the pane named `middle` between the other two. Running the import again should change nothing. Leave the tabs unnamed: that's the case revision 2 fixes.
6. **Current folder** (revision 2). In a pane, `Set-Location` to another folder, then take a manual backup. That pane's `folder` in the file should be the new folder, with its starting folder as `startFolder`.
5. **Fresh Claude** (during the deferred stop/start test). In a pane, start `claude` and type nothing. Stop and start herdr-core. In `ask` mode, that pane should ask `Start a new Claude session in <folder>?`, and answering Enter should start a new Claude there.
