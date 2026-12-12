---
status: approved
---

# Restore renamed Spaces: match open Spaces by id and by their terminals

With a new switch, `-MatchRenamed`, an import recognizes a Space that was renamed, or moved to another folder, since the backup, and fills it instead of creating a second copy under the old name. With the switch, an open Space is matched by id first, then, for backups without ids, by the backed-up Space's live terminals and running sessions, and only then by name, folder and machine. Without it, Spaces are matched by name, folder and machine only, as today. Backups record each Space's and tab's id either way.

**Related documents**
- [Herdr layout backup](../herdr-layout-backup/implementation_plan.md)
- [Herdr restore fidelity walkthrough](../herdr-restore-fidelity/walkthrough.md)

## User Review Required

> [!IMPORTANT]
> **The new matching is opt-in.** Without `-MatchRenamed`, an import matches Spaces and tabs exactly as it does today, so a renamed Space is still created again under its old name. With `-MatchRenamed`, an import can fill a Space whose name or folder differs from the backup, when its id or its live terminals show it's the same Space. A fill only adds what's missing, as it does today. Nothing is renamed, moved or closed: the Space keeps the name and folder you gave it, the same way a renamed pane keeps its name.

> [!NOTE]
> **Without the switch, the preview points at it.** When a Space would be created, but an open Space matches it by id or terminals, the preview adds a hint: `(open as '<new name>'? add -MatchRenamed to fill it instead)`. The hint changes nothing.

> [!NOTE]
> **Backups gain `id` fields** on each Space and tab. The version stays 1, since the fields are optional and backups without them import as before. Because the ids are part of the snapshot fingerprint, the first automatic snapshot after updating counts as a change and is written even if nothing else changed.

> [!NOTE]
> **Unchanged:** `-All` still creates every Space, with or without `-MatchRenamed`. A Space that was closed, or lost with the layout, has no open Space with its id or terminals, so it's still created.

## Open Questions

- **Does a rename keep a Space's id?** The Sandbox test showed ids kept across a herdr-core restart, but a rename wasn't tried. TASK-1 checks it in a throwaway Space before anything relies on it. If the id changes, the id match can't help with renames, and the plan needs revising to rely on the terminal match alone.
- **Does reopening a Space from Herdr's recently closed list keep its id or terminals?** There's no command for it, only the window, so manual step 2 checks it. Nothing in this plan depends on the answer. The result goes into the walkthrough and the README.

## Proposed Changes

### Tests

#### [MODIFY] `scratch/test_hc_claude_backup.ps1`
- [x] **TASK-1:** Add a live check, in the existing live section, that a rename keeps a Space's id.
  - Create a throwaway `hcb-test-<id>` Space, as the live import checks do, and read its id and tab id from the layout document (`Get-HcLayoutDocument`).
  - Run `herdr-app do space.rename --id <space id> --name hcb-test-<id>-renamed`, read the document again, and check that the Space has the new name with the same id, and its tab the same id.
  - Close the Space afterwards, as the other live checks do.
  - If the id changes, stop the spec here and report it (see Open Questions).

### Backup and import

#### [MODIFY] `hc-claude-backup.ps1`
- [x] **TASK-2:** `ConvertTo-HcClaudeBackup` writes `id` on each Space and tab, copied from the layout document (machine-prefixed for remote Spaces, as `ConvertTo-HcMachineLayout` already makes them). A Space or tab without an id in the layout gets no `id` key. `$script:BackupVersion` stays 1. Carried-over Spaces (`Get-HcCarriedSpaces`) are copied as they are, with or without ids.
- [ ] **TASK-3:** Add `Find-HcOpenSpace -Space <backup space> -Open <layout> -Live <records> -Present <sessions> -Claimed <hashtable>`, which returns `@{ OpenSpace; MatchedBy }` or `$null`. It looks only at open Spaces on the same machine (`Get-HcSpaceMachine`) that aren't in `-Claimed`, and tries in order:
  1. `id`: the backup Space has an `id`, and an open Space has the same one.
  2. `terminals`: an open Space holds a terminal that one of the backed-up Space's panes recorded, and that terminal's live record has a `cwd` matching the pane's start folder (`Get-HcPaneStartFolder` and `Test-HcSameFolder`, the same test as `Get-HcOpenTabMatches`' first rule); or an open Space holds the terminal where one of the backed-up sessions is running (`$Present`).
  3. `name`: same name (case-sensitive), same folder (`Test-HcSameFolder`) and same machine, as today.

  `Get-HcClaudeImportPlan` gets a `-MatchRenamed` switch.
  - **With it**, it calls `Find-HcOpenSpace` in place of the current `Where-Object` (lines 1284–1287), adds each matched open Space to a `$claimed` table so no open Space is matched twice, and stores `MatchedBy` on the entry.
  - **Without it**, the match is the current `Where-Object`, unchanged, and `MatchedBy` is `name`. When that finds nothing, it still calls `Find-HcOpenSpace` and keeps any `id` or `terminals` match as `$entry.Hint`, without acting on it (TASK-5).
  - `-All` still skips the match either way.
