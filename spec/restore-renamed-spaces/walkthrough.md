# Walkthrough: Restore renamed Spaces

Backups now record each Space's and tab's id. A new `-Import -MatchRenamed` switch uses those ids, or, for older backups, the Space's live terminals and running sessions, to find a Space renamed or moved to another folder since the backup. It fills that Space instead of creating a second copy under the old name. Without the switch, matching is exactly as before, and the preview points out an open Space that looks like a renamed one.

## What Was Implemented

### 1. Backups record ids
- **`hc-claude-backup.ps1`, `ConvertTo-HcClaudeBackup`**: each Space and tab entry starts with `id`, copied from the layout document. Remote ids keep their machine prefix (`box/sp…`), as `ConvertTo-HcMachineLayout` makes them. A Space or tab without an id gets no `id` key. Pane and split ids are still left out, and the backup version stays 1. The id counts in the fingerprint, so the first automatic snapshot after updating is written even if nothing else changed.

### 2. Matching renamed Spaces
- **`Find-HcOpenSpace`** (new): looks only at open Spaces on the backed-up Space's machine that aren't already claimed, and tries each rule against all of them before the next:
  1. `id`: the same id.
  2. `terminals`: the open Space holds a terminal a backed-up pane recorded, and that terminal started in the pane's starting folder; or a backed-up session is running in one of its terminals.
  3. `name`: the same name and folder, as the default matches.
- **`Get-HcClaudeImportPlan -MatchRenamed`**: with the switch, it uses `Find-HcOpenSpace` and a `$claimed` table, so each open Space is matched once. Each entry gets `MatchedBy`. Without the switch, the match is the unchanged name, folder and machine filter. When that finds nothing, an `id` or `terminals` match from `Find-HcOpenSpace` is stored as `Hint`, for the preview only. `-All` skips matching either way.
- **`Get-HcOpenTabMatches -ById`**: a new first rule matches tabs by id. The plan passes it only with `-MatchRenamed`, so a renamed tab is filled with only its missing panes.

### 3. The preview
- **`Format-HcClaudeImportPlan`**: a matched Space whose name or folder differs reads `open as '<name>'`, `open in <folder>`, or `open as '<name>' in <folder>`. Without the switch, a `create` with a hint ends `(open as '<name>'? add -MatchRenamed to fill it instead)`. The import never renames or moves a Space; it keeps the user's new name and folder.

### 4. Command line and docs
- **`hc-claude-backup.ps1` parameters**: `-MatchRenamed` is passed through `Invoke-HcClaudeBackupImport` and `Import-HcClaudeBackup` to the plan, for the preview and the run. Without `-Import`, it's refused before anything is read or written. The comment-based help describes it, with an example. The fill already targets the matched Space by its id, and the re-read of running sessions before panes start reads the whole layout, so neither needed a change.
- **`README.md`**: the restore section describes `-MatchRenamed` with an example. The note from `263b847` now covers the default, the preview hint, and a Space that was closed. "What a backup holds" lists the ids.
- **`CHANGELOG.md`**: two entries under `[Unreleased]` › Added.

## Verification & Test Results

### Automated Tests
Ran `pwsh -NoProfile -File scratch/test_hc_claude_backup.ps1`: **All checks passed** (193). By plan item:

1. Live: `space.rename` keeps the Space's and tab's ids: **Passed**.
2. The export writes ids first on Spaces and tabs, local and remote (`box/sp3`, `box/tb3`), leaves them out when the layout has none, and keeps pane and split ids out. The id counts in the fingerprint: **Passed**.
3. Default: a renamed Space is still created, with the open one as a hint; no hint when nothing matches; renamed tabs aren't matched by id without the switch: **Passed**.
4. With the switch, a renamed Space is matched by id and filled, with only its missing tab added. The line reads `open as 'alpha-v2'`: **Passed**.
5. A moved Space reads `open in <folder>`, and one that's renamed and moved reads both. A match by name, with only case and a trailing slash differing, still reads just `open`: **Passed**.
6. Without ids, a Space is matched by a terminal that started in its pane's folder, and separately by a running session: **Passed**.
7. A terminal that started somewhere else, with no session, doesn't match, and gets no hint: **Passed**.
8. `A` renamed to `B` plus a new `A`: with the switch, the backup's `A` matches `B` by id; without it, it matches the new `A` by name: **Passed**.
9. With the switch, one open Space is matched to one backed-up Space only; the second is created: **Passed**.
10. The same id on another machine doesn't match: **Passed**.
11. With `-ById`, two renamed tabs in swapped order are matched by id; through the plan, a renamed tab is filled with only its missing pane: **Passed**.
12. `-All` with `-MatchRenamed` still creates every Space, with a running session as a shell: **Passed**.
13. Every existing check passes unchanged: **Passed**.
14. Live: a two-pane Space is backed up with its id, renamed with `space.rename`, and loses a pane. The preview without the switch shows `create` with the hint. With `-MatchRenamed`, it shows `open as '<new name>'` with one pane to add. The import adds the pane back, the Space keeps its new name, and a second preview finds nothing to do. The test Space and its terminals are gone afterwards: **Passed**.

Also: `-MatchRenamed` without `-Import` exits 1 with a message, and writes nothing: **Passed**.

### Regression Testing
- `pwsh -NoProfile -File scratch/test_hc_claude_resume.ps1`: **All checks passed** (90).

## Manual Verification

1. **Rename in the window.** In the Herdr window, make a throwaway Space with two panes, then take a manual backup:

   ```powershell
   pwsh -NoProfile -File ~/.claude/hooks/hc-claude-resume/hc-claude-backup.ps1 -Export -Path ~/.hc-claude-resume/backups/rename-test.json
   ```

   - Rename the Space in the window (not with `herdr-app`), and close one of its panes.
   - Preview: `... -Import ~/.hc-claude-resume/backups/rename-test.json -WhatIf`. The Space shows `create`, ending `(open as '<new name>'? add -MatchRenamed to fill it instead)`.
   - Preview again with `-WhatIf -MatchRenamed`. The Space shows `open as '<new name>'` with one pane to add, and no Space to create.
   - Run the import with `-MatchRenamed`. The pane comes back, and the Space keeps its new name.
   - A second preview with `-MatchRenamed` finds nothing to do.
2. **Reopen from recently closed** (for the record; no code depends on it). Close that throwaway Space, reopen it from Herdr's recently closed list, and preview the same backup with `-MatchRenamed`. Note whether it matched (`open …`) or would be created, and whether `hc ls` shows the same terminal addresses as before. Afterwards, close the Space and delete `rename-test.json`.

## Follow-ups
- Whether a Space reopened from Herdr's recently closed list keeps its id hasn't been checked (manual step 2). The README makes no claim about it.
- In a Space moved to another folder, a missing tab that `-MatchRenamed` recreates is opened with `tab.new --folder` set to the backed-up folder, as before. Its panes still change to their own recorded folders, so this only affects the tab's starting folder.
- None of this spec's commits are pushed yet.
