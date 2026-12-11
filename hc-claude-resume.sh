#!/usr/bin/env bash
#
# hc-claude-resume.sh - resumes the Claude Code session a herdr-core terminal held, when
# that terminal comes back with a fresh shell. The Linux counterpart of
# hc-claude-resume.ps1, with the same decisions.
#
# Sourced from ~/.bashrc, in interactive shells with HC_TERMINAL_ID set. herdr-core
# recovers a kept terminal after a core stop/start or a reboot by starting a new shell
# in it; it never reruns the program that was there. hc-claude-session.sh records the
# pane's Claude session as terminal labels, and herdr-core keeps those labels, so this
# script reads them back and runs `claude --resume <id>` in the recovered root shell.
# It finds the session's transcript by id and resumes in the session's own folder as
# the transcript records it, so a session moved with /cd comes back where it was.
#
# What it does with a recorded session depends on the mode in config.json beside this
# script: off (nothing), ask (asks [Y/n] first; the default) or all (resumes straight
# away). HC_CLAUDE_RESUME=0 forces off. It stays quiet unless it has something to offer.
#
# Run rather than sourced, `hc-claude-resume.sh --check <id>...` prints one line per
# session id: the id, its transcript (or `none`) and its session folder (or nothing),
# separated by tabs. The Windows import runs it through `hc exec` to learn which
# sessions on this machine can be resumed.
#
# Needs bash 4 or later, jq and hc. Every function and variable is prefixed hcr_ or
# HCR_, since sourcing puts them in the user's shell.
#
# Test-only environment variable:
#   HCR_TAIL_BYTES  how much of a transcript's end to read first (default 1 MB)

HCR_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HCR_SESSION_ID_PATTERN='^[0-9a-fA-F-]{36}$'

# Prints Claude Code's projects folder: under CLAUDE_CONFIG_DIR when that is set, else ~/.claude.
hcr_projects_root() {
    printf '%s/projects' "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
}

# Reads the resume mode from a config file, setting HCR_MODE ('off', 'ask' or 'all') and
# HCR_MODE_WARNING. A missing file means 'ask'. A file that can't be parsed, or names an
# unknown mode, also gives 'ask', with a warning for the caller to print.
hcr_read_mode() {
    local config="$1" mode
    HCR_MODE=ask
    HCR_MODE_WARNING=''
    [ -f "$config" ] || return 0
    if ! mode=$(jq -r 'if type == "object" then (.mode // "" | tostring) else error("not an object") end' "$config" 2>/dev/null); then
        HCR_MODE_WARNING="can't read '$config'; using mode 'ask'."
        return 0
    fi
    case "${mode,,}" in
        off | ask | all) HCR_MODE="${mode,,}" ;;
        '') HCR_MODE_WARNING="no mode set in '$config'; using mode 'ask'. Use off, ask or all." ;;
        *) HCR_MODE_WARNING="unknown mode '$mode' in '$config'; using mode 'ask'. Use off, ask or all." ;;
    esac
}

# Prints the transcript of a session, found by id in whichever project folder holds it,
# or nothing. Claude Code's /cd moves a transcript without any hook event, so a path
# recorded earlier can go stale. Only direct children of the projects folder are
# checked, so subagent transcripts never match. When several hold the id, the most
# recently written copy wins, because Claude keeps appending to the file it already had.
hcr_find_transcript() {
    local id="$1" root="$2" candidate newest=''
    for candidate in "$root"/*/"$id.jsonl"; do
        [ -f "$candidate" ] || continue
        if [ -z "$newest" ] || [ "$candidate" -nt "$newest" ]; then newest="$candidate"; fi
    done
    [ -n "$newest" ] && printf '%s\n' "$newest"
}

# Prints the name Claude Code gives the project folder for a folder: every character
# that isn't an ASCII letter or digit becomes '-'. The letters are listed one by one,
# because a range such as A-Z can match other letters in some locales.
hcr_project_name() {
    printf '%s' "${1//[^ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789]/-}"
}

# Reads JSON transcript lines on stdin and prints the folders their cwd and
# relocatedCwd fields name, latest first, each once, unescaped. A regex is used rather
# than parsing each line, since transcripts can hold hundreds of thousands of lines; a
# false hit, such as a cwd inside a tool result, is harmless because the caller checks
# every folder.
hcr_transcript_folders() {
    grep -aoE '"(cwd|relocatedCwd)"[[:space:]]*:[[:space:]]*"([^"\\]|\\.)*"' |
        tac |
        sed -E 's/^"(cwd|relocatedCwd)"[[:space:]]*:[[:space:]]*//' |
        awk '!seen[$0]++' |
        jq -R -r 'fromjson? // empty' 2>/dev/null
}

