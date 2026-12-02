#!/usr/bin/env bash
# Behavior tests for the schedule adapter of the process-to-event runner
# (bin/fm-procevent-cron.sh).
#
# Every scenario runs through the adapter's public commands and the generic
# runner. The clock is pinned with FM_PROCEVENT_CRON_NOW so a fire is due
# immediately instead of after a real minute boundary.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP_ROOT=$(fm_test_tmproot fm-procevent-cron-tests)
export FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims"

pe()   { FM_HOME="$1" "$ROOT/bin/fm-procevent.sh" "${@:2}"; }
cron() { FM_HOME="$1" "$ROOT/bin/fm-procevent-cron.sh" "${@:2}"; }
new_home() { mkdir -p "$1/state"; fm_test_track_procevent_home "$1"; }

first_result() {  # <home> <source-id>
  local g
  for g in "$1/state/procevent-inbox/$2".*.result; do
    [ -e "$g" ] || continue
    printf '%s\n' "$g"
    return 0
  done
  return 1
}

wait_for_wake() {  # <home> <payload-prefix>
  local _
  for _ in $(seq 1 100); do
    awk -F '\t' '{print $5}' "$1/state/.wake-queue" 2>/dev/null | grep -F -- "$2" >/dev/null && return 0
    sleep 0.1
  done
  return 1
}

wait_for_result() {  # <home> <source-id>
  local _
  for _ in $(seq 1 150); do
    first_result "$1" "$2" >/dev/null 2>&1 && return 0
    sleep 0.1
  done
  return 1
}

# A quarter-hour boundary well in the past, so every pinned clock below is
# deterministic regardless of the host's local zone offset.
T0=$(( ($(date +%s) / 86400 - 30) * 86400 ))

test_arm_validation_and_calendar() {
  local H="$TMP_ROOT/h-calendar" out bad
  new_home "$H"
  for bad in '@daily' '10/15 * * * *' '61 * * * *' '* * *' '0 0 30 2 *' 'every day at noon' '*/0 * * * *' '5-1 * * * *'; do
    if cron "$H" arm validation --schedule "$bad" --prompt x >/dev/null 2>"$TMP_ROOT/calendar.err"; then
      fail "arm must refuse an invalid schedule: $bad"
    fi
    assert_grep "invalid schedule" "$TMP_ROOT/calendar.err" "the refusal names the schedule problem: $bad"
  done
  out=$(TZ=UTC FM_PROCEVENT_CRON_NOW=1704067200 cron "$H" arm stepped-dom --schedule '0 9 */2 * mon' --prompt x) \
    || fail "stepped day-of-month schedule did not arm"
  assert_contains "$out" "2024-01-01T09:00:00" "January 1 is both an odd date and a Monday"
  out=$(TZ=UTC FM_PROCEVENT_CRON_NOW=1704100800 cron "$H" arm stepped-dow --schedule '0 9 2 * */2' --prompt x) \
    || fail "stepped day-of-week schedule did not arm"
  assert_contains "$out" "2024-01-02T09:00:00" "January 2 is a Tuesday and matches both day fields"
  out=$(TZ=UTC FM_PROCEVENT_CRON_NOW=1704100800 cron "$H" arm next-mon --schedule '0 9 */2 * mon' --prompt x) \
    || fail "stepped day-of-month schedule did not arm after January 1"
  assert_contains "$out" "2024-01-15T09:00:00" "January 15 is the next odd Monday"
  out=$(TZ=UTC FM_PROCEVENT_CRON_NOW=3981312000 cron "$H" arm leap --schedule '0 0 29 2 *' --prompt x) \
    || fail "leap-day schedule did not arm across 2100"
  assert_contains "$out" "2104-02-29T00:00:00" "2100 has no leap day and 2104 does"
  pass "arm validates five fields and handles Vixie day matching and leap gaps"
}

