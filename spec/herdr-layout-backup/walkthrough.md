# Walkthrough: Herdr layout backup

`hc-claude-backup.ps1` saves the Herdr layout (Spaces, tabs, the panes' split tree, each pane's folder and Claude session) to a JSON file. The hook does this automatically every few minutes, and you can run it yourself. The script can also restore whatever is missing from such a file into the Herdr window. That makes it a fallback for when the automatic resume can't bring sessions back. The snapshot interval and retention are settings in `config.json`, which the installer now updates instead of overwriting.

## What Was Implemented

### 1. Backup script
- **`hc-claude-backup.ps1`** (new):
  - **`-Export`** reads the layout document from herdr-core (`doc.get` over `hc connect`, so the window doesn't need to be open) and `hc get` for each terminal. It writes a versioned backup, using a temp file and then a rename so a half-written file is never left behind.
    - A local session's folder comes from its transcript, so a session moved with `/cd` comes back in the right place.
    - A remote session's folder comes from `claude.cwd`.
    - Mod panes are dropped. No layout ids or terminal addresses are kept.
  - **`-Export -Auto`** is the automatic snapshot. It skips when `snapshotMinutes` is 0, or when the newest snapshot is more recent than that. A layout equal to the newest snapshot isn't written again; that snapshot's time is refreshed instead, so the hook doesn't keep restarting it.
    - After writing, it prunes `auto-*` files down to the newest `keepSnapshots` plus the last of each day for `keepDailySnapshots` days. Manual backups are never pruned.
  - **`-Import <file> [-WhatIf] [-All]`**:
    - **Plan.** `Get-HcClaudeImportPlan` decides `create`, `fill` or `skip` per Space.
      - A session counts as present when any live terminal carries it in its labels. That includes a recovered pane waiting at the `ask` prompt, so the import never races the automatic resume.
      - Tabs are matched by name, unnamed ones by position, then by holding a running session.
    - **Building.** The import creates Spaces and tabs with `--focus false`, and rebuilds the split tree with `pane.split`. A row splits right and a column splits down, and siblings are made before any is subdivided.
    - **Starting panes.** Each pane's command is typed into the pane's own shell with `hc send`, so the hook records the resumed session as usual: `Set-Location` and `claude --resume <id>` locally, `cd … && claude --resume` on a remote `bash`, `zsh` or `sh`.
    - **Re-check.** Running sessions are read again just before each Space's panes are started.
  - The settings reader and help header cover all of the above.

### 2. Hook
- **`hc-claude-session.ps1`**: after labeling a session, `Start-AutoSnapshot` starts `hc-claude-backup.ps1 -Export -Auto` in a hidden process, without waiting for it.
  - It first checks the newest `auto-*` file's time against `snapshotMinutes`, so most session starts don't start a process at all.
  - It reads `snapshotMinutes` itself, because loading the backup script would load the resume script, which would run the resume step in the hook's terminal.
  - Failures go to `hook.log` only. The hook still prints nothing and exits 0.

### 3. Installer
- **`install.ps1`**:
  - It copies the backup script.
  - It has three new flags, `-SnapshotMinutes`, `-KeepSnapshots` and `-KeepDailySnapshots`, each with a validated range.
  - **`config.json` is now updated, not overwritten.** A flag changes only its own key, and a rerun without flags writes nothing. A fresh install writes `ask` and the three defaults. A file that isn't a JSON object is saved as `config.json.bak-<time>` and replaced.
  - It prints the snapshot settings and the backups folder.
  - Uninstall leaves `~/.hc-claude-resume/` and says where the backups are.

### 4. Docs
- **`README.md`**: a new "Backup and restore" section, and a "Settings" table covering all four `config.json` keys, which replaces the old mode-only paragraph. The install, uninstall, troubleshooting and tests sections are updated.
- **`CHANGELOG.md`**: entries under Unreleased.

## Verification & Test Results

### Automated Tests
Ran `pwsh -NoProfile -File scratch/test_hc_claude_backup.ps1`: **63 checks, all passed.**
- **Conversion** (9 checks): names, folders, machine, row-holding-column tree, dropped mod block, missing terminal kept as a shell, the `/cd`-moved session's folder from its transcript, the remote session's `claude.cwd`, and no ids or addresses kept. **Passed.**
- **Settings** (4 checks): defaults with no warning, in-range values, bad values and bad JSON fall back with a warning. **Passed.**
- **Export and retention:**
  - A manual export writes its file, which reads back with no temp file left behind.
  - Automatic snapshots: the first is written; a snapshot within the interval is skipped; an unchanged layout writes nothing and restarts the clock; a changed one is written; `0` turns them off.
  - Pruning 30 synthetic snapshots keeps 13 plus an unrelated file. With `keepSnapshots` 3 and `keepDailySnapshots` 0, it keeps exactly 3.
  - **Passed.**
- **Import plan:** create, skip (ignoring folder case and trailing slash), fill with exactly the missing tab and session, a tab matched by a running session after a rename, `-All` never resuming a running session, a missing transcript becoming a shell with the reason, a remote resume, an unnamed Space and tab, and the `-WhatIf` lines. Files with another format, a newer version or invalid JSON are refused. **Passed.**
- **Splits:** a recording runner shows the `pane.split` sequence `right>p0, right>p1, down>p1`, with each backed-up pane getting its own terminal in order. **Passed.**
- **Remote shells:** with a stand-in `hc`, bash gets `cd '/srv/it'\''s' && claude --resume <id>`, and an unknown shell gets nothing sent. **Passed.**
- **Live import** into the window:
  - A throwaway Space comes back with both tabs and the split.
  - The stand-in Claude ran `--resume <id>` in the session's folder, and the plain pane's shell sits in its subfolder.
  - A second import skips the Space and changes nothing.
  - The Space is closed afterwards and its three terminals are gone.
  - **Passed.**
- **Hook:**
  - It starts a snapshot when none exists, with the right arguments, and exits 0 with no output.
  - It doesn't start one when one is recent.
  - With `snapshotMinutes: 1`, it starts one when the newest is 2 minutes old. With `0`, it never does.
  - **Passed.**
- **Installer:**
  - It copies the backup script, and a fresh install writes `ask` plus 5, 10 and 7.
  - `-SnapshotMinutes 15` changes only that key, and `-Mode all` keeps the snapshot settings.
  - A rerun without flags leaves the file untouched, including an extra key and its write time.
  - An out-of-range flag is refused.
  - An unparsable file is backed up and replaced with the defaults plus the flag.
  - Uninstall removes the install folder and leaves the backups (in a temp home).
  - **Passed.**

Problems found and fixed while testing:
- **`herdr-app` output.** `herdr-app.exe` is a GUI program. Called without piping its output, it returned nothing and panicked writing to a closed pipe. Its runner now pipes through `Out-String`, which makes PowerShell wait for it and keep its output.
- **A leftover test Space.** An early failing run left a throwaway Space open. It was closed by hand, and the test now ends with a sweep that closes any `hcb-test-*` Space.
- **Installer flags ignored.** Inside the install function, `$PSBoundParameters` held the function's own (empty) parameters, so the snapshot flags were ignored. The script's flags are now captured at the top.

Also checked against the real layout, read-only:
- A fresh export, then an import with `-WhatIf`, showed every open Space as `skip` with nothing to create or fill.
- The exported file was deleted afterwards.

### Regression Testing
- `scratch/test_hc_claude_resume.ps1`, re-run after the hook and installer changes: **76 checks, all passed.** Its installer checks, including mode handling and uninstall, still pass with the new merge behavior.
- `scratch/dry_run_resume.ps1` still runs cleanly.

## Manual Verification

1. **Reinstall.** Run `pwsh -NoProfile -File install.ps1`. It should keep your resume mode, say the snapshot settings are every 5 minutes, keep 10 and 7 days, and print the backups folder. `~/.claude/hooks/hc-claude-resume/` should now hold `hc-claude-backup.ps1`.
2. **Manual export.** Run `pwsh -NoProfile -File ~/.claude/hooks/hc-claude-resume/hc-claude-backup.ps1 -Export`. It should print the number of Spaces, panes and Claude sessions, and a `manual-*.json` path. Open the file and check that a few Spaces have the right tabs and sessions.
3. **Automatic snapshot.** Start or resume a Claude session in any pane. Within a few seconds, an `auto-*.json` file should appear in `~/.hc-claude-resume/backups/`.

   The hook's log is `~/.claude/hooks/hc-claude-resume/hook.log`. Show its last lines with:

   ```powershell
   Get-Content ~/.claude/hooks/hc-claude-resume/hook.log -Tail 10
   ```

   They should include a `snapshot started` line, and then a `[backup] snapshot written: auto-<date>-<time>.json` line.
4. **Preview.** Preview an import of the newest automatic snapshot:

   ```powershell
   $latest = Get-ChildItem ~/.hc-claude-resume/backups/auto-*.json | Sort-Object LastWriteTime | Select-Object -Last 1
   pwsh -NoProfile -File ~/.claude/hooks/hc-claude-resume/hc-claude-backup.ps1 -Import $latest.FullName -WhatIf
   ```

   It prints one line per Space, then `Nothing was changed (-WhatIf).` Every Space should end in `nothing to do`, with all its sessions running, for example `Space 'docs' in <folder>: open, 2 of 2 sessions running; nothing to do`. To preview another backup, such as the manual one from step 2, pass its path to `-Import` instead of `$latest.FullName`.
5. **Fill in one session.** First take a backup that still holds the session, to a file of its own:

   ```powershell
   pwsh -NoProfile -File ~/.claude/hooks/hc-claude-resume/hc-claude-backup.ps1 -Export -Path ~/.hc-claude-resume/backups/before-close.json
   ```

   Then, in a tab with more than one pane, close a pane whose Claude session you don't mind restarting. Use the backup you just made, not a newer snapshot: a snapshot taken after closing the pane no longer has its session. Preview the import, then run it:

   ```powershell
   pwsh -NoProfile -File ~/.claude/hooks/hc-claude-resume/hc-claude-backup.ps1 -Import ~/.hc-claude-resume/backups/before-close.json -WhatIf
   pwsh -NoProfile -File ~/.claude/hooks/hc-claude-resume/hc-claude-backup.ps1 -Import ~/.hc-claude-resume/backups/before-close.json
   ```

   The preview should show only that Space as `add 0 tab(s), resume 1 session(s) in open tabs`. After the import, the session should come back in a new pane on the right of the same tab, and nothing else should change. Delete `before-close.json` afterwards if you don't want to keep it; files not named `auto-*` are never pruned.
6. **During the stop/start test** (resume-modes walkthrough step 3, still to do), while recovered panes wait at the `ask` prompt, run the preview command from step 4. Those sessions should count as running, not missing.

## Follow-ups
- **Remote machines** (its own spec): a bash version of the hook installed on remote machines (`install.ps1 -Machine`), so remote sessions get labeled, backed up and resumed automatically. Until then, a remote session is only in a backup if something labeled it.
- **Out of scope by design:** pane sizes, pane names, screen contents, and backing up transcripts. A backup is only as good as the transcripts it points to.
