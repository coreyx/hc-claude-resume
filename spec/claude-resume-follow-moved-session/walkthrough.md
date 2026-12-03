# Walkthrough: Resume a session from its transcript, wherever `/cd` moved it

The resume step now finds a session's transcript by its id, in whichever project folder Claude filed it under. It resumes the session in the session's own folder, which it reads from that transcript, so a session moved with `/cd` comes back where it was. The hook no longer records the transcript path, which went stale after `/cd` and caused sessions to be dropped.

**Related documents**
- [Implementation plan](implementation_plan.md)
- [Investigation findings](../../investigations/claude-resume-wrong-folder/findings.md)

## What Was Implemented

### 1. Resume step (`hc-claude-resume.ps1`)
- **`Find-HcClaudeTranscript`** looks for `<id>.jsonl` in each direct child of Claude's projects folder. If more than one copy exists, it returns the most recently written.
- **`ConvertTo-HcClaudeProjectName`** gives the name Claude Code uses for a folder's project folder: every character that isn't a letter or digit becomes `-`.
- **`Get-HcClaudeSessionFolder`** returns the session's folder: the most recent `cwd` or `relocatedCwd` in the transcript whose project name matches the transcript's project folder and which still exists.
  - This rule replaced TASK-2's "last `cwd`". Implementation showed that a transcript entry's `cwd` follows Claude's shell into subfolders. The plan was reopened, revised and approved again as TASK-8.
  - The function reads 1 MB from the end, then 16 MB, then 128 MB, and only then the whole file.
    - The plan said 1 MB, then the whole file. The widening was added because one real 557 MB transcript took 17 s with the plan's approach and takes 0.45 s with widening, with the same result.
    - In that transcript, Claude's shell had stayed in a subfolder for the last 4 MB.
- **`Get-HcClaudeResumeDecision`** takes `-ProjectsRoot`. It finds the transcript and takes the session folder from it, falling back to `claude.cwd`. It clears only when no transcript exists, or when no folder can be found. It ignores `claude.transcript`, and its result carries `Transcript`.
- **`Invoke-HcClaudeResume`** looks under `CLAUDE_CONFIG_DIR`, or `~/.claude` when that isn't set. The resume notice now names the folder.

### 2. Hook (`hc-claude-session.ps1`)
- **`Invoke-SessionStart`** writes `claude.session` and `claude.cwd`, and blanks `claude.transcript`. A comment explains why the payload's `transcript_path` isn't trusted.

### 3. Tests (`scratch/test_hc_claude_resume.ps1`)
- **Fake config folder.** Tests build a fake Claude config folder with synthetic transcripts. The project folder names are made with `ConvertTo-HcClaudeProjectName`.
- **New cases.** Moved transcript, stale label, shell `cd` into a subfolder, `/cd` as the last entry, the two fallbacks, found nowhere, two copies, a large file, a tail that starts mid-line, the whole-file stream, and project naming.
- **Changed cases.**
  - The hook check now expects `claude.transcript` blanked.
  - The live resume check runs with `CLAUDE_CONFIG_DIR` pointing at the fake folder. It expects the session folder from the transcript, not `claude.cwd` or the subfolder.

### 4. Docs
- **`README.md`:**
  - the labels table drops `claude.transcript`;
  - "What gets resumed" covers `/cd`, a shell `cd` and the fallbacks;
  - it notes that `CLAUDE_CONFIG_DIR` is honored.
- **`investigations/claude-resume-wrong-folder/findings.md`:** corrected. A shell `cd` into a child folder does persist, and the transcript's `cwd` follows it.

## Verification & Test Results

### Automated Tests
Ran `pwsh -NoProfile -File scratch/test_hc_claude_resume.ps1`. All 49 checks passed (exit 0), with 12 checks new to this spec.

