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

### Fixed
- A session moved with `/cd` is resumed instead of dropped. The resume step finds the transcript by session id, in whichever project folder holds it, and resumes in the session's folder as the transcript records it.
- A session whose Claude ran commands in a subfolder resumes in the session's folder, not the subfolder.
- The hook no longer records the transcript path (`claude.transcript`), which could go stale after `/cd` or name a file that never existed. It blanks the label instead.
