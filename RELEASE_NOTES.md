# Release Notes

## 0.1.0 (2026-12-11)

The first release. hc-claude-resume brings your Claude Code sessions back in [Herdr](https://herdr.dev) panes after herdr-core is stopped and started again, or after a reboot, and keeps backups of your Spaces so you can restore them when that isn't enough.

### Your Claude sessions come back after a restart

A Claude Code hook records each pane's session on its herdr-core terminal. When herdr-core brings the terminal back, a PowerShell profile step finds the session's transcript and runs `claude --resume` in the session's own folder, even if you moved it with `/cd`. By default it asks first (`Resume Claude session … [Y/n]`). You can also set it to resume straight away, or to stay off. A pane where Claude was open but nothing was typed gets a fresh Claude instead. Sessions you ended yourself with `/exit` stay ended.

### Backups of every Space, and a restore that fills the gaps

`hc-claude-backup.ps1` saves your Spaces, tabs, split panes, pane names, folders and Claude sessions to a JSON file. It does this automatically as you work, and whenever you ask. Importing a backup restores only what's missing: whole Spaces, lost tabs, closed panes, each put back beside its old neighbor. A session that's already running is never started twice. Run the import with `-WhatIf` first to see what it would do.

### Linux machines too

Spaces on Linux machines that Herdr connects to get the same treatment. A bash hook and resume step installed on the machine bring sessions back after its herdr-core restarts. The backups taken on Windows include those machines' Spaces, and keep them even while a machine is down. The `hc-claude-resume-linux-0.1.0.tar.gz` asset holds the two scripts, and `SHA256SUMS` lets you check it. The README's "Remote machines" section has the install steps.

### Install

On Windows, run `pwsh -NoProfile -File install.ps1` from the repository. It installs the hook and the profile step, and can be run again safely. `-Uninstall` removes them. Built against herdr-core 0.1.22 and herdr-app 0.1.17.
