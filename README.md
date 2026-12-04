# hc-claude-resume

Brings Claude Code sessions back in [Herdr](https://herdr.dev) panes after herdr-core is stopped and started again, or after a reboot.

When herdr-core stops, it ends every program in its terminals. When it starts again, each kept terminal comes back with a fresh shell, by design: herdr-core never reruns a terminal's program. Your Spaces and tabs come back, but the Claude Code session that was running in each pane does not. Neither herdr-core nor herdr-app records which session a pane held. [The investigation](investigations/claude-sessions-not-restored-after-core-restart/findings.md) has the details.

hc-claude-resume adds the missing piece on your side, without changing Herdr:

1. **A Claude Code hook** (`hc-claude-session.ps1`). When a session starts, it records the session on its herdr-core terminal as labels. herdr-core keeps labels when it recovers a terminal.
2. **A PowerShell profile step** (`hc-claude-resume.ps1`). When a recovered terminal's shell starts, it reads those labels, finds the session's transcript, and runs `claude --resume <id>` in the session's folder. By default it asks first (see [Resume modes](#resume-modes)).
3. **A backup script** (`hc-claude-backup.ps1`). It saves your Spaces, tabs, panes and their Claude sessions to a file, automatically every few minutes and whenever you ask, and restores whatever is missing from such a file into the Herdr window. It's the fallback for when the automatic resume can't help (see [Backup and restore](#backup-and-restore)).

It's for Windows, with PowerShell 7 (`pwsh`) as the pane shell. It was built against herdr-core 0.1.22 and herdr-app 0.1.17.

## Install

From this folder:

```powershell
pwsh -NoProfile -File install.ps1
```

The installer:

- copies the three scripts to `~/.claude/hooks/hc-claude-resume/`;
- backs up `~/.claude/settings.json` to `settings.json.bak-<timestamp>`, then adds a `SessionStart` and a `SessionEnd` hook. Rewriting the file may change its whitespace;
- adds a marked block to your PowerShell profile (`$PROFILE.CurrentUserAllHosts`), creating the profile if it doesn't exist;
- writes the [settings](#settings) to `config.json`: the resume mode `ask` and the snapshot defaults, or the values you pass with `-Mode`, `-SnapshotMinutes`, `-KeepSnapshots` and `-KeepDailySnapshots`.

Running it again is safe. It replaces its own entries rather than adding more, so it also updates an older install. It updates `config.json` rather than replacing it: a rerun changes only the settings whose flags you pass, and a rerun without flags keeps every setting you already have. Sessions that were already running when you installed aren't recorded; start Claude again in those panes.

## Uninstall

```powershell
pwsh -NoProfile -File install.ps1 -Uninstall
```

This removes the hooks (after another backup), the profile block, the installed scripts and `config.json`. Everything else in both files stays as it was. If the profile held nothing but the block, it is deleted. Your backups in `~/.hc-claude-resume/backups/` are left in place; the uninstaller says where they are, so you can delete them yourself if you don't need them.

## Resume modes

The mode decides what a recovered pane does with the session it recorded:

| Mode | What a recovered pane does |
|---|---|
| `off` | Nothing. The pane is a plain shell, as Herdr leaves it. |
| `ask` | Asks before resuming. This is the default. |
| `all` | Resumes straight away. |

In `ask` mode, each recovered pane with a session to resume shows:

```
Resume Claude session 1a2b3c4d in <folder>? (last active 2 h ago) [Y/n]
```

- **Enter or `y`** resumes the session.
- **`n`, Esc or Ctrl+C** gives a plain shell. The pane forgets the session, so the next recovery doesn't ask about it again. The pane prints the `claude --resume <id>` command, in case you want it back later.

The prompt waits for an answer, with no timeout, so the pane's shell isn't usable until you answer. A session that can't be resumed is never offered. If the shell has no one to ask, for example because its input is redirected, it doesn't resume and keeps the record.

To change the mode, run the installer again:

```powershell
pwsh -NoProfile -File install.ps1 -Mode all
```

The mode is kept in `config.json` (see [Settings](#settings)). Every recovered shell reads the file when it starts, so a change applies at the next recovery. If the file is missing, the mode is `ask`. If it can't be read or names another mode, the mode is also `ask`, and the pane prints a one-line warning.

Sessions are recorded in every mode, including `off`. So after switching from `off` to `ask` or `all`, the next recovery picks up sessions that were recorded while resume was off.

The settings live in a file, not in environment variables, because a recovered shell inherits herdr-core's environment from when herdr-core started. A change made with `setx` may not reach it until herdr-core is started again from a fresh environment, for example after signing out and back in.

Setting the environment variable `HC_CLAUDE_RESUME` to `0` still forces `off`, whatever the file says.

## What gets resumed

In `ask` or `all` mode, a recovered pane resumes its session when all of these hold:

- Claude was started directly in the pane's own shell.
- You didn't end the session yourself. `/exit`, Ctrl+D and logging out forget it. `/clear` records the new session that replaces it.
- The session's transcript still exists. If Claude has no transcript for it any more, the step clears the record and says why.

The session comes back in its own folder, as of when herdr-core stopped:

- **After `/cd`:** a session you moved with `/cd` comes back in the folder you moved it to. `/cd` moves the session's transcript, and the step finds the transcript by session id, wherever it is.
- **After a shell `cd`:** a session whose Claude ran commands in a subfolder comes back in the session's folder, not that subfolder.
- **When no folder can be found:** if the transcript names no folder that still exists, the session resumes in `claude.cwd`. If that's gone too, the record is cleared.

Transcripts are looked up under `CLAUDE_CONFIG_DIR` when it's set, otherwise under `~/.claude`, the same as Claude Code.

These are skipped on purpose:

- **Claude started in a nested shell** (you typed `pwsh`, then `claude`). Only the pane's root shell is tracked.
- **Claude started by Claude**, for example a tool running `claude -p`.
- **Print mode** (`-p` / `--print`), which has no interactive session to return to.
- **Subagents**, which aren't sessions of their own.
- **Shells started by Claude**, which have `CLAUDECODE` set, so a command Claude runs never starts another Claude.

Resume runs plain `claude --resume <id>`. Flags from the original launch, such as `--model` or a permission mode, aren't replayed; your Claude settings apply.

`hc server restart` and `hc update` are meant to hand running programs over without ending them, so Claude should keep running through those, with nothing to resume.

## Backup and restore

The automatic resume depends on herdr-core bringing your terminals back with their labels. When it can't, for example after a crash that loses the layout, after closing a Space by mistake, or when a pane's terminal was ended, the backup is how you get your Spaces and sessions back.

### What a backup holds

A backup is a JSON file with every Space in the Herdr window: its name, folder and machine, its tabs in order with their names, and each tab's panes as they're split. For each pane it keeps the folder its shell was in and, when Claude was running there, the session id and the session's folder.

It doesn't hold pane sizes, pane names, the screen contents, or the sessions' transcripts. The transcripts stay where Claude Code keeps them; a backup is only useful while they exist.

### When backups are made

- **Automatically.** When a Claude session starts or resumes, the hook starts a snapshot in the background, at most once every `snapshotMinutes` (5 by default). It doesn't wait for the snapshot, so Claude isn't held up. A snapshot that would equal the newest one isn't written again.
- **When you ask.** Run the export yourself, for example before a risky change:

  ```powershell
  pwsh -NoProfile -File ~/.claude/hooks/hc-claude-resume/hc-claude-backup.ps1 -Export
  ```

  It prints how many Spaces, panes and Claude sessions it saved, and where. Add `-Path <file>` to write somewhere else.

Backups are kept in `~/.hc-claude-resume/backups/`: automatic ones as `auto-<date>-<time>.json`, yours as `manual-<date>-<time>.json`. Only automatic snapshots are pruned. After each one, the newest `keepSnapshots` (10) are kept, plus the last snapshot of each day for `keepDailySnapshots` (7) days, so a snapshot from before a bad day is still there afterwards. Manual backups are never deleted.

The export reads the layout from herdr-core, so it works whether or not the Herdr window is open. Automatic snapshots have no one watching, so they write to `hook.log` instead, in lines marked `[backup]`: each snapshot written, and anything that went wrong.

### Restoring

Open the Herdr window, then preview what an import would do:

```powershell
pwsh -NoProfile -File ~/.claude/hooks/hc-claude-resume/hc-claude-backup.ps1 -Import ~/.hc-claude-resume/backups/<file>.json -WhatIf
```

For each Space in the backup, the preview says what it would do, and how many of the Space's sessions are already running:

- **create**: no open Space has the same name, folder and machine, so the Space is created with all its tabs and panes.
- **fill**: the Space is open, but something is missing. A missing tab is created whole. A missing session gets a new pane on the right of its tab. Plain shells aren't added to an open tab, since they hold nothing to restore.
- **skip**: the Space is open and nothing is missing.

Then run the same command without `-WhatIf` to do it. New Spaces and tabs are created without switching your view to them. Each new pane changes to its folder, and a pane with a session runs `claude --resume <id>` in the session's folder.

A session counts as running when any live terminal carries it in its labels. That includes a recovered pane still waiting at the `ask` prompt, so an import never starts a second copy of a session the automatic resume is handling. The running sessions are checked again just before each Space's panes are started.

A restore brings back everything the backup holds, including sessions you ended on purpose since it was made. It's a restore, not a sync. If you don't want one of those sessions back, quit it again.

`-All` creates every Space in the backup, even ones that are open, for example to get a second copy of a layout. Sessions that are running are still never resumed twice; their panes come back as plain shells.

Things to know:

- **The Herdr window must be open.** The import creates Spaces, tabs and panes through `herdr-app`. If it isn't running, the import stops and says so.
- **A session whose transcript is gone** comes back as a plain shell in its folder, and the import says why.
- **Remote Spaces** are created on their machine. Sessions on a remote machine are only in a backup if something labeled them there, and this tool doesn't install a hook on remote machines yet. When a remote pane does carry a session, the import resumes it if the new pane's shell is `bash`, `zsh` or `sh`; otherwise the pane is left as a shell.

## Settings

The settings are kept in `config.json` in `~/.claude/hooks/hc-claude-resume/`. Change them by running the installer with the flag, or edit the file by hand. Each script reads the file every time it runs, so a change applies the next time it's needed.

| Key | Default | Range | Installer flag | What it does |
|---|---|---|---|---|
| `mode` | `ask` | `off`, `ask`, `all` | `-Mode` | What a recovered pane does with its session (see [Resume modes](#resume-modes)). |
| `snapshotMinutes` | `5` | 0 to 1440 | `-SnapshotMinutes` | How often, at most, the hook takes an automatic snapshot. `0` turns automatic snapshots off. |
| `keepSnapshots` | `10` | 1 to 1000 | `-KeepSnapshots` | How many of the newest automatic snapshots are kept. |
| `keepDailySnapshots` | `7` | 0 to 365 | `-KeepDailySnapshots` | For how many days the last snapshot of each day is also kept. |

For example:

```json
{ "mode": "ask", "snapshotMinutes": 5, "keepSnapshots": 10, "keepDailySnapshots": 7 }
```

A missing key takes its default. A value that isn't valid takes its default too, with a one-line warning: from the pane for `mode`, and in `hook.log` for the snapshot settings. If the installer finds a `config.json` it can't read, it saves it as `config.json.bak-<timestamp>` and writes a fresh one.

## Labels

The hook writes two labels on the pane's herdr-core terminal:

| Label | Value |
|---|---|
| `claude.session` | The session id |
| `claude.cwd` | The session's folder when it last started, resumed, compacted or cleared. Resume uses it only when the transcript names no folder. |

Earlier versions also wrote `claude.transcript`. The path could go stale, so the hook now blanks it, and the resume step ignores it.

See them with `hc get <terminal> --json`. The tool never touches `herdr.*` labels, which belong to herdr-app.

### Finding a pane

herdr-core names each terminal by an address such as `t25`, which the Herdr app doesn't show. To match an address to a pane:

- `hc ls` lists every live terminal with its folder and its `where`, the pane's Space and tab written as `Space / tab`.
- `hc get <terminal>` also shows the terminal's title, which Claude Code sets to the conversation's title.
- Inside a pane, `$env:HC_TERMINAL_ID` prints that pane's own address. In Claude Code, type `! $env:HC_TERMINAL_ID`.

`hc` talks to herdr-core directly, so these work from any shell, or with `!` in a Claude Code session. They only read, so they don't affect the terminal you ask about.

## Troubleshooting

The hook appends one line per decision to `hook.log` next to the installed hook, in `~/.claude/hooks/hc-claude-resume/`. It keeps the last 200 lines. Each line names the terminal and says whether the session was labeled, skipped (and why) or cleared, and whether a snapshot was started. Automatic snapshots add lines marked `[backup]`.

The hook always exits successfully and prints nothing, so it can't block or change a Claude session. If the profile step fails, it prints one line starting with `hc-claude-resume:` and leaves the shell working.

## Tests

```powershell
pwsh -NoProfile -File scratch/test_hc_claude_resume.ps1
```

The script needs `hc` on `PATH` and a running herdr-core. It creates and removes a throwaway terminal named `hcr-test`, and it works only on temp copies of the settings and profile.

```powershell
pwsh -NoProfile -File scratch/test_hc_claude_backup.ps1
```

The backup checks use synthetic layouts, labels and transcripts in a temp folder. They also need the Herdr window open: they import a small backup into a throwaway Space named `hcb-test-<id>`, created without switching your view, and close it again. They create and remove a throwaway terminal named `hcb-hook-test`, and run the installer only against a temp home.
