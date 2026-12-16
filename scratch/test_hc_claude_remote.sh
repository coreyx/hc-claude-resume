#!/usr/bin/env bash
#
# Regression checks for the Linux scripts: the Claude Code hook (hc-claude-session.sh)
# and the resume step (hc-claude-resume.sh).
#
# Run on Linux (WSL works) with bash and jq: bash scratch/test_hc_claude_remote.sh
# Prints PASS/FAIL per check and exits 1 when any check fails. Everything runs in a
# temp folder: a stand-in hc on PATH that keeps one terminal's labels in a file, a
# fake /proc tree (HCR_PROC_ROOT) and a fake Claude projects folder. Session ids,
# folders and payloads are synthetic.

set -u

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
FAILURES=0

# Records one check: prints PASS or FAIL with its name and, on failure, the detail given.
check() {
    local name="$1" detail="$2"
    shift 2
    if "$@"; then
        echo "PASS  $name"
    else
        echo "FAIL  $name $detail"
        FAILURES=$((FAILURES + 1))
    fi
}

if ! command -v jq >/dev/null; then
    echo 'FAIL  jq is needed to run these checks'
    exit 1
fi

# --- Setup ---------------------------------------------------------------------
HOOKS="$WORK/hooks"
BIN="$WORK/bin"
PROC="$WORK/proc"
STATE="$WORK/hc-state"
mkdir -p "$HOOKS" "$BIN" "$PROC" "$STATE"
cp "$REPO/hc-claude-session.sh" "$HOOKS/"
[ -f "$REPO/hc-claude-resume.sh" ] && cp "$REPO/hc-claude-resume.sh" "$HOOKS/"
LOG="$HOOKS/hook.log"

