#!/usr/bin/env bash
#
# hc-claude-session.sh - Claude Code hook that records the running Claude session on
# its herdr-core terminal, and forgets it when the user ends the session. The Linux
# counterpart of hc-claude-session.ps1, with the same rules.
#
# herdr-core gives a recovered terminal a fresh shell and never reruns the program
# that was in it, so nothing remembers which Claude session a pane held. On
# SessionStart this hook writes the session id and working folder onto the terminal
# as labels (claude.session, claude.cwd) and blanks claude.transcript, which older
# versions wrote. herdr-core keeps labels across recovery, so hc-claude-resume.sh can
# resume the session in the recovered shell. On SessionEnd it clears those labels when
# the user quit Claude deliberately.
#
# Only a Claude started directly in the terminal's root shell is recorded. A Claude
# whose environment has any of config.json's skipVariables set (BORG_AGENT by default),
# as an agent orchestrator's agents do, is left alone before anything else runs. The
# hook never writes to stdout, because Claude Code adds SessionStart stdout to the model's
# context, and it always exits 0 so it can never block a session. Each decision is
# appended to hook.log beside this script, which keeps its last 200 lines.
#
# Needs bash, jq and hc. Automatic backup snapshots are taken on the Windows side
# only, so unlike the PowerShell hook this one starts none.
#
# Test-only environment variables:
#   HCR_PROC_ROOT  a folder laid out like /proc, in place of /proc
#   HCR_SELF_PID   the pid to start the process walk from, in place of this script's

# Nothing this hook runs may reach Claude's context or its error display.
exec >/dev/null 2>&1

HCR_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_PATH="$HCR_DIR/hook.log"
LOG_MAX_LINES=200
PROC_ROOT="${HCR_PROC_ROOT:-/proc}"
SESSION_ID_PATTERN='^[0-9a-fA-F-]{36}$'
# Used when config.json doesn't say, so installs from before the setting skip Borg's agents too.
DEFAULT_SKIP_VARIABLES='BORG_AGENT'
# The same rule as the Windows hook: only plain variable names count.
VARIABLE_NAME_PATTERN='^[A-Za-z_][A-Za-z0-9_]*$'

# Appends one timestamped line to hook.log and keeps only its last 200 lines.
# Logging must never break the hook, so every failure here is ignored.
log() {
    {
        printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${HC_TERMINAL_ID:-}" "$1" >>"$LOG_PATH"
        local count
        count=$(wc -l <"$LOG_PATH")
        if [ "$count" -gt "$LOG_MAX_LINES" ]; then
            tail -n "$LOG_MAX_LINES" "$LOG_PATH" >"$LOG_PATH.tmp" && mv -f "$LOG_PATH.tmp" "$LOG_PATH"
        fi
    } || true
}

# Prints one top-level string field of the payload, or nothing when it is missing or null.
payload_field() {
    printf '%s' "$PAYLOAD" | jq -r --arg key "$1" '.[$key] // "" | tostring'
}

# Prints the names of the environment variables that mark a Claude this hook leaves
# alone, one per line: config.json's skipVariables beside this script. A missing file
# or key, a file that can't be read, or no jq gives the default; an empty list turns
# the skip off.
skip_variables() {
    local config="$HCR_DIR/config.json" names
    if [ -f "$config" ] && command -v jq >/dev/null &&
        names=$(jq -r 'if type == "object" and has("skipVariables") then (.skipVariables // [] | .[]? | strings) else error("no key") end' "$config" 2>/dev/null); then
        printf '%s\n' "$names"
    else
        printf '%s\n' "$DEFAULT_SKIP_VARIABLES"
    fi
}

# Succeeds when any skip variable is set and not empty in this process.
is_skipped_agent() {
    local name
    while IFS= read -r name; do
        [[ "$name" =~ $VARIABLE_NAME_PATTERN ]] || continue
        [ -n "${!name:-}" ] && return 0
    done < <(skip_variables)
    return 1
}

# Prints one field of a process's status file (Name, PPid, ...).
proc_status() {
    sed -n "s/^$2:[[:space:]]*//p" "$PROC_ROOT/$1/status" 2>/dev/null | head -n 1
}

# Succeeds when a process is Claude Code: its program is the native claude.exe of the
# npm package (seen through the /usr/local/bin/claude symlink), or its name is claude.
is_claude() {
    local exe name
    exe=$(readlink "$PROC_ROOT/$1/exe" 2>/dev/null)
    case "$exe" in */claude-code/bin/claude.exe) return 0 ;; esac
    name=$(proc_status "$1" Name)
    [ "$name" = claude ] || [ "$name" = claude.exe ]
}

# Succeeds when a process was started in print mode (-p or --print), which has no
# interactive session to come back to.
is_print_mode() {
    [ -r "$PROC_ROOT/$1/cmdline" ] || return 1
    tr '\0' '\n' <"$PROC_ROOT/$1/cmdline" | grep -qE -e '^(-p|--print)(=.*)?$'
}

