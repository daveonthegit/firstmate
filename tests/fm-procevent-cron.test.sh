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

test_preview_and_validation() {
  local H="$TMP_ROOT/h-preview" out lines
  new_home "$H"
  out=$(FM_PROCEVENT_CRON_NOW=$T0 cron "$H" preview '*/15 * * * *' --count 3) \
    || fail "preview must accept a valid schedule"
  lines=$(printf '%s\n' "$out" | grep -c .)
  assert_equals 3 "$lines" "preview prints the requested number of fire times"
  out=$(cron "$H" preview '@daily' --count 1) || fail "preview must accept a macro"
  assert_contains "$out" "T00:00:00" "@daily fires at local midnight"
  local bad
  for bad in '61 * * * *' '* * *' '0 0 30 2 *' 'every day at noon' '*/0 * * * *' '5-1 * * * *'; do
    if cron "$H" preview "$bad" >/dev/null 2>"$TMP_ROOT/preview.err"; then
      fail "preview must refuse an invalid schedule: $bad"
    fi
    assert_grep "invalid schedule" "$TMP_ROOT/preview.err" "the refusal names the schedule problem: $bad"
  done
  pass "preview lists fire times and refuses invalid or never-firing schedules"
}

test_arm_retire() {
  local H="$TMP_ROOT/h-arm" out
  new_home "$H"
  if cron "$H" arm Bad_Name --schedule '@daily' --prompt x 2>/dev/null; then
    fail "arm must refuse a name that is not lowercase, digits, and dashes"
  fi
  if cron "$H" arm nightly --schedule '@daily' 2>/dev/null; then
    fail "arm must require a prompt"
  fi
  if cron "$H" arm nightly --schedule '@daily' --prompt $'two\nlines' 2>/dev/null; then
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
  if cron "$H" arm nightly --schedule '@hourly' --prompt x 2>"$TMP_ROOT/dup.err"; then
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
  out=$(cron "$H" poll cron-broken --schedule '99 * * * *' --prompt x)
  assert_contains "$out" "status: error" "an invalid registered schedule produces an error result"
  printf '%s\n' "$out" > "$TMP_ROOT/error.result"
  assert_equals error "$(cron "$H" classify "$TMP_ROOT/error.result")" "classify reports error"
  cron "$H" terminal "$TMP_ROOT/error.result" || fail "an error result must end the source"
  printf 'cron: x\nstatus: whatever\n' > "$TMP_ROOT/unknown.result"
  assert_equals unknown "$(cron "$H" classify "$TMP_ROOT/unknown.result")" "an unrecognized status is unknown"
  pass "an error result is classified and terminal"
}

test_runner_end_to_end() {
  local H="$TMP_ROOT/h-e2e" result
  new_home "$H"
  FM_PROCEVENT_CRON_NOW=$T0 cron "$H" arm digest --schedule '@hourly' --prompt 'Post the hourly digest' >/dev/null \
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
  test_preview_and_validation \
  test_arm_retire \
  test_poll_coalesces_and_never_refires \
  test_poll_error_is_terminal \
  test_runner_end_to_end
printf 'all fm-procevent-cron tests passed\n'