test_private_state_and_concurrent_arm() {
  local H="$TMP_ROOT/h-private" out first second success=0 expected
  new_home "$H"
  mkdir -m 700 "$H/state/cron"
  printf '%s\n' "$T0" > "$H/state/cron/cron-race.last"
  chmod 770 "$H/state"
  if FM_PROCEVENT_CRON_NOW=$((T0 + 60)) cron "$H" arm race --schedule '* * * * *' --prompt x >/dev/null 2>&1; then
    fail "arm must refuse a group-writable state root"
  fi
  assert_equals "$T0" "$(cat "$H/state/cron/cron-race.last")" "a refused arm leaves the baseline intact"
  chmod 700 "$H/state"
  chmod 770 "$H/state/cron"
  if cron "$H" arm race --schedule '* * * * *' --prompt x >/dev/null 2>&1; then
    fail "arm must refuse a group-writable cron directory"
  fi
  out=$(FM_PROCEVENT_CRON_NOW=$((T0 + 60)) cron "$H" poll cron-race --schedule '* * * * *' --prompt x)
  assert_contains "$out" "status: error" "poll refuses the same unsafe cron directory"
  if cron "$H" retire race >/dev/null 2>&1; then
    fail "retire must refuse the same unsafe cron directory"
  fi
  assert_equals "$T0" "$(cat "$H/state/cron/cron-race.last")" "unsafe state is left intact"
  chmod 700 "$H/state/cron"
  FM_PROCEVENT_CRON_NOW=$T0 cron "$H" arm race --schedule '* * * * *' --prompt first >"$TMP_ROOT/arm-one" 2>&1 &
  first=$!
  FM_PROCEVENT_CRON_NOW=$((T0 + 60)) cron "$H" arm race --schedule '* * * * *' --prompt second >"$TMP_ROOT/arm-two" 2>&1 &
  second=$!
  if wait "$first"; then success=$((success + 1)); expected=$T0; fi
  if wait "$second"; then success=$((success + 1)); expected=$((T0 + 60)); fi
  assert_equals 1 "$success" "only one overlapping arm succeeds"
  assert_equals "$expected" "$(cat "$H/state/cron/cron-race.last")" "the baseline belongs to the winning arm"
  cron "$H" retire race >/dev/null || fail "retire failed"
  assert_absent "$H/state/cron/cron-race.last" "retire removes the schedule baseline"
  pass "cron keeps baseline access private and serializes concurrent arms"
}

test_large_backlog() {
  local H="$TMP_ROOT/h-backlog" out
  new_home "$H"
  TZ=UTC FM_PROCEVENT_CRON_NOW=$T0 cron "$H" arm backlog --schedule '* * * * *' --prompt x >/dev/null \
    || fail "arm failed"
  out=$(TZ=UTC FM_PROCEVENT_CRON_NOW=$((T0 + 1200005 * 60 + 7)) cron "$H" poll cron-backlog \
    --schedule '* * * * *' --prompt x)
  assert_contains "$out" "($((T0 + 1200005 * 60)))" "the newest of 1200005 due minutes fires"
  assert_contains "$out" "missed: 1200004" "every earlier minute is counted"
  pass "a backlog over one million slots coalesces into one fire"
}

test_daylight_saving_fold() {
  local H="$TMP_ROOT/h-fold" out
  new_home "$H"
  TZ=America/New_York FM_PROCEVENT_CRON_NOW=1730592000 cron "$H" arm fold --schedule '30 1 * * *' --prompt x >/dev/null \
    || fail "arm failed"
  out=$(TZ=America/New_York FM_PROCEVENT_CRON_NOW=1730615500 cron "$H" poll cron-fold \
    --schedule '30 1 * * *' --prompt x)
  assert_contains "$out" "2024-11-03T01:30:00-0500 (1730615400)" "the second local 01:30 is the newest slot"
  assert_contains "$out" "missed: 1" "the first local 01:30 also counted"
  pass "a repeated local minute has two distinct scheduled slots"
}

