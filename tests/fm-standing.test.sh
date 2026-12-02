#!/usr/bin/env bash
# Behavior tests for bin/fm-standing.sh and its embedding by bin/fm-brief.sh:
# recording entries from the captain's words, whole embedding in ship and scout
# briefs, the size cap and structure refusals, the "needs rechecking" flag for
# a changed source, and stale-copy detection for live tasks.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-brief-heading-lib.sh
. "$ROOT/bin/fm-brief-heading-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-standing)
STANDING="$ROOT/bin/fm-standing.sh"

# new_home <name>: a home with one approved asset file and one plan file.
new_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/data/plan" "$home/assets/kit" "$home/state" "$home/config"
  printf 'Islands are Blender meshes; no built-in terrain.\n' > "$home/data/plan/map.md"
  printf 'tile-a\n' > "$home/assets/kit/a.txt"
  printf '%s\n' "$home"
}

record_sample() {  # <home>
  FM_HOME=$1 "$STANDING" approve game --name 'Map kit' --quote 'yes, that map kit is the one' \
    --source data/plan/map.md --source assets/kit --date 2026-11-28 >/dev/null \
    || fail "approve failed"
  FM_HOME=$1 "$STANDING" rule game --name 'No built-in terrain' --quote 'never use Smooth Terrain' \
    --date 2026-11-29 >/dev/null || fail "rule failed"
}

test_entries_are_written_from_captain_words() {
  local home file out rc
  home=$(new_home write)
  record_sample "$home"
  file=$(FM_HOME="$home" "$STANDING" path game)
  assert_equals "$home/data/projects/game/standing.md" "$file" "path did not name the home-local standing file"
  assert_grep '## Approved designs and assets' "$file" "approvals section missing"
  assert_grep '## Standing rules' "$file" "rules section missing"
  assert_grep '- captain: "yes, that map kit is the one"' "$file" "approval did not quote the captain"
  assert_grep '- date: 2026-11-28' "$file" "approval did not carry its date"
  assert_grep '- wired: not yet' "$file" "a new approval was not recorded as not yet wired"
  assert_grep "- source: data/plan/map.md @sha256:$(FM_HOME="$home" "$STANDING" digest data/plan/map.md | sed 's/^sha256://')" \
    "$file" "approval did not record the source digest"
  # The rule lands in the rules section, after the approval.
  [ "$(grep -n '^### No built-in terrain' "$file" | cut -d: -f1)" -gt "$(grep -n '^## Standing rules' "$file" | cut -d: -f1)" ] \
    || fail "rule was not written under Standing rules"

  FM_HOME="$home" "$STANDING" wired game --name 'Map kit' --status 'in game' >/dev/null || fail "wired failed"
  assert_grep '- wired: in game' "$file" "wired did not update the status"
  assert_no_grep '- wired: not yet' "$file" "wired left the old status behind"

  out=$(FM_HOME="$home" "$STANDING" rule game --name 'Guess' 2>&1); rc=$?
  expect_code 1 "$rc" "a rule without the captain's words must be refused"
  assert_contains "$out" "captain's own words" "missing-quote refusal did not explain itself"
  out=$(FM_HOME="$home" "$STANDING" approve game --name 'Ghost' --quote 'ok' --source missing.png 2>&1); rc=$?
  expect_code 1 "$rc" "an approval citing a missing source must be refused"
  out=$(FM_HOME="$home" "$STANDING" approve game --name 'Map kit' --quote 'ok' --source data/plan/map.md 2>&1); rc=$?
  expect_code 1 "$rc" "a duplicate title must be refused"
  assert_no_grep '### Ghost' "$file" "a refused approval was written"
  pass "fm-standing: entries carry date, captain quote, source digests, and wired status"
}

