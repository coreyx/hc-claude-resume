# Walkthrough: Remote machine resume

Spaces on Linux machines that Herdr connects to now get the same protection as local ones. A bash hook and resume step bring Claude sessions back after a machine's herdr-core restarts. The Windows export and import read and restore those machines' Spaces. The work shipped as v0.1.0, the project's first release, with a Linux tarball for the infra Ansible role.

**Related documents**
- [Implementation plan](implementation_plan.md)
- [Herdr layout backup walkthrough](../herdr-layout-backup/walkthrough.md)
- [Herdr restore fidelity walkthrough](../herdr-restore-fidelity/walkthrough.md)

## What Was Implemented

### 1. Export and import of remote Spaces (`hc-claude-backup.ps1`)
- **Reading machines:** `Get-HcMachines` reads `hc machine ls --json`. `Get-HcAllLayouts` reads this computer's layout, then each connected machine's, through `hc exec --on <machine> --timeout 20 -i hc connect` with a `doc.get` request. Each source comes back with its layout, or with the reason it couldn't be read.
- **Machine-prefixed ids:** `ConvertTo-HcMachineLayout` rewrites a remote layout's Space, tab and terminal ids as `<machine>/<id>` and sets `machine`. An id that already has the prefix is left alone, so either form of the remote document works.
- **Unreachable machines:** `Export-HcClaudeBackup` carries an unreachable machine's Spaces over from the newest earlier backup (`Get-HcCarriedSpaces`), and warns which file they came from. Without that, one snapshot taken while a machine is down would drop its Spaces.
- **Remote sessions:** `Join-HcLayouts` merges the sources for the import. `Get-HcRemoteSessionInfo` runs `hc-claude-resume.sh --check` on each machine once and parses its `id`, `transcript|none` and `folder` lines.
  - `Get-HcPaneAction` resumes a remote session in the folder the machine reports.
  - A session with no transcript gives `remote-new`: a new Claude in that folder.
  - When the check fails, the session is resumed anyway, noted as "not checked on `<machine>`".
- **Skipped Spaces:** the import plan gains an `unavailable` action for Spaces on machines that are down or not added. It's shown as `skip: <reason>`, even with `-All`.

### 2. Line endings (`.gitattributes`)
- `*.sh text eol=lf`, so the shell scripts stay LF in every Windows checkout.

### 3. Linux hook (`hc-claude-session.sh`)
- Records `claude.session` and `claude.cwd`, and blanks `claude.transcript`, on SessionStart.
- Clears the labels on a deliberate SessionEnd (`prompt_input_exit`, `logout`), only while they still name this session.
- **Skips:** subagents, print mode, nested Claudes and malformed ids. It finds the root shell from `/proc`: `exe` ending in `/claude-code/bin/claude.exe`, or a process named `claude`, up to 8 levels.
- Prints nothing, always exits 0, and keeps the last 200 lines of `hook.log`. It takes no snapshots.

### 4. Linux resume step (`hc-claude-resume.sh`)
- Sourced from `~/.bashrc` in interactive shells with `HC_TERMINAL_ID`. It makes the same decisions as the PowerShell step:
  - the `off`/`ask`/`all` modes from `config.json`, and `HC_CLAUDE_RESUME=0`;
  - the skip and clear rules;
  - the transcript found by id in any project folder;
  - the session folder from the newest `cwd`/`relocatedCwd`, searched in widening tails, then the whole file;
  - a new Claude when there's no transcript.
- It prints the same prompts as Windows. Keys are read with `dd` under `stty -icanon -echo -isig`, so Ctrl+C and Esc answer no and an arrow key is ignored. Bash's `read -n` turns signals back on while it waits, which let Ctrl+C kill the prompt.
- Run as `hc-claude-resume.sh --check <ids…>`, it answers the Windows import.

### 5. Docs and release
- **README:** a "Remote machines" section: what happens there, the requirements, and the install steps (files, the managed-settings drop-in, the `.bashrc` block, `config.json`). It also covers how to check an install, and the bash tests.
- **`build-linux-release.ps1`:** builds `dist/hc-claude-resume-linux-<version>.tar.gz` and `dist/SHA256SUMS` from the commit with `git archive`. The scripts are mode 755 with LF line endings. It refuses uncommitted changes, a changelog without the version's section, and scripts that aren't executable or have CRs. `dist/` is ignored.
- **Release:** `main` was pushed (the GitHub repo was empty, so all history went up after a scan for private details). v0.1.0 was tagged and released with both assets, and the asset URL and SHA-256 went to the infra session.

