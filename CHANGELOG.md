# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- A Claude Code hook that records each Herdr pane's Claude session on its herdr-core terminal, as the labels `claude.session`, `claude.cwd` and `claude.transcript`. It forgets the session when you quit Claude with `/exit`, Ctrl+D or by logging out.
- A PowerShell profile step that resumes the recorded session when herdr-core brings a terminal back with a fresh shell after a stop/start or a reboot.
- `install.ps1` installs both pieces and can be run again safely. `-Uninstall` removes them.
- The `HC_CLAUDE_RESUME=0` switch turns resume off.
- A regression script, `scratch/test_hc_claude_resume.ps1`.
