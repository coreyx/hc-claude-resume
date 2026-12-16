# hc-claude-resume

Brings Claude Code sessions back in [Herdr](https://herdr.dev) panes after herdr-core is stopped and started again, or after a reboot.

When herdr-core stops, it ends every program in its terminals. When it starts again, each kept terminal comes back with a fresh shell, by design: herdr-core never reruns a terminal's program. Your Spaces and tabs come back, but the Claude Code session that was running in each pane does not. Neither herdr-core nor herdr-app records which session a pane held. [The investigation](investigations/claude-sessions-not-restored-after-core-restart/findings.md) has the details.

hc-claude-resume adds the missing piece on your side, without changing Herdr:

1. **A Claude Code hook** (`hc-claude-session.ps1`). When a session starts, it records the session on its herdr-core terminal as labels. herdr-core keeps labels when it recovers a terminal.
2. **A PowerShell profile step** (`hc-claude-resume.ps1`). When a recovered terminal's shell starts, it reads those labels, finds the session's transcript, and runs `claude --resume <id>` in the session's folder. By default it asks first (see [Resume modes](#resume-modes)).
3. **A backup script** (`hc-claude-backup.ps1`). It saves your Spaces, tabs, panes and their Claude sessions to a file, automatically as you work and whenever you ask, and restores whatever is missing from such a file into the Herdr window. It's the fallback for when the automatic resume can't help (see [Backup and restore](#backup-and-restore)). A small helper, `hc-claude-snapshot.ps1`, starts the automatic snapshots.

It's for Windows, with PowerShell 7 (`pwsh`) as the pane shell. It was built against herdr-core 0.1.22 and herdr-app 0.1.17.

Spaces on Linux machines that Herdr connects to get the same protection, through a bash version of the hook and the resume step (`hc-claude-session.sh` and `hc-claude-resume.sh`) installed on each machine. Backups taken on Windows include those Spaces. See [Remote machines](#remote-machines).

## Install

From this folder:

```powershell
pwsh -NoProfile -File install.ps1
```

The installer:

- copies the four scripts to `~/.claude/hooks/hc-claude-resume/`;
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

A pane where Claude was open but had no conversation yet has nothing to resume (see [What gets resumed](#what-gets-resumed)). It asks instead:

```
Start a new Claude session in <folder>? (session 1a2b3c4d had no conversation to resume) [Y/n]
```

Enter or `y` starts a new `claude` in that folder, and `n` leaves a shell and forgets the session. In `all` mode the new session starts straight away.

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
- The session's transcript still exists.

When the transcript doesn't exist, the pane starts a **new** Claude session in the session's folder (`claude.cwd`) instead, asking first in `ask` mode. Claude Code writes a transcript only once something is typed, even a local command like `/reload-plugins`, so a pane where Claude sat unused has none. Claude Code also deletes old transcripts, after 30 days by default. Either way the pane ran Claude, so a fresh Claude is the closest thing to what was there. If that folder is gone too, the step clears the record and says why.

The session comes back in its own folder, as of when herdr-core stopped:

- **After `/cd`:** a session you moved with `/cd` comes back in the folder you moved it to. `/cd` moves the session's transcript, and the step finds the transcript by session id, wherever it is.
- **After a shell `cd`:** a session whose Claude ran commands in a subfolder comes back in the session's folder, not that subfolder.
- **When no folder can be found:** if the transcript names no folder that still exists, the session resumes in `claude.cwd`. If that's gone too, the record is cleared.

Transcripts are looked up under `CLAUDE_CONFIG_DIR` when it's set, otherwise under `~/.claude`, the same as Claude Code.

These are skipped on purpose:

- **Claude started in a nested shell** (you typed `pwsh`, then `claude`). Only the pane's root shell is tracked.
- **Claude started by Claude**, for example a tool running `claude -p`.
- **Agents started by an orchestrator** such as Borg, which set an environment variable on each agent (`BORG_AGENT` for Borg). The hook leaves any Claude with one of the [`skipVariables`](#settings) set alone at once, so the agent's start doesn't wait for the checks above.
- **Print mode** (`-p` / `--print`), which has no interactive session to return to.
- **Subagents**, which aren't sessions of their own.
- **Shells started by Claude**, which have `CLAUDECODE` set, so a command Claude runs never starts another Claude.

Resume runs plain `claude --resume <id>`. Flags from the original launch, such as `--model` or a permission mode, aren't replayed; your Claude settings apply.

`hc server restart` and `hc update` are meant to hand running programs over without ending them, so Claude should keep running through those, with nothing to resume.

## Backup and restore

The automatic resume depends on herdr-core bringing your terminals back with their labels. When it can't, for example after a crash that loses the layout, after closing a Space by mistake, or when a pane's terminal was ended, the backup is how you get your Spaces and sessions back.

### What a backup holds

A backup is a JSON file with every Space in the Herdr window, on this computer and on each machine added to `hc` (see [Remote machines](#remote-machines)): its name, folder, machine and id, its tabs in order with their names and ids, and each tab's panes as they're split. Herdr keeps a Space's and a tab's id when you rename it, which is how `-MatchRenamed` finds them again (see [Restoring](#restoring)). For each pane it keeps:

- the folder its shell is in, which follows `cd` and `Set-Location`, and, when that's not where its terminal started, the starting folder too;
- its terminal's address, such as `t1x`, which tells apart panes that started in the same folder;
- its name, if you gave it one. To name a pane, right-click inside it and choose **Rename** (Shift+right-click if the pane's program takes right-clicks);
- when Claude was running there, the session id and the session's folder.

It doesn't hold pane sizes, which Herdr doesn't record anywhere a backup can read, the screen contents, which programs other than Claude were running, or the sessions' transcripts. The transcripts stay where Claude Code keeps them; a backup is only useful while they exist.

### When backups are made

- **Automatically**, in the background, at most once every `snapshotMinutes` (5 by default), when:
  - a Claude session starts or resumes;
  - a pane's shell starts: a new tab, a new split, or a recovered pane. Shells that Claude starts for its own commands don't count;
  - you end a Claude session with `/exit`, Ctrl+D or by logging out, so the backup knows the pane is now a shell.

  A session ended by stopping herdr-core doesn't start one: while herdr-core stops, terminals are ending, and a snapshot then could record panes as shells that still had sessions. Nothing waits for a snapshot, so neither Claude nor your shell is held up. A change made within `snapshotMinutes` of the last snapshot is saved by the next one after that. A snapshot that would equal the newest one isn't written again. After a herdr-core restart, every pane's shell starts at once; a lock file in the backups folder lets only one of them start the snapshot.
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
- **fill**: the Space is open, but something is missing. A missing tab is created whole and moved back to its place among the Space's tabs. In a tab that's open, only the panes it lost come back (see below).

Most tabs have no name, so an open tab is matched to a backed-up one by the terminals it still shows, then by name, then by a running session, and only then by its position. Each open tab is matched once. So closing a Space's first tab brings that tab back, instead of filling the tab that moved into its place.
- **skip**: the Space is open and nothing is missing.
- **skip: `<machine>` can't be reached** or **isn't added**: the Space is on another machine that is down or has been removed from `hc`, so nothing can be made there. This holds even with `-All`.

Then run the same command without `-WhatIf` to do it. New Spaces and tabs are created without switching your view to them. Each new pane changes to the folder its shell was in and gets its name back, and a pane with a session runs `claude --resume <id>` in the session's folder.

In a tab that's open, the panes are matched one by one, so a pane that's still there is never added twice:

- **A pane with a conversation** (a session with a transcript) comes back if no live terminal carries its session.
- **A pane without one** (a shell, or a Claude pane with nothing typed yet) is matched to the tab's other panes: first by its terminal, then by its name, then by the folder its shell is in now, then by order. Only the ones left over come back, a Claude pane as a new Claude session and a shell as a shell.
- **Placement:** a restored pane goes beside its old neighbor, split the same way: right of it in a row, below it in a column, swapped to come first if it came first before. With no neighbor left in its row or column, it goes at the right of the tab. Herdr gives it its default size.
- **Names:** a pane that's still there but has no name gets its old name back. A pane you've renamed since keeps the name you gave it.

The preview lists each pane it would add and where, for example `add shell 'logs' in <folder>, right of <folder>`. Running the import again after it's done adds nothing.

A session counts as running when any live terminal carries it in its labels. That includes a recovered pane still waiting at the `ask` prompt, so an import never starts a second copy of a session the automatic resume is handling. The running sessions are checked again just before each Space's panes are started.

A restore brings back everything the backup holds, including sessions you ended on purpose since it was made. It's a restore, not a sync. If you don't want one of those sessions back, quit it again.

`-All` creates every Space in the backup, even ones that are open, for example to get a second copy of a layout. Sessions that are running are still never resumed twice; their panes come back as plain shells.

`-MatchRenamed` also finds Spaces you've renamed or moved to another folder since the backup, and fills them instead of creating them again:

```powershell
pwsh -NoProfile -File ~/.claude/hooks/hc-claude-resume/hc-claude-backup.ps1 -Import ~/.hc-claude-resume/backups/<file>.json -MatchRenamed -WhatIf
```

With it, an open Space on the same machine is matched first by its id, then, for backups made before ids were recorded, by a terminal it still holds that started where the backed-up pane did, or by a backed-up session running in it, and only then by name and folder. Each open Space is matched once. Tabs are matched by id first too, so a renamed tab is filled rather than created again. The Space and its tabs keep their new names and folder; the preview says so, as in `open as 'api-v2'`, `open in <folder>`, or both.

Things to know:

- **The Herdr window must be open.** The import creates Spaces, tabs and panes through `herdr-app`. If it isn't running, the import stops and says so.
- **A session whose transcript is gone** comes back as a new Claude session in its folder, since Claude was running there but has nothing to resume.
- **Remote Spaces** are created on their machine, and an open one is filled like a local one. See [Remote machines](#remote-machines).
- **A Space renamed or moved to another folder since the backup** counts as missing without `-MatchRenamed`, because Spaces are then matched by name, folder and machine. The import creates it again under its old name, beside the renamed one, and panes whose sessions are still running come back as shells. Preview with `-WhatIf` first: when an open Space looks like the renamed one, its `create` line ends `(open as '<name>'? add -MatchRenamed to fill it instead)`. Add `-MatchRenamed`, use a backup taken after the change, or rename the Space back before importing.
- **A Space that was closed**, or lost with the layout, is created again even with `-MatchRenamed`, since there's no open Space to match.

## Remote machines

Herdr can show Spaces from other machines that `hc` reaches over SSH (`hc machine add`). Each machine's herdr-core keeps its own terminals and its own Spaces, so the parts that run in a pane's shell have to be installed there too. This covers Linux machines with bash.

### What it does there

- **Resume:** after that machine's herdr-core restarts, its panes pick up their Claude sessions the same way as on Windows, with the same [modes](#resume-modes), prompts and [rules](#what-gets-resumed).
- **Backups:** the export on Windows reads each connected machine's layout as well as this computer's, so a backup holds the Spaces of every machine, this computer's first. A remote pane's session folder is its `claude.cwd` label. The Linux side takes no snapshots of its own: a change there is saved by the next snapshot on Windows.
- **A machine that can't be reached** keeps the Spaces it had in the newest earlier backup. The export says so (in `hook.log` for an automatic snapshot), for example `<machine> couldn't be reached (...); kept its 2 Spaces from auto-<date>-<time>.json`. Without that, a snapshot taken while the machine is down would drop its Spaces. A machine that doesn't answer within 20 seconds counts as unreachable, so a snapshot can take that much longer while one is down.
- **Restoring:** the import asks each reachable machine, once, which of its missing sessions still have a transcript, and where each was last. One with a transcript is resumed in that folder; one without, a Claude pane with nothing typed yet, gets a new Claude session. When the machine can't answer (the scripts aren't installed there, say), the import resumes the session anyway and the preview adds `(not checked on <machine>)`. Commands are sent only when the new pane's shell is `bash`, `zsh` or `sh`; otherwise the pane is left as a shell.

Remote Spaces are matched by machine name, as `hc machine ls` shows it. Renaming a machine in `hc` makes an import treat its open Spaces as missing.

### Requirements

On each Linux machine: bash 4 or later, `jq`, and `hc` on `PATH` (it is there in herdr-core terminals). Claude Code must be the one that runs in the panes, installed the usual way.

### Installing on a machine

There's no installer for Linux; these are the steps, for an Ansible role or by hand. Each [release](https://github.com/coreyx/hc-claude-resume/releases) has a `hc-claude-resume-linux-<version>.tar.gz`, with a `SHA256SUMS` file to check it against (`sha256sum -c SHA256SUMS`). It holds the two scripts, already executable, and the README and changelog, all at its top level, so it unpacks straight into the install folder. `build-linux-release.ps1 -Version <version>` builds it from the current commit.

1. **The scripts.** Copy `hc-claude-session.sh` and `hc-claude-resume.sh` to `~/.claude/hooks/hc-claude-resume/` of the user the panes run as, executable (mode 755). The hook writes `hook.log` there, so the folder must be writable by that user.

2. **The hooks.** On a machine whose Claude Code settings are managed, give the hooks a file of their own, `/etc/claude-code/managed-settings.d/hc-claude-resume.json`. Claude Code merges hooks from every settings file. The command needs the script's absolute path:

   ```json
   {
     "hooks": {
       "SessionStart": [
         { "hooks": [{ "type": "command", "command": "/home/<user>/.claude/hooks/hc-claude-resume/hc-claude-session.sh", "timeout": 10 }] }
       ],
       "SessionEnd": [
         { "hooks": [{ "type": "command", "command": "/home/<user>/.claude/hooks/hc-claude-resume/hc-claude-session.sh", "timeout": 10 }] }
       ]
     }
   }
   ```

   On a machine without managed settings, put the same `hooks` key in `~/.claude/settings.json` instead, next to any hooks already there.

3. **The resume step.** Add this block to the user's `~/.bashrc`. It runs only in interactive shells inside a herdr-core terminal:

   ```bash
   # >>> hc-claude-resume >>>
   if [[ $- == *i* && -n "${HC_TERMINAL_ID:-}" && -f ~/.claude/hooks/hc-claude-resume/hc-claude-resume.sh ]]; then
       source ~/.claude/hooks/hc-claude-resume/hc-claude-resume.sh
   fi
   # <<< hc-claude-resume <<<
   ```

4. **The settings (optional).** To use a mode other than `ask`, write `~/.claude/hooks/hc-claude-resume/config.json`, for example `{ "mode": "all" }`. [`skipVariables`](#settings) works there too, with the same default, `["BORG_AGENT"]`. The hook command stays as it is: bash starts in milliseconds, and the script checks the variables before anything else. The snapshot settings don't apply on Linux.

### Checking it

Start `claude` in a new pane on the machine, then, from anywhere:

```bash
hc get <machine>/<terminal> --json
```

Its `labels` should show `claude.session` and `claude.cwd`. On the machine, `~/.claude/hooks/hc-claude-resume/hook.log` should have a line ending `labeled (source=startup)`. If it says `skipped`, the rest of the line says why; if there's no line at all, Claude Code didn't run the hook, so check the settings file. Quitting with `/exit` should clear the labels.

To check what the import would learn from the machine, run the check yourself:

```bash
hc exec --on <machine> bash .claude/hooks/hc-claude-resume/hc-claude-resume.sh --check <session id>
```

It prints the id, the transcript (or `none`) and the session's folder, separated by tabs.

## Settings

The settings are kept in `config.json` in `~/.claude/hooks/hc-claude-resume/`. Change them by running the installer with the flag, or edit the file by hand. Each script reads the file every time it runs, so a change applies the next time it's needed.

| Key | Default | Range | Installer flag | What it does |
|---|---|---|---|---|
| `mode` | `ask` | `off`, `ask`, `all` | `-Mode` | What a recovered pane does with its session (see [Resume modes](#resume-modes)). |
| `snapshotMinutes` | `5` | 0 to 1440 | `-SnapshotMinutes` | How often, at most, an automatic snapshot is taken. `0` turns automatic snapshots off. |
| `keepSnapshots` | `10` | 1 to 1000 | `-KeepSnapshots` | How many of the newest automatic snapshots are kept. |
| `keepDailySnapshots` | `7` | 0 to 365 | `-KeepDailySnapshots` | For how many days the last snapshot of each day is also kept. |
| `skipVariables` | `["BORG_AGENT"]` | variable names | `-SkipVariables` | Environment variables that mark a Claude the hook leaves alone, such as an orchestrator's agents. `[]` turns this off. |

For example:

```json
{ "mode": "ask", "snapshotMinutes": 5, "keepSnapshots": 10, "keepDailySnapshots": 7, "skipVariables": ["BORG_AGENT"] }
```

**Skip variables.** When any of the `skipVariables` is set to something other than an empty string in a Claude's environment, the hook does nothing for it: it isn't recorded or resumed, no snapshot is started, and nothing is written to `hook.log`, which would otherwise fill up with agent starts. Borg, for example, starts its agents with `claude -p` inside a pane. The hook would skip them anyway, but only after a check that takes a few seconds of each agent's start. Give the installer the full list, as a list or comma-separated; it replaces the current one, and `-SkipVariables ''` turns the skip off:

```powershell
pwsh -NoProfile -File install.ps1 -SkipVariables BORG_AGENT,MY_AGENT_ID
```

Names must be plain variable names: letters, digits and `_`, not starting with a digit. When Claude Code runs hooks with Git Bash, as it does when Git for Windows is installed, the installer also puts the check in the hook command in `settings.json`, so a skipped agent doesn't even wait for PowerShell to start. That copy is written by the installer, so after editing `skipVariables` in `config.json` by hand, run the installer again. The installer says where the check runs.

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

The hook appends one line per decision to `hook.log` next to the installed hook, in `~/.claude/hooks/hc-claude-resume/`. It keeps the last 200 lines. Each line names the terminal and says whether the session was labeled, skipped (and why) or cleared, and whether a snapshot was started. A Claude with one of the [`skipVariables`](#settings) set leaves no line. Automatic snapshots add lines marked `[backup]`. Snapshots started by a pane's shell aren't logged when they start, only when they write something.

The hook always exits successfully and prints nothing, so it can't block or change a Claude session. If the profile step fails, it prints one line starting with `hc-claude-resume:` and leaves the shell working.

## Tests

```powershell
pwsh -NoProfile -File scratch/test_hc_claude_resume.ps1
```

The script needs `hc` on `PATH` and a running herdr-core. It creates and removes a throwaway terminal named `hcr-test`, and it works only on temp copies of the settings and profile.

```powershell
pwsh -NoProfile -File scratch/test_skip_agent_variables.ps1
```

The skip-variable checks need the same, with Git for Windows for the hook-command checks. They create and remove a throwaway terminal named `hcs-test-<id>`, and run the installer only against temp files.

```powershell
pwsh -NoProfile -File scratch/test_hc_claude_backup.ps1
```

The backup checks use synthetic layouts, labels, machines and transcripts in a temp folder, with a stand-in for `hc exec` on other machines. They also need the Herdr window open: they import small backups into throwaway Spaces named `hcb-test-<id>`, created without switching your view, close a pane and a tab in one to restore them, and close each Space again. Closed Spaces show up in Herdr's recently closed list. They create and remove a throwaway terminal named `hcb-hook-test`, and run the installer only against a temp home.

```bash
bash scratch/test_hc_claude_remote.sh
```

The Linux scripts' checks run on Linux with bash and `jq`; WSL works (`wsl bash scratch/test_hc_claude_remote.sh` from this folder). They need no herdr-core: a stand-in `hc`, a fake `/proc` tree and a fake Claude projects folder live in a temp folder, and `script` gives the prompt a terminal to answer in.
