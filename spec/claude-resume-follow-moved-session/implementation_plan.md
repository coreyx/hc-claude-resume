---
status: approved
---

# Resume a session from its transcript, wherever `/cd` moved it

Claude Code's `/cd` moves a session, and its transcript, to another folder, and no hook event tells hc-claude-resume. The recorded `claude.transcript` path then goes stale, and the resume step drops the session instead of resuming it. The `SessionStart` `resume` payload can also report a transcript file that doesn't exist.

This fix changes how the resume step finds the session:

- It finds the transcript by session id, wherever it is.
- It resumes in the folder the session was last in, which it reads from the transcript.
- The recorded transcript path is no longer used.

**Related documents**
- [Investigation findings](../../investigations/claude-resume-wrong-folder/findings.md)
- [Original resume spec](../claude-session-resume-after-core-restart/implementation_plan.md)

## User Review Required

> [!IMPORTANT]
> **A resumed session opens in its latest folder.** That's the folder it was in when herdr-core stopped, including after a `/cd`. It may be a subfolder or parent of the folder Claude was launched in. The launch folder isn't recorded.

> [!NOTE]
> - **`claude.transcript` is retired.**
>   - The hook stops writing it and blanks it on each `SessionStart`, so older records lose it the next time their session starts.
>   - The resume step ignores it. A clear still blanks all three labels.
> - **`claude.cwd` stays.** It's now the fallback folder: the one the session was in at its last `SessionStart`.
> - **Panes already recorded are fixed without action.** The two panes with stale transcript paths (t3z and t41) resume correctly once the fix is installed, because the lookup goes by session id.
> - **Where transcripts are looked up.** The step searches `<config>/projects/*/<id>.jsonl`. `<config>` is `CLAUDE_CONFIG_DIR` when it's set, otherwise `~/.claude`, the same rule Claude Code uses. The regression script points `CLAUDE_CONFIG_DIR` at a temp folder, so the tests never read real transcripts.

## Open Questions

None at this time. The folder rule (latest folder, falling back to `claude.cwd`, with no launch-folder label) was decided in review of the findings.

## Proposed Changes

### Resume step

#### [MODIFY] `hc-claude-resume.ps1`
- [x] **TASK-1:** Add `Find-HcClaudeTranscript -SessionId <id> -ProjectsRoot <dir>`.
  - Return the full path of `<ProjectsRoot>/<any project folder>/<id>.jsonl`, or `$null` when no project folder has it. Only direct children of `ProjectsRoot` are checked, never recursively, so subagent transcripts under a session folder can't match.
  - If more than one project folder has the file, return the most recently written one. Claude keeps writing to the original file after a resume from elsewhere, so the newest is the live one.
- [ ] **TASK-2:** Add `Get-HcClaudeTranscriptCwd -Path <transcript>`. It returns the folder the session was last in, or `$null`.
  - Read the last 1 MB of the file. If no folder turns up and the file is larger, stream the whole file. Transcripts reach tens of MB, and the tail almost always holds the answer.
  - Walk the lines from the end. Parse only lines that contain `"cwd"` or `"relocatedCwd"`, and skip any line that doesn't parse, such as a line cut at the start of the tail.
  - Return `relocatedCwd` for a `relocated` entry, otherwise `cwd`. `/cd` writes `relocated` entries, so a session stopped straight after a `/cd` still reports its new folder.
- [ ] **TASK-3:** Rework `Get-HcClaudeResumeDecision`.
  - Add a `-ProjectsRoot` parameter.
  - After the existing skip checks and the malformed-id clear, it decides in this order:
    1. **Transcript.** Find it with `Find-HcClaudeTranscript`. If none is found, clear: "no transcript for this session under `<ProjectsRoot>`".
    2. **Folder.** Use `Get-HcClaudeTranscriptCwd` if that folder exists. Otherwise use `claude.cwd` if it exists. If neither exists, clear: "neither the session's last folder nor `claude.cwd` exists".
  - The decision gains a `Transcript` field. Its `Reason` says where the folder came from: "folder from transcript" or "folder from `claude.cwd`".
  - Update the comment-based help to match.
- [ ] **TASK-4:** Update `Invoke-HcClaudeResume`.
  - Compute `ProjectsRoot`: `$env:CLAUDE_CONFIG_DIR` if set, otherwise `~/.claude`, plus `projects`. Pass it to the decision.
  - The resume notice also names the folder: `Resuming Claude session <8 chars> in <folder> (herdr-core recovery)…`.
  - `clear` still blanks `claude.session`, `claude.cwd` and `claude.transcript`.
  - Update the file header comment, which still describes the transcript label.

