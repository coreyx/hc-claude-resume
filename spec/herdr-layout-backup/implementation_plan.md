---
status: approved
---

# Back up and restore Herdr Spaces, tabs and Claude sessions

Adds a backup file that records every Herdr Space, its tabs and panes, and the Claude session in each pane. An import fills in what's missing from the Herdr window: Spaces that are gone, tabs that are gone, and sessions no longer running anywhere. It's a fallback for when the automatic resume can't help, such as when herdr-core's own state is partly or wholly lost. Backups are made automatically as sessions start, and on demand.

**Related documents**
- [Investigation findings](../../investigations/claude-sessions-not-restored-after-core-restart/findings.md)
- [Resume modes](../claude-resume-modes/implementation_plan.md)

## User Review Required

> [!IMPORTANT]
> **The hook starts a background process.** On `SessionStart`, the hook now starts a hidden `pwsh` that writes a snapshot, at most once every `snapshotMinutes` (5 by default).
> - The hook itself still returns at once and prints nothing.
> - The snapshot reads the layout and every terminal's labels. It takes a few seconds and changes nothing.
>
> **Import creates real Spaces, tabs and terminals, and resumes real sessions.** By default it only fills in what's missing (see below), and `-WhatIf` shows what it would do without doing it.
>
> **A restore brings back every backed-up session that isn't running.** That includes sessions you ended on purpose since the backup, with `/exit` or by answering `n` at the `ask` prompt. Nothing keeps a list of ended sessions, because ending one may itself have been the accident.