| Plan item | What was verified | Result |
|---|---|---|
| 1 | Moved transcript: resumes in the new folder, with the new file | **Passed** |
| 2 | A stale `claude.transcript` label is ignored | **Passed** |
| 3 | A shell `cd` into a subfolder resumes in the session folder | **Passed** |
| 4 | `/cd` as the last entry resumes in the relocated folder | **Passed** |
| 5 | No matching folder falls back to `claude.cwd` | **Passed** |
| 6 | A deleted session folder falls back to `claude.cwd` | **Passed** |
| 7 | No folder and no `claude.cwd`: cleared | **Passed** |
| 8 | Transcript found nowhere: cleared | **Passed** |
| 9 | A folder behind a 2 MB line is found, by a wider tail and by the whole-file stream | **Passed** |
| 10 | A tail that starts mid-line doesn't throw | **Passed** |
| 11 | With two copies, the newer one wins | **Passed** |
| 12 | Project naming | **Passed** |
| 13 | `SessionStart` labels session and folder, and blanks `claude.transcript` | **Passed** |
| 14 | Live in the throwaway terminal: `claude --resume <id>` runs in the session folder, and the notice names it | **Passed** |

### Regression Testing
The same script's 37 earlier checks still pass, adjusted where the plan changed them: skips, malformed id, the hook's `SessionEnd` handling, bad input, the resume step's clear, the installer, and cleanup. There are no other `scratch/test_*` scripts.

### Checks against real data
These were read-only, using the repo copy, not the installed one.
- **Every recorded pane.** A dry run of the decision against all 25 recorded panes gives `resume: folder from transcript` for each. Each folder equals that pane's `claude.cwd`. This includes this session's own pane, where the first rule would have chosen a subfolder Claude's shell had `cd`'d into.
- **The largest transcripts** (557, 243 and 183 MB): the session folder is found in 0.45 s, 5 ms and 3 ms.
- **The test session in the investigation.** `claude --resume <id>`, run from another folder, found the moved session and kept writing to its file.

### Live check after reinstall (manual step 3)
This ran in a throwaway terminal with the installed scripts and Claude Code 2.1.335. All four checks **passed**:

| Step | Labels | Resume decision |
|---|---|---|
| Start in `herdr` | `claude.cwd` is `herdr`, `claude.transcript` blank | – |
| `/cd hc-claude-resume` | still `herdr`: no hook event, the original bug | **resume, folder from transcript, in `hc-claude-resume`**. The transcript had moved to that project. |
| `/clear` | new session, with `claude.cwd` `hc-claude-resume` and `claude.transcript` blank | – |
| `/exit` | labels cleared | – |

The first attempt stopped at Claude's trust prompt for `hc-claude-resume`, which wasn't answered for you. It was rerun after you trusted the folder.

## Manual Verification
1. **Reinstall.** From the repo, run `pwsh -NoProfile -File install.ps1`. The running panes keep the old hook until their next `SessionStart`, and the new resume step applies at the next recovery.
2. **Dry run, with no restart.** At a PowerShell prompt, from the repo folder, run:

   ```powershell
   pwsh -NoProfile -File scratch/dry_run_resume.ps1
   ```

   It prints one line per recorded pane: the address, the action, the reason, and the folder the session would resume in. Every pane should show `resume` and `folder from transcript`. It only reads, so it changes no labels and starts nothing.

   This replaces the plan's inline command, which had two problems:
   - It reads `.terminals.address`, which PowerShell resolves to an array method.
   - It's too long to paste reliably, because the terminal's line wrapping can break it.
3. **`/cd`, then compact.** In a throwaway Claude pane, `/cd` into a subfolder, then `/compact`. `hc get <t> --json` should show `claude.cwd` as the subfolder and no `claude.transcript` value.
4. **Deferred to the stop/start test**, after the resume-modes spec:
   - a pane moved with `/cd` comes back in its new folder;
   - a pane whose Claude only `cd`'d into a subfolder comes back in its session folder.

## Follow-ups
- **Resume modes** (off, ask, all; ask by default) are next, as their own spec. Then comes the stop/start test.
- **`CwdChanged` never fired** in Claude Code 2.1.334 for `/cd` or for a shell `cd`. If a later version fires it, the hook could keep `claude.cwd` current. It isn't needed for resume.
- **Paths over about 200 characters.** Claude Code appears to shorten their project folder names, so the match fails and resume falls back to `claude.cwd`.
