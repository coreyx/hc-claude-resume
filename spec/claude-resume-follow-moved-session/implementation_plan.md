---
status: approved
---

# Resume a session from its transcript, wherever `/cd` moved it

Claude Code's `/cd` moves a session, and its transcript, to another folder, and no hook event tells hc-claude-resume. The recorded `claude.transcript` path then goes stale, and the resume step drops the session instead of resuming it. The `SessionStart` `resume` payload can also report a transcript file that doesn't exist.

This fix changes how the resume step finds the session:

- It finds the transcript by session id, wherever it is.
- It resumes in the session's folder: the one Claude files the transcript under, which follows `/cd`.
- The recorded transcript path is no longer used.

**Related documents**
- [Investigation findings](../../investigations/claude-resume-wrong-folder/findings.md)
- [Original resume spec](../claude-session-resume-after-core-restart/implementation_plan.md)

## User Review Required

> [!IMPORTANT]
> **A resumed session opens in its session folder as of when herdr-core stopped, including after a `/cd`.**
> - It may be a subfolder or a parent of the folder Claude was launched in.
> - Folders Claude's shell `cd`'d into during the session don't count.
>   - Each transcript entry's `cwd` records Claude's shell folder, and that changes whenever a command `cd`s into a subfolder.
>   - So the step takes the most recent folder whose name matches the transcript's project folder. A `/cd` moves the transcript, and a shell `cd` doesn't.
> - The launch folder isn't recorded.

> [!NOTE]
> - **`claude.transcript` is retired.**
>   - The hook stops writing it and blanks it on each `SessionStart`, so older records lose it the next time their session starts.
>   - The resume step ignores it. A clear still blanks all three labels.
> - **`claude.cwd` stays.** It's now the fallback folder: the one the session was in at its last `SessionStart`.
> - **Panes already recorded need no action.** The lookup goes by session id. The panes that had stale transcript paths (t3z and t41) have since been ended with `/exit`, so their labels are gone.
> - **Where transcripts are looked up.** The step searches `<config>/projects/*/<id>.jsonl`. `<config>` is `CLAUDE_CONFIG_DIR` when it's set, otherwise `~/.claude`, the same rule Claude Code uses. The regression script points `CLAUDE_CONFIG_DIR` at a temp folder, so the tests never read real transcripts.
> - **How a project folder is named.** Claude Code names a project folder after the session folder, with every character that isn't a letter or digit replaced by `-`.
>   - The name matches `claude.cwd` for all 25 recorded panes on this machine.
>   - The longest project folder name here is 199 characters, so Claude probably shortens longer paths. When no folder matches, the step falls back to `claude.cwd`.

## Open Questions