test_arm_retire() {
  local H="$TMP_ROOT/h-arm" out
  new_home "$H"
  if cron "$H" arm Bad_Name --schedule '0 0 * * *' --prompt x 2>/dev/null; then
    fail "arm must refuse a name that is not lowercase, digits, and dashes"
  fi
  if cron "$H" arm nightly --schedule '0 0 * * *' 2>/dev/null; then
    fail "arm must require a prompt"
  fi
  if cron "$H" arm nightly --schedule '0 0 * * *' --prompt $'two\nlines' 2>/dev/null; then
    fail "arm must refuse a multi-line prompt"
  fi
  if cron "$H" arm nightly --schedule 'nonsense' --prompt x 2>/dev/null; then
    fail "arm must refuse an invalid schedule"
  fi
  assert_absent "$H/state/procevent/cron-nightly.source" "a refused arm registers nothing"
  out=$(cron "$H" arm nightly --schedule '0 3 * * *' --prompt 'Run the nightly Roblox asset sweep') \
    || fail "arm must accept a valid schedule and prompt"
  assert_contains "$out" "armed: cron-nightly" "arm reports the canonical source id"
  assert_contains "$out" "next: " "arm reports the next fire time"
  assert_present "$H/state/procevent/cron-nightly.source" "arm registers the process-event source"
  if cron "$H" arm nightly --schedule '0 * * * *' --prompt x 2>"$TMP_ROOT/dup.err"; then
    fail "re-arming an armed schedule must be refused"
  fi
  assert_grep "already armed" "$TMP_ROOT/dup.err" "the duplicate refusal says why"
  out=$(cron "$H" source-id nightly)
  assert_equals cron-nightly "$out" "source-id prints the canonical id"
  out=$(cron "$H" retire nightly)
  assert_contains "$out" "retired: cron-nightly" "retire reports the source"
  assert_absent "$H/state/procevent/cron-nightly.source" "retire drops the registration"
  out=$(cron "$H" retire nightly)
  assert_contains "$out" "retired: cron-nightly" "retire is idempotent"
  pass "arm validates and registers once, and retire is idempotent"
}

test_poll_coalesces_and_never_refires() {
  local H="$TMP_ROOT/h-poll" out
  new_home "$H"
  FM_PROCEVENT_CRON_NOW=$T0 cron "$H" arm sweep --schedule '*/15 * * * *' --prompt 'Check lead volume' >/dev/null \
    || fail "arm failed"
  # An hour later: four quarter-hour slots passed while nothing polled.
  out=$(FM_PROCEVENT_CRON_NOW=$((T0 + 3600 + 20)) cron "$H" poll cron-sweep \
    --schedule '*/15 * * * *' --prompt 'Check lead volume')
  assert_contains "$out" "status: fired" "a due slot fires"
  assert_contains "$out" "($((T0 + 3600)))" "the newest due slot is reported"
  assert_contains "$out" "missed: 3" "older missed slots are coalesced and counted"
  assert_contains "$out" "late_seconds: 20" "lateness is measured from the reported slot"
  assert_contains "$out" "prompt: Check lead volume" "the named prompt is carried"
  printf '%s\n' "$out" > "$TMP_ROOT/fired.result"
  assert_equals fired "$(cron "$H" classify "$TMP_ROOT/fired.result")" "classify reports fired"
  if cron "$H" terminal "$TMP_ROOT/fired.result"; then
    fail "a fired result must keep the schedule armed"
  fi
  # The next poll starts from the recorded slot, so it fires the following
  # slot once instead of repeating the one already fired.
  out=$(FM_PROCEVENT_CRON_NOW=$((T0 + 4500)) cron "$H" poll cron-sweep \
    --schedule '*/15 * * * *' --prompt 'Check lead volume')
  assert_contains "$out" "($((T0 + 4500)))" "the following slot fires next"
  assert_contains "$out" "missed: 0" "no slot is double-counted"
  cron "$H" retire sweep >/dev/null
  pass "poll coalesces missed slots into one fire and never refires a recorded slot"
}

