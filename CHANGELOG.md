# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.2.0] - 2026-12-18

### Added
- Backups record each Space's and tab's id. Herdr keeps them when a Space or tab is renamed.
- `-Import -MatchRenamed` fills a Space that was renamed or moved to another folder since the backup, instead of creating a second copy under its old name. It finds the Space by its id, or, in backups made before ids were recorded, by its terminals and running sessions, and matches renamed tabs by id. The Space keeps its new name and folder, and the preview shows it as `open as '<name>'` or `open in <folder>`. Without the switch, matching is unchanged, and the preview points out an open Space that looks like a renamed one.
- The session hook leaves alone a Claude whose environment has any of `skipVariables` set (default `BORG_AGENT`), such as an agent orchestrator's agents, on Windows and Linux. It exits before reading the payload or calling `hc`, so a skipped agent's start no longer waits a few seconds for the hook. Set the list with `install.ps1 -SkipVariables`. When Claude Code runs hooks with Git Bash, the installer also puts the check in the hook command, so PowerShell isn't started at all.

## [0.1.0] - 2026-12-11

### Added
- A Claude Code hook that records each Herdr pane's Claude session on its herdr-core terminal, as the labels `claude.session` and `claude.cwd`. It forgets the session when you quit Claude with `/exit`, Ctrl+D or by logging out.
- A PowerShell profile step that resumes the recorded session when herdr-core brings a terminal back with a fresh shell after a stop/start or a reboot.
- `install.ps1` installs both pieces and can be run again safely. `-Uninstall` removes them.
- The `HC_CLAUDE_RESUME=0` switch turns resume off.
- A regression script, `scratch/test_hc_claude_resume.ps1`.
- Resume modes. `off` leaves recovered panes as plain shells. `ask` asks `Resume Claude session … [Y/n]` in each recovered pane, and answering `n` forgets the session. `all` resumes straight away. The mode is kept in `config.json` in the install folder, so every recovered shell sees a change, which `setx` couldn't guarantee.
- `install.ps1 -Mode off|ask|all` sets the mode. A rerun without `-Mode` keeps it.
- `scratch/dry_run_resume.ps1` shows what a recovery would do for each recorded pane, under the installed mode, without changing anything.
- Backup and restore, with `hc-claude-backup.ps1`. `-Export` saves every Herdr Space, its tabs, the panes' split tree, each pane's folder and its Claude session to a JSON file in `~/.hc-claude-resume/backups/`. `-Import <file>` restores what's missing into the Herdr window: Spaces and tabs that are gone, and sessions no running terminal carries. `-WhatIf` previews it, and `-All` recreates every Space. A session that's already running, including one waiting at the `ask` prompt, is never resumed twice.
- Automatic snapshots. The hook starts a backup in the background as sessions start, at most every 5 minutes. It skips a layout that hasn't changed, and keeps the newest 10 snapshots plus the last of each day for 7 days.
- `install.ps1 -SnapshotMinutes`, `-KeepSnapshots` and `-KeepDailySnapshots` set how often snapshots are taken and how many are kept. `0` minutes turns them off.
- A regression script for backups, `scratch/test_hc_claude_backup.ps1`.
- A pane whose recorded Claude session has no transcript (Claude was open but nothing was typed, or Claude deleted the transcript) now gets a new Claude session in its folder. After a herdr-core restart it asks `Start a new Claude session in <folder>? … [Y/n]` in `ask` mode and starts straight away in `all` mode. An import starts one too.
- Backups keep pane names (set with Rename in a pane's right-click menu) and each pane's terminal address. An import gives restored panes their names back, and names matched panes that have none.
- An import into an open Space moves restored tabs back to their place among its tabs.
- More automatic snapshots: whenever a pane's shell starts (a new tab, a split or a recovered pane) and whenever you end a Claude session with `/exit`, Ctrl+D or by logging out. A session ended by stopping herdr-core doesn't start one. A lock file lets only one snapshot start at a time. The snapshot code is in a new script, `hc-claude-snapshot.ps1`, which the installer copies.
- Linux machines that Herdr connects to: a bash hook (`hc-claude-session.sh`) and resume step (`hc-claude-resume.sh`, sourced from `~/.bashrc`) with the same modes, prompts and rules as on Windows. The README's "Remote machines" section has the install steps, for an Ansible role or by hand. Each release has a `hc-claude-resume-linux-<version>.tar.gz` with a `SHA256SUMS` file, built by `build-linux-release.ps1`.
- Backups include the Spaces of every connected machine, read from that machine's herdr-core. A machine that can't be reached keeps its Spaces from the newest earlier backup, and the export says so.
- An import asks each remote machine which of its sessions still have a transcript and where each was last, so a remote Claude pane with nothing typed comes back as a new Claude session. A Space on a machine that is down or removed from `hc` is skipped, with the reason.
- `.gitattributes` keeps the shell scripts' line endings LF on every checkout.
- A regression script for the Linux scripts, `scratch/test_hc_claude_remote.sh`, run with bash and `jq` (WSL works), and one for the release build, `scratch/test_build_linux_release.ps1`.

### Changed
- `install.ps1` now updates `config.json` instead of overwriting it, so a flag changes only its own setting and a rerun without flags changes nothing. A `config.json` it can't read is saved as `config.json.bak-<timestamp>` and replaced.
- `install.ps1 -Uninstall` leaves your backups in `~/.hc-claude-resume/` and says where they are.
- Recovered panes now ask before resuming, by default. Run `install.ps1 -Mode all` to resume without asking.
- The resume notice names the mode and no longer mentions `HC_CLAUDE_RESUME=0`, which still forces `off`.
- An import into an open tab now matches its panes one by one: by running session, then terminal, name, folder and order. Lost shells and blank Claude panes come back, and panes still open are never added twice. Each restored pane goes beside its old neighbor, split the same way, rather than at the right of the tab.
- Backups record the folder each pane's shell is in now, which follows `cd` and `Set-Location`, not just the folder its terminal started in. That starting folder is kept as `startFolder` when the two differ. A restored pane goes back to where its shell was.

### Fixed
- An import no longer adds an empty shell pane to an open tab for a session that can't be resumed.
- An import into an open Space no longer mistakes an unnamed tab for the one that moved into its place. Tabs are matched by the terminals they still show, then by name, then by a running session, and by position only after that. Before, closing a Space's first tab and importing recreated the second tab in full and never brought the first one back.
- Automatic snapshots started from a pane's shell can find `hc` again. With the Microsoft Store pwsh, a background process started there could get a `PATH` without it, so the snapshot failed.
- A session moved with `/cd` is resumed instead of dropped. The resume step finds the transcript by session id, in whichever project folder holds it, and resumes in the session's folder as the transcript records it.
- A session whose Claude ran commands in a subfolder resumes in the session's folder, not the subfolder.
- The hook no longer records the transcript path (`claude.transcript`), which could go stale after `/cd` or name a file that never existed. It blanks the label instead.

[Unreleased]: https://github.com/coreyx/hc-claude-resume/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/coreyx/hc-claude-resume/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/coreyx/hc-claude-resume/releases/tag/v0.1.0