> [!NOTE]
> **Filling in, and why it can't race the automatic resume.**
> - **Present:** a backed-up session counts as present when any live terminal carries its `claude.session` label. That holds from the moment herdr-core brings the terminal back:
>   - before its shell starts;
>   - while it waits at the `ask` prompt;
>   - after Claude is running.
>
>   So import never starts a second copy of a session that the automatic resume is handling.
> - **Missing:** anything else counts as missing.
> - **For each Space in the backup:**
>   - **No open Space with the same name and folder:** the whole Space is recreated, with its plain-shell panes and its sessions.
>   - **An open Space matches:**
>     - each backed-up tab with no open tab of the same name, and none of its sessions present, is recreated in that Space;
>     - each missing session from a tab that still exists is resumed in a new pane, split to the right of that tab's last pane;
>     - plain-shell panes aren't added to an open Space, because they hold nothing to restore.
> - **`-WhatIf`** prints, for each Space, something like `open: 3 of 4 sessions running; would add 1 tab, resume 1 session`.
> - **`-All`** recreates every Space in full, whether or not it's open. Use it to get a second copy on purpose.
>
> **Running the import twice is safe.** A resumed session gets its label again as soon as Claude starts, so the second run finds it present.
>
> **Where backups go:** `~/.hc-claude-resume/backups/`.
> - It's outside the install folder, so `install.ps1 -Uninstall` leaves it.
> - It's outside herdr-core's state folder, so a Herdr reinstall does too.
>
> **Retention:**
> - **Automatic snapshots** are named `auto-<time>.json`.
>   - A snapshot identical to the newest one, apart from its time, isn't written.
>   - The newest `keepSnapshots` are kept, plus the newest one from each of the last `keepDailySnapshots` days. That way a run of snapshots taken after a loss can't push out the last good one.
> - **Manual exports** are named `manual-<time>.json`, or whatever `-Path` says, and are never deleted.
>
> **Snapshot settings.** They live in the same `config.json` as the resume mode, in the install folder:
>
> | Key | Default | Meaning |
> |---|---|---|
> | `snapshotMinutes` | 5 | The least time between automatic snapshots. `0` turns them off; manual exports still work. |
> | `keepSnapshots` | 10 | How many of the newest automatic snapshots to keep. At least 1. |
> | `keepDailySnapshots` | 7 | For how many days to also keep each day's newest snapshot. `0` keeps none extra. |
>
> - **Setting them.** Use `install.ps1 -SnapshotMinutes <n> -KeepSnapshots <n> -KeepDailySnapshots <n>`, or edit the file. Like `-Mode`, a flag you leave out keeps its current value.
> - **Bad values.** A missing key, or one that isn't a whole number in range, uses its default. The export prints a warning, and the hook logs one to `hook.log`.
> - **Why a file, not an environment variable.** `setx` writes to the user environment in the registry, but only programs started afterwards see it. herdr-core passes its own environment from when it started to every terminal, and Claude and its hooks inherit it from there. So a `setx` change can't reach them until herdr-core is started again from a fresh environment, such as after signing out and back in. The file is read every time, so a change applies at the next session start. For the same reason there's no environment switch for snapshots: `snapshotMinutes: 0` turns them off.
> - **The installer must keep the other keys.** Today it writes `config.json` as `{ "mode": … }` only, which would erase the snapshot settings. It changes to read the file, update only the keys given, and write it back.
>
> **The backup holds local folder paths and session ids.** It stays on this machine, and nothing writes it into the repo.
>
> **Where the layout comes from:** herdr-core's `herdr-app` layout document, read with `hc connect` (`doc.get`). That works even when the Herdr window is closed.
> - Each terminal's folder and `claude.*` labels come from `hc get`.
> - The session folder of a local session comes from the transcript, using the same rule as resume.
>
> **How a local pane is rebuilt.** Import creates each pane as Herdr's normal shell, then sends it `Set-Location -LiteralPath '<folder>'` and, for a session, `claude --resume <id>`.
> - A probe showed that `herdr-app do … --argv` runs the program inside the pane's shell. A `pwsh -Command` wrapper would be a nested shell, and the hook ignores a Claude started there.
> - Sending the command instead runs Claude in the pane's own shell, so the hook records the restored session as usual.
>
> **Splits:** `pane.split` has no folder option, which the `Set-Location` covers. A `row` splits right and a `column` splits down. Panes come back evenly sized.
>
> **Remote Spaces** (with a `machine`) are recreated with `--machine` and their folder.
> - A remote pane's session is stored when its terminal carries `claude.session`. Its folder is `claude.cwd`, because the transcript is on the other machine.
> - Import resumes it with `cd '<folder>' && claude --resume <id>`, when the new terminal's shell is `bash`, `zsh` or `sh`. Otherwise the pane gets the layout only, and the import says so.
> - Nothing records remote sessions yet: that needs a hook on the remote machine, which is a follow-up spec. Until then, remote panes come back as shells.
>
> **Import needs the Herdr window open.** `herdr-app do` talks to the window. Without it, import stops with a one-line message.
>
> **Out of scope:**
> - pane sizes, settled tabs, pane names and the Space's position;
> - Claude's own transcripts;
> - writing the layout document directly;
> - recording sessions on remote machines.

## Open Questions

None at this time. The questions from scoping are settled:
1. Backups are made automatically and on demand.
2. Import fills in what's missing in open Spaces. `-All` restores everything.
3. Backups live in `~/.hc-claude-resume/backups/`.
4. Remote Spaces are recreated with `--machine`. Remote sessions are stored and resumed when their labels exist, and recording them is a follow-up spec.

## Proposed Changes

### Backup script

#### [NEW] `hc-claude-backup.ps1`
It runs as its own process:

```
pwsh -NoProfile -File hc-claude-backup.ps1 -Export [-Path <file>] [-Auto]
pwsh -NoProfile -File hc-claude-backup.ps1 -Import <file> [-WhatIf] [-All]
```

It blanks `HC_TERMINAL_ID` in its own process, then dot-sources `hc-claude-resume.ps1` from its own folder to reuse `Find-HcClaudeTranscript` and `Get-HcClaudeSessionFolder`.

