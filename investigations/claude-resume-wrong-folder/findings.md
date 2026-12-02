# Findings: recorded sessions go stale when Claude changes folder

## Problem

Another session reported two Claude panes in one Space whose records didn't match:

- one was recorded in a subfolder of the folder Claude was launched in;
- its `claude.transcript` label named a file that doesn't exist.

When herdr-core recovers a pane, the resume step checks that file. If it's missing, the step clears the labels, so the session would be dropped instead of resumed.

A check of all 29 recorded panes on this machine found two with this problem. Call them pane A and pane B.

| Pane | Recorded at | `claude.cwd` | `claude.transcript` points to | Where the transcript actually is |
|---|---|---|---|---|
| A | `startup` | `<repo>\spec\<sub>` | `<repo>\spec\<sub>`'s project folder | `<repo>`'s project folder |
| B | `startup` | `<repo>` | `<repo>`'s project folder | `<repo>\spec\<sub>`'s project folder |

A third pane in the same Space started in the subfolder and stayed there. Its labels are consistent.

## Investigation

1. **Labels against disk.** For each recorded pane, I compared the `claude.transcript` label with where `<session id>.jsonl` actually is under `~/.claude/projects/`. Only A and B differ. In both, the file is in the project folder of the other folder: the parent for A, the subfolder for B.
2. **Pane A's transcript.** It has a series of `/cd` commands, each followed by `relocated` entries that carry `relocatedCwd`. Claude Code 2.1.334 has a `/cd <dir>` command. It changes the session's folder and moves the transcript into the new folder's project folder.
3. **Live test.** I ran Claude Code 2.1.334 in a throwaway git repo with a `spec\demo` subfolder. A separate `--settings` file logged the `SessionStart`, `SessionEnd` and `CwdChanged` payloads; user settings weren't touched. The results:

   | Step | Hook event | `cwd` in payload | `transcript_path` in payload | Transcript on disk |
   |---|---|---|---|---|
   | Start in the repo root | `SessionStart` `startup` | root | root project | root project |
   | `/cd spec/demo` | none | – | – | moved to the `spec-demo` project |
   | `! cd ..` (a shell command) | none | – | – | not moved. Claude reset the shell to `spec\demo` afterwards. |
   | `/compact` | `SessionStart` `compact` | `spec\demo` | `spec-demo` project | `spec-demo` project |
   | `/clear` | `SessionEnd` `clear`, then `SessionStart` `clear` (new id) | `spec\demo` | `spec-demo` project | `spec-demo` project |
   | `/exit` | `SessionEnd` `prompt_input_exit` | `spec\demo` | `spec-demo` project | – |
   | `claude --resume <first id>`, run from the repo root | `SessionStart` `resume` | root | **root project, a file that doesn't exist** | stays in the `spec-demo` project |
   | One message, then `/exit` | `SessionEnd` `prompt_input_exit` | root | `spec-demo` project | written to the `spec-demo` file |

4. **What `claude --resume <id>` needs.** It found the session from a different folder than the one whose project holds the transcript. It opened the session in the folder it was run from, and it kept appending to the original file.
5. **Transcript content.** Every transcript entry carries the session's `cwd` at that point. So the folder a session was last in can be read from the end of its transcript, with no hook involved.

## Root Cause(s)

```mermaid
flowchart TD
    S["SessionStart (startup)<br/>hook records folder X and transcript path in X's project"] --> C["/cd Y during the session"]
    C --> M["Claude moves the transcript to Y's project<br/>No hook event reaches hc-claude-resume"]
    M --> R["herdr-core stops and starts"]
    R --> D{"Resume step:<br/>does the recorded transcript exist?"}
    D -- "No: it moved" --> X["Labels cleared<br/>session not resumed"]
```

1. **`/cd` makes the record stale, and the hook isn't told.**
   - The hook records `cwd` and `transcript_path` only on `SessionStart` (`hc-claude-session.ps1:168-169`).
   - `/cd` moves the session and its transcript to a different project folder, and no `SessionStart` fires. `CwdChanged` exists in the 2.1.334 binary, but in the live test it didn't fire for `/cd` or for a shell `cd`.
   - The resume step then sees the recorded transcript is missing and clears the record (`hc-claude-resume.ps1:78-79`).
   - This is panes A and B.
2. **The `resume` payload's `transcript_path` can name a file that doesn't exist.**
   - On `SessionStart` with source `resume`, Claude reports a transcript path built from the folder Claude is running in. It isn't the file Claude actually uses.
   - When those differ, the hook records a path that doesn't exist, and the next recovery clears the session.
   - `SessionEnd` reports the real path.
3. **Which folder gets recorded is whichever `SessionStart` came last.**
   - After a `/cd`, any later `SessionStart` (`compact`, `clear` or `resume`) records the new folder, so the session comes back there.
   - This is consistent and resumes correctly, as the third pane does.
   - But the folder can be a subfolder of the one Claude was launched in. That's what the other session saw, and it may not be what you expect.

The resume step itself is fine about folders. `claude --resume <id>` finds the session from any folder. The only things that break it are the two label checks that trust a recorded transcript path.

## Recommended Fix

A light-tier fix spec, done before the resume-modes spec because it changes the same two scripts:

1. **Find the transcript by session id when resuming.**
   - Look for `~/.claude/projects/*/<id>.jsonl` and don't trust the `claude.transcript` label.
   - Clear the record only when no file is found anywhere.
   - This also fixes panes A and B without any action in those panes.
2. **Choose the folder from the transcript.**
   - Read the last `cwd` from the end of the file that was found. That's where the session was when herdr-core stopped, including after a `/cd`.
   - If that folder no longer exists, fall back to the `claude.cwd` label.
   - If neither exists, clear the record.
   - **Your decision:** resume in the session's latest folder, or in the folder it was launched in. Latest is recommended: it's where the conversation itself last was.
3. **Hook.**
   - Keep recording `claude.session` and `claude.cwd`.
   - Stop depending on `transcript_path`: drop the `claude.transcript` label, or keep it only as a hint the resume step checks first.
   - The `SessionStart` `resume` payload's path can't be trusted, so it mustn't drive a clear.
4. **Regression script.**
   - A session whose transcript is in a different project folder than its label resumes rather than clears.
   - The folder is taken from the transcript's last `cwd`.
   - A stale `claude.transcript` label doesn't clear the record.
   - A session found nowhere is still cleared.