test_briefs_embed_the_file_whole() {
  local home file brief kind intent
  home=$(new_home embed)
  record_sample "$home"
  file="$home/data/projects/game/standing.md"
  for kind in ship scout; do
    if [ "$kind" = ship ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "embed-$kind" game --mode no-mistakes >/dev/null || fail "ship scaffold failed"
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "embed-$kind" game --scout >/dev/null || fail "scout scaffold failed"
    fi
    brief="$home/data/embed-$kind/brief.md"
    assert_equals "$(cat "$file")" \
      "$(sed -n '/^<!-- fm-standing:begin -->$/,/^<!-- fm-standing:end -->$/p' "$brief" | sed '1d;$d')" \
      "$kind brief did not carry the standing file whole"
    fm_brief_heading_present "$brief" '# Project standing knowledge' || fail "$kind brief has no standing section"
    assert_grep '<!-- fm-standing project=game digest=sha256:' "$brief" "$kind brief has no digest marker"
    assert_grep 'Sources used:' "$brief" "$kind brief does not ask for a Sources used line"
    intent=$(fm_brief_task_heading_body "$brief" "## Captain's intent")
    assert_not_contains "$intent" 'fm-standing' "$kind standing section leaked into the captain's intent"
  done
  assert_grep "$home/data/embed-ship/sources-used.md" "$home/data/embed-ship/brief.md" "ship brief did not name its sources-used file"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" embed-other other-proj --mode no-mistakes >/dev/null || fail "scaffold for another project failed"
  assert_no_grep 'Project standing knowledge' "$home/data/embed-other/brief.md" "another project's brief took this project's standing knowledge"
  FM_HOME="$home" FM_SECONDMATE_CHARTER='Supervise.' "$ROOT/bin/fm-brief.sh" embed-mate --secondmate game >/dev/null \
    || fail "secondmate scaffold failed"
  assert_no_grep 'Project standing knowledge' "$home/data/embed-mate/brief.md" "a secondmate charter embedded standing knowledge"
  pass "fm-brief: ship and scout briefs embed the project's standing file whole, outside the captain's intent"
}

test_size_cap_and_structure_stop_the_scaffold() {
  local home file out rc before
  home=$(new_home cap)
  record_sample "$home"
  file="$home/data/projects/game/standing.md"

  out=$(FM_STANDING_MAX_BYTES=64 FM_HOME="$home" "$ROOT/bin/fm-brief.sh" cap-ship game --mode no-mistakes 2>&1); rc=$?
  expect_code 1 "$rc" "a standing file over the cap must stop the scaffold"
  assert_contains "$out" "over the 64-byte cap" "size-cap refusal did not explain itself"
  assert_absent "$home/data/cap-ship" "a refused scaffold left a partial brief behind"

  before=$(cat "$file")
  out=$(FM_STANDING_MAX_BYTES=$(wc -c < "$file" | tr -d ' ') FM_HOME="$home" "$STANDING" rule game --name 'One more' --quote 'and this' 2>&1); rc=$?
  expect_code 1 "$rc" "a write that would pass the cap must be refused"
  assert_equals "$before" "$(cat "$file")" "a refused write changed the file"

  printf '%s\n' '' '```sh' '# a shell comment, not a heading' '```' >> "$file"
  FM_HOME="$home" "$STANDING" render game >/dev/null || fail "a fenced comment line was refused as a heading"
  printf '%s\n' '# Task' >> "$file"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" cap-heading game --scout 2>&1); rc=$?
  expect_code 1 "$rc" "a level-1 heading in the standing file must stop the scaffold"
  assert_contains "$out" "level-1 heading" "heading refusal did not explain itself"
  printf '%s\n' "$before" '```' > "$file"
  out=$(FM_HOME="$home" "$STANDING" render game 2>&1); rc=$?
  expect_code 1 "$rc" "an unclosed fence must be refused"
  assert_contains "$out" "unclosed code fence" "fence refusal did not explain itself"
  pass "fm-standing: the size cap and structure rules refuse instead of truncating"
}

test_changed_source_needs_rechecking() {
  local home file out
  home=$(new_home recheck)
  record_sample "$home"
  file="$home/data/projects/game/standing.md"
  out=$(FM_HOME="$home" "$STANDING" render game)
  assert_not_contains "$out" 'needs rechecking**:' "an unchanged source was flagged"
  assert_not_contains "$out" 'Needs rechecking now' "an unchanged file listed entries to recheck"

  printf 'tile-b\n' > "$home/assets/kit/b.txt"
  out=$(FM_HOME="$home" "$STANDING" render game)
  assert_contains "$out" 'assets/kit @sha256:' "rendered file lost the directory source"
  assert_contains "$out" 'this source changed after it was recorded' "a changed directory source was not flagged"
  assert_contains "$out" 'Needs rechecking now: Map kit.' "the changed entry was not listed for rechecking"
  [ "$(printf '%s\n' "$out" | grep -c 'needs rechecking\*\*:')" = 1 ] || fail "the unchanged sibling source was flagged too"

  rm "$home/data/plan/map.md"
  out=$(FM_HOME="$home" "$STANDING" render game)
  assert_contains "$out" 'this source is missing' "a vanished source was not flagged"
  printf '%s\n' '' '### Hand entry' '- captain: "keep it"' '- source: data/plan/other.md' >> "$file"
  out=$(FM_HOME="$home" "$STANDING" render game)
  assert_contains "$out" 'no digest was recorded for this source' "a source without a digest was not flagged"
  assert_contains "$out" 'Needs rechecking now: Map kit; Hand entry.' "flagged titles were not listed once each"
  pass "fm-standing: a source that changed, vanished, or has no digest needs rechecking"
}

test_live_tasks_holding_an_older_copy_are_detected() {
  local home out rc
  home=$(new_home check)
  record_sample "$home"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" live-ship game --mode no-mistakes >/dev/null || fail "ship scaffold failed"
  fm_write_meta "$home/state/live-ship.meta" kind=ship "project=$TMP_ROOT/projects/game"
  fm_write_meta "$home/state/other-ship.meta" kind=ship "project=$TMP_ROOT/projects/other"
  fm_write_secondmate_meta "$home/state/game-mate.meta" "$home/game"

  out=$(FM_HOME="$home" "$STANDING" check game)
  assert_equals 'current live-ship' "$out" "a freshly briefed task was not current"

  # A worker-host task's brief is re-rendered on that host without the
  # section, so its local brief marker never counts as delivered.
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" host-ship game --mode no-mistakes >/dev/null || fail "host ship scaffold failed"
  fm_write_meta "$home/state/host-ship.meta" kind=ship remote_project=game remote_backend=tmux
  out=$(FM_HOME="$home" "$STANDING" check game)
  assert_equals $'stale host-ship\ncurrent live-ship' "$out" "a worker-host task counted its local brief marker as delivered"
  rm "$home/state/host-ship.meta"

  out=$(FM_HOME="$home" "$STANDING" rule game --name 'Second rule' --quote 'test it on device')
  assert_contains "$out" 'live tasks holding an older copy: live-ship' "a write did not name the stale live task"
  out=$(FM_HOME="$home" "$STANDING" check game)
  assert_equals 'stale live-ship' "$out" "a changed file did not mark the live task stale"
  printf 'tile-c\n' >> "$home/assets/kit/a.txt"
  printf '%s\n' "$(FM_HOME="$home" "$STANDING" render game | sed -n 's/.*digest=sha256:\([0-9a-f]*\) -->$/\1/p')" \
    > "$home/data/live-ship/standing.delivered"
  out=$(FM_HOME="$home" "$STANDING" check game)
  assert_equals 'current live-ship' "$out" "a recorded delivery of the current copy was not honored"

  # The task has no endpoint, so the steer fails and nothing is recorded.
  rm "$home/data/live-ship/standing.delivered"
  out=$(FM_HOME="$home" "$STANDING" resend game 2>/dev/null); rc=$?
  expect_code 1 "$rc" "a failed resend must exit nonzero"
  assert_equals 'failed live-ship' "$out" "a failed resend was not reported"
  assert_absent "$home/data/live-ship/standing.delivered" "a failed resend recorded a delivery"
  pass "fm-standing: check and resend find live tasks holding an older copy"
}

fm_test_run \
  test_entries_are_written_from_captain_words \
  test_briefs_embed_the_file_whole \
  test_size_cap_and_structure_stop_the_scaffold \
  test_changed_source_needs_rechecking \
  test_live_tasks_holding_an_older_copy_are_detected
