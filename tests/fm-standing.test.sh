#!/usr/bin/env bash
# Behavior tests for bin/fm-standing.sh and its embedding by bin/fm-brief.sh:
# recording entries from the captain's words, whole embedding in ship and scout
# briefs, structural refusals, source rechecking, and live replacement.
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
  git init --quiet "$home/projects/game" || return 1
  printf '%s\n' "$home"
}

record_sample() {  # <home>
  FM_HOME=$1 "$STANDING" approve game --name 'Map kit' --quote 'yes, that map kit is the one' \
    --source data/plan/map.md --source assets/kit >/dev/null \
    || fail "approve failed"
  FM_HOME=$1 "$STANDING" rule game --name 'No built-in terrain' --quote 'never use Smooth Terrain' >/dev/null || fail "rule failed"
}

test_entries_are_written_from_captain_words() {
  local home file out rc
  home=$(new_home write)
  record_sample "$home"
  file="$home/data/projects/game/standing.md"
  assert_grep '## Approved designs and assets' "$file" "approvals section missing"
  assert_grep '## Standing rules' "$file" "rules section missing"
  assert_grep '- captain: "yes, that map kit is the one"' "$file" "approval did not quote the captain"
  assert_grep '- wired: not yet' "$file" "a new approval was not recorded as not yet wired"
  assert_grep "- source: data/plan/map.md @sha256:ec659a901927487182ce5502e2ddb8bec2a6b3535daa058aa0c3f6156b723fa0" \
    "$file" "approval did not record the source digest"
  # The rule lands in the rules section, after the approval.
  [ "$(grep -n '^### No built-in terrain' "$file" | cut -d: -f1)" -gt "$(grep -n '^## Standing rules' "$file" | cut -d: -f1)" ] \
    || fail "rule was not written under Standing rules"

  FM_HOME="$home" "$STANDING" wired game --name 'Map kit' --status 'in game' >/dev/null || fail "wired failed"
  assert_grep '- wired: in game' "$file" "wired did not update the status"
  assert_no_grep '- wired: not yet' "$file" "wired left the old status behind"
  out=$(FM_HOME="$home" "$STANDING" wired game --name 'No built-in terrain' --status 'in game' 2>&1); rc=$?
  expect_code 1 "$rc" "wired accepted a standing rule"

  out=$(FM_HOME="$home" "$STANDING" rule game --name 'Guess' 2>&1); rc=$?
  expect_code 1 "$rc" "a rule without the captain's words must be refused"
  assert_contains "$out" "captain's own words" "missing-quote refusal did not explain itself"
  out=$(FM_HOME="$home" "$STANDING" approve game --name 'Ghost' --quote 'ok' --source missing.png 2>&1); rc=$?
  expect_code 1 "$rc" "an approval citing a missing source must be refused"
  out=$(FM_HOME="$home" "$STANDING" approve game --name 'Map kit' --quote 'ok' --source data/plan/map.md 2>&1); rc=$?
  expect_code 1 "$rc" "a duplicate title must be refused"
  assert_no_grep '### Ghost' "$file" "a refused approval was written"
  pass "fm-standing: entries carry captain quote, source digests, and wired status"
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
    assert_grep '<!-- fm-standing digest=sha256:' "$brief" "$kind brief has no digest marker"
    assert_grep 'Sources used:' "$brief" "$kind brief does not ask for a Sources used line"
    intent=$(fm_brief_task_heading_body "$brief" "## Captain's intent")
    assert_not_contains "$intent" 'fm-standing' "$kind standing section leaked into the captain's intent"
  done
  assert_grep "beside this task's" "$home/data/embed-ship/brief.md" "ship brief did not locate its sources-used file in the receiving home"
  assert_grep 'End your scout report with it.' "$home/data/embed-scout/brief.md" "scout brief did not use the scout report"
  assert_grep 'newer explicit instruction' "$home/data/embed-ship/brief.md" "brief did not restrict overrides to explicit captain instructions"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" embed-other other-proj --mode no-mistakes >/dev/null || fail "scaffold for another project failed"
  assert_no_grep 'Project standing knowledge' "$home/data/embed-other/brief.md" "another project's brief took this project's standing knowledge"
  git init --quiet "$home/outside/game" || fail "could not create the same-named checkout"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" embed-external game --mode local-only --project "$home/outside/game" >/dev/null \
    || fail "scaffold for an external checkout failed"
  assert_no_grep 'Project standing knowledge' "$home/data/embed-external/brief.md" "a same-named external checkout received standing knowledge"
  FM_HOME="$home" FM_SECONDMATE_CHARTER='Supervise.' "$ROOT/bin/fm-brief.sh" embed-mate --secondmate game >/dev/null \
    || fail "secondmate scaffold failed"
  assert_no_grep 'Project standing knowledge' "$home/data/embed-mate/brief.md" "a secondmate charter embedded standing knowledge"
  pass "fm-brief: ship and scout briefs embed the project's standing file whole, outside the captain's intent"
}