# Decides whether the Claude that ran this hook was started directly in the terminal's
# root shell, and sets CHECK_REASON to say why or why not.
#
# Walks up from this process through each parent (PPid in /proc/<pid>/status), at most
# 8 levels. The first Claude found is the session that fired the hook: Claude runs
# hooks through `sh -c`, so it is not always the direct parent. It counts only if its
# own parent is the terminal's root shell. A Claude in a nested shell, or one started
# by another Claude, has something else in between, and resuming it later would be wrong.
check_root_shell() {
    local terminal_pid="$1" pid="${HCR_SELF_PID:-$$}" level parent
    for ((level = 0; level < 8; level++)); do
        if [ ! -r "$PROC_ROOT/$pid/status" ]; then
            CHECK_REASON="process $pid not found before claude"
            return 1
        fi
        if is_claude "$pid"; then
            parent=$(proc_status "$pid" PPid)
            if [ "$parent" != "$terminal_pid" ]; then
                CHECK_REASON="claude $pid is not a child of root shell $terminal_pid"
                return 1
            fi
            if is_print_mode "$pid"; then
                CHECK_REASON='print mode'
                return 1
            fi
            CHECK_REASON="claude $pid under root shell $terminal_pid"
            return 0
        fi
        if [ "$pid" = "$terminal_pid" ]; then
            CHECK_REASON='reached root shell without passing claude'
            return 1
        fi
        pid=$(proc_status "$pid" PPid)
        if [ -z "$pid" ]; then
            CHECK_REASON='process tree ended before claude'
            return 1
        fi
    done
    CHECK_REASON='no claude within 8 levels'
    return 1
}

# Prints the terminal's `hc get --json` record, or fails when hc can't provide it.
terminal_record() {
    hc get "$HC_TERMINAL_ID" --json 2>/dev/null
}

# Handles SessionStart: labels the terminal with the session now running in its root
# shell. It fires for a new session, a resume and a /clear alike, so the labels always
# name the latest session in the pane.
session_start() {
    local session_id="$1" record terminal_pid
    record=$(terminal_record)
    terminal_pid=$(printf '%s' "$record" | jq -r '.pid // empty' 2>/dev/null)
    if [ -z "$terminal_pid" ]; then
        log "SessionStart $session_id skipped: hc get returned no terminal pid"
        return
    fi
    if ! check_root_shell "$terminal_pid"; then
        log "SessionStart $session_id skipped: $CHECK_REASON"
        return
    fi
    # claude.transcript is blanked, not written: a resume payload's transcript_path can
    # name a file that doesn't exist, and /cd moves the file without any hook event. The
    # resume step finds the transcript by session id instead.
    if hc label "$HC_TERMINAL_ID" "claude.session=$session_id" "claude.cwd=$(payload_field cwd)" 'claude.transcript='; then
        log "SessionStart $session_id labeled (source=$(payload_field source))"
    else
        log "SessionStart $session_id failed: hc label exited $?"
    fi
}

# Handles SessionEnd: forgets the session when the user ended it on purpose.
#
# Only prompt_input_exit (/exit, Ctrl+D) and logout count as a deliberate end. 'clear'
# is followed by a SessionStart that overwrites the labels anyway, and 'other' (or any
# reason added later) is what Claude reports when herdr-core kills it on stop, which
# is exactly the case resume exists for. The labels are cleared only when they still
# name this session, so a nested or earlier Claude ending can never erase the pane's
# current session.
session_end() {
    local session_id="$1" reason labeled
    reason=$(payload_field reason)
    case "$reason" in
        prompt_input_exit | logout) ;;
        *)
            log "SessionEnd $session_id kept labels (reason=$reason)"
            return
            ;;
    esac
    labeled=$(terminal_record | jq -r '.labels["claude.session"] // ""' 2>/dev/null)
    if [ "$labeled" != "$session_id" ]; then
        log "SessionEnd $session_id kept labels (terminal names '$labeled')"
        return
    fi
    if hc label "$HC_TERMINAL_ID" 'claude.session=' 'claude.cwd=' 'claude.transcript='; then
        log "SessionEnd $session_id cleared labels (reason=$reason)"
    else
        log "SessionEnd $session_id failed: hc label exited $?"
    fi
}

main() {
    [ -n "${HC_TERMINAL_ID:-}" ] || return 0
    # Before the payload, hc or the log: an agent's start shouldn't wait on any of them.
    is_skipped_agent && return 0
    PAYLOAD=$(cat)
    [ -n "${PAYLOAD//[[:space:]]/}" ] || return 0
    if ! command -v jq >/dev/null; then
        log 'skipped: jq is not installed'
        return 0
    fi
    if ! command -v hc >/dev/null; then
        log 'skipped: hc is not on PATH'
        return 0
    fi
    printf '%s' "$PAYLOAD" | jq -e 'type == "object"' >/dev/null 2>&1 || return 0

    # Subagents share the parent's terminal but are not resumable sessions of their own.
    [ -z "$(payload_field agent_id)" ] || return 0

    local session_id
    session_id=$(payload_field session_id)
    if ! [[ "$session_id" =~ $SESSION_ID_PATTERN ]]; then
        log 'ignored payload with malformed session_id'
        return 0
    fi

    case "$(payload_field hook_event_name)" in
        SessionStart) session_start "$session_id" ;;
        SessionEnd) session_end "$session_id" ;;
    esac
}

main
exit 0