# Prints the first folder on stdin that is the session's own folder: its project name
# equals the transcript's project folder, and it still exists.
hcr_first_session_folder() {
    local project="$1" folder
    while IFS= read -r folder; do
        [ -n "$folder" ] || continue
        if [ "$(hcr_project_name "$folder")" = "$project" ] && [ -d "$folder" ]; then
            printf '%s\n' "$folder"
            return 0
        fi
    done
    return 1
}

# Prints the folder a session belongs to as of its latest transcript entry, or nothing.
#
# It is not simply the last cwd: each entry's cwd is Claude's shell folder at that
# moment, which follows a shell cd into a subfolder. The session's own folder is the one
# Claude files the transcript under; /cd moves the transcript and writes a relocatedCwd.
# So the answer is the most recent folder in the transcript whose project name equals
# the transcript's project folder and which still exists. The answer is almost always
# near the end, so the last 1 MB is read first, then 16 MB and 128 MB, then the whole file.
hcr_session_folder() {
    local transcript="$1" project size window base="${HCR_TAIL_BYTES:-1048576}"
    project="$(basename "$(dirname "$transcript")")"
    size=$(wc -c <"$transcript") || return 1
    for window in "$base" $((base * 16)) $((base * 128)); do
        [ "$size" -gt "$window" ] || break
        # The first line of a tail is usually cut off mid-entry; the regex finds nothing in it.
        tail -c "$window" "$transcript" | hcr_transcript_folders | hcr_first_session_folder "$project" && return 0
    done
    hcr_transcript_folders <"$transcript" | hcr_first_session_folder "$project"
}

# Decides what to do in this shell, from the mode, the terminal's `hc get --json`
# record and this shell's pid. It changes nothing; it sets HCR_ACTION ('resume', 'ask',
# 'skip' or 'clear'), HCR_REASON, HCR_SESSION, HCR_CWD, HCR_TRANSCRIPT and HCR_FRESH
# ('1' when a new session is to start instead of a resume).
#
#   skip   - resume is off (HC_CLAUDE_RESUME=0 or mode off); the shell was started by
#            Claude (CLAUDECODE); it isn't the terminal's root shell; or no session is
#            recorded.
#   clear  - the session can never be resumed and there is nowhere to start a new one:
#            a malformed id; no transcript and no claude.cwd folder; or no session
#            folder in the transcript and no claude.cwd folder either.
#   resume - mode all: resume in the session's folder (hcr_session_folder), or in
#            claude.cwd when the transcript yields none. With HCR_FRESH, the session
#            has no transcript (Claude writes one only once something is typed), so a
#            new session starts in claude.cwd instead.
#   ask    - mode ask: the same as resume, but the user is asked first.
hcr_decide() {
    local mode="$1" record="$2" pid="$3" resume_action=resume terminal_pid label_cwd folder
    HCR_ACTION=skip
    HCR_REASON=''
    HCR_SESSION=''
    HCR_CWD=''
    HCR_TRANSCRIPT=''
    HCR_FRESH=''
    [ "$mode" = ask ] && resume_action=ask

    if [ "${HC_CLAUDE_RESUME:-}" = 0 ]; then HCR_REASON='HC_CLAUDE_RESUME=0'; return; fi
    # The record is left alone, so switching the mode back later still resumes it.
    if [ "$mode" = off ]; then HCR_REASON='resume mode is off'; return; fi
    if [ -n "${CLAUDECODE:-}" ]; then HCR_REASON='shell started by Claude'; return; fi
    terminal_pid=$(printf '%s' "$record" | jq -r '.pid // empty' 2>/dev/null)
    if [ -z "$terminal_pid" ] || [ "$terminal_pid" != "$pid" ]; then
        HCR_REASON="not the root shell (terminal pid $terminal_pid, this pid $pid)"
        return
    fi
    HCR_SESSION=$(printf '%s' "$record" | jq -r '.labels["claude.session"] // "" | tostring' 2>/dev/null)
    if [ -z "$HCR_SESSION" ]; then HCR_REASON='no Claude session recorded'; return; fi

    label_cwd=$(printf '%s' "$record" | jq -r '.labels["claude.cwd"] // "" | tostring' 2>/dev/null)
    HCR_CWD="$label_cwd"
    if ! [[ "$HCR_SESSION" =~ $HCR_SESSION_ID_PATTERN ]]; then
        HCR_ACTION=clear
        HCR_REASON="malformed session id '$HCR_SESSION'"
        return
    fi

    HCR_TRANSCRIPT=$(hcr_find_transcript "$HCR_SESSION" "$(hcr_projects_root)")
    if [ -z "$HCR_TRANSCRIPT" ]; then
        if [ -n "$label_cwd" ] && [ -d "$label_cwd" ]; then
            HCR_ACTION=$resume_action
            HCR_REASON='no conversation to resume; starting a new session'
            HCR_FRESH=1
            return
        fi
        HCR_ACTION=clear
        HCR_REASON="no transcript for this session under '$(hcr_projects_root)', and claude.cwd '$label_cwd' doesn't exist"
        return
    fi

    folder=$(hcr_session_folder "$HCR_TRANSCRIPT")
    if [ -n "$folder" ]; then
        HCR_ACTION=$resume_action
        HCR_REASON='folder from transcript'
        HCR_CWD="$folder"
        return
    fi
    if [ -n "$label_cwd" ] && [ -d "$label_cwd" ]; then
        HCR_ACTION=$resume_action
        HCR_REASON='folder from claude.cwd'
        return
    fi
    HCR_ACTION=clear
    HCR_REASON="no folder for the session, and claude.cwd '$label_cwd' doesn't exist"
}