test_large_ledgers_and_fenced_examples() {
  local home file out rc before
  home=$(new_home cap)
  record_sample "$home"
  file="$home/data/projects/game/standing.md"

  before=$(cat "$file")
  printf '%s\n' '' '````md' '```' '# a fenced heading' '## Approved designs and assets' \
    '### New approval' '- wired: example' '- source: missing-example' '````' >> "$file"
  FM_HOME="$home" "$STANDING" approve game --name 'New approval' --quote 'approved' --source assets/kit >/dev/null \
    || fail "a fenced example was treated as an existing approval"
  FM_HOME="$home" "$STANDING" wired game --name 'New approval' --status 'in game' >/dev/null \
    || fail "a real approval was not found outside the example"
  assert_grep '- wired: example' "$file" "wired changed a fenced example"
  awk 'BEGIN { for (i = 0; i < 10000; i++) print "Full ledger line." }' >> "$file"
  out=$(FM_HOME="$home" "$STANDING" render game) || fail "a large ledger was refused"
  assert_equals 10000 "$(printf '%s\n' "$out" | grep -cFx 'Full ledger line.')" "render truncated a large ledger"
  assert_not_contains "$out" 'Needs rechecking now' "fenced source examples were treated as real sources"

  printf '%s\n' '# Task' >> "$file"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" cap-heading game --scout 2>&1); rc=$?
  expect_code 1 "$rc" "a level-1 heading in the standing file must stop the scaffold"
  assert_contains "$out" "level-1 heading" "heading refusal did not explain itself"
  printf '%s\n' "$before" '```' > "$file"
  out=$(FM_HOME="$home" "$STANDING" render game 2>&1); rc=$?
  expect_code 1 "$rc" "an unclosed fence must be refused"
  assert_contains "$out" "unclosed code fence" "fence refusal did not explain itself"
  pass "fm-standing: large ledgers render whole and fenced examples stay inert"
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

test_partial_directory_enumeration_fails_closed() {
  local home tools out rc
  home=$(new_home partial)
  record_sample "$home"
  tools=$(fm_fakebin "$home")
  cat > "$tools/find" <<'SH'
#!/usr/bin/env bash
printf './a.txt\0'
exit 1
SH
  chmod +x "$tools/find"
  out=$(PATH="$tools:$PATH" FM_HOME="$home" "$STANDING" approve game --name 'Partial' \
    --quote 'approved' --source assets/kit 2>&1); rc=$?
  expect_code 1 "$rc" "partial enumeration was accepted as a valid digest"
  assert_not_contains "$(cat "$home/data/projects/game/standing.md")" '### Partial' "failed approval was published"
  out=$(PATH="$tools:$PATH" FM_HOME="$home" "$STANDING" render game) || fail "rechecking failed"
  assert_contains "$out" 'this source is missing or unreadable' "partial enumeration appeared unchanged"
  pass "fm-standing: partial directory enumeration cannot certify a kit"
}

test_resend_scope_and_withdrawal() {
  local home tools out rc project='# Bake a Critter' receipt message
  home=$(new_home resend)
  tools=$(fm_fakebin "$home")
  fm_fake_exit0 "$tools" tmux
  FM_HOME="$home" "$STANDING" rule "$project" --name 'No terrain' --quote 'use the map kit' >/dev/null \
    || fail "recording rejected the registry name"
  git init --quiet "$home/projects/$project" || fail "could not register the fixture checkout"
  git init --quiet "$home/elsewhere/$project" || fail "could not create the same-named external checkout"
  fm_write_meta "$home/state/external-ship.meta" kind=ship harness=claude window=sess:fm-external-ship \
    "project=$home/elsewhere/$project"
  fm_write_meta "$home/state/live-ship.meta" kind=ship harness=claude window=sess:fm-live-ship \
    "project=$home/projects/$project"
  fm_write_meta "$home/state/other-ship.meta" kind=ship harness=claude window=sess:fm-other-ship project=/projects/other
  fm_write_secondmate_meta "$home/state/game-mate.meta" "$home/projects/$project"
  out=$(PATH="$tools:$PATH" FM_HOME="$home" "$STANDING" resend "$project" --force other-ship game-mate external-ship 2>&1); rc=$?
  expect_code 1 "$rc" "forced resend accepted a worker outside the project or role"
  assert_absent "$home/state/external-ship.inbox" "a same-named external checkout was sent the ledger"
  assert_absent "$home/state/other-ship.inbox" "a foreign worker was sent the ledger"
  assert_absent "$home/state/game-mate.inbox" "a secondmate was sent the ledger"

  out=$(PATH="$tools:$PATH" FM_HOME="$home" "$STANDING" resend "$project") || fail "resend failed"
  assert_equals 'sent live-ship' "$out" "automatic resend chose the wrong recipients"
  receipt="$home/data/live-ship/standing.delivered"
  message=$(cat "$home/state/live-ship.inbox/001.msg")
  assert_contains "$message" 'use the map kit' "the current directions did not reach the worker"
  assert_contains "$message" "digest=sha256:$(cat "$receipt") " "the receipt did not identify the sent snapshot"
  out=$(PATH="$tools:$PATH" FM_HOME="$home" "$STANDING" resend "$project") || fail "current resend check failed"
  assert_equals 'current live-ship' "$out" "the delivered copy still appeared stale"

  rm "$home/data/projects/$project/standing.md"
  out=$(PATH="$tools:$PATH" FM_HOME="$home" "$STANDING" resend "$project") || fail "withdrawal failed"
  assert_equals 'sent live-ship' "$out" "removing the last entry did not resend"
  message=$(cat "$home/state/live-ship.inbox/002.msg")
  assert_contains "$message" 'There are no standing entries for this project now.' "withdrawal did not replace the set"
  assert_not_contains "$message" 'use the map kit' "withdrawn instructions were resent"
  rm "$receipt"
  out=$(PATH="$tools:$PATH" FM_HOME="$home" "$STANDING" resend "$project" --force live-ship) \
    || fail "forced withdrawal after an unknown delivery failed"
  assert_equals 'sent live-ship' "$out" "a missing receipt prevented a forced withdrawal"
  assert_grep 'There are no standing entries for this project now.' "$home/state/live-ship.inbox/003.msg" \
    "the forced resend did not withdraw the set"
  pass "fm-standing: resend scopes its recipients and delivers withdrawal"
}

test_parallel_writes_preserve_ledger_updates() {
  local home file i pid pids=()
  home=$(new_home parallel)
  record_sample "$home"
  file="$home/data/projects/game/standing.md"
  FM_HOME="$home" "$STANDING" wired game --name 'Map kit' --status 'in game' >/dev/null &
  pids+=("$!")
  for i in 1 2 3 4; do
    FM_HOME="$home" "$STANDING" rule game --name "Rule $i" --quote "Direction $i" >/dev/null &
    pids+=("$!")
    FM_HOME="$home" "$STANDING" approve game --name "Asset $i" --quote "Approval $i" --source data/plan/map.md >/dev/null &
    pids+=("$!")
  done
  for pid in "${pids[@]}"; do
    wait "$pid" || fail "a concurrent ledger update failed"
  done
  assert_grep '- wired: in game' "$file" "a concurrent writer lost the status update"
  for i in 1 2 3 4; do
    assert_grep "### Rule $i" "$file" "a concurrent writer lost rule $i"
    assert_grep "### Asset $i" "$file" "a concurrent writer lost approval $i"
  done
  pass "parallel approvals, rules, and wiring preserve every successful ledger update"
}

fm_test_run \
  test_entries_are_written_from_captain_words \
  test_briefs_embed_the_file_whole \
  test_large_ledgers_and_fenced_examples \
  test_changed_source_needs_rechecking \
  test_partial_directory_enumeration_fails_closed \
  test_resend_scope_and_withdrawal \
  test_parallel_writes_preserve_ledger_updates
