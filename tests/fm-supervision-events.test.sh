#!/usr/bin/env bash
# tests/fm-supervision-events.test.sh - unit tests for the watcher's native
# event-wait splice (event_wait_or_sleep in bin/fm-watch.sh and
# handle_push_transition in bin/fm-push-transition-lib.sh). The watcher's source
# guard lets this file source it to load
# the functions WITHOUT acquiring the singleton lock or entering the blocking
# loop; wake/sleep and the backend dispatchers are overridden so the exemptions,
# capability memo, and fail-closed disable are asserted deterministically with no
# real herdr, watcher process, or blocking sleeps.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP=$(fm_test_tmproot fm-supervision-events)
STATE_DIR="$TMP/state"
mkdir -p "$STATE_DIR"

# Source the watcher with an isolated state/home. The guard returns before the
# lock/loop, so only the functions load.
export FM_STATE_OVERRIDE="$STATE_DIR"
export FM_ROOT_OVERRIDE="$ROOT"
export FM_POLL=8 FM_GUARD_GRACE=10 FM_WATCHER_STALE_GRACE=10
unset FM_WATCHER_CHECKPOINT_SECS
# Production modules are independently linted canonical roots. Keep this test's
# ShellCheck context local while preserving its unchanged runtime source path.
# shellcheck source=/dev/null
. "$ROOT/bin/fm-watch.sh"

# Overrides: capture wake reasons and neutralize real sleeps.
WAKE_LOG="$TMP/wakes"
SLEEP_LOG="$TMP/sleeps"
wake() { printf '%s\n' "$1" >> "$WAKE_LOG"; return 0; }
# shellcheck disable=SC2329 # Runtime override called by the isolated watcher.
sleep() { printf 'SLEEP\n' >> "$SLEEP_LOG"; }