- [x] **TASK-1:** Add `Get-HcLayoutDocument` and `ConvertTo-HcClaudeBackup`.
  - `Get-HcLayoutDocument` pipes one `doc.get {name: "herdr-app"}` JSON-RPC request into `hc connect` and returns `result.value`.
  - `ConvertTo-HcClaudeBackup -Layout <doc> -Terminals <hashtable of address → hc get record> -ProjectsRoot <dir>` returns:
    `{ format: "hc-claude-backup", version: 1, created: <ISO time>, spaces: [ { name, folder, machine, tabs: [ { name, root } ] } ] }`
  - `root` mirrors the layout tree. Container nodes keep `type` and `children`. Each `block` node becomes a pane: `{ folder, session, sessionFolder }`.
  - `folder` is the terminal's `cwd`.
  - `session` is `claude.session`. For a local session, `sessionFolder` comes from the transcript, falling back to `claude.cwd`. A remote session uses `claude.cwd`.
  - A terminal that no longer exists keeps the Space's folder and no session.
  - Layout ids and terminal addresses aren't kept, because they mean nothing after a restore.
- [x] **TASK-2:** Add `Get-HcClaudeBackupSettings` and `Export-HcClaudeBackup [-Path <file>] [-Auto]`.
  - **`Get-HcClaudeBackupSettings -ConfigPath <file>`** returns `SnapshotMinutes`, `KeepSnapshots` and `KeepDailySnapshots`, plus a `Warnings` list.
    - The config path is `config.json` beside the script.
    - The ranges are: `snapshotMinutes` 0 to 1440, `keepSnapshots` 1 to 1000, `keepDailySnapshots` 0 to 365.
    - A missing file or key gives the default with no warning. Bad JSON, a value that isn't a whole number, or one out of range gives the default with a warning.
  - **`Export-HcClaudeBackup`** writes the backup as UTF-8 JSON to `-Path`, or by default to `~/.hc-claude-resume/backups/manual-<yyyyMMdd-HHmmss>.json`. It prints the path, the number of Spaces, panes and sessions, and any settings warnings.
  - It writes to a temp file and renames it, so a backup is never left half-written.
  - **With `-Auto`**, it writes `auto-<yyyyMMdd-HHmmss>.json`, with these rules:
    - It does nothing if `snapshotMinutes` is 0, or if the newest `auto-*` file is younger than `snapshotMinutes`.
    - It does nothing if the new backup equals the newest one apart from `created`.
    - Afterwards, it deletes every `auto-*` file that is neither among the newest `keepSnapshots` nor the newest of its day within the last `keepDailySnapshots` days.

### Import

- [x] **TASK-3:** Add `Get-HcClaudeImportPlan -Backup <obj> -Open <layout doc> -Live <hashtable of address → hc get record> [-All]`.
  - A session is **present** if any live terminal's `claude.session` equals it, and **missing** otherwise.
  - It returns one entry per Space:
    - **`create`:** no open Space has the same name and folder, or `-All` is set. It lists every tab and pane.
    - **`fill`:** an open Space matches. It lists the tabs to add and the sessions to resume into existing tabs. A tab is matched by name. Unnamed tabs match by position.
    - **`skip`:** an open Space matches and nothing is missing.
  - Each Space entry carries its counts: sessions present and missing. Each pane carries its action:
    - `resume <id> in <folder>`;
    - `shell in <folder>`, with "transcript not found" when a local session can't be resumed;
    - `remote shell`.
  - `-WhatIf` prints this plan and stops. Running without `-WhatIf` prints the same plan, then carries it out.