test_poll_error_is_terminal() {
  local H="$TMP_ROOT/h-error" out
  new_home "$H"
  FM_PROCEVENT_CRON_NOW=$T0 cron "$H" arm broken --schedule '* * * * *' --prompt x >/dev/null \
    || fail "could not seed a schedule baseline"
  out=$(FM_PROCEVENT_CRON_NOW=$((T0 + 60)) cron "$H" poll cron-broken --schedule '99 * * * *' --prompt x)
  assert_contains "$out" "detail: schedule evaluation failed" "poll refuses an invalid minute even with a valid baseline"
  printf '%s\n' "$out" > "$TMP_ROOT/error.result"
  assert_equals error "$(cron "$H" classify "$TMP_ROOT/error.result")" "classify reports error"
  cron "$H" terminal "$TMP_ROOT/error.result" || fail "an error result must end the source"
  printf 'cron: x\nstatus: whatever\n' > "$TMP_ROOT/unknown.result"
  assert_equals unknown "$(cron "$H" classify "$TMP_ROOT/unknown.result")" "an unrecognized status is unknown"
  pass "an error result is classified and terminal"
}

test_timezone_change_while_waiting() {
  local H="$TMP_ROOT/h-zone-change" tools="$TMP_ROOT/zone-tools" active="$TMP_ROOT/active-zone" out
  new_home "$H"
  mkdir "$tools"
  python3 - "$active" <<'PY'
import struct
import sys

header = struct.pack(">4sc15x6I", b"TZif", b"\0", 0, 0, 0, 0, 1, 4)
for suffix, offset in [("", -5 * 3600), (".new", 0)]:
    with open(sys.argv[1] + suffix, "wb") as zone:
        zone.write(header + struct.pack(">iBB4s", offset, 0, 0, b"FIX\0"))
PY
  cat > "$tools/sleep" <<'SH'
#!/bin/sh
mv "$TEST_ACTIVE_ZONE.new" "$TEST_ACTIVE_ZONE"
SH
  chmod +x "$tools/sleep"
  out=$(TZ=":$active" FM_PROCEVENT_CRON_NOW=1704096000 cron "$H" arm zone --schedule '0 9 * * mon' --prompt x) \
    || fail "arm failed"
  assert_contains "$out" "2024-01-01T09:00:00-0500" "the initial Monday 09:00 is still in the future"
  out=$(PATH="$tools:$PATH" TEST_ACTIVE_ZONE="$active" TZ=":$active" FM_PROCEVENT_CRON_NOW=1704103200 \
    cron "$H" poll cron-zone --schedule '0 9 * * mon' --prompt x) || fail "poll did not pick up the new zone"
  assert_contains "$out" "2024-01-01T09:00:00+0000 (1704099600)" "the wait honors 09:00 in the new timezone"
  pass "poll reevaluates a cached fire time when timezone rules change"
}

test_sweep_preserves_restorable_schedule() {
  local H="$TMP_ROOT/h-swept" source result
  new_home "$H"
  TZ=UTC FM_PROCEVENT_CRON_NOW=$T0 cron "$H" arm restored --schedule '* * * * *' --prompt 'Resume after return' >/dev/null \
    || fail "arm failed"
  TZ=UTC FM_PROCEVENT_CRON_NOW=$((T0 + 2 * 60)) cron "$H" poll cron-restored \
    --schedule '* * * * *' --prompt 'Resume after return' >/dev/null || fail "initial poll failed"
  source="$H/state/procevent/cron-restored.source"
  cp "$source" "$TMP_ROOT/restored.source" || fail "could not snapshot the registration"
  chmod 770 "$H/state/cron"
  pe "$H" sweep-home --preflight >/dev/null || fail "sweep preflight failed"
  pe "$H" sweep-home >/dev/null || fail "sweep failed"
  chmod 700 "$H/state/cron"
  assert_absent "$source" "sweep removes the registration"
  cp "$TMP_ROOT/restored.source" "$source" || fail "could not restore the registration"
  TZ=UTC FM_PROCEVENT_CRON_NOW=$((T0 + 5 * 60)) pe "$H" start cron-restored >/dev/null \
    || fail "the restored schedule failed to run"
  result=$(first_result "$H" cron-restored) || fail "the restored schedule never produced a result"
  assert_equals fired "$(pe "$H" classify "$result")" "the restored schedule resumes from its baseline"
  assert_grep 'missed: 2' "$result" "all three due minutes survived the sweep and restore"
  cron "$H" retire restored >/dev/null || fail "explicit retirement failed"
  assert_absent "$H/state/cron/cron-restored.last" "explicit retirement removes the baseline"
  pass "a reversible home sweep leaves the cron baseline available for rollback"
}