reset_state() {
  rm -f "$STATE_DIR"/*.meta "$STATE_DIR"/*.status "$STATE_DIR"/.wake-queue \
    "$STATE_DIR"/.wake-queue.seq "$STATE_DIR"/.watch-triage.log \
    "$STATE_DIR"/.herdr-escalated-* "$TMP"/panes "$TMP"/wtcalls "$TMP"/wtcalled 2>/dev/null || true
  : > "$WAKE_LOG"
  : > "$SLEEP_LOG"
  _event_cap_key=""
  _event_cap_ok=0
  _event_cap_fails=0
}

mkrec() {  # <pane_id> <status>
  fm_transition_record "$1" "wG" "" "$2" claude
}

# --- handle_push_transition: enqueue + wake for a non-paused blocked crew -----

reset_state
fm_write_meta "$STATE_DIR/tk1.meta" "window=default:wG:pQ" "backend=herdr" "kind=ship"
handle_push_transition herdr default "$(mkrec wG:pQ blocked)"
[ -e "$STATE_DIR/.wake-queue" ] || fail "handle_push_transition should enqueue a wake for a blocked crew"
grep -q 'stale' "$STATE_DIR/.wake-queue" || fail "the enqueued wake must be a stale record: $(cat "$STATE_DIR/.wake-queue")"
grep -q 'default:wG:pQ' "$STATE_DIR/.wake-queue" || fail "the stale record must name the crew's window"
grep -q 'herdr: agent blocked' "$STATE_DIR/.wake-queue" || fail "the stale payload must name the herdr-blocked cause"
[ -s "$WAKE_LOG" ] || fail "handle_push_transition must wake the supervisor for a blocked crew"
[ -e "$STATE_DIR/.herdr-escalated-default_wG_pQ" ] || fail "handle_push_transition must commit dedupe only after enqueue"
pass "handle_push_transition: a blocked crew enqueues a stale wake naming its window and wakes the supervisor"

reset_state
rm -f "$STATE_DIR"/.rex-escalated-* 2>/dev/null || true
fm_write_meta "$STATE_DIR/tk1.meta" "window=0a1b-c2:3d4e-f5" "backend=rex" "kind=ship"
handle_push_transition rex 0a1b-c2 "$(fm_transition_record 3d4e-f5 "" "" blocked claude-code "permission: Allow Bash: rm -rf build")"
grep -q 'stale	0a1b-c2:3d4e-f5' "$STATE_DIR/.wake-queue" || fail "a rex push must name the task's recorded window: $(cat "$STATE_DIR/.wake-queue")"
grep -q 'rex: agent blocked (permission: Allow Bash: rm -rf build) - waiting on human' "$STATE_DIR/.wake-queue" \
  || fail "the stale payload must name rex and carry the blocked kind and message: $(cat "$STATE_DIR/.wake-queue")"
[ -e "$STATE_DIR/.rex-escalated-0a1b-c2_3d4e-f5" ] || fail "the rex dedupe marker must be committed after enqueue"
pass "handle_push_transition: a rex blocked edge's wake names the backend and carries Rex's blocked kind and message"

reset_state
fm_write_meta "$STATE_DIR/tk1.meta" "window=default:wG:pQ" "backend=herdr" "kind=ship"
(
  # shellcheck disable=SC2329 # Runtime override called by the isolated production owner.
  fm_wake_append() { return 1; }
  handle_push_transition herdr default "$(mkrec wG:pQ blocked)"
) >/dev/null 2>&1 || true
[ ! -e "$STATE_DIR/.herdr-escalated-default_wG_pQ" ] || fail "a failed durable enqueue must leave the blocked edge eligible for reconnect reconciliation"
pass "handle_push_transition: enqueue failure cannot commit the Herdr dedupe marker"

# --- handle_push_transition: absorb (no wake, no enqueue) for a declared pause -

reset_state
fm_write_meta "$STATE_DIR/tk2.meta" "window=default:wG:pQ" "backend=herdr" "kind=ship"
printf 'paused: waiting on the upstream release\n' > "$STATE_DIR/tk2.status"
handle_push_transition herdr default "$(mkrec wG:pQ blocked)"
if [ -e "$STATE_DIR/.wake-queue" ] && grep -q 'stale' "$STATE_DIR/.wake-queue"; then
  fail "a declared-pause crew must NOT be fast-escalated: $(cat "$STATE_DIR/.wake-queue")"
fi
[ ! -s "$WAKE_LOG" ] || fail "a declared-pause crew must not wake the supervisor from the event fast-path"
grep -q 'absorbed push' "$STATE_DIR/.watch-triage.log" 2>/dev/null || fail "the paused absorb should be logged to the triage log"
pass "handle_push_transition: a declared-pause crew is absorbed (no fast wake), left to the poll loop's long cadence"

# --- handle_push_transition: absorb for a verified captain-held transfer -------

reset_state
fm_write_meta "$STATE_DIR/tk2h.meta" "window=default:wG:pQ" "backend=herdr" "kind=ship"
printf 'captain-held [key=route]: tracked by task-decision-route\n' > "$STATE_DIR/tk2h.status"
handle_push_transition herdr default "$(mkrec wG:pQ blocked)"
if [ -e "$STATE_DIR/.wake-queue" ] && grep -q 'stale' "$STATE_DIR/.wake-queue"; then
  fail "a captain-held crew must NOT be fast-escalated: $(cat "$STATE_DIR/.wake-queue")"
fi
[ ! -s "$WAKE_LOG" ] || fail "a captain-held crew must not wake the supervisor from the event fast-path"
grep -q 'absorbed push' "$STATE_DIR/.watch-triage.log" 2>/dev/null || fail "the captain-held absorb should be logged to the triage log"
pass "handle_push_transition: a captain-held crew is absorbed (no fast wake), left to the poll loop's long cadence"

# --- event_wait_or_sleep: secondmate windows are excluded from the pane list --

reset_state
fm_write_meta "$STATE_DIR/tk3.meta" "window=default:wG:pQ" "backend=herdr" "kind=ship"
fm_write_meta "$STATE_DIR/sm1.meta" "window=default:wA:pS" "backend=herdr" "kind=secondmate"
# shellcheck disable=SC2329 # Runtime overrides called by the isolated watcher.
fm_backend_events_capable() { return 0; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated watcher.
fm_backend_wait_transition() { shift 4; printf '%s\n' "$*" > "$TMP/panes"; return 1; }
event_wait_or_sleep
PANES=$(cat "$TMP/panes" 2>/dev/null || true)
case "$PANES" in *"default:wG:pQ"*) : ;; *) fail "the ship window must be in the event pane list, got '$PANES'" ;; esac
case "$PANES" in *"default:wA:pS"*) fail "a kind=secondmate window must be EXCLUDED from the event pane list, got '$PANES'" ;; *) : ;; esac
pass "event_wait_or_sleep: herdr windows go on the event pane list, but kind=secondmate endpoints are excluded"

# --- event_wait_or_sleep: a T3 task never takes herdr's fast path away -------

reset_state
fm_write_meta "$STATE_DIR/api-fix.meta" "window=fm-api-fix" "backend=t3code" "t3_thread_id=mcp:thread-api" "kind=ship"
fm_write_meta "$STATE_DIR/web-ui.meta" "window=default:wG:pQ" "backend=herdr" "kind=ship"
# shellcheck disable=SC2329 # Runtime overrides called by the isolated watcher.
fm_backend_events_capable() { return 0; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated watcher.
fm_backend_wait_transition() { printf '%s %s\n' "$1" "$*" > "$TMP/panes"; return 1; }
event_wait_or_sleep
PANES=$(cat "$TMP/panes" 2>/dev/null || true)
case "$PANES" in "herdr "*"default:wG:pQ"*) : ;; *) fail "a mixed home must keep herdr's push wait even when a T3 task sorts first, got '$PANES'" ;; esac
rm -f "$STATE_DIR/web-ui.meta" "$TMP/panes"
_event_cap_key=""
event_wait_or_sleep
PANES=$(cat "$TMP/panes" 2>/dev/null || true)
case "$PANES" in "t3code "*) : ;; *) fail "a T3-only home must use T3's bounded wait, got '$PANES'" ;; esac
pass "event_wait_or_sleep: herdr keeps the push wait in a mixed home; T3's wait runs only without another push backend"

reset_state
fm_write_meta "$STATE_DIR/tk3.meta" "window=default:wG:pQ" "backend=herdr" "kind=ship"
: > "$TMP/cap-calls"
# shellcheck disable=SC2329 # Runtime overrides called by the isolated watcher.
fm_backend_events_capable() { printf 'probe\n' >> "$TMP/cap-calls"; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated watcher.
fm_backend_wait_transition() {
  # The wait runs in its own process, so record what it saw for the assertion.
  printf '%s\n' "${FM_BACKEND_EVENTS_CAPABILITY_CONFIRMED:-0}" >> "$TMP/wtcalls"
  return 1
}
: > "$TMP/wtcalls"
event_wait_or_sleep
event_wait_or_sleep
assert_equals probe "$(cat "$TMP/cap-calls")" "the capability probe must be memoized across waits"
[ "$(cat "$TMP/wtcalls")" = $'1\n1' ] || fail "cached capability verdict was not passed to each wait, got: $(cat "$TMP/wtcalls")"
pass "event_wait_or_sleep: one cached capability probe owns validation across bounded waits"

reset_state
fm_write_meta "$STATE_DIR/tk3.meta" "window=default:wG:pQ" "backend=herdr" "kind=ship"
# shellcheck disable=SC2329 # Runtime override called by the isolated watcher.
fm_backend_wait_transition() { mkrec wG:pQ blocked; printf '\n'; }
event_wait_or_sleep
assert_grep 'default:wG:pQ' "$STATE_DIR/.wake-queue" "the bounded wait must deliver an actionable native record"

# --- event_wait_or_sleep: a tmux-only home never runs the event path ----------

reset_state
# shellcheck disable=SC2329 # Runtime override called by the isolated watcher.
mktemp() { printf 'mktemp\n' >> "$TMP/event-setup"; command mktemp "$@"; }
event_wait_or_sleep
assert_absent "$TMP/event-setup" "an empty home must never allocate native wait resources"
fm_write_meta "$STATE_DIR/tk4.meta" "window=fmses:fm-tk4" "kind=ship"   # no backend= -> tmux
# shellcheck disable=SC2329 # Runtime override called by the isolated watcher.
fm_backend_wait_transition() { printf 'CALLED\n' > "$TMP/wtcalled"; return 1; }
event_wait_or_sleep
assert_absent "$TMP/event-setup" "a tmux-only home must never allocate native wait resources"
[ ! -e "$TMP/wtcalled" ] || fail "a tmux-only home must never invoke the event wait path"
grep -q 'SLEEP' "$SLEEP_LOG" || fail "a tmux-only home must sleep POLL exactly as before"
pass "event_wait_or_sleep: a home with no push-capable window is inert (sleeps POLL, never touches the event path)"

# --- event_wait_or_sleep: runtime failures disable the event path (fail-closed)

reset_state
fm_write_meta "$STATE_DIR/tk5.meta" "window=default:wG:pQ" "backend=herdr" "kind=ship"
export EVENT_CAP_FAIL_MAX=2
# shellcheck disable=SC2329 # Runtime overrides called by the isolated watcher.
fm_backend_events_capable() { return 0; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated watcher.
fm_backend_wait_transition() { printf 'WT\n' >> "$TMP/wtcalls"; return 2; }
: > "$TMP/wtcalls"
event_wait_or_sleep   # fails=1
event_wait_or_sleep   # fails=2 -> disable
rm -f "$TMP/event-setup"
event_wait_or_sleep   # disabled: sleeps without calling wait_transition
assert_absent "$TMP/event-setup" "a disabled event path must never allocate native wait resources"
unset -f mktemp
WTN=$(wc -l < "$TMP/wtcalls" | tr -d '[:space:]')
[ "$WTN" = 2 ] || fail "after EVENT_CAP_FAIL_MAX connect failures the event path must be disabled for the process (expected 2 wait_transition calls, got $WTN)"
pass "event_wait_or_sleep: consecutive event-path failures disable the fast-path and revert to pure polling (fail-closed)"

assert_terminal_wait_fits_grace() {
  assert_equals 8 "$1" "the terminal wait should keep the requested eight-second poll"
  [ $((SECONDS - WATCHER_BEAT_AT + 8)) -lt 10 ] || fail "the terminal wait can outlive the beacon"
}

# shellcheck disable=SC2329 # Runtime override called by the isolated watcher.
sleep() {
  case "$1" in 0.01) command sleep "$@"; return ;; esac
  assert_terminal_wait_fits_grace "$1"
  printf 'sleep\n' >> "$SLEEP_LOG"
}

# shellcheck disable=SC2329 # Runtime override called by the isolated watcher.
fm_backend_wait_transition() {
  assert_terminal_wait_fits_grace "$3"
  printf 'native\n' >> "$SLEEP_LOG"
  command sleep 3
  return 2
}

reset_state
WATCHER_BEAT_AT=$((SECONDS - 4))
event_wait_or_sleep
assert_equals sleep "$(cat "$SLEEP_LOG")" "a plain poll must get a fresh enough beacon"

fm_write_meta "$STATE_DIR/tk5.meta" "window=default:wG:pQ" "backend=herdr" "kind=ship"
# shellcheck disable=SC2329 # Runtime override called by the isolated watcher.
fm_backend_events_capable() { return 1; }
: > "$SLEEP_LOG"
WATCHER_BEAT_AT=$((SECONDS - 4))
event_wait_or_sleep
assert_equals sleep "$(cat "$SLEEP_LOG")" "an unsupported event path must get a fresh enough beacon"

_event_cap_key=""
# shellcheck disable=SC2329 # Runtime override called by the isolated watcher.
fm_backend_events_capable() { return 0; }
: > "$SLEEP_LOG"
WATCHER_BEAT_AT=$((SECONDS - 4))
event_wait_or_sleep
assert_equals $'native\nsleep' "$(cat "$SLEEP_LOG")" "the native wait and fallback sleep need separate reservations"
pass "event_wait_or_sleep reserves beacon grace at every blocking wait"

reset_state
fm_write_meta "$STATE_DIR/slow.meta" "window=default:wG:pQ" "backend=herdr" "kind=ship"
WATCHER_WAIT_SECS=3
WATCHER_WAIT_RESERVE=3
# shellcheck disable=SC2329 # Runtime override called by the isolated watcher.
fm_backend_events_capable() { command sleep 1; }
fm_backend_wait_transition() {
  printf '%s\n' "$3" >> "$TMP/wtcalls"
  command sleep 8
}
started=$SECONDS
event_wait_or_sleep
[ "$((SECONDS - started))" -lt 5 ] || fail "adapter setup and waiting ran beyond the shared three-second deadline"
[ "$(cat "$TMP/wtcalls")" -lt 3 ] || fail "the capability probe consumed none of the native wait budget"
assert_equals 0 "$_event_cap_fails" "a deadline cut must not count as a native adapter refusal"
[ ! -s "$SLEEP_LOG" ] || fail "an expired native wait slept a second poll interval"

reset_state
fm_write_meta "$STATE_DIR/slow.meta" "window=default:wG:pQ" "backend=herdr" "kind=ship"
# shellcheck disable=SC2329 # Runtime override called by the isolated watcher.
fm_backend_events_capable() { command sleep 8; }
started=$SECONDS
event_wait_or_sleep
[ "$((SECONDS - started))" -lt 5 ] || fail "a capability probe held the watcher past the shared deadline"
assert_absent "$TMP/wtcalls" "an expired capability probe proceeded to wait"

reset_state
fm_write_meta "$STATE_DIR/short.meta" "window=0a1b-c2:3d4e-f5" "backend=rex" "kind=ship"
WATCHER_WAIT_SECS=0.5
WATCHER_WAIT_RESERVE=1
sleep() { printf '%s\n' "$1" >> "$SLEEP_LOG"; }
# shellcheck disable=SC2329 # Runtime override called by the isolated watcher.
fm_backend_events_capable() { printf 'unexpected probe\n' >> "$TMP/wtcalls"; }
event_wait_or_sleep
assert_equals 0.5 "$(cat "$SLEEP_LOG")" "a fractional interval must use polling when Rex requires a whole second"
assert_absent "$TMP/wtcalls" "a fractional interval reached the Rex capability or wait adapter"
assert_equals 0 "$_event_cap_fails" "an unsupported timeout must not count as an event failure"

mkdir -p "$TMP/wait-tools"
real_sleep=$(type -P sleep)
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\nexec "%s" "$@"\n' \
  "$TMP/sleep-processes" "$real_sleep" > "$TMP/wait-tools/sleep"
chmod +x "$TMP/wait-tools/sleep"
export PATH="$TMP/wait-tools:$PATH"

WATCHER_WAIT_SECS=2
WATCHER_WAIT_RESERVE=2
for frame in complete partial nonactionable; do
  reset_state
  fm_write_meta "$STATE_DIR/slow.meta" "window=default:wG:pQ" "backend=herdr" "kind=ship"
  # shellcheck disable=SC2329 # Runtime override called by the isolated watcher.
  fm_backend_events_capable() { return 0; }
  fm_backend_wait_transition() {
    case "$frame" in
      complete) mkrec wG:pQ blocked; printf '\n' ;;
      partial) mkrec wG:pQ blocked ;;
      nonactionable) mkrec wG:pQ working; printf '\n' ;;
    esac
    command sleep 8
  }
  event_wait_or_sleep
  if [ "$frame" = complete ]; then
    assert_grep 'default:wG:pQ' "$STATE_DIR/.wake-queue" "deadline cleanup lost a complete actionable transition"
  else
    assert_absent "$STATE_DIR/.wake-queue" "deadline cleanup delivered a $frame transition"
  fi
done
assert_no_grep '0.05' "$TMP/sleep-processes" "native waiting must not spawn periodic sleep processes"

# shellcheck disable=SC2034 # Read by the sourced watcher.
WATCHER_WAIT_SECS=3
# shellcheck disable=SC2034 # Read by the sourced watcher.
WATCHER_WAIT_RESERVE=3
# shellcheck disable=SC2329 # Runtime override called by the isolated watcher.
recorded_windows() { command sleep 8; }
: > "$SLEEP_LOG"
started=$SECONDS
event_wait_or_sleep
[ "$((SECONDS - started))" -lt 5 ] || fail "window enumeration held the watcher past the shared deadline"
assert_equals 3 "$(cat "$SLEEP_LOG")" "expired window discovery must fall back to polling"

reset_state
fm_write_meta "$STATE_DIR/slow.meta" "window=fm-slow" "backend=t3code" "t3_thread_id=mcp:thread-slow" "kind=ship"
recorded_windows() { printf 'mcp:thread-slow\t%s\n' "$STATE_DIR/slow.meta"; }
fm_backend_event_session() { command sleep 3; printf 'mcp\n'; }
fm_backend_events_capable() { printf 'unexpected probe\n' >> "$TMP/wtcalls"; }
event_wait_or_sleep
assert_equals 3 "$(cat "$SLEEP_LOG")" "expired backend selection must fall back to polling"
assert_absent "$TMP/wtcalls" "expired backend selection must skip the capability probe"
pass "native window discovery and backend selection fall back to polling at the deadline"

echo "# fm-supervision-events.test.sh: all assertions passed"