# Prints how long ago a Unix time was: "just now", "5 min ago", "3 h ago" or "2 days ago".
hcr_format_age() {
    local seconds=$(($2 - $1))
    if [ "$seconds" -lt 60 ]; then
        printf 'just now'
    elif [ "$seconds" -lt 3600 ]; then
        printf '%d min ago' $((seconds / 60))
    elif [ "$seconds" -lt 172800 ]; then
        printf '%d h ago' $((seconds / 3600))
    else
        printf '%d days ago' $((seconds / 86400))
    fi
}

# Reads one byte from the terminal into HCR_KEY, newline included (the trailing x keeps
# command substitution from stripping it); HCR_KEY is empty at end of input.
hcr_read_byte() {
    HCR_KEY=$(dd bs=1 count=1 2>/dev/null; printf x)
    HCR_KEY="${HCR_KEY%x}"
}

# Asks whether to go ahead with an 'ask' decision, and waits for a key. Enter, y or Y
# mean yes; n, N, Esc and Ctrl+C mean no; anything else, an arrow key included, is
# ignored. There is no timeout: a pane nobody has looked at yet waits until someone
# does. Ctrl+C is read as a key while asking, so it answers no instead of interrupting
# .bashrc. That's why keys are read with dd under `stty -icanon -isig`: bash's own
# `read -n` turns signals back on while it waits.
# Returns 0 for yes, 1 for no, and 2 when nobody can answer (input isn't a terminal).
hcr_ask() {
    [ -t 0 ] || return 2
    local short="${HCR_SESSION:0:8}" age='' key rest saved answer=2
    if [ -n "$HCR_FRESH" ]; then
        printf 'Start a new Claude session in %s? (session %s had no conversation to resume) [Y/n] ' "$HCR_CWD" "$short"
    else
        if [ -f "$HCR_TRANSCRIPT" ]; then
            age=" (last active $(hcr_format_age "$(date -r "$HCR_TRANSCRIPT" +%s)" "$(date +%s)"))"
        fi
        printf 'Resume Claude session %s in %s?%s [Y/n] ' "$short" "$HCR_CWD" "$age"
    fi
    saved=$(stty -g 2>/dev/null)
    stty -icanon -echo -isig min 1 time 0 2>/dev/null
    while :; do
        hcr_read_byte
        key="$HCR_KEY"
        case "$key" in
            # End of input: the terminal went away, so nobody answered.
            '') printf '\n'; break ;;
            $'\n' | $'\r' | y | Y) answer=0; printf 'y\n'; break ;;
            n | N | $'\x03') answer=1; printf 'n\n'; break ;;
            $'\e')
                # Esc alone is no; an arrow or function key sends more bytes right after it.
                stty min 0 time 1 2>/dev/null
                rest=$(dd bs=16 count=1 2>/dev/null)
                stty min 1 time 0 2>/dev/null
                if [ -z "$rest" ]; then answer=1; printf 'n\n'; break; fi
                ;;
        esac
    done
    [ -n "$saved" ] && stty "$saved" 2>/dev/null
    return "$answer"
}