# A stand-in hc for one terminal: `get` prints its pid and labels from $STATE, `label`
# sets or (with an empty value) removes labels there. Every call is appended to calls.
cat >"$BIN/hc" <<'EOF'
#!/usr/bin/env bash
state="$HC_FAKE_STATE"
printf '%s\n' "$*" >>"$state/calls"
touch "$state/labels"
case "$1" in
    get)
        [ "${HC_FAKE_GET_FAILS:-}" = 1 ] && exit 1
        jq -n --rawfile labels "$state/labels" --arg pid "${HC_FAKE_PID:-$(cat "$state/pid" 2>/dev/null)}" '
            { pid: ($pid | if . == "" then null else tonumber end),
              labels: ($labels | split("\n") | map(select(length > 0) | capture("^(?<k>[^=]*)=(?<v>.*)$")) | map({(.k): .v}) | add // {}) }'
        ;;
    label)
        shift 2
        for pair in "$@"; do
            key="${pair%%=*}"
            value="${pair#*=}"
            # Rebuild without this key, then add it back when it has a value.
            awk -F= -v k="$key" '$1 != k' "$state/labels" >"$state/labels.tmp"
            mv "$state/labels.tmp" "$state/labels"
            [ -n "$value" ] && printf '%s=%s\n' "$key" "$value" >>"$state/labels"
        done
        ;;
esac
exit 0
EOF
chmod +x "$BIN/hc"
export HC_FAKE_STATE="$STATE"

SESSION='00000000-0000-4000-8000-0000000000c1'
OTHER='00000000-0000-4000-8000-0000000000c2'
NATIVE='/usr/local/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe'

# Adds a process to the fake /proc: pid, parent, name, the program its exe link names
# (or '' for none), then its command line.
make_proc() {
    local pid="$1" ppid="$2" name="$3" exe="$4"
    shift 4
    mkdir -p "$PROC/$pid"
    printf 'Name:\t%s\nUmask:\t0022\nState:\tS (sleeping)\nPid:\t%s\nPPid:\t%s\n' "$name" "$pid" "$ppid" >"$PROC/$pid/status"
    [ -n "$exe" ] && ln -s "$exe" "$PROC/$pid/exe"
    if [ "$#" -gt 0 ]; then printf '%s\0' "$@" >"$PROC/$pid/cmdline"; else : >"$PROC/$pid/cmdline"; fi
}

# The usual tree: root shell 100 runs the native claude 200, which runs the hook (400)
# through sh -c (300).
reset_proc() {
    rm -rf "$PROC" && mkdir -p "$PROC"
    make_proc 100 1 bash /usr/bin/bash -bash
    make_proc 200 100 claude "$NATIVE" claude
    make_proc 300 200 sh /usr/bin/dash sh -c hook
    make_proc 400 300 bash /usr/bin/bash bash hook
}

# Resets the terminal: root shell pid 100, the given labels (key=value lines), no calls.
reset_terminal() {
    printf '100' >"$STATE/pid"
    printf '%s' "${1:-}" >"$STATE/labels"
    : >"$STATE/calls"
}

# Runs the hook with a payload; extra arguments are VAR=value settings for it.
# Its stdout goes to $WORK/out and its exit code to $WORK/rc.
run_hook() {
    local payload="$1"
    shift
    printf '%s' "$payload" | env HC_TERMINAL_ID=t1 HCR_PROC_ROOT="$PROC" HCR_SELF_PID=400 PATH="$BIN:$PATH" "$@" \
        bash "$HOOKS/hc-claude-session.sh" >"$WORK/out"
    echo "$?" >"$WORK/rc"
    if [ -s "$WORK/out" ] || [ "$(cat "$WORK/rc")" != 0 ]; then QUIET_BROKEN=1; fi
}

start_payload() { printf '{"hook_event_name":"SessionStart","session_id":"%s","cwd":"%s","source":"%s"}' "$1" "${2:-/srv/app}" "${3:-startup}"; }
end_payload() { printf '{"hook_event_name":"SessionEnd","session_id":"%s","reason":"%s"}' "$1" "$2"; }
has_label() { grep -q -F -x "$1" "$STATE/labels"; }
no_label() { ! grep -q -F "$1=" "$STATE/labels"; }
no_label_call() { ! grep -q '^label' "$STATE/calls"; }
last_log() { tail -n 1 "$LOG" 2>/dev/null; }
log_has() { last_log | grep -q -F -- "$1"; }
QUIET_BROKEN=0

# --- 1. The hook ------------------------------------------------------------------
echo '# hc-claude-session.sh'
reset_proc
reset_terminal 'claude.transcript=/old/path.jsonl'
run_hook "$(start_payload "$SESSION" '/srv/my app')"
check 'hook: SessionStart labels the session and its folder, and blanks claude.transcript' "(labels: $(tr '\n' ' ' <"$STATE/labels"))" \
    eval 'has_label "claude.session=$SESSION" && has_label "claude.cwd=/srv/my app" && no_label claude.transcript'
check 'hook: SessionStart is logged with its source' "(log: $(last_log))" log_has "SessionStart $SESSION labeled (source=startup)"

run_hook "$(end_payload "$SESSION" other)"
check 'hook: SessionEnd for another reason keeps the labels' "(log: $(last_log))" eval 'has_label "claude.session=$SESSION" && log_has "kept labels (reason=other)"'
run_hook "$(end_payload "$SESSION" clear)"
check 'hook: SessionEnd for clear keeps the labels' '' has_label "claude.session=$SESSION"
run_hook "$(end_payload "$OTHER" prompt_input_exit)"
check "hook: SessionEnd of a session the terminal doesn't name keeps the labels" "(log: $(last_log))" eval 'has_label "claude.session=$SESSION" && log_has "terminal names '\''$SESSION'\''"'
run_hook "$(end_payload "$SESSION" prompt_input_exit)"
check 'hook: SessionEnd on /exit clears the labels' "(labels: $(tr '\n' ' ' <"$STATE/labels"))" eval 'no_label claude.session && no_label claude.cwd && log_has "cleared labels (reason=prompt_input_exit)"'
reset_terminal "claude.session=$SESSION"
run_hook "$(end_payload "$SESSION" logout)"
check 'hook: SessionEnd on logout clears the labels' '' no_label claude.session

reset_terminal
run_hook "$(printf '{"hook_event_name":"SessionStart","session_id":"%s","agent_id":"a1","cwd":"/srv"}' "$SESSION")"
check 'hook: a subagent is ignored' '' no_label_call
run_hook '{"hook_event_name":"SessionStart","session_id":"../../etc","cwd":"/srv"}'
check 'hook: a malformed session id is ignored and logged' "(log: $(last_log))" eval 'no_label_call && log_has "malformed session_id"'
lines_before=$(wc -l <"$LOG")
run_hook "$(start_payload "$SESSION")" HC_TERMINAL_ID=
check 'hook: with no HC_TERMINAL_ID it does nothing, and logs nothing' '' eval '[ ! -s "$STATE/calls" ] && [ "$(wc -l <"$LOG")" = "$lines_before" ]'
run_hook 'not json {'
check "hook: a payload that isn't JSON is ignored" '' no_label_call
run_hook '["SessionStart"]'
check "hook: JSON that isn't an object is ignored" '' no_label_call
run_hook ''
check 'hook: an empty payload is ignored' '' no_label_call
run_hook "$(start_payload "$SESSION")" HC_FAKE_GET_FAILS=1
check 'hook: when hc get fails, nothing is labeled' "(log: $(last_log))" eval 'no_label_call && log_has "hc get returned no terminal pid"'

# A PATH with the tools the hook uses, but no jq.
NOJQ="$WORK/nojq"
mkdir -p "$NOJQ"
for tool in bash cat date wc tail mv sed head readlink tr grep dirname env; do ln -s "$(command -v "$tool")" "$NOJQ/$tool"; done
printf '%s' "$(start_payload "$SESSION")" | env -i HC_TERMINAL_ID=t1 HC_FAKE_STATE="$STATE" PATH="$BIN:$NOJQ" "$NOJQ/bash" "$HOOKS/hc-claude-session.sh" >"$WORK/out"
nojq_rc=$?
check 'hook: without jq it logs that and exits 0' "(log: $(last_log))" eval '[ "$nojq_rc" = 0 ] && [ ! -s "$WORK/out" ] && log_has "jq is not installed"'

# Root-shell check.
reset_terminal
run_hook "$(start_payload "$SESSION")"
check 'root shell: the native claude.exe (matched by its program) under the root shell is accepted' "(log: $(last_log))" log_has 'labeled'
reset_proc
rm "$PROC/200/exe"
reset_terminal
run_hook "$(start_payload "$SESSION")"
check 'root shell: a process named claude, with no exe link, is accepted' "(log: $(last_log))" log_has 'labeled'
reset_proc
rm "$PROC/200/exe"
sed -i 's/^Name:.*/Name:\tnode/' "$PROC/200/status"
reset_terminal
run_hook "$(start_payload "$SESSION")"
check 'root shell: without claude in the tree, the walk stops at the root shell' "(log: $(last_log))" eval 'no_label_call && log_has "reached root shell without passing claude"'
reset_proc
make_proc 150 100 bash /usr/bin/bash bash
sed -i 's/^PPid:.*/PPid:\t150/' "$PROC/200/status"
reset_terminal
run_hook "$(start_payload "$SESSION")"
check 'root shell: a Claude in a nested shell is rejected' "(log: $(last_log))" eval 'no_label_call && log_has "claude 200 is not a child of root shell 100"'
reset_proc
printf '%s\0' claude -p hello >"$PROC/200/cmdline"
reset_terminal
run_hook "$(start_payload "$SESSION")"
check 'root shell: print mode is rejected' "(log: $(last_log))" eval 'no_label_call && log_has "print mode"'
rm -rf "$PROC" && mkdir -p "$PROC"
for pid in $(seq 401 410); do make_proc "$pid" $((pid + 1)) bash /usr/bin/bash bash; done
reset_terminal
printf '%s' "$(start_payload "$SESSION")" | env HC_TERMINAL_ID=t1 HCR_PROC_ROOT="$PROC" HCR_SELF_PID=401 PATH="$BIN:$PATH" bash "$HOOKS/hc-claude-session.sh" >"$WORK/out"
check 'root shell: the walk gives up after 8 levels' "(log: $(last_log))" eval 'no_label_call && log_has "no claude within 8 levels"'

# The log keeps its last 200 lines.
for i in $(seq 1 250); do echo "old line $i"; done >"$LOG"
reset_proc
reset_terminal
run_hook "$(start_payload "$SESSION")"
check 'hook: hook.log keeps its last 200 lines' "($(wc -l <"$LOG") lines)" eval '[ "$(wc -l <"$LOG")" = 200 ] && log_has labeled && ! grep -q -x "old line 51" "$LOG" && grep -q -x "old line 52" "$LOG"'
check 'hook: every run wrote nothing to stdout and exited 0' '' eval '[ "$QUIET_BROKEN" = 0 ]'

# --- 1b. Skip variables -----------------------------------------------------------
echo '# hc-claude-session.sh skip variables'
# A skipped run calls no hc, writes no log and labels nothing.
skipped() { [ ! -s "$STATE/calls" ] && [ ! -e "$LOG" ] && no_label claude.session; }
labeled() { has_label "claude.session=$SESSION"; }
# Runs a SessionStart with the given config.json text ('' for no file) and VAR=value settings.
run_skip() {
    local config="$1"
    shift
    rm -f "$LOG" "$HOOKS/config.json"
    [ -n "$config" ] && printf '%s' "$config" >"$HOOKS/config.json"
    reset_proc
    reset_terminal
    run_hook "$(start_payload "$SESSION")" "$@"
}
run_skip '' BORG_AGENT=worker-1
check 'skip: with no config.json, BORG_AGENT set skips: no hc call, no log, no label' "(calls: $(tr '\n' ' ' <"$STATE/calls"))" skipped
run_skip ''
check 'skip: with BORG_AGENT unset, the session is labeled as before' '' labeled
run_skip '' BORG_AGENT=
check 'skip: BORG_AGENT set but empty doesn'"'"'t skip' '' labeled
run_skip '{"mode":"all"}' BORG_AGENT=worker-1
check 'skip: a config.json without skipVariables uses the default' '' skipped
run_skip 'not json {' BORG_AGENT=worker-1
check 'skip: an unreadable config.json uses the default' '' skipped
run_skip '{"skipVariables":[]}' BORG_AGENT=worker-1
check 'skip: an empty skipVariables turns the skip off' '' labeled
run_skip '{"skipVariables":["HCS_TEST_ONE","HCS_TEST_TWO"]}' HCS_TEST_TWO=x
check 'skip: a custom variable in the list skips' '' skipped
run_skip '{"skipVariables":["HCS_TEST_ONE"]}' BORG_AGENT=worker-1
check 'skip: a variable not in a custom list doesn'"'"'t skip, BORG_AGENT included' '' labeled
run_skip '{"skipVariables":["BAD NAME","X;rm","HCS_TEST_ONE",3]}' HCS_TEST_ONE=x
check 'skip: invalid names are dropped, and the valid ones still count' '' skipped
run_skip '{"skipVariables":["PATH;x","1ABC"]}' BORG_AGENT=worker-1
check 'skip: a list of only invalid names skips nothing' '' labeled
# Without jq, the payload can't be read either, so all that's left to check is that the
# skip still holds with the default list and no hc call is made.
mkdir -p "$WORK/nojq"
for tool in bash cat dirname env; do ln -sf "$(command -v "$tool")" "$WORK/nojq/$tool"; done
rm -f "$LOG" "$HOOKS/config.json"
reset_terminal
printf '%s' "$(start_payload "$SESSION")" | env -i HC_TERMINAL_ID=t1 BORG_AGENT=worker-1 PATH="$BIN:$WORK/nojq" "$WORK/nojq/bash" "$HOOKS/hc-claude-session.sh" >"$WORK/out"
check 'skip: without jq, the default list still skips' "(calls: $(tr '\n' ' ' <"$STATE/calls"))" skipped
rm -f "$HOOKS/config.json"
check 'skip: every run wrote nothing to stdout and exited 0' '' eval '[ "$QUIET_BROKEN" = 0 ]'

# --- 3. Resume decisions ---------------------------------------------------------
echo '# hc-claude-resume.sh decisions'
export CLAUDE_CONFIG_DIR="$WORK/claude"
PROJECTS="$CLAUDE_CONFIG_DIR/projects"
APP="$WORK/srv/app"
MOVED="$WORK/srv/moved"
ODD="$WORK/srv/it's \"quoted\" \\ here"
mkdir -p "$PROJECTS" "$APP/sub" "$MOVED/sub" "$ODD"
S_SUB='00000000-0000-4000-8000-0000000000d1'
S_MOVED='00000000-0000-4000-8000-0000000000d2'
S_BLANK='00000000-0000-4000-8000-0000000000d3'
S_TAIL16='00000000-0000-4000-8000-0000000000d4'
S_WHOLE='00000000-0000-4000-8000-0000000000d5'
S_ODD='00000000-0000-4000-8000-0000000000d6'
S_NOFOLDER='00000000-0000-4000-8000-0000000000d7'

project_of() { printf '%s' "${1//[^ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789]/-}"; }
# One transcript line naming a folder as cwd (or as relocatedCwd with a second argument).
entry() { jq -cn --arg f "$1" --arg k "${2:-cwd}" '{type: "user", ($k): $f, message: "x"}'; }
# Writes a transcript, from the lines on stdin, under a folder's project folder.
transcript() { mkdir -p "$PROJECTS/$(project_of "$2")" && cat >"$PROJECTS/$(project_of "$2")/$1.jsonl"; }
filler() { local i; for ((i = 0; i < $1; i++)); do entry "$APP/sub"; done; }

{ entry "$APP"; entry "$APP/sub"; entry "$APP/sub"; } | transcript "$S_SUB" "$APP"
{ entry "$APP"; entry "$MOVED" relocatedCwd; entry "$MOVED/sub"; } | transcript "$S_MOVED" "$MOVED"
# With HCR_TAIL_BYTES=100 the tails are 100 B, 1.6 KB and 12.8 KB. The session folder
# sits about 700 B from the end of a 4 KB file (only the 1.6 KB tail holds it), and at
# the start of a 26 KB file (only the whole file holds it).
{ filler 50; entry "$APP"; filler 10; } | transcript "$S_TAIL16" "$APP"
{ entry "$APP"; filler 400; } | transcript "$S_WHOLE" "$APP"
{ entry "$ODD"; entry "$ODD/../.."; } | transcript "$S_ODD" "$ODD"
{ entry "$APP/sub"; } | transcript "$S_NOFOLDER" "$APP"
# An older copy in another project folder loses to the newer one.
mkdir -p "$PROJECTS/elsewhere" && entry "$MOVED" >"$PROJECTS/elsewhere/$S_SUB.jsonl" && touch -d '2020-01-01' "$PROJECTS/elsewhere/$S_SUB.jsonl"

# Runs hcr_decide in a fresh bash that sources the script, and prints
# action|folder|fresh|reason. Arguments: mode, session label, claude.cwd label, then
# VAR=value settings. The terminal's pid is 4242 and the shell's 4242 unless PID= is given.
decide() {
    local mode="$1" session="$2" cwd="$3"
    shift 3
    local record
    record=$(jq -cn --arg s "$session" --arg c "$cwd" '{pid: 4242, labels: ({"claude.session": $s, "claude.cwd": $c} | with_entries(select(.value != "")))}')
    env -u HC_CLAUDE_RESUME -u CLAUDECODE PID=4242 HCR_TAIL_BYTES=100 "$@" bash -c '
        source "$1"
        hcr_decide "$2" "$3" "$PID"
        printf "%s|%s|%s|%s" "$HCR_ACTION" "$HCR_CWD" "$HCR_FRESH" "$HCR_REASON"' _ "$HOOKS/hc-claude-resume.sh" "$mode" "$record"
}
expect() {
    local name="$1" want="$2" got="$3"
    check "$name" "(got $got)" eval '[[ "$got" == $want ]]'
}

expect 'decide: HC_CLAUDE_RESUME=0 skips' 'skip|*|HC_CLAUDE_RESUME=0' "$(decide all "$S_SUB" "$APP" HC_CLAUDE_RESUME=0)"
expect 'decide: mode off skips' 'skip|*|resume mode is off' "$(decide off "$S_SUB" "$APP")"
expect 'decide: a shell started by Claude skips' 'skip|*|shell started by Claude' "$(decide all "$S_SUB" "$APP" CLAUDECODE=1)"
expect "decide: a shell that isn't the root shell skips" 'skip|*|not the root shell*' "$(decide all "$S_SUB" "$APP" PID=99)"
expect 'decide: no recorded session skips' 'skip|*|no Claude session recorded' "$(decide all '' '')"
expect 'decide: a malformed id is cleared' 'clear|*|malformed session id*' "$(decide all 'abc;rm' "$APP")"
expect 'decide: no transcript and no folder is cleared' "clear|*||no transcript*doesn't exist" "$(decide all "$S_BLANK" "$WORK/gone")"
expect 'decide: no transcript but claude.cwd exists starts a new session (all)' "resume|$APP|1|no conversation to resume*" "$(decide all "$S_BLANK" "$APP")"
expect 'decide: ... and asks first in ask mode' "ask|$APP|1|*" "$(decide ask "$S_BLANK" "$APP")"
expect 'decide: a shell cd into a subfolder resumes in the session folder, from the newest copy' "resume|$APP||folder from transcript" "$(decide all "$S_SUB" "$APP/sub")"
expect 'decide: a session moved with /cd resumes in its new folder' "resume|$MOVED||folder from transcript" "$(decide all "$S_MOVED" "$APP")"
expect 'decide: the folder is found past the first tail' "resume|$APP||folder from transcript" "$(decide all "$S_TAIL16" '')"
expect 'decide: the folder is found by reading the whole file' "resume|$APP||folder from transcript" "$(decide all "$S_WHOLE" '')"
got=$(decide all "$S_ODD" '')
check 'decide: escaped quotes and backslashes in a folder are unescaped' "(got $got)" eval '[ "$got" = "resume|$ODD||folder from transcript" ]'
expect 'decide: with no session folder in the transcript, claude.cwd is used' "ask|$APP||folder from claude.cwd" "$(decide ask "$S_NOFOLDER" "$APP")"
expect 'decide: ... and with no claude.cwd either, it is cleared' "clear|*||no folder for the session*" "$(decide ask "$S_NOFOLDER" '')"

# Mode from config.json.
mode_of() {
    printf '%s' "$1" >"$WORK/config.json"
    bash -c 'source "$1"; hcr_read_mode "$2"; printf "%s|%s" "$HCR_MODE" "$HCR_MODE_WARNING"' _ "$HOOKS/hc-claude-resume.sh" "$WORK/config.json"
}
expect 'mode: ALL is read as all' 'all|' "$(mode_of '{"mode":"ALL"}')"
expect 'mode: off is read' 'off|' "$(mode_of '{"mode":"off","snapshotMinutes":5}')"
expect 'mode: an unknown mode gives ask, with a warning' "ask|unknown mode 'later'*" "$(mode_of '{"mode":"later"}')"
expect 'mode: bad JSON gives ask, with a warning' "ask|can't read*" "$(mode_of '{ nope')"
expect 'mode: no mode gives ask, with a warning' 'ask|no mode set*' "$(mode_of '{}')"
got=$(bash -c 'source "$1"; hcr_read_mode /nonexistent/config.json; printf "%s|%s" "$HCR_MODE" "$HCR_MODE_WARNING"' _ "$HOOKS/hc-claude-resume.sh")
expect 'mode: a missing file gives ask quietly' 'ask|' "$got"

# --- 4. What the resume step runs ------------------------------------------------
echo '# hc-claude-resume.sh in a shell'
# A stand-in claude records the folder it ran in and its arguments.
cat >"$BIN/claude" <<'EOF'
#!/usr/bin/env bash
printf '%s|%s\n' "$PWD" "$*" >>"$HC_FAKE_STATE/claude"
EOF
chmod +x "$BIN/claude"

# Runs the resume step in a fresh shell whose pid is the terminal's, with the given mode
# and labels; stdin is the given answer typed into a terminal (script), or /dev/null
# when the answer is 'none'. A | in the answer is a pause before the rest is typed.
# Prints the shell's output; claude's calls land in $STATE/claude.
resume_in_shell() {
    local mode="$1" labels="$2" answer="$3"
    reset_terminal "$labels"
    : >"$STATE/claude"
    printf '{"mode":"%s"}' "$mode" >"$HOOKS/config.json"
    local run='export HC_FAKE_PID=$$; source "$HCR_SCRIPT"; hcr_resume_main'
    if [ "$answer" = none ]; then
        env HC_TERMINAL_ID=t1 HCR_SCRIPT="$HOOKS/hc-claude-resume.sh" PATH="$BIN:$PATH" bash -c "$run" </dev/null 2>&1
    else
        # The answer is typed a moment later, once the prompt is waiting with Ctrl+C
        # turned into a key; typed earlier, the terminal would turn Ctrl+C into a signal.
        # Input stays open a moment after the last key: at its end, script types Ctrl+D,
        # which right after an Esc would look like the rest of an arrow key's bytes.
        { sleep 1; printf '%s' "${answer%%|*}"; if [[ "$answer" == *'|'* ]]; then sleep 1; printf '%s' "${answer#*|}"; fi; sleep 1; } | env HC_TERMINAL_ID=t1 HCR_SCRIPT="$HOOKS/hc-claude-resume.sh" PATH="$BIN:$PATH" \
            script -qec "bash -c '$run'" /dev/null 2>&1 | tr -d '\r'
    fi
}

out=$(resume_in_shell all "claude.session=$S_SUB
claude.cwd=$APP/sub" none)
check 'run: mode all resumes in the session folder with claude --resume' "(claude: $(cat "$STATE/claude"); out: $out)" \
    eval '[ "$(cat "$STATE/claude")" = "$APP|--resume $S_SUB" ] && [[ "$out" == *"Resuming Claude session 00000000 in $APP (herdr-core recovery, resume mode: all)."* ]]'
out=$(resume_in_shell all "claude.session=$S_BLANK
claude.cwd=$APP" none)
check 'run: a session with no transcript starts claude with no --resume in claude.cwd' "(claude: $(cat "$STATE/claude"); out: $out)" \
    eval '[ "$(cat "$STATE/claude")" = "$APP|" ] && [[ "$out" == *"Starting a new Claude session in $APP"*"had no conversation to resume."* ]]'
out=$(resume_in_shell ask "claude.session=$S_SUB
claude.cwd=$APP" 'y')
check 'run: ask shows the Windows prompt, and y resumes' "(claude: $(cat "$STATE/claude"); out: $out)" \
    eval '[ "$(cat "$STATE/claude")" = "$APP|--resume $S_SUB" ] && [[ "$out" == *"Resume Claude session 00000000 in $APP? (last active just now) [Y/n] y"* ]]'
out=$(resume_in_shell ask "claude.session=$S_SUB
claude.cwd=$APP" $'\r')
check 'run: Enter answers yes' "(claude: $(cat "$STATE/claude"))" eval '[ "$(cat "$STATE/claude")" = "$APP|--resume $S_SUB" ]'
out=$(resume_in_shell ask "claude.session=$S_BLANK
claude.cwd=$APP" 'xn')
check 'run: ask for a blank session asks to start one; other keys are ignored, and n forgets it' "(labels: $(tr '\n' ' ' <"$STATE/labels"); out: $out)" \
    eval '[ ! -s "$STATE/claude" ] && no_label claude.session && [[ "$out" == *"Start a new Claude session in $APP? (session 00000000 had no conversation to resume) [Y/n] n"* ]] && [[ "$out" == *"no new session started"* ]]'
out=$(resume_in_shell ask "claude.session=$S_SUB
claude.cwd=$APP" $'\x03')
check 'run: Ctrl+C answers no, and the message says how to resume later' "(out: $out)" \
    eval '[ ! -s "$STATE/claude" ] && no_label claude.session && [[ "$out" == *"To resume it later: claude --resume $S_SUB"* ]]'
out=$(resume_in_shell ask "claude.session=$S_SUB
claude.cwd=$APP" $'\e')
check 'run: Esc answers no' "(out: $out)" eval '[ ! -s "$STATE/claude" ] && no_label claude.session'
out=$(resume_in_shell ask "claude.session=$S_SUB
claude.cwd=$APP" $'\e[A|y')
check 'run: an arrow key is ignored, not taken for Esc' "(claude: $(cat "$STATE/claude"); out: $out)" eval '[ "$(cat "$STATE/claude")" = "$APP|--resume $S_SUB" ]'
for copy in "$PROJECTS"/*/"$S_SUB.jsonl"; do touch -d '3 hours ago' "$copy"; done
out=$(resume_in_shell ask "claude.session=$S_SUB
claude.cwd=$APP" 'n')
check 'run: the prompt says how long ago the session was last active' "(out: $out)" eval '[[ "$out" == *"(last active 3 h ago) [Y/n] n"* ]]'
out=$(resume_in_shell ask "claude.session=$S_SUB
claude.cwd=$APP" none)
check 'run: with nobody to ask, the record is kept' "(out: $out)" \
    eval '[ ! -s "$STATE/claude" ] && has_label "claude.session=$S_SUB" && [[ "$out" == *"nobody to ask"* ]]'
out=$(resume_in_shell all "claude.session=$S_BLANK
claude.cwd=$WORK/gone" none)
check "run: a session that can't come back is cleared, saying why" "(out: $out)" eval '[ ! -s "$STATE/claude" ] && no_label claude.session && [[ "$out" == *"cleared the recorded session."* ]]'
out=$(resume_in_shell all '' none)
check 'run: with no session recorded it prints nothing' "(out: $out)" eval '[ -z "$out" ] && [ ! -s "$STATE/claude" ]'

# Sourced from .bashrc: only interactive shells, and only once.
reset_terminal "claude.session=$S_SUB
claude.cwd=$APP"
: >"$STATE/claude"
printf '{"mode":"all"}' >"$HOOKS/config.json"
env HC_TERMINAL_ID=t1 PATH="$BIN:$PATH" bash -c 'export HC_FAKE_PID=$$; source "$1"' _ "$HOOKS/hc-claude-resume.sh" </dev/null >/dev/null 2>&1
check 'run: sourcing in a non-interactive shell does nothing' '' eval '[ ! -s "$STATE/claude" ]'
env HC_TERMINAL_ID=t1 PATH="$BIN:$PATH" bash --norc -i -c 'export HC_FAKE_PID=$$; source "$1"; source "$1"' _ "$HOOKS/hc-claude-resume.sh" </dev/null >/dev/null 2>&1
check 'run: sourcing twice in an interactive shell resumes once' "(claude: $(cat "$STATE/claude"))" eval '[ "$(wc -l <"$STATE/claude")" = 1 ]'

# --check, as the Windows import runs it.
out=$(bash "$HOOKS/hc-claude-resume.sh" --check "$S_MOVED" "$S_BLANK" 'x;y')
expected=$(printf '%s\t%s\t%s\n%s\tnone\t\nx;y\tnone\t' "$S_MOVED" "$PROJECTS/$(project_of "$MOVED")/$S_MOVED.jsonl" "$MOVED" "$S_BLANK")
check 'check: one line per id: transcript or none, then the session folder' "(got $out)" eval '[ "$out" = "$expected" ]'
bash "$HOOKS/hc-claude-resume.sh" >/dev/null 2>&1
usage_rc=$?
check 'check: run without --check, it prints usage and exits 2' "(exit $usage_rc)" eval '[ "$usage_rc" = 2 ]'

# --- 5. Every script -----------------------------------------------------------
echo '# Scripts'
for script in "$REPO"/*.sh "$REPO"/scratch/*.sh; do
    [ -f "$script" ] || continue
    name="${script#"$REPO"/}"
    check "scripts: $name has LF line endings" '' eval '! grep -q $'"'"'\r'"'"' "$script"'
    check "scripts: $name passes bash -n" '' bash -n "$script"
done

echo ''
if [ "$FAILURES" -gt 0 ]; then
    echo "$FAILURES check(s) failed"
    exit 1
fi
echo 'All checks passed'
exit 0
