---
status: approved
---

# Remote machines: resume and backups for Spaces on other machines

Spaces on another machine that Herdr connects to get the same protection as local ones. A bash version of the hook and the resume step lets a Linux machine's panes pick up their Claude sessions after its herdr-core restarts. Backups read each machine's own layout, so the export includes remote Spaces and the import can rebuild them. The Linux scripts ship as a tagged release that an Ansible role installs on managed machines.

**Related documents**
- [Herdr layout backup](../herdr-layout-backup/implementation_plan.md)
- [Herdr restore fidelity walkthrough](../herdr-restore-fidelity/walkthrough.md)

## User Review Required

> [!IMPORTANT]
> **This spec ends with the project's first tagged release, published on the public GitHub repo.** It holds everything under `[Unreleased]` in the changelog, not just this spec, and needs the local commits pushed first. TASK-11 stops and asks before pushing, tagging or publishing. After that, the infra session opens the Ansible PR, and each run of it on the server needs your OK too.

> [!IMPORTANT]
> **Every export now contacts each connected machine**, including the automatic snapshots a few times an hour. It runs one `hc exec --on <machine>` that reads the layout, plus one `hc get` per remote pane, over the SSH connection Herdr already uses. A machine that doesn't answer within 20 seconds is skipped, so a snapshot can take that much longer while a machine is down. Remote folders and session ids are saved in the backups, which stay on this computer as before.

> [!NOTE]
> **A machine that can't be reached keeps its Spaces in the backup.** The export copies that machine's Spaces from the newest earlier backup, and says so. Without that, a snapshot taken while the server is down would drop them, and the next ones would keep them dropped.

> [!NOTE]
> **The Linux side starts no snapshots.** Backups are written only on this computer, so a change on the server is saved at the next snapshot here. That's usually within minutes, since every new pane here and every Claude session start or deliberate end here starts one.

> [!NOTE]
> **Remote Spaces are matched by machine name**, as `hc machine ls` shows it. Renaming a machine in hc makes an import treat its open Spaces as missing.

## Open Questions

- **What a machine's own layout document looks like.** Read on the machine itself, its Spaces should have no `machine`, and its panes bare addresses like `t1`. The window names them `<machine>/t1` and `<machine>/sp…`. TASK-1 confirms this with one read-only `doc.get` on the server before relying on it. Infra has agreed to such reads.
- **How to test the Linux scripts on the server before the release exists.** The Ansible role installs from a release, but the scripts should be tested on the server first. Proposed: put them in a temporary folder there. Load the hooks with `claude --settings <file>`, and the resume step with `bash --rcfile <file>`, in throwaway terminals. Nothing in `~/.claude`, `~/.bashrc` or `/etc` changes, and the folder is deleted afterwards. It needs a Claude login for the server's user, and your OK and infra's before it runs. See manual step 2.

## Proposed Changes

### Remote Spaces in backups

#### [MODIFY] `hc-claude-backup.ps1`
- [x] **TASK-1:** Read every connected machine's layout as well as this computer's.
  - `Get-HcMachines` returns the names of machines whose `hc machine ls --json` state is `connected`.
  - `Get-HcLayoutDocument -Machine <name>` sends the same `doc.get` through `hc exec --on <name> --timeout 20 -i hc connect`, using a new `$script:InvokeHcExec` hook point so tests can fake it.
  - `Get-HcAllLayouts` returns one entry per source: `@{ Machine = $null | '<name>'; Layout; Reachable; Error }`. Inside each remote layout, it rewrites Space ids, tab ids and terminal addresses as `<machine>/<id>`, and sets each Space's `machine` to the machine's name, so that later steps treat it the way the window does. An error or timeout gives `Reachable = $false` and the error text.
  - `Get-HcTerminalRecords` then reads remote panes with `hc get <machine>/tN --json`, unchanged.