- [x] **TASK-4:** Add `Import-HcClaudeBackup -Path <file> [-All] [-WhatIf] [-ClaudeCommand 'claude']`.
  - **Checks first.** It rejects a file whose `format` or `version` it doesn't know. If `herdr-app` can't reach the window, it stops with "Open Herdr, then run the import again."
  - **Reading what's open.** It reads the layout with `Get-HcLayoutDocument` and the live terminals with `hc ls` and `hc get`. Then it builds the plan.
  - **`create`:**
    1. Run `herdr-app do space.new --folder <folder> [--name <name>] [--tab <first tab name>] [--machine <machine>] --focus false`. A `--name` or `--tab` is passed only when the backup's name isn't empty, so unnamed ones stay unnamed.
    2. Create each later tab with `herdr-app do tab.new --space <id> --folder <folder> [--name <name>] --focus false`.
    3. Look up each new tab's first pane with `herdr-app ls`, because `space.new` returns only the terminal.
  - **`fill`:**
    - Add each missing tab with `tab.new --space <open space id> --focus false`.
    - Add each missing session with `herdr-app do pane.split --pane <the tab's last pane> --direction right`.
  - **Splits.** Walking a tab's tree in order, the first pane of a container takes the existing pane. Each later child is made with `pane.split --pane <previous child's first pane>`, with `--direction right` for a `row` and `down` for a `column`. An unknown container type splits right, with a warning.
  - **Each new pane.** It waits for the shell's prompt (`hc wait <t> --output '$ '` or `'PS '`, up to 15 s), then:
    - **Local:** sends `Set-Location -LiteralPath '<folder>'`, or for a session whose transcript still exists, `Set-Location -LiteralPath '<sessionFolder>'; <ClaudeCommand> --resume <id>`.
    - **Remote,** when the new terminal's shell (from `hc get`'s `argv`) is `bash`, `zsh` or `sh`: sends `cd '<folder>'`, or `cd '<sessionFolder>' && <ClaudeCommand> --resume <id>`.
    - `-ClaudeCommand` lets tests use a stand-in.
  - **Just before resuming each session,** it checks again that no live terminal carries it, so an automatic resume that finished meanwhile wins.
  - **Summary.** It prints the Spaces created, filled and skipped, and the sessions resumed and not resumed, with reasons.

### Hook

#### [MODIFY] `hc-claude-session.ps1`
- [x] **TASK-5:** After a successful `SessionStart` label, start an automatic snapshot.
  - It reads `snapshotMinutes` from `config.json` beside the hook. The hook can't load the resume script, which would run the resume step, so it has its own small reader. A missing or bad value means 5, with a line in `hook.log` for a bad one.
  - It runs only when `snapshotMinutes` isn't 0, `hc-claude-backup.ps1` sits beside the hook, and the newest `auto-*` backup is missing or at least `snapshotMinutes` old. Checking the file time keeps the common case from starting a process.
  - It runs `Start-Process pwsh -WindowStyle Hidden -ArgumentList '-NoProfile', '-File', <backup script>, '-Export', '-Auto'` without waiting.
  - Errors are logged to `hook.log` only. The hook still exits 0 and prints nothing.

### Installer

#### [MODIFY] `install.ps1`
- [x] **TASK-6:** Copy `hc-claude-backup.ps1` and add the snapshot settings.
  - Copy `hc-claude-backup.ps1` with the other two scripts.
  - Add `-SnapshotMinutes`, `-KeepSnapshots` and `-KeepDailySnapshots`, with `ValidateRange` matching TASK-2's ranges.
  - **`config.json` changes from overwrite to update.** The installer reads the existing file, sets only the keys whose flags are given, and writes the result back. A fresh install writes `mode: "ask"` and the three defaults. A rerun without flags changes nothing. A file it can't parse is backed up to `config.json.bak-<time>` and replaced with the defaults plus the flags given, with a message saying so.
  - Print the settings in effect, as it does the mode now.
  - Uninstall removes the script with the install folder, leaves `~/.hc-claude-resume/`, and says where the backups are.
  - Update the help.

### Tests

#### [NEW] `scratch/test_hc_claude_backup.ps1`
- [x] **TASK-7:** Add the cases under Verification Plan.

### Docs

#### [MODIFY] `README.md`
- [ ] **TASK-8:** Add a "Backup and restore" section.
  - Cover when snapshots are made and kept, where they are, manual export, and import with `-WhatIf` and `-All`.
  - Include the three snapshot settings, with their defaults and installer flags. Turn the resume-modes `config.json` paragraph into one settings table covering all four keys.
  - Explain filling in, and that a restore brings back sessions ended since the backup.
  - Say what's restored and what isn't, that remote sessions need the follow-up, and that the window must be open.
  - Add the file to the install list.

## Verification Plan

### Automated Tests
`scratch/test_hc_claude_backup.ps1`, run with `pwsh -NoProfile -File scratch/test_hc_claude_backup.ps1`. It uses synthetic layouts, labels and transcripts, plus at most one throwaway Space created with `--focus false` and always closed afterwards.

1. **Conversion.** A synthetic layout with:
   - two Spaces, one unnamed;
   - a tab with a `row` holding a `column`;
   - a remote Space with a labeled pane;
   - a missing terminal;
   - a session whose transcript moved with `/cd`.

   The backup has the right names, folders, machine, tree and sessions. The moved session gets the transcript's folder, and the remote one gets `claude.cwd`. No layout id or terminal address is kept.
2. **Settings.**
   - A missing file gives 5, 10 and 7 with no warning.
   - Each key set in range is read back.
   - A value that isn't a whole number, is out of range, or comes from bad JSON gives the default with a warning.
3. **Export and retention,** in a temp backups folder:
   - A manual export writes `manual-*.json`.
   - `-Auto` skips when `snapshotMinutes` is 0, skips within `snapshotMinutes`, and skips a backup equal to the newest.
   - Pruning, with files with synthetic dates, keeps the newest 10 plus one per day for 7 days by default. With `keepSnapshots: 3` and `keepDailySnapshots: 0`, it keeps exactly 3.
4. **Import plan.**
   - A missing Space is `create`.
   - An open Space with everything present is `skip`.
   - An open Space with one missing tab and one missing session is `fill`, with exactly those two.
   - A session carried by a live terminal, such as one waiting at the `ask` prompt, is present and never resumed.
   - `-All` turns an open Space's `skip` into `create`.
   - A session with no transcript becomes a shell, with the reason.
   - A remote pane with a session is `resume` in bash, and one on an unknown shell is `remote shell`.
   - A file with an unknown `format` or `version` is refused.
5. **Splits.** A `row` of three panes, then a `column` of two inside the second, gives the expected `pane.split` sequence. The command runner is replaced with one that records calls.
6. **Live import** into the window with `--focus false`, using a backup with one Space: two tabs, one split, one stand-in session.
   - `herdr-app ls` shows the Space, tabs and panes.
   - The stand-in runs `--resume <id>` in the session folder.
   - The plain pane's shell sits in its folder.
   - A second import of the same file finds everything present and changes nothing.
   - The Space is closed afterwards, and its terminals are gone.
7. **Hook.**
   - `SessionStart` starts a snapshot when none is recent, and doesn't when one is.
   - With `snapshotMinutes: 0`, it never starts one. With `snapshotMinutes: 1`, it starts one when the newest is 2 minutes old.
   - The hook still exits 0 with no output.
8. **Installer.**
   - The backup script is copied.
   - A fresh install writes `ask` and the three defaults.
   - `-SnapshotMinutes 15` changes only that key: the mode and the other settings are kept.
   - `-Mode all` keeps the snapshot settings.
   - A rerun without flags changes nothing.
   - An unparsable file is backed up and replaced.
   - Uninstall leaves `~/.hc-claude-resume/`. A temp home stands in for the real one.

Also re-run `scratch/test_hc_claude_resume.ps1`, since the hook and installer change.

### Manual Verification
1. **Reinstall.** Run `pwsh -NoProfile -File install.ps1`. It should keep your resume mode and report the snapshot settings as 5, 10 and 7.
2. **Manual export.** Run `pwsh -NoProfile -File ~/.claude/hooks/hc-claude-resume/hc-claude-backup.ps1 -Export`. It should report your Spaces, panes and sessions. Open the file and check a few Spaces.
3. **Automatic snapshot.** Start a Claude session in any pane. Within a few seconds, an `auto-*.json` should appear in `~/.hc-claude-resume/backups/`.
4. **Preview.** Run the import with `-WhatIf` against that file. Every Space should show `skip` with all its sessions present.
5. **Fill in one session.** In a tab with more than one pane, close a pane whose Claude session you don't mind restarting. Closing it ends its terminal, so its labels go with it, and it isn't a deliberate exit. Run the import. That session should come back in a new pane in the same tab, and nothing else should change.
6. **During the stop/start test** (resume-modes manual step 3), with panes still waiting at the `ask` prompt, run the import with `-WhatIf`. Those sessions should show as present.