### Hook

#### [MODIFY] `hc-claude-session.ps1`
- [ ] **TASK-5:** Stop recording the transcript path.
  - `Invoke-SessionStart` writes `claude.session` and `claude.cwd`, and sets `claude.transcript` to empty, so a value left over from before the fix is removed.
  - Remove the use of `$Payload.transcript_path`. Update the header and function help to say why: the `resume` payload's path can name a file that doesn't exist, and `/cd` moves the file without telling the hook.
  - `Invoke-SessionEnd` still blanks all three labels.

### Tests

#### [MODIFY] `scratch/test_hc_claude_resume.ps1`
- [ ] **TASK-6:** Update the existing checks for the new behavior, and add the cases listed under Verification Plan.
  - Build a fake `<work>/config/projects/<a>/` and `<b>/` tree with synthetic transcripts. The lines are minimal JSON with `cwd`, `relocatedCwd` and `type` fields.
  - Pass `-ProjectsRoot` to the decision.
  - Set `CLAUDE_CONFIG_DIR` in the throwaway terminal for the live resume-step checks.
  - Update the old cases "missing transcript clears" and "SessionStart labels the terminal" to the new rules.

### Docs

#### [MODIFY] `README.md`
- [ ] **TASK-7:** Bring the README in line with the fix.
  - Labels table: drop `claude.transcript`, and describe `claude.cwd` as the folder at the session's last start and the fallback for resume.
  - "What gets resumed": the session comes back in the folder it was last in, including after `/cd`. It's cleared only when its transcript can't be found or neither folder exists.
  - Mention that `CLAUDE_CONFIG_DIR` is honored.

## Verification Plan

### Automated Tests
Extend `scratch/test_hc_claude_resume.ps1` and run it with `pwsh -NoProfile -File scratch/test_hc_claude_resume.ps1`. Every existing check must still pass, plus:

1. **Moved transcript.** The transcript is in project `<b>`, while `claude.cwd` names the folder for `<a>`. The decision is resume, and `Transcript` is the `<b>` file.
2. **Stale `claude.transcript` label.** The label names a file that doesn't exist, but the transcript is found by id. The decision is resume.
3. **Folder from the transcript.** The last entry's `cwd` differs from `claude.cwd`. The decision's `Cwd` is the transcript's.
4. **`/cd` as the last thing.** The last entry is `relocated`, with `relocatedCwd`. `Cwd` is `relocatedCwd`.
5. **No folder in the transcript.** `Cwd` falls back to `claude.cwd`.
6. **The transcript's folder was deleted.** `Cwd` falls back to `claude.cwd`.
7. **Neither folder exists.** Clear.
8. **Not found anywhere.** Clear.
9. **Large transcript.** The folder entry sits 2 MB before the end, behind a long line with no `cwd`. It's still found.
10. **Truncated first line.** A tail that starts mid-line doesn't throw.
11. **Two copies of the transcript.** The newer one is chosen.
12. **Hook.** `SessionStart` writes `claude.session` and `claude.cwd`, and blanks an existing `claude.transcript`.
13. **Resume step, live in the throwaway terminal.** With `CLAUDE_CONFIG_DIR` pointing at the fake tree, the stand-in `claude` runs `--resume <id>` from the transcript's last folder, not from `claude.cwd`.

### Manual Verification
1. **Reinstall.** Run `pwsh -NoProfile -File install.ps1`. It replaces the installed scripts.
2. **Dry run against a real pane, with no restart.** In any shell, run:

   ```powershell
   $env:HC_TERMINAL_ID=''
   . ~/.claude/hooks/hc-claude-resume/hc-claude-resume.ps1
   $t = hc get t41 --json | ConvertFrom-Json
   Get-HcClaudeResumeDecision -Terminal $t -ProcessId $t.pid -Environment @{} -ProjectsRoot ~/.claude/projects
   ```

   The action should be `resume`, with the session's current folder. Repeat for t3z. This only reads, and it starts nothing.
3. **`/cd` then compact.** In a throwaway Claude pane, run `/cd` into a subfolder, then `/compact`. `hc get <t> --json` should show `claude.cwd` as the subfolder and `claude.transcript` blank.
4. **Deferred to the stop/start test**, after the resume-modes spec: a pane that used `/cd` comes back in its latest folder, and t41 comes back instead of being cleared.