None at this time. The folder rule (the session's folder including `/cd`, falling back to `claude.cwd`, with no launch-folder label) was decided in review of the findings. It was refined after implementation showed that a transcript entry's `cwd` follows Claude's shell.

## Proposed Changes

### Resume step

#### [MODIFY] `hc-claude-resume.ps1`
- [x] **TASK-1:** Add `Find-HcClaudeTranscript -SessionId <id> -ProjectsRoot <dir>`.
  - Return the full path of `<ProjectsRoot>/<any project folder>/<id>.jsonl`, or `$null` when no project folder has it. Only direct children of `ProjectsRoot` are checked, never recursively, so subagent transcripts under a session folder can't match.
  - If more than one project folder has the file, return the most recently written one. Claude keeps writing to the original file after a resume from elsewhere, so the newest is the live one.
- [x] **TASK-2:** Add `Get-HcClaudeTranscriptCwd -Path <transcript>`. It returns the folder the session was last in, or `$null`.
  - Read the last 1 MB of the file. If no folder turns up and the file is larger, stream the whole file. Transcripts reach tens of MB, and the tail almost always holds the answer.
  - Walk the lines from the end. Parse only lines that contain `"cwd"` or `"relocatedCwd"`, and skip any line that doesn't parse, such as a line cut at the start of the tail.
  - Return `relocatedCwd` for a `relocated` entry, otherwise `cwd`. `/cd` writes `relocated` entries, so a session stopped straight after a `/cd` still reports its new folder.
- [x] **TASK-8:** Replace `Get-HcClaudeTranscriptCwd` with `Get-HcClaudeSessionFolder -Path <transcript>`. It returns the session's folder, or `$null`.
  - Add `ConvertTo-HcClaudeProjectName -Path <folder>`, which replaces every character that isn't a letter or digit with `-`.
  - A folder is a match when its project name equals the name of the transcript's parent folder, compared case-insensitively, and the folder still exists.
  - Return the most recent matching folder. It can come from `relocatedCwd` (on a `relocated` entry) or from `cwd`.
  - Keep TASK-2's reading strategy:
    1. Walk the last 1 MB from the end, and return the first match.
    2. If there's none and the file is larger, stream the whole file and keep the last match.
  - In the full stream, take the folder out of each candidate line with a regex, not by parsing JSON. A false hit can't do harm, because it must still name a real folder whose project name matches.
  - Update the doc comments to say why the shell's folder isn't used.
- [x] **TASK-3:** Rework `Get-HcClaudeResumeDecision`.
  - Add a `-ProjectsRoot` parameter.
  - After the existing skip checks and the malformed-id clear, it decides in this order:
    1. **Transcript.** Find it with `Find-HcClaudeTranscript`. If none is found, clear: "no transcript for this session under `<ProjectsRoot>`".
    2. **Folder.** Use `Get-HcClaudeSessionFolder` if it returns one. Otherwise use `claude.cwd` if it exists. If neither, clear: "no folder for the session, and `claude.cwd` doesn't exist".
  - The decision gains a `Transcript` field. Its `Reason` says where the folder came from: "folder from transcript" or "folder from `claude.cwd`".
  - Update the comment-based help to match.
- [x] **TASK-4:** Update `Invoke-HcClaudeResume`.
  - Compute `ProjectsRoot`: `$env:CLAUDE_CONFIG_DIR` if set, otherwise `~/.claude`, plus `projects`. Pass it to the decision.
  - The resume notice also names the folder: `Resuming Claude session <8 chars> in <folder> (herdr-core recovery)…`.
  - `clear` still blanks `claude.session`, `claude.cwd` and `claude.transcript`.
  - Update the file header comment, which still describes the transcript label.

### Hook

#### [MODIFY] `hc-claude-session.ps1`
- [x] **TASK-5:** Stop recording the transcript path.
  - `Invoke-SessionStart` writes `claude.session` and `claude.cwd`, and sets `claude.transcript` to empty, so a value left over from before the fix is removed.
  - Remove the use of `$Payload.transcript_path`. Update the header and function help to say why: the `resume` payload's path can name a file that doesn't exist, and `/cd` moves the file without telling the hook.
  - `Invoke-SessionEnd` still blanks all three labels.

### Tests

#### [MODIFY] `scratch/test_hc_claude_resume.ps1`
- [x] **TASK-6:** Update the existing checks for the new behavior, and add the cases listed under Verification Plan.
  - Build a fake `<work>/config/projects/` tree whose project folders are named with `ConvertTo-HcClaudeProjectName` from real temp folders. Fill them with synthetic transcripts: minimal JSON lines with `cwd`, `relocatedCwd` and `type` fields.
  - Pass `-ProjectsRoot` to the decision.
  - Set `CLAUDE_CONFIG_DIR` in the throwaway terminal for the live resume-step checks.
  - Update the old cases "missing transcript clears" and "SessionStart labels the terminal" to the new rules.

### Docs

#### [MODIFY] `README.md`
- [x] **TASK-7:** Bring the README in line with the fix.
  - Labels table: drop `claude.transcript`, and describe `claude.cwd` as the folder at the session's last start and the fallback for resume.
  - "What gets resumed":
    - The session comes back in its own folder, including after `/cd`, but not in a subfolder Claude's shell `cd`'d into.
    - It's cleared only when its transcript can't be found, or when no folder can be determined and `claude.cwd` is gone.
  - Mention that `CLAUDE_CONFIG_DIR` is honored.

## Verification Plan

### Automated Tests
Extend `scratch/test_hc_claude_resume.ps1` and run it with `pwsh -NoProfile -File scratch/test_hc_claude_resume.ps1`. Every existing check must still pass, plus:

1. **Moved transcript.** The transcript is in the project folder for `<b>`, while `claude.cwd` names `<a>`. The decision is resume, `Transcript` is the `<b>` file, and `Cwd` is `<b>`.
2. **Stale `claude.transcript` label.** The label names a file that doesn't exist, but the transcript is found by id. The decision is resume.
3. **Shell `cd` into a subfolder.** The last entries' `cwd` is `<b>\sub`, and the transcript is under `<b>`'s project folder. `Cwd` is `<b>`, not `<b>\sub`.
4. **`/cd` as the last thing.** The last entry is `relocated`, with `relocatedCwd` `<b>`, and the transcript is under `<b>`'s project folder. `Cwd` is `<b>`.
5. **No matching folder in the transcript.** Every entry's folder is outside the project folder. `Cwd` falls back to `claude.cwd`.
6. **The matching folder was deleted.** `Cwd` falls back to `claude.cwd`.
7. **Neither works.** No matching folder, and `claude.cwd` is gone. Clear.
8. **Not found anywhere.** Clear.
9. **Large transcript.** The matching entry sits 2 MB before the end, behind a long line with no folder. It's still found.
10. **Truncated first line.** A tail that starts mid-line doesn't throw.
11. **Two copies of the transcript.** The newer one is chosen.
12. **Project name.** `ConvertTo-HcClaudeProjectName` turns `C:\Users\x\my.repo` into `C--Users-x-my-repo`.
13. **Hook.** `SessionStart` writes `claude.session` and `claude.cwd`, and blanks an existing `claude.transcript`.
14. **Resume step, live in the throwaway terminal.** With `CLAUDE_CONFIG_DIR` pointing at the fake tree, the stand-in `claude` runs `--resume <id>` from the session folder the transcript gives, not from `claude.cwd`.

### Manual Verification
1. **Reinstall.** Run `pwsh -NoProfile -File install.ps1`. It replaces the installed scripts.
2. **Dry run against real panes, with no restart.** In any shell, run:

   ```powershell
   $env:HC_TERMINAL_ID=''
   . ~/.claude/hooks/hc-claude-resume/hc-claude-resume.ps1
   foreach ($a in (hc ls --json | ConvertFrom-Json).terminals.address) {
     $t = hc get $a --json | ConvertFrom-Json
     if ($t.labels.'claude.session') {
       "$a " + (Get-HcClaudeResumeDecision -Terminal $t -ProcessId $t.pid -Environment @{} -ProjectsRoot ~/.claude/projects).Reason
     }
   }
   ```

   Every recorded pane should report a `resume` reason, and none should name a subfolder its Claude only `cd`'d into. This only reads, and it starts nothing.
3. **`/cd` then compact.** In a throwaway Claude pane, run `/cd` into a subfolder, then `/compact`. `hc get <t> --json` should show `claude.cwd` as the subfolder and `claude.transcript` blank.
4. **Deferred to the stop/start test**, after the resume-modes spec: a pane that used `/cd` comes back in its new folder, and a pane whose Claude only `cd`'d into a subfolder comes back in its session folder.