- [ ] **TASK-4:** `Get-HcOpenTabMatches` gets a `-ById` switch, which adds a new first rule: a backed-up tab with an `id` matches the open tab with the same id. `Get-HcClaudeImportPlan` passes `-ById` only with `-MatchRenamed`. The existing rules (terminals, name, running session, then position) follow unchanged, so without the switch, and for backups without tab ids, tabs are matched exactly as before.
- [ ] **TASK-5:** `Format-HcClaudeImportPlan` says when a matched Space was renamed or moved, and hints at the switch when one wasn't used.
  - With `-MatchRenamed`, on `skip` and `fill` lines, `open` becomes `open as '<new name>'` when the open Space's name differs, `open in <new folder>` when its folder differs (`Test-HcSameFolder` false), or `open as '<new name>' in <new folder>` when both differ. For example: `Space 'api' in <folder>: open as 'api-v2', 1 of 2 sessions running; resume 1 session(s) in open tabs`.
  - Without it, a `create` line with an `$entry.Hint` ends with `(open as '<new name>'? add -MatchRenamed to fill it instead)`, using `in <folder>` in the same way when the folder differs.
  - The import itself sends no `space.rename`: the Space keeps its current name and folder.
- [ ] **TASK-6:** Add the `-MatchRenamed` switch to the script's parameters and to `Import-HcClaudeBackup`, which passes it to `Get-HcClaudeImportPlan` for the preview and for the run. It's valid only with `-Import`, like `-All` and `-WhatIf`, and the comment-based help says what it does. When `Import-HcClaudeBackup` re-reads the layout before each Space's panes are started, the Space it fills is the one the plan matched, by its id, so a renamed Space isn't looked up again by name.

### Docs

#### [MODIFY] `README.md`
- [ ] **TASK-7:** Update the restore section.
  - Keep the "A Space renamed or moved to another folder since the backup" note (from `263b847`) for the default, and add how to handle it with `-MatchRenamed`: the Space is found by its id (backups from this version on) or by its live terminals and running sessions (older backups), is filled, and keeps its new name and folder. The preview shows `open as '<name>'` or `open in <folder>`, and without the switch it hints at it. A Space that was closed, or lost with the layout, is still created.
  - Add `-MatchRenamed` next to `-All` in the restore section, with an example command.
  - Add Space and tab ids to "What a backup holds".

#### [MODIFY] `CHANGELOG.md`
- [ ] **TASK-8:** Under `[Unreleased]`:
  - **Added:** backups record each Space's and tab's id.
  - **Added:** `-Import -MatchRenamed` fills a Space that was renamed or moved to another folder since the backup, instead of creating a second copy under the old name. Without it, the preview hints when an open Space looks like a renamed one.

## Verification Plan

### Automated Tests

**`scratch/test_hc_claude_backup.ps1`** (extended):
1. Live: `space.rename` keeps the Space's and tab's ids (TASK-1).
2. The export writes `id` on Spaces and tabs, local and remote (`box/sp…`), and leaves it out when the layout has none.
3. **Default (no switch):** a renamed Space with an id is still planned `create`, as today, and its line ends with the `add -MatchRenamed` hint. A Space with no open match by any rule gets no hint. Tabs with ids are matched by the existing rules only.
4. With `-MatchRenamed`, a backed-up Space with an id matches an open Space with that id under another name: the action is `fill` or `skip`, not `create`, and the line says `open as '<new name>'`.
5. The same for a different folder (`open in <folder>`), and for both.
6. A backup without ids, with `-MatchRenamed`: an open Space under another name is matched by a terminal whose live folder matches, and, separately, by a running session.
7. Not matched by terminals: an open Space holds the recorded terminal, but its live folder differs and no backed-up session runs there. The Space is created, with no hint.
8. A Space renamed from `A` to `B`, plus a new, empty Space named `A`. With `-MatchRenamed`, the backup's `A` matches `B` by id, and the new `A` is left alone. Without it, the backup's `A` matches the new `A` by name, as today.
9. With `-MatchRenamed`, each open Space is matched once: two backed-up Spaces whose ids or terminals point to the same open Space give one match and one `create`.
10. A machine mismatch never matches: the same id on another machine creates the Space.
11. With `-MatchRenamed`, a renamed tab with an id is matched by id, and only its missing panes are planned.
12. `-All` still creates every Space, with running sessions as shells, with or without `-MatchRenamed`.
13. Every existing check still passes unchanged, which shows the default matching didn't change, including imports of backups without ids.
14. Live: export a throwaway Space, rename it with `space.rename`, and close one of its panes. A preview without the switch shows `create` with the hint. With `-MatchRenamed`, the preview shows `open as …` and one pane to add. After that import, a second preview with the switch finds nothing to do.

**`scratch/test_hc_claude_resume.ps1`**: all existing checks still pass.

### Manual Verification

1. **Rename in the window.** In the Herdr window, make a throwaway Space with two panes, then take a manual backup:

   ```powershell
   pwsh -NoProfile -File ~/.claude/hooks/hc-claude-resume/hc-claude-backup.ps1 -Export -Path ~/.hc-claude-resume/backups/rename-test.json
   ```

   - Rename the Space in the window, and close one of its panes.
   - Preview the import with `-WhatIf`. The Space should show `create`, ending with the `add -MatchRenamed` hint.
   - Preview again with `-WhatIf -MatchRenamed`. The Space should show `open as '<new name>'` with one pane to add, and no Space to create.
   - Run the import with `-MatchRenamed`. The pane comes back, and the Space keeps its new name.
   - A second preview with `-MatchRenamed` finds nothing to do.
2. **Reopen from recently closed** (for the record; no code depends on it). Close that throwaway Space, reopen it from Herdr's recently closed list, and preview the same backup with `-MatchRenamed`. Note whether it matched (`open …`) or would be created, and whether `hc ls` shows the same terminal addresses as before. Afterwards, close the Space and delete `rename-test.json`.
