# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- A Claude Code hook that records each Herdr pane's Claude session on its herdr-core terminal, as the labels `claude.session` and `claude.cwd`. It forgets the session when you quit Claude with `/exit`, Ctrl+D or by logging out.
- A PowerShell profile step that resumes the recorded session when herdr-core brings a terminal back with a fresh shell after a stop/start or a reboot.
- `install.ps1` installs both pieces and can be run again safely. `-Uninstall` removes them.
- The `HC_CLAUDE_RESUME=0` switch turns resume off.
- A regression script, `scratch/test_hc_claude_resume.ps1`.
- Resume modes. `off` leaves recovered panes as plain shells. `ask` asks `Resume Claude session … [Y/n]` in each recovered pane, and answering `n` forgets the session. `all` resumes straight away. The mode is kept in `config.json` in the install folder, so every recovered shell sees a change, which `setx` couldn't guarantee.
- `install.ps1 -Mode off|ask|all` sets the mode. A rerun without `-Mode` keeps it.
- `scratch/dry_run_resume.ps1` shows what a recovery would do for each recorded pane, under the installed mode, without changing anything.

### Changed
- Recovered panes now ask before resuming, by default. Run `install.ps1 -Mode all` to resume without asking.
- The resume notice names the mode and no longer mentions `HC_CLAUDE_RESUME=0`, which still forces `off`.

### Fixed
- A session moved with `/cd` is resumed instead of dropped. The resume step finds the transcript by session id, in whichever project folder holds it, and resumes in the session's folder as the transcript records it.
- A session whose Claude ran commands in a subfolder resumes in the session's folder, not the subfolder.
- The hook no longer records the transcript path (`claude.transcript`), which could go stale after `/cd` or name a file that never existed. It blanks the label instead.
