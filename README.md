# hc-claude-resume

Brings Claude Code sessions back in [Herdr](https://herdr.dev) panes after herdr-core is stopped and started again, or after a reboot.

When herdr-core stops, it ends every program in its terminals. When it starts again, each kept terminal comes back with a fresh shell, by design: herdr-core never reruns a terminal's program. Your Spaces and tabs come back, but the Claude Code session that was running in each pane does not. Neither herdr-core nor herdr-app records which session a pane held. [The investigation](investigations/claude-sessions-not-restored-after-core-restart/findings.md) has the details.

hc-claude-resume adds the missing piece on your side, without changing Herdr:

1. **A Claude Code hook** (`hc-claude-session.ps1`). When a session starts, it records the session on its herdr-core terminal as labels. herdr-core keeps labels when it recovers a terminal.
2. **A PowerShell profile step** (`hc-claude-resume.ps1`). When a recovered terminal's shell starts, it reads those labels, finds the session's transcript, and runs `claude --resume <id>` in the session's folder. By default it asks first (see [Resume modes](#resume-modes)).

It's for Windows, with PowerShell 7 (`pwsh`) as the pane shell. It was built against herdr-core 0.1.22 and herdr-app 0.1.17.

## Install

From this folder:

```powershell
pwsh -NoProfile -File install.ps1
```

The installer:

- copies the two scripts to `~/.claude/hooks/hc-claude-resume/`;
- backs up `~/.claude/settings.json` to `settings.json.bak-<timestamp>`, then adds a `SessionStart` and a `SessionEnd` hook. Rewriting the file may change its whitespace;
- adds a marked block to your PowerShell profile (`$PROFILE.CurrentUserAllHosts`), creating the profile if it doesn't exist;
- sets the [resume mode](#resume-modes) to `ask`, or to the mode you pass with `-Mode off|ask|all`.

Running it again is safe. It replaces its own entries rather than adding more, so it also updates an older install. A rerun without `-Mode` keeps the mode you already have. Sessions that were already running when you installed aren't recorded; start Claude again in those panes.

## Uninstall

```powershell
pwsh -NoProfile -File install.ps1 -Uninstall
```

This removes the hooks (after another backup), the profile block, the installed scripts and the mode file. Everything else in both files stays as it was. If the profile held nothing but the block, it is deleted.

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

The mode is kept in `config.json` in `~/.claude/hooks/hc-claude-resume/`, as `{ "mode": "ask" }`, and you can also edit it by hand. Every recovered shell reads the file when it starts, so a change applies at the next recovery. If the file is missing, the mode is `ask`. If it can't be read or names another mode, the mode is also `ask`, and the pane prints a one-line warning.

Sessions are recorded in every mode, including `off`. So after switching from `off` to `ask` or `all`, the next recovery picks up sessions that were recorded while resume was off.

The mode lives in a file, not an environment variable, because a recovered shell inherits herdr-core's environment from when herdr-core started. A change made with `setx` may not reach it until herdr-core is started again from a fresh environment, for example after signing out and back in.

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

The hook appends one line per decision to `hook.log` next to the installed hook, in `~/.claude/hooks/hc-claude-resume/`. It keeps the last 200 lines. Each line names the terminal and says whether the session was labeled, skipped (and why) or cleared.

The hook always exits successfully and prints nothing, so it can't block or change a Claude session. If the profile step fails, it prints one line starting with `hc-claude-resume:` and leaves the shell working.

## Tests

```powershell
pwsh -NoProfile -File scratch/test_hc_claude_resume.ps1
```

The script needs `hc` on `PATH` and a running herdr-core. It creates and removes a throwaway terminal named `hcr-test`, and it works only on temp copies of the settings and profile.