## Verification & Test Results

### Automated Tests
- `scratch/test_hc_claude_backup.ps1`: **Passed**, 158 checks. It covers Get-HcAllLayouts, the export with machines and carried Spaces, the join, the remote plan, `Get-HcRemoteSessionInfo`, pane actions and tab plans, `remote-new` in `Initialize-HcPane`, and live imports into the window.
- `scratch/test_hc_claude_remote.sh`: **Passed**, 67 checks. It covers the hook, the resume decisions, mode reading, the step run in a real terminal (via `script`) for every answer key, `--check`, and LF and `bash -n` for each script.
  - It ran in **WSL Ubuntu**, not Git Bash as the plan said. Git Bash can't make the dangling symlinks the fake `/proc` needs, and has no `jq`. That was the user's choice; `jq` was installed in WSL for it.
  - Along the way it found two bugs, both fixed before the commit:
    - Ctrl+C killed the prompt (`read -n` re-enables signals).
    - Enter was read as end of input (command substitution strips the newline).
- `scratch/test_build_linux_release.ps1`: **Passed**, 11 checks. They cover the refusals, the archive's contents and modes (755/644), LF line endings, byte-for-byte scripts, and the `SHA256SUMS` format.
- **Release asset:** the published tarball downloaded from GitHub passes `sha256sum -c SHA256SUMS`. Unpacked in WSL, its scripts have LF line endings and pass `bash -n`.

### Regression Testing
- `scratch/test_hc_claude_resume.ps1`: **Passed** on two reruns.
  - The first run had one failure: "resume step starts a snapshot from the pane shell". It waits up to 8 s for a background snapshot to start, and the test hasn't changed since before this spec.
  - Both reruns passed, so it's a timing flake, not a regression. It's noted under Follow-ups.

## Manual Verification

Step 1 of the plan ran: one read-only `doc.get` on the server. The server's document had no Spaces at the time, so the remote id format is still unconfirmed. The code accepts both bare and prefixed ids. Steps 2–5 haven't run. Each needs a run on the server, which needs your OK and infra's.

The release went out before step 2's test on the server, so the first real run of the Linux scripts on the server will be from v0.1.0. If something turns up, the fix goes out as a patch release.

1. **Remote layout format.** With at least one Space open on the server, preview an import:
   ```powershell
   pwsh -NoProfile -File hc-claude-backup.ps1 -Export
   ```
   The server's Spaces should appear with `machine` set, and their panes as `<machine>/tN`.
2. **After the Ansible role runs.** Open a new terminal on the server and start `claude`.
   - `hc get <machine>/tN --json` should show `claude.session` and `claude.cwd`.
   - `~/.claude/hooks/hc-claude-resume/hook.log` should have a line ending `labeled (source=startup)`. That line confirms Claude Code reads the managed-settings drop-in.
   - `/exit` should clear the labels.
3. **Resume on the server.** Leave one pane with a blank Claude and one with a Claude that has a prompt in it. Restart the server's herdr-core with the app open.
   - The blank pane should ask `Start a new Claude session in <folder>?` and the other `Resume Claude session …?`.
   - Enter should do each.
4. **Remote backup and import.**
   - Take a manual export. The server's Space should be in it, with its sessions.
   - Close one remote pane and run the import with `-WhatIf`. It should show `add …` for that pane and nothing else.
   - Run the import, then preview again. The second preview should find nothing to do.
5. **Unreachable machine.** With the server's connection down (`hc machine ls` not `connected`), take a manual export.
   - The server's Spaces should be kept, with the "couldn't be reached … kept its N Spaces from …" warning.
   - An import preview should say `skip: <machine> can't be reached`.
6. **Cleanup.** Close any test terminals and Spaces made on the server.

## Follow-ups
- Run manual steps 1–5 once infra has applied the role, with your OK.
- The pane-snapshot check in `scratch/test_hc_claude_resume.ps1` can time out under load. A longer wait would steady it.
- **Out of scope, as planned:**
  - zsh and macOS machines;
  - snapshots started by events on remote machines (a change there is saved by the next snapshot on Windows);
  - pane sizes.