- [x] **TASK-2:** Include remote Spaces in the export, and carry over an unreachable machine's Spaces.
  - `Export-HcClaudeBackup` builds the backup from `Get-HcAllLayouts`: local Spaces first, then each machine's, in `hc machine ls` order. Remote panes keep `claude.cwd` as their session folder, as now.
  - New `Get-HcCarriedSpaces -Machine -BackupDir` returns that machine's Spaces from the newest backup in the folder (automatic or manual) that has any. The export adds them, adds a warning (`<machine> couldn't be reached; kept its N Spaces from <file>`), and writes that warning to the snapshot log.
  - The fingerprint comparison is unchanged. A carried-over Space is identical to the earlier one, so a snapshot with only carried-over Spaces counts as unchanged.
- [x] **TASK-3:** Match open remote Spaces during an import.
  - `Invoke-HcClaudeBackupImport` reads the open layout with `Get-HcAllLayouts`. An open remote Space then fills like a local one rather than being created twice. Its live terminals come from the layout's addresses, which `Get-HcLiveTerminals` already reads.
  - A backed-up Space whose machine is unreachable or no longer added is skipped. The preview and the run say `skip: <machine> can't be reached` or `skip: <machine> isn't added (hc machine ls)`.
- [x] **TASK-4:** Ask the remote machine about its sessions, so a blank remote Claude comes back as a new Claude.
  - New `Get-HcRemoteSessionInfo -Machine -SessionIds` runs one `hc exec --on <machine> bash .claude/hooks/hc-claude-resume/hc-claude-resume.sh --check <ids…>` per machine and import. It parses one line per id: `<id>\t<transcript|none>\t<session folder or empty>` (TASK-7).
  - `Get-HcPaneAction` with a machine uses that answer:
    - with a transcript: `remote-resume` in the reported folder (falling back to `sessionFolder`);
    - none: new kind `remote-new`, which starts `claude` in `sessionFolder`.
  - When the check fails (scripts not installed, machine unreachable), the import keeps today's `remote-resume` and notes `(not checked on <machine>)` in the preview.
  - `Initialize-HcPane` sends `cd '<folder>' && claude` for `remote-new`, under the same bash/zsh/sh rule as `remote-resume`. `Format-HcPaneAction` shows `new Claude session in <folder> (remote; session … had no conversation to resume)`.

### Linux hook and resume step

#### [NEW] `.gitattributes`
- [x] **TASK-5:** Add `*.sh text eol=lf`, so the bash scripts keep LF line endings in a Windows checkout and in the release.

#### [NEW] `hc-claude-session.sh`
- [ ] **TASK-6:** Write the bash version of the Claude Code hook (`SessionStart` and `SessionEnd`), with the same rules as `hc-claude-session.ps1`.
  - It exits 0 quietly when `HC_TERMINAL_ID` is empty, the payload is empty or not JSON, `agent_id` is set (a subagent), or `session_id` is malformed. It reads the payload with `jq` and never writes to stdout.
  - **Root-shell check:** starting from the hook's parent, it walks up through `/proc/<pid>/status` (`PPid:`), at most 8 levels. It stops at the first process whose `/proc/<pid>/exe` ends in `/claude-code/bin/claude.exe` or whose name is `claude`. That process's parent must be the terminal's pid from `hc get $HC_TERMINAL_ID --json`.
  - **SessionStart** sets `claude.session=<id> claude.cwd=<cwd> claude.transcript=` with `hc label`.
  - **SessionEnd** clears the three labels only for `prompt_input_exit` or `logout`, and only when `claude.session` still names this session.
  - Each decision is appended to `hook.log` beside the script, which keeps its last 200 lines.
  - A missing `jq` or `hc` is logged and the hook exits 0, so it can never block a session.

#### [NEW] `hc-claude-resume.sh`
- [ ] **TASK-7:** Write the bash resume step, with the same decisions as `Get-HcClaudeResumeDecision`.
  - **When sourced** from `.bashrc`, it runs once, only in an interactive shell with `HC_TERMINAL_ID` set. It stays quiet unless it has something to offer.
  - **Mode:** `off`, `ask` (the default) or `all`, read with `jq` from `config.json` beside the script. A bad file or value gives `ask` and one warning line. `HC_CLAUDE_RESUME=0` turns it off.
  - **It skips when:** the shell was started by Claude (`CLAUDECODE` is set), the shell isn't the terminal's root shell (`$$` isn't the terminal's pid), or no session is recorded.
  - **Transcript and folder.** It finds the transcript as `~/.claude/projects/*/<id>.jsonl`, taking the newest copy. The session folder is the most recent `cwd`/`relocatedCwd` in the transcript whose project name (every character that isn't a letter or digit becomes `-`) equals the transcript's folder, and which still exists. It reads the last 1 MB, then 16 MB, then 128 MB with `tail -c`, then the whole file. Each folder is extracted with `grep -oE` and unescaped.
  - **Actions:**
    - a transcript: resume with `cd -- <folder> && claude --resume <id>`;
    - no transcript but `claude.cwd` exists: start a new `claude` there;
    - neither: clear the labels.

    In `ask` mode it asks first, with the same prompts as Windows, e.g. `Resume Claude session <id8> in <folder>? (last active 5 min ago) [Y/n]`.
  - **`--check <ids…>`**, when the script is run rather than sourced, prints one line per id for TASK-4: the transcript (or `none`) and the session folder.

### Documentation

#### [MODIFY] `README.md`
- [ ] **TASK-8:** Add a "Remote machines" section.
  - What the export and import do with remote Spaces: carried-over Spaces, skipped machines, and the check on the remote machine.
  - **Requirements on the remote machine:** bash 4 or later, `jq`, and `hc`.
  - **What to install, for an Ansible role or by hand:**
    - the two `.sh` files into `~/.claude/hooks/hc-claude-resume/`;
    - the hooks, as a whole file `/etc/claude-code/managed-settings.d/hc-claude-resume.json` with an absolute path to `hc-claude-session.sh` (full JSON shown). On a machine without managed settings, the same `hooks` key can go in `~/.claude/settings.json` instead;
    - a `.bashrc` block that sources `hc-claude-resume.sh` only in interactive shells with `HC_TERMINAL_ID` set (shown in full);
    - the optional `config.json` with `mode`.
  - How to check the install: `hook.log`, and `hc get <t> --json` showing the labels.

### Release

#### [NEW] `build-linux-release.ps1`
- [ ] **TASK-9:** Build the Linux release file.
  - The script builds `dist/hc-claude-resume-linux-<version>.tar.gz` with Windows' `tar`. It holds the two `.sh` files, with mode 755 and LF line endings, plus `README.md` and `CHANGELOG.md`.
  - It also writes `dist/SHA256SUMS`.
  - It refuses to run when the working tree has uncommitted changes to those files.
  - It takes `-Version`.

#### [MODIFY] `.gitignore`
- [ ] **TASK-10:** Ignore `dist/`.

#### Release and hand-off (no file)
- [ ] **TASK-11:** Publish the release, with your OK at each step.
  1. Scan the outgoing commits for private details.
  2. Push `main`.
  3. Run `prepare-release`, then tag.
  4. Create the GitHub release with the tarball and `SHA256SUMS` attached.
  5. Send the infra session the asset URL, its SHA-256, and a pointer to the README section.

  Each step that publishes stops and asks first.

## Verification Plan

### Automated Tests

**`scratch/test_hc_claude_backup.ps1`** (extended), with stand-ins for `hc`, `hc exec` and `herdr-app`:
1. `Get-HcAllLayouts` rewrites a remote layout's Space, tab and terminal ids as `<machine>/…`, sets `machine`, and marks a failing or timed-out machine unreachable.
2. The export holds local and remote Spaces in order, with remote session folders from `claude.cwd`.
3. An unreachable machine's Spaces are carried over from the newest backup that has them, with the warning. With no earlier backup, nothing is carried and the warning says so. A snapshot whose only change would be the carried-over Spaces counts as unchanged.
4. The import fills an open remote Space instead of creating it, and skips a Space whose machine is unreachable or not added, with the reason in the preview.
5. `Get-HcRemoteSessionInfo` parses the `--check` lines. `Get-HcPaneAction` gives `remote-resume` with the reported folder, `remote-new` for `none`, and `remote-resume` with the "not checked" note when the check fails.
6. `Initialize-HcPane` sends `cd '<folder>' && claude` for `remote-new` in bash, and nothing for an unknown shell.

**`scratch/test_hc_claude_resume.ps1`**: all existing checks still pass.

**`scratch/test_hc_claude_remote.sh`** (new), run in Git Bash with a stand-in `hc` on `PATH`, a fake projects folder and fake payloads:
1. The hook labels on SessionStart. It clears on `prompt_input_exit` and `logout` only, and only when the label names this session. It ignores subagents, malformed ids, an empty `HC_TERMINAL_ID` and non-JSON input. It never writes to stdout, always exits 0, and keeps `hook.log` to 200 lines.
2. The root-shell check, against a fake `/proc` tree given through a test-only `HCR_PROC_ROOT`:
   - accepts `claude.exe` (matched by exe path) or `claude` directly under the terminal's shell;
   - rejects a nested Claude;
   - gives up after 8 levels.
3. The resume decisions for every row of `Get-HcClaudeResumeDecision`'s table:
   - skip: off, `HC_CLAUDE_RESUME=0`, `CLAUDECODE`, not the root shell, no session;
   - clear: malformed id, no transcript and no folder;
   - fresh: no transcript but `claude.cwd` exists;
   - resume in the transcript's folder after a `/cd` (`relocatedCwd`) and after a shell `cd` into a subfolder;
   - a match found only in the 16 MB tail, or only by reading the whole file;
   - escaped characters in a folder.
4. `ask` and `all` send the same commands as Windows. `--check` prints the expected lines.
5. Every `.sh` file has LF line endings and passes `bash -n`.

### Manual Verification

1. **Remote layout format** (read-only, during TASK-1). Run one `doc.get` on the server through `hc exec --on <machine> -i hc connect`, and confirm the format described in Open Questions.
2. **Linux scripts on the server** (needs your OK and infra's, and a Claude login for the server's user). Copy the two scripts into a temporary folder on the server. Then, in throwaway terminals:
   - start `claude --settings <temp>/settings.json` in a shell started with `bash --rcfile <temp>/bashrc`;
   - check that `hc get <machine>/tN --json` shows `claude.session` and `claude.cwd`;
   - `/exit` clears them; a blank Claude and a Claude with one prompt keep them.

   Restart that machine's herdr-core with the app open. The blank pane should ask `Start a new Claude session in <folder>?`, the other should ask `Resume Claude session …?`, and Enter should do each.

   Afterwards, delete the temporary folder and close the terminals.
3. **Remote backup and import** (same session, before cleanup).
   - Take a manual export. The remote Space should be in it, with its sessions.
   - Close one remote pane and preview the import. It should show `add …` for that pane, `remote-new` or `resume` as appropriate, and nothing else.
   - Run the import. A second preview should find nothing to do.
4. **Unreachable machine.** With the server's connection down (`hc machine ls` not `connected`), take a manual export. The server's Spaces should be carried over, with the warning, and an import preview should say `skip: <machine> can't be reached`.
5. **After the Ansible role runs** (infra, with your OK).
   - Open a new terminal on the server and start `claude` with no extra flags. `hook.log` should show `SessionStart … labeled`, which confirms the drop-in managed-settings file is read on Claude Code 2.1.332.
   - A new herdr-core shell should run the resume step from `.bashrc`.
