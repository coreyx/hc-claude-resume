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
        jq -n --rawfile labels "$state/labels" --arg pid "$(cat "$state/pid" 2>/dev/null)" '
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