# Reads this terminal's record and acts on hcr_decide: resumes the session, clears stale
# labels, or does nothing. Runs once per shell. A failure prints one line at most,
# because a broken .bashrc step must never leave the user without a working shell.
#
# In ask mode, answering no clears the record, so the next recovery doesn't ask about
# the same session again. When nobody can answer, the record is kept for later. A
# fresh decision starts `claude` with no --resume; its SessionStart hook then records
# the new session on the pane in place of the old one.
hcr_resume_main() {
    [ -n "${HC_TERMINAL_ID:-}" ] || return 0
    # Sourcing .bashrc again in a shell that already resumed must not start Claude again.
    [ -z "${HCR_RESUME_DONE:-}" ] || return 0
    HCR_RESUME_DONE=1
    if ! command -v jq >/dev/null || ! command -v hc >/dev/null; then
        printf 'hc-claude-resume: needs jq and hc on PATH; not resuming.\n'
        return 0
    fi

    local record dim='' reset='' short
    record=$(hc get "$HC_TERMINAL_ID" --json 2>/dev/null) || return 0
    [ -n "$record" ] || return 0
    if [ -t 1 ]; then dim=$'\e[2m'; reset=$'\e[0m'; fi

    hcr_read_mode "$HCR_SCRIPT_DIR/config.json"
    [ -n "$HCR_MODE_WARNING" ] && printf 'hc-claude-resume: %s\n' "$HCR_MODE_WARNING"
    hcr_decide "$HCR_MODE" "$record" "$$"
    short="${HCR_SESSION:0:8}"

    case "$HCR_ACTION" in
        resume) hcr_start ;;
        ask)
            hcr_ask
            case $? in
                0) hcr_start ;;
                1)
                    hcr_clear_record
                    if [ -n "$HCR_FRESH" ]; then
                        printf '%shc-claude-resume: no new session started; forgot the session and left a shell.%s\n' "$dim" "$reset"
                    else
                        printf '%shc-claude-resume: not resuming; forgot the session. To resume it later: claude --resume %s%s\n' "$dim" "$HCR_SESSION" "$reset"
                    fi
                    ;;
                *) printf '%shc-claude-resume: not resuming, nobody to ask in this shell; kept the recorded session.%s\n' "$dim" "$reset" ;;
            esac
            ;;
        clear)
            hcr_clear_record
            printf '%shc-claude-resume: not resuming, %s; cleared the recorded session.%s\n' "$dim" "$HCR_REASON" "$reset"
            ;;
    esac
}

# Starts the decided session in this shell: changes to its folder, then runs
# `claude --resume <id>`, or `claude` for a fresh decision. It runs in the root shell
# itself, so the hook sees Claude as the root shell's child and records it as usual.
hcr_start() {
    local short="${HCR_SESSION:0:8}"
    if [ -n "$HCR_FRESH" ]; then
        printf '%sStarting a new Claude session in %s (herdr-core recovery, resume mode: %s); session %s had no conversation to resume.%s\n' "$dim" "$HCR_CWD" "$HCR_MODE" "$short" "$reset"
        cd -- "$HCR_CWD" && claude
    else
        printf '%sResuming Claude session %s in %s (herdr-core recovery, resume mode: %s).%s\n' "$dim" "$short" "$HCR_CWD" "$HCR_MODE" "$reset"
        cd -- "$HCR_CWD" && claude --resume "$HCR_SESSION"
    fi
}

# Forgets the recorded session by clearing the terminal's labels.
hcr_clear_record() {
    hc label "$HC_TERMINAL_ID" 'claude.session=' 'claude.cwd=' 'claude.transcript=' >/dev/null 2>&1
}

# Answers --check: one line per id, with its transcript (or none) and its session folder
# (empty when the transcript yields none). A malformed id is reported as none.
hcr_check() {
    local id transcript folder root
    root="$(hcr_projects_root)"
    for id in "$@"; do
        transcript=''
        folder=''
        if [[ "$id" =~ $HCR_SESSION_ID_PATTERN ]]; then
            transcript=$(hcr_find_transcript "$id" "$root")
            [ -n "$transcript" ] && folder=$(hcr_session_folder "$transcript")
        fi
        printf '%s\t%s\t%s\n' "$id" "${transcript:-none}" "$folder"
    done
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    if [ "${1:-}" = --check ]; then
        shift
        if ! command -v jq >/dev/null; then
            printf 'hc-claude-resume: --check needs jq\n' >&2
            exit 1
        fi
        hcr_check "$@"
        exit 0
    fi
    printf 'usage: hc-claude-resume.sh --check <session id>...\n       (source it from ~/.bashrc to resume sessions)\n' >&2
    exit 2
elif [[ $- == *i* ]]; then
    hcr_resume_main
fi