test_capture_budget_before_baseline_write() {
  local H="$TMP_ROOT/h-capture-budget" prompt out
  new_home "$H"
  prompt=$(printf '%0900d' 0)
  if FM_PROCEVENT_MAX_OUTPUT_BYTES=1024 cron "$H" arm capped --schedule '* * * * *' --prompt "$prompt" >/dev/null 2>&1; then
    fail "arm accepted a budget too small for this prompt"
  fi
  assert_absent "$H/state/cron/cron-capped.last" "an insufficient budget leaves no new baseline"
  FM_PROCEVENT_CRON_NOW=$T0 cron "$H" arm capped --schedule '* * * * *' --prompt "$prompt" >/dev/null || fail "arm failed"
  if out=$(FM_PROCEVENT_MAX_OUTPUT_BYTES=100 FM_PROCEVENT_CRON_NOW=$((T0 + 60)) pe "$H" start cron-capped 2>&1); then
    fail "the runner accepted a 100-byte capture budget"
  fi
  assert_contains "$out" "FM_PROCEVENT_MAX_OUTPUT_BYTES" "the runner explains why it did not launch the source"
  if out=$(FM_PROCEVENT_MAX_OUTPUT_BYTES=1024 FM_PROCEVENT_CRON_NOW=$((T0 + 60)) \
    cron "$H" poll cron-capped --schedule '* * * * *' --prompt "$prompt" 2>&1); then
    fail "poll accepted a budget too small for the full prompt"
  fi
  assert_contains "$out" "FM_PROCEVENT_MAX_OUTPUT_BYTES" "poll diagnoses the source-specific budget"
  assert_equals "$T0" "$(cat "$H/state/cron/cron-capped.last")" "an insufficient budget never advances the baseline"
  out=$(FM_PROCEVENT_CRON_NOW=$((T0 + 60)) cron "$H" poll cron-capped --schedule '* * * * *' --prompt "$prompt")
  assert_contains "$out" "prompt: $prompt" "a corrected budget captures the entire overdue prompt"
  pass "the cron budget covers the complete result before committing a slot"
}

test_runner_end_to_end() {
  local H="$TMP_ROOT/h-e2e" result
  new_home "$H"
  FM_PROCEVENT_CRON_NOW=$T0 cron "$H" arm digest --schedule '0 * * * *' --prompt 'Post the hourly digest' >/dev/null \
    || fail "arm failed"
  FM_PROCEVENT_CRON_NOW=$((T0 + 3600)) pe "$H" reconcile >/dev/null || true
  wait_for_result "$H" cron-digest || fail "the runner never captured the schedule fire"
  result=$(first_result "$H" cron-digest)
  assert_grep "status: fired" "$result" "the captured result is the fire document"
  assert_grep "prompt: Post the hourly digest" "$result" "the captured result carries the prompt"
  assert_equals fired "$(pe "$H" classify "$result")" "the generic classify routes to the cron adapter"
  wait_for_wake "$H" "procevent cron cron-digest 1" || fail "the fire is published as a durable wake"
  assert_present "$H/state/procevent/cron-digest.source" "a fired schedule stays registered for its next slot"
  cron "$H" retire digest >/dev/null
  pass "the runner captures a fire, publishes a wake, and keeps the schedule armed"
}

fm_test_run \
  test_arm_validation_and_calendar \
  test_private_state_and_concurrent_arm \
  test_large_backlog \
  test_daylight_saving_fold \
  test_arm_retire \
  test_poll_coalesces_and_never_refires \
  test_poll_error_is_terminal \
  test_timezone_change_while_waiting \
  test_sweep_preserves_restorable_schedule \
  test_capture_budget_before_baseline_write \
  test_runner_end_to_end
printf 'all fm-procevent-cron tests passed\n'
