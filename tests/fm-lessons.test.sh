#!/usr/bin/env bash
# Lessons CLI, generated journal, and watcher behavior using isolated homes.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-lessons)
LESSONS_SH="$ROOT/bin/fm-lessons.sh"
DAY=86400
T0=1790000000

new_home() {
  HOME_DIR="$TMP_ROOT/$1"
  mkdir -p "$HOME_DIR/data" "$HOME_DIR/config" "$HOME_DIR/state"
  cat > "$HOME_DIR/.tasks.toml" <<EOF
backend = "markdown"
[markdown]
path = "data/backlog.md"
archive = "data/archived-tasks.md"
done_keep = ${2:-10}
EOF
}

lessons() {
  FM_HOME="$HOME_DIR" "$LESSONS_SH" "$@"
}

backlog() {
  FM_HOME="$HOME_DIR" "$ROOT/bin/fm-tasks-axi.sh" "$@" >/dev/null || fail "fixture backlog command failed: $*"
}

backlog_transition() (
  local action=$1 id=$2
  shift 2
  export FM_HOME="$HOME_DIR"
  . "$ROOT/bin/fm-tasks-axi-lib.sh"
  . "$ROOT/bin/fm-backlog-transition-lib.sh"
  if [ "$action" = dispatch ]; then
    printf '%s\n' 'spawn_gen=s1' > "$HOME_DIR/state/$id.meta"
    fm_backlog_atomic_transition dispatch "$HOME_DIR/state/$id.meta" "$HOME_DIR/data" "$id" "$HOME_DIR/state"
  else
    local -a flags=()
    [ "$action" != retain ] || flags=(--retain)
    [ -f "$HOME_DIR/state/$id.meta" ] || printf '%s\n' 'spawn_gen=s1' > "$HOME_DIR/state/$id.meta"
    fm_backlog_close_marker_write "$HOME_DIR/state" "$id" "$HOME_DIR/data" s1 \
      "${flags[@]+"${flags[@]}"}" "$@" &&
      fm_backlog_atomic_transition "$action" "$HOME_DIR/state/$id.meta" "$HOME_DIR/state/$id.backlog-close" \
        "$HOME_DIR/data" "$id" "$HOME_DIR/state" "$@"
  fi
)

backlog_body() {
  FM_HOME="$HOME_DIR" "$ROOT/bin/fm-tasks-axi.sh" show "$1" --full | sed -n 's/^  body: //p'
}

entry() {
  printf -- '- Went wrong: %s\n  Root cause: %s\n  Prevention: %s\n  Tags: %s\n' "$1" "$2" "$3" "$4"
}

journal() {
  local task=$1
  shift
  mkdir -p "$HOME_DIR/data/$task"
  {
    printf -- '## Outcome\n- shipped\n\n## Lessons\n'
    printf '%s\n' "$@"
    printf '\n## Role: captain vs AI workers\n- **Captain:** set the goal\n'
  } > "$HOME_DIR/data/$task/journal.md"
}

finish() {
  local id=$1
  shift
  backlog add "$id" "Task $id" --kind ship
  backlog start "$id"
  backlog done "$id" "$@"
}

test_check_accepts_only_usable_blocks() {
  local j out tags bad
  new_home check
  j="$HOME_DIR/data/example/journal.md"
  mkdir -p "$(dirname "$j")"
  lessons template > "$j"
  out=$(lessons check "$j" 2>&1)
  expect_code 1 "$?" "unfilled template"
  assert_contains "$out" "entry 1 needs a real Went wrong" "placeholder prose fields are refused"

  journal example '<!-- guidance' '- Went wrong: hidden inside a comment' '-->' \
    '- Went wrong: stale assertion' '  Root cause: wording changed' '  without its test' \
    '  Prevention: run changed tests' '  Tags: stale-test'
  out=$(lessons check "$j")
  expect_code 0 "$?" "filled block"
  assert_equals "ok: 1 lesson entry" "$out" "commented-out content does not count"

  journal example '- none'
  out=$(lessons check "$j")
  expect_code 0 "$?" "documented sentinel"
  assert_equals "ok: none" "$out" "the sole empty sentinel passes"

  for bad in '- None.' '- none, except the deploy' $'- none\n- stray bullet' \
    $'- none\n### Omitted details' \
    $'- none\n- Went wrong: stale\n  Root cause: drift\n  Prevention: test\n  Tags: ci' \
    $'* Went wrong: stale\n  Root cause: drift\n  Prevention: test\n  Tags: ci' \
    $'- What went wrong: stale\n  Root cause: drift\n  Prevention: test\n  Tags: ci' \
    $'- Went wrong: stale\n  Root cause: drift\n  Prevention: test\n  Tag: ci' \
    $'- Went wrong: stale\n  Root cause: drift\n  Prevention: test\n  Tags: ci\n  Tags: lint' \
    '- a legacy free-form bullet' ''; do
    journal example "$bad"
    lessons check "$j" >/dev/null 2>&1
    expect_code 1 "$?" "reject malformed Lessons block"
  done

  {
    printf '%s\n' '## Examples' '````md' '## Lessons' '- none' '```' '## Other' '````'
    printf '%s\n' '## Lessons' '- none'
  } > "$j"
  out=$(lessons check "$j")
  assert_equals "ok: none" "$out" "a fenced example leaves one real Lessons block"
  printf '%s\n' '~~~md' '## Lessons' '- none' '## Outcome' '~~~' > "$j"
  lessons check "$j" >/dev/null 2>&1
  expect_code 1 "$?" "a fenced example cannot supply the Lessons block"

  for tags in '' '!!!' 'ci, lint' 'ci, ci' 'ci, !!!' 'ci, <tag>' 'ci lint' 'ci; lint' 'Lint' 'lint__check' 'lint--check' "$(printf '%049d' 1)"; do
    journal example "$(entry 'ci broke' 'skipped lint' 'run lint' "$tags")"
    out=$(lessons check "$j" 2>&1)
    expect_code 1 "$?" "reject anything other than one canonical tag"
    assert_contains "$out" "needs one lowercase-kebab tag in Tags" "tag validation names the failing field"
  done
  for bad in '## lessons' '## Lessons Learned' '## Outcome'; do
    printf '%s\n- none\n' "$bad" > "$j"
    out=$(lessons check "$j" 2>&1)
    expect_code 1 "$?" "check requires the exact heading"
    assert_contains "$out" "no ## Lessons section" "alternate headings are refused"
  done
  : > "$j"
  lessons check "$j" >/dev/null 2>&1
  expect_code 1 "$?" "zero-byte journal"
  lessons check "$HOME_DIR/data/absent/journal.md" >/dev/null 2>&1
  expect_code 1 "$?" "missing journal"
  pass "check requires the documented, usable Lessons block"
}

test_digest_ranks_separate_canonical_tags() {
  local out id
  new_home digest
  journal a "$(entry 'shellcheck failed in CI' 'no local lint' 'run lint before done' 'lint')"
  journal b "$(entry 'lint failed again' 'skipped lint' 'pre-push lint hook' 'lint')"
  journal c "$(entry 'lint broke the build' 'no hook' 'install the hook' 'lint')" \
    "$(entry 'stale test text' 'wording drift' 'run brief tests' 'stale-test')"
  journal d "$(entry 'stale assertion' 'docs changed alone' 'grep tests' 'stale-test')" \
    "$(entry 'second stale assertion' 'same drift' 'grep tests' 'stale-test')"
  journal e '- an older free-form insight'
  journal f "$(entry 'brief wording unclear' '<why it happened>' 'use examples' 'brief-wording')"
  journal g '- none'
  journal h "$(entry 'shellcheck failed' 'skipped lint' 'install hook' 'lint, stale-test')"
  journal i "$(entry 'shellcheck failed' 'skipped lint' 'install hook' 'lint')" '- none'
  for id in a b c d e f g h i; do finish "$id" --note 'local main'; done

  out=$(lessons digest --new)
  assert_contains "$out" "from 6 lesson entries in 4 journals" "the new digest counts only usable entries and contributing journals"
  assert_contains "$(lessons digest)" "from 6 lesson entries in 4 journals" "the full digest uses the same eligible population"
  assert_contains "$out" "2 new recurring themes (seen in 2+ tasks)" "each recurring canonical tag gets its own digest row"
  assert_contains "$out" "1. lint - 3 tasks, 3 entries" "the most widespread theme ranks first"
  assert_contains "$out" "2. stale-test - 2 tasks, 3 entries" "entry counts break task-count ties"
  assert_contains "$out" "2 incomplete entries skipped" "placeholder and multi-tag entries are excluded"
  assert_not_contains "$out" "h (new)" "an alias list contributes to neither recurrence"
  assert_contains "$out" "prevention: pre-push lint hook" "each source has a proposed prevention"
  assert_not_contains "$out" "brief-wording" "one complete task does not make a recurrence"

  out=$(lessons due)
  assert_equals "due: 2 recurring lesson themes with unreviewed evidence; never reviewed" "$out" \
    "due and digest agree on canonical theme count"
  pass "digest and due share the explicit-tag evidence"
}

test_scan_stays_within_its_home() {
  local out foreign
  new_home containment 1
  foreign="$TMP_ROOT/foreign-home"
  mkdir -p "$foreign/task"
  printf '%s\n' '## Lessons' "$(entry 'private foreign lesson' 'private cause' 'private check' lint)" \
    > "$foreign/task/journal.md"
  journal a "$(entry 'first local lesson' 'skipped lint' 'run lint' lint)"
  journal b "$(entry 'second local lesson' 'skipped lint' 'run lint' lint)"
  mkdir -p "$HOME_DIR/data/file-link"
  ln -s "$foreign/task/journal.md" "$HOME_DIR/data/file-link/journal.md"
  ln -s "$foreign/task" "$HOME_DIR/data/directory-link"
  for id in a b file-link directory-link; do finish "$id" --note 'local main'; done
  mv "$HOME_DIR/data/archived-tasks.md" "$foreign/explicit-archive.md"
  printf 'backend = "markdown"\n[markdown]\narchive = "../foreign-home/explicit-archive.md"\n' > "$HOME_DIR/.tasks.toml"

  out=$(lessons digest --new) || fail "the explicitly configured archive should be readable"
  assert_contains "$out" "lint - 2 tasks, 2 entries" "only local journals count, including those on archived Done rows"
  assert_contains "$out" "second local lesson" "the explicitly configured archive supplies the completed row"
  assert_not_contains "$out" "private foreign lesson" "foreign journal symlinks supply no review evidence"

  mv "$HOME_DIR/data/backlog.md" "$foreign/backlog.md"
  ln -s "$foreign/backlog.md" "$HOME_DIR/data/backlog.md"
  out=$(lessons digest 2>&1)
  expect_code 3 "$?" "reject a foreign live backlog"
  assert_not_contains "$out" "lesson entries in" "a foreign live backlog yields no digest"
  rm "$HOME_DIR/data/backlog.md"
  mv "$foreign/backlog.md" "$HOME_DIR/data/backlog.md"

  mv "$HOME_DIR/.tasks.toml" "$foreign/.tasks.toml"
  ln -s "$foreign/.tasks.toml" "$HOME_DIR/.tasks.toml"
  lessons digest >/dev/null 2>&1
  expect_code 3 "$?" "reject foreign backend configuration before addressing"
  rm "$HOME_DIR/.tasks.toml"
  printf 'backend = "markdown"\n' > "$HOME_DIR/.tasks.toml"
  ln -s "$foreign/explicit-archive.md" "$HOME_DIR/data/done-archive.md"
  lessons digest >/dev/null 2>&1
  expect_code 3 "$?" "reject a foreign default archive"
  pass "the lesson scan rejects foreign evidence and honors an explicitly configured archive"
}

test_only_completed_backlog_outcomes_count() {
  local out id valid invalid body
  new_home completion 1
  for id in archived finished discarded retained inflight queued missing; do
    journal "$id" "$(entry "$id signal" 'missed setup' 'check setup' 'setup')"
  done
  finish archived --note 'local main'
  backlog add discarded 'Discarded attempt' --kind scout
  backlog_transition dispatch discarded || fail "could not dispatch the discarded attempt"
  backlog_transition close discarded --lessons-discarded --note discarded || fail "could not close the discarded attempt"
  assert_contains "$(backlog_body discarded)" discarded "forced scout cleanup keeps its backlog disposition"
  backlog add inflight 'In flight task' --kind ship
  backlog start inflight
  backlog add queued 'Queued task' --kind scout

  out=$(lessons digest --new)
  assert_contains "$out" "0 new recurring themes" "one archived completion plus drafts and a discard is not a recurrence"
  lessons due >/dev/null 2>&1
  expect_code 1 "$?" "draft and discarded journals do not make review due"

  backlog add retained 'Held work, later closed' --kind scout
  backlog_transition dispatch retained || fail "could not dispatch the retained attempt"
  FM_HOME="$HOME_DIR" "$ROOT/bin/fm-captain-hold.sh" hold retained --reason "Keep the discarded work?" \
    >/dev/null || fail "could not hold the retained task"
  printf '%s\n' 'A retained report' > "$HOME_DIR/data/retained/report.md"
  backlog_transition retain retained --lessons-discarded --report data/retained/report.md \
    || fail "could not retire the retained discard"
  printf '%s\n' "Reject the discarded work." > "$HOME_DIR/decision.txt"
  FM_HOME="$HOME_DIR" "$ROOT/bin/fm-captain-hold.sh" answer retained --decision-file "$HOME_DIR/decision.txt" \
    >/dev/null || fail "could not close the retained hold"
  out=$(FM_HOME="$HOME_DIR" "$ROOT/bin/fm-tasks-axi.sh" show retained)
  assert_contains "$out" "state: done" "an attended rejection closes the held task"
  assert_contains "$out" "report:data/retained/report.md" "the retained report survives settlement"

  backlog add approved 'Approved lesson check' --kind ship --body $'Example output:\n\n```text\ndiscarded\n```'
  body=$(backlog_body approved)
  assert_contains "$body" discarded "the task body fixture includes a literal discarded line"
  backlog_transition dispatch approved || fail "could not dispatch the queued task"
  assert_equals "$body" "$(backlog_body approved)" "dispatch from Queued preserves the literal body"
  FM_HOME="$HOME_DIR" "$ROOT/bin/fm-captain-hold.sh" hold approved --reason "Build the proposed check?" \
    >/dev/null || fail "could not hold the implementation task"
  body=$(backlog_body approved)
  backlog_transition retain approved --lessons-discarded || fail "could not retire the first attempt"
  assert_equals "$body" "$(backlog_body approved)" "retaining a discarded attempt preserves the task body"
  printf '%s\n' "Approve the proposed check." > "$HOME_DIR/decision.txt"
  FM_HOME="$HOME_DIR" "$ROOT/bin/fm-captain-hold.sh" answer approved --decision-file "$HOME_DIR/decision.txt" --release \
    >/dev/null || fail "could not release the approved hold"
  out=$(FM_HOME="$HOME_DIR" "$ROOT/bin/fm-tasks-axi.sh" ready)
  assert_contains "$out" "approved" "an attended approval makes implementation ready for dispatch"

  backlog add finished 'Completed task with a disposition note' --kind scout
  backlog_transition dispatch finished || fail "could not dispatch the completed attempt"
  backlog_transition close finished --note discarded || fail "could not close the completed attempt"
  out=$(lessons digest --new)
  assert_contains "$out" "archived (new): archived signal" "archived completion remains discoverable"
  assert_contains "$out" "finished (new): finished signal" "a disposition note alone cannot exclude a completed attempt"
  for id in discarded retained inflight queued missing; do
    assert_not_contains "$out" "$id signal" "ineligible $id evidence remains excluded"
  done
  body=$(backlog_body approved)
  backlog start approved
  backlog_transition dispatch approved || fail "could not redispatch the already started task"
  assert_equals "$body" "$(backlog_body approved)" "dispatch from In flight preserves the literal body"
  journal approved "$(entry 'replacement signal' 'missed setup' 'check setup' 'setup')"
  backlog_transition close approved || fail "could not close the successful replacement"
  assert_equals "$body" "$(backlog_body approved)" "successful completion preserves the literal body"
  out=$(lessons digest --new)
  assert_contains "$out" "approved (new): replacement signal" "a successful redispatch supersedes the old discard"
  assert_not_contains "$out" "retained signal" "a retained discard still excludes its closed attempt"

  read -r valid _ <<< "$(printf '%s\n' "$out" | sed -n 's/^   Review pairs: //p')"
  invalid="setup:inflight:${valid##*:}"
  lessons mark-reviewed "$valid" "$invalid" >/dev/null 2>&1
  expect_code 1 "$?" "a draft cannot be acknowledged alongside completed evidence"
  assert_absent "$HOME_DIR/data/lessons-reviewed.tsv" "invalid acknowledgement writes no ledger"
  pass "only completed backlog outcomes contribute lessons across current and archived records"
}

test_review_ledger_acknowledges_only_displayed_evidence() {
  local out id prior a_pair b_pair c_pair
  new_home ledger
  for id in a b c; do
    journal "$id" "$(entry 'lint failed' 'no hook' 'install hook' 'lint')"
  done
  finish a --note 'local main'
  finish b --note 'local main'
  out=$(FM_LESSONS_NOW=$T0 lessons digest --new)
  read -r a_pair b_pair <<< "$(printf '%s\n' "$out" | sed -n 's/^   Review pairs: //p')"
  assert_equals "lint:a" "${a_pair%:*}" "the digest identifies the first reviewed task"
  assert_equals "lint:b" "${b_pair%:*}" "the digest identifies the second reviewed task"

  finish c --note 'local main'
  printf '%s\t%s\t%s\t%s' "$T0" lint a "${a_pair##*:}" > "$HOME_DIR/data/lessons-reviewed.tsv"
  out=$(FM_LESSONS_NOW=$T0 lessons due)
  expect_code 0 "$?" "an interrupted ledger row does not delay review"
  assert_contains "$out" "never reviewed" "an unterminated row is ignored"
  out=$(FM_LESSONS_NOW=$T0 lessons mark-reviewed "$a_pair" "$b_pair")
  expect_code 0 "$?" "acknowledge the reviewed pair set"
  assert_equals "marked 2 theme-task pairs reviewed across 1 theme" "$out" "only reviewed sources are acknowledged"
  out=$(lessons digest --new)
  assert_contains "$out" "1. lint - 3 tasks, 3 entries, 1 new; last reviewed" "an unseen source still resurfaces"
  c_pair=$(printf '%s\n' "$out" | sed -n 's/^   Review pairs: //p')
  assert_equals "lint:c" "${c_pair%:*}" "only the newly completed source remains to review"
  assert_not_contains "$out" "a (new)" "already reviewed evidence stays reviewed"

  prior=$(cat "$HOME_DIR/data/lessons-reviewed.tsv")
  out=$(FM_LESSONS_NOW=$((T0 + DAY)) lessons mark-reviewed "$a_pair")
  assert_contains "$out" "marked 0 theme-task pairs" "retrying the same pair is a no-op"
  assert_equals "$prior" "$(cat "$HOME_DIR/data/lessons-reviewed.tsv")" "retry never shifts the cadence"

  out=$(FM_LESSONS_NOW=$((T0 + 7 * DAY - 1)) lessons due)
  expect_code 1 "$?" "the cadence waits the full seven days"
  assert_equals "" "$out" "a not-due check is silent"
  out=$(FM_LESSONS_NOW=$((T0 + 7 * DAY)) lessons due)
  expect_code 0 "$?" "unseen evidence is due at the seven-day boundary"
  assert_contains "$out" "due: 1 recurring lesson theme" "the pending evidence is still due"

  FM_LESSONS_NOW=$((T0 + 7 * DAY)) lessons mark-reviewed "$c_pair" >/dev/null || fail "could not acknowledge lint:c"
  out=$(FM_LESSONS_NOW=$((T0 + 30 * DAY)) lessons due)
  expect_code 1 "$?" "all reviewed evidence is quiet even when the date is old"
  assert_equals "" "$out" "no unseen evidence means no due output"
  pass "only explicit acknowledgements change the review date or pending evidence"
}

test_unreadable_ledger_cannot_be_replaced() {
  local ledger out id a_pair b_pair command
  new_home unreadable-ledger
  for id in a b; do
    journal "$id" "$(entry 'lint failed' 'no hook' 'install hook' 'lint')"
    finish "$id" --note 'local main'
  done
  out=$(lessons digest --new)
  read -r a_pair b_pair <<< "$(printf '%s\n' "$out" | sed -n 's/^   Review pairs: //p')"
  FM_LESSONS_NOW=$T0 lessons mark-reviewed "$a_pair" >/dev/null || fail "could not seed prior review history"
  ledger="$HOME_DIR/data/lessons-reviewed.tsv"
  cp "$ledger" "$HOME_DIR/prior-ledger" || fail "could not preserve a copy of the prior ledger"
  chmod 000 "$ledger" || fail "could not make the review ledger unreadable"
  if cat "$ledger" >/dev/null 2>&1; then
    chmod 600 "$ledger"
    pass "skipped unreadable-ledger case because this user can read mode 000 files"
    return
  fi

  for command in digest digest-new due mark-reviewed; do
    case "$command" in
      digest-new) out=$(lessons digest --new 2>&1) ;;
      mark-reviewed) out=$(lessons mark-reviewed "$b_pair" 2>&1) ;;
      *) out=$(lessons "$command" 2>&1) ;;
    esac
    expect_code 3 "$?" "$command fails when prior review history cannot be read"
    assert_contains "$out" "cannot read review ledger" "$command explains the ledger read failure"
  done
  chmod 600 "$ledger" || fail "could not restore review ledger permissions"
  cmp -s "$ledger" "$HOME_DIR/prior-ledger" || fail "the unreadable review ledger was replaced"
  pass "an unreadable review ledger remains intact and fails review commands"
}

test_reused_task_id_has_new_review_evidence() {
  local old_a b_pair out new_a lint_entry manual_tokens
  new_home reuse 1
  lint_entry=$(entry 'lint failed' 'no hook' 'install hook' 'lint')
  journal a "$lint_entry" "$(entry 'late release' 'missed review' 'review release notes' 'release')"
  journal _manual "$(entry 'lint failed' 'missed check' 'run lint' 'lint')"
  journal -manual "$(entry 'lint failed' 'missed check' 'run lint' 'lint')"
  journal b "$(entry 'lint failed' 'CI missed lint' 'require lint' 'lint')"
  finish a --note 'local main'
  finish b --note 'local main'
  out=$(lessons digest --new)
  read -r old_a b_pair <<< "$(printf '%s\n' "$out" | sed -n 's/^   Review pairs: //p')"
  FM_LESSONS_NOW=$T0 lessons mark-reviewed "$old_a" "$b_pair" >/dev/null || fail "initial review failed"

  printf '\nNew narrative outside the Lessons block.\n' >> "$HOME_DIR/data/a/journal.md"
  out=$(lessons digest --new)
  assert_contains "$out" "0 new recurring themes" "changing journal narrative preserves review identity"

  journal a "$(entry 'late release' 'missed test' 'run release smoke test' 'release')" "$lint_entry"
  out=$(lessons digest --new)
  assert_contains "$out" "0 new recurring themes" "editing and moving another theme preserves lint review identity"

  printf '%s\n' 'spawn_gen=replacement' > "$HOME_DIR/state/a.meta"
  out=$(lessons digest)
  assert_contains "$out" "0 recurring themes" "a running manual replacement cannot join the archived completion"
  rm "$HOME_DIR/state/a.meta"
  finish a --note 'local main'
  out=$(lessons digest --new)
  assert_contains "$out" "1 new recurring theme" "same-day reuse with identical lint evidence returns to review"
  new_a=$(printf '%s\n' "$out" | sed -n 's/^   Review pairs: //p')
  assert_equals "lint:a" "${new_a%:*}" "only the reused task needs review"
  [ "$new_a" != "$old_a" ] || fail "replacement attempt reused its old review token"
  lessons mark-reviewed "$old_a" >/dev/null 2>&1
  expect_code 1 "$?" "old review token cannot acknowledge replacement content"
  out=$(FM_LESSONS_NOW=$((T0 + 7 * DAY)) lessons due)
  assert_contains "$out" "due: 1 recurring lesson theme" "replacement evidence remains due"
  lessons mark-reviewed "$new_a" >/dev/null || fail "replacement evidence could not be acknowledged"
  journal a "$(entry 'lint failed' 'the hook ran from the wrong directory' 'install hook' 'lint')"
  out=$(lessons digest --new)
  assert_contains "$out" "root cause: the hook ran from the wrong directory" "the digest shows the evidence that reopened review"

  printf '%s\n' '## Archived 2026-01-01' '- [x] _manual - Manual task (kind: ship) (done 2026-01-01)' \
    >> "$HOME_DIR/data/archived-tasks.md"
  printf '%s\n' '- [x] -manual - Another manual task (kind: ship) (done 2026-01-01)' >> "$HOME_DIR/data/backlog.md"
  out=$(lessons digest --new)
  manual_tokens=$(printf '%s\n' "$out" | awk '/^   Review pairs:/ { for (i = 3; i <= NF; i++) if ($i ~ /^lint:[_-]manual:/) print $i }')
  assert_equals 2 "$(printf '%s\n' "$manual_tokens" | awk 'NF { count++ } END { print count + 0 }')" \
    "both live and archived manual task ids produce review tokens"
  while IFS= read -r new_a; do
    lessons mark-reviewed "$new_a" >/dev/null || fail "manual task id could not be acknowledged"
  done <<< "$manual_tokens"
  pass "review tokens identify a completed attempt and usable evidence for its theme"
}

test_empty_home_and_usage() {
  local out
  HOME_DIR="$TMP_ROOT/no-data"
  mkdir -p "$HOME_DIR"
  out=$(lessons digest)
  expect_code 0 "$?" "digest with no data directory"
  assert_contains "$out" "0 recurring themes" "an empty home has no themes"
  lessons due >/dev/null 2>&1
  expect_code 1 "$?" "an empty home is never due"

  lessons digest --min 2 >/dev/null 2>&1; expect_code 2 "$?" "removed recurrence override"
  lessons due --days 7 >/dev/null 2>&1; expect_code 2 "$?" "removed cadence override"
  lessons help >/dev/null 2>&1; expect_code 2 "$?" "bare help is not a command"
  lessons -h >/dev/null 2>&1; expect_code 0 "$?" "short help flag"
  lessons --help >/dev/null 2>&1; expect_code 0 "$?" "long help flag"
  lessons mark-reviewed >/dev/null 2>&1; expect_code 2 "$?" "review requires explicit pairs"
  lessons mark-reviewed lint:a >/dev/null 2>&1; expect_code 2 "$?" "bare task IDs cannot acknowledge evidence"
  lessons check >/dev/null 2>&1; expect_code 2 "$?" "check without a file"
  assert_absent "$HOME_DIR/data/lessons-reviewed.tsv" "rejected acknowledgements create no ledger"
  pass "an empty home stays quiet and unsupported inputs fail"
}

test_vault_template_embeds_a_fillable_lessons_block() {
  local j out vault_tpl
  new_home vault
  j="$HOME_DIR/data/vault/journal.md"
  mkdir -p "$(dirname "$j")"
  vault_tpl=$(FM_HOME="$HOME_DIR" "$ROOT/bin/fm-vault.sh" template) || fail "vault template failed"
  assert_contains "$vault_tpl" "## Role: captain vs AI workers" "the vault keeps the sections after Lessons"
  printf '%s\n' "$vault_tpl" | sed \
    -e 's/^\(- Went wrong: \)<[^>]*>$/\1Lint failed before review/' \
    -e 's/^\(  Root cause: \)<[^>]*>$/\1CI alone ran lint/' \
    -e 's/^\(  Prevention: \)<[^>]*>$/\1Run lint before review/' \
    -e 's/^\(  Tags: \)<[^>]*>$/\1lint/' > "$j"
  out=$(lessons check "$j")
  expect_code 0 "$?" "vault template filled using the published Lessons fields"
  assert_equals "ok: 1 lesson entry" "$out" "the generated vault journal supplies one usable entry"
  pass "the vault template includes a fillable, checkable Lessons block"
}

test_vault_classifies_work_narrative() {
  local j out note
  new_home vault-export
  mkdir -p "$HOME_DIR/vault" "$HOME_DIR/data/example"
  printf '%s\n' "$HOME_DIR/vault" > "$HOME_DIR/config/obsidian-vault"
  j="$HOME_DIR/data/example/journal.md"
  printf '%s\n' '## Lessons' '- none' > "$j"
  out=$(FM_HOME="$HOME_DIR" FM_VAULT_TODAY=2026-10-02 "$ROOT/bin/fm-vault.sh" journal example) \
    || fail "could not export a lessons-only journal"
  note="$HOME_DIR/vault/${out##* -> }"
  assert_grep 'narrative: missing' "$note" "a lessons-only journal supplies no work narrative"
  assert_grep '## Lessons' "$note" "the generated note keeps the lessons"

  printf '%s\n' '## Outcome' 'Shipped widget export.' '## Lessons' '- <one or two reusable lessons>' > "$j"
  FM_HOME="$HOME_DIR" FM_VAULT_TODAY=2026-10-02 "$ROOT/bin/fm-vault.sh" journal example >/dev/null \
    || fail "could not export a legacy narrative draft"
  assert_grep 'narrative: incomplete' "$note" "an old draft placeholder still marks the narrative incomplete"

  printf '%s\n' '## Outcome' 'Shipped widget export.' '## Lessons' '- none' > "$j"
  FM_HOME="$HOME_DIR" FM_VAULT_TODAY=2026-10-02 "$ROOT/bin/fm-vault.sh" journal example >/dev/null \
    || fail "could not export a filled narrative"
  assert_grep 'narrative: captured' "$note" "a filled narrative is captured alongside the Lessons block"
  pass "vault exports distinguish lesson-only journals, drafts, and captured narratives"
}

test_lessons_wake_preserves_fleet_heartbeat() {
  local state out pid posture now expected sig sequence generation i j out_pairs a_pair b_pair
  for posture in quiet attended away failure; do
    new_home "wake-$posture"
    make_case "wake-$posture" >/dev/null
    state="$HOME_DIR/state"
    out="$HOME_DIR/watch.out"
    journal a "$(entry 'lint failed' 'no hook' 'install hook' 'lint')"
    journal b "$(entry 'lint failed' 'no hook' 'install hook' 'lint')"
    finish a --note 'local main'
    finish b --note 'local main'
    now=$T0
    expected='check: lessons due: 1 recurring lesson theme with unreviewed evidence; never reviewed'
    case "$posture" in
      away) date +%s > "$state/.afk" ;;
      attended|failure)
        printf 'working: setup\nneeds-decision: pick A or B\nworking: tidying the branch\n' > "$state/miss.status"
        sig=$(seen_sig "$state/miss.status")
        printf '%s' "$sig" > "$state/.seen-miss_status"
        ;;
    esac
    if [ "$posture" = failure ]; then
      now=invalid
      expected='check: lessons scan failed (exit 3)'
    fi
    if [ "$posture" = quiet ]; then printf '40\n' > "$state/.wake-queue.seq"; fi
    printf '3\n' > "$state/.heartbeat-streak"
    touch "$state/.last-heartbeat"
    set_mtime "$(( $(date +%s) - 30 ))" "$state/.last-heartbeat"
    PATH="$HOME_DIR/fakebin:$PATH" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$state" FM_BACKEND=tmux \
      FM_LESSONS_NOW="$now" FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=1 "$WATCH" > "$out" &
    pid=$!
    wait_for_exit "$pid" 100 || fail "$posture watcher did not surface a due lessons review"
    case "$posture" in
      attended|failure)
        assert_equals heartbeat "$(cat "$out")" "$posture watcher gives fleet review its own heartbeat trigger"
        assert_equals "$expected" "$(awk -F '\t' '$3 == "check" && $4 ~ /^lessons:/ { print $5 }' "$state/.wake-queue")" \
          "$posture heartbeat wake carries the actionable lessons reason"
        ;;
      *) assert_equals "$expected" "$(cat "$out")" "$posture watcher preserves the actionable lessons reason" ;;
    esac
    awk -F '\t' '$3 == "check" && $4 ~ /^lessons:/ { found=1 } END { exit !found }' \
      "$state/.wake-queue" || fail "$posture watcher did not enqueue the lessons check"
    if [ "$posture" != quiet ]; then
      awk -F '\t' '$3 == "heartbeat" && $4 == "heartbeat" { found=1 } END { exit !found }' \
        "$state/.wake-queue" || fail "$posture watcher lost the eligible heartbeat"
    fi
    assert_equals 0 "$(cat "$state/.heartbeat-streak")" "$posture watcher resets idle backoff for actionable evidence"
    case "$posture" in
      attended|failure)
        ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge the $posture heartbeat wake"
        rm -f "$state/miss.status" "$state/.seen-miss_status"
        set_mtime "$(( $(date +%s) - 30 ))" "$state/.last-heartbeat"
        PATH="$HOME_DIR/fakebin:$PATH" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$state" FM_BACKEND=tmux \
          FM_LESSONS_NOW="$now" FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=1 "$WATCH" > "$out" &
        pid=$!
        i=0
        while [ "$(cat "$state/.heartbeat-streak" 2>/dev/null || echo 0)" -lt 1 ] && [ "$i" -lt 100 ]; do
          is_live_non_zombie "$pid" || break
          sleep 0.1
          i=$((i + 1))
        done
        is_live_non_zombie "$pid" || fail "$posture lessons carried by a heartbeat woke Firstmate again: $(cat "$out")"
        ! awk -F '\t' '$3 == "check" && $4 ~ /^lessons:/ { found=1 } END { exit !found }' "$state/.wake-queue" 2>/dev/null \
          || fail "$posture lessons carried by a heartbeat were queued again at the next heartbeat"
        reap "$pid"
        ;;
    esac
    if [ "$posture" = quiet ]; then
      FM_HOME="$HOME_DIR" "$ROOT/bin/fm-wake-drain.sh" > /dev/null 2> "$HOME_DIR/drain.err" \
        || fail "could not drain the first lesson wake"
      sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation .*$/\1/p' "$HOME_DIR/drain.err")
      generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$HOME_DIR/drain.err")
      assert_equals 41 "$sequence" "draining presents the first lesson wake for acknowledgement"
      FM_HOME="$HOME_DIR" "$ROOT/bin/fm-wake-drain.sh" --ack-through "$sequence" --recovery-generation "$generation" \
        >/dev/null || fail "could not acknowledge the first lesson wake"
      [ ! -s "$state/.wake-queue" ] || fail "the acknowledged queue is not empty"
      set_mtime "$(( $(date +%s) - 30 ))" "$state/.last-heartbeat"
      PATH="$HOME_DIR/fakebin:$PATH" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$state" FM_BACKEND=tmux \
        FM_LESSONS_NOW="$now" FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=1 "$WATCH" > "$out" &
      pid=$!
      i=0
      while [ "$(cat "$state/.heartbeat-streak" 2>/dev/null || echo 0)" -lt 2 ] && [ "$i" -lt 100 ]; do
        is_live_non_zombie "$pid" || break
        sleep 0.1
        i=$((i + 1))
      done
      is_live_non_zombie "$pid" || fail "a persisting due review woke Firstmate again: $(cat "$out")"
      [ "$(cat "$state/.heartbeat-streak")" -ge 2 ] || fail "idle backoff did not grow while the review stayed due"
      [ ! -s "$out" ] || fail "a persisting due review surfaced again: $(cat "$out")"
      ! awk -F '\t' '$3 == "check" && $4 ~ /^lessons:/ { found=1 } END { exit !found }' "$state/.wake-queue" 2>/dev/null \
        || fail "a persisting due review queued another lesson wake"

      mkdir "$HOME_DIR/data/lessons-reviewed.tsv"
      wait_for_exit "$pid" 300 || fail "a new scan failure did not surface while a review was deferred"
      assert_equals 'check: lessons scan failed (exit 3)' "$(cat "$out")" "a scan failure surfaces once"
      ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge the scan failure wake"
      rmdir "$HOME_DIR/data/lessons-reviewed.tsv"
      set_mtime "$(( $(date +%s) - 30 ))" "$state/.last-heartbeat"
      PATH="$HOME_DIR/fakebin:$PATH" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$state" FM_BACKEND=tmux \
        FM_LESSONS_NOW="$now" FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=1 "$WATCH" > "$out" &
      pid=$!
      for i in 1 2; do
        j=0
        while [ "$(cat "$state/.heartbeat-streak" 2>/dev/null || echo 0)" -lt "$i" ] && [ "$j" -lt 100 ]; do
          is_live_non_zombie "$pid" || break
          sleep 0.1
          j=$((j + 1))
        done
        is_live_non_zombie "$pid" || fail "an alternating lessons condition surfaced twice within 24 hours: $(cat "$out")"
        [ "$i" = 2 ] || mkdir "$HOME_DIR/data/lessons-reviewed.tsv"
      done
      rmdir "$HOME_DIR/data/lessons-reviewed.tsv"
      [ ! -s "$out" ] || fail "an alternating lessons condition surfaced again: $(cat "$out")"

      printf 'lessons:review-due\t%s\n' "$(( $(date +%s) - DAY - 60 ))" > "$state/.seen-lessons-wake"
      wait_for_exit "$pid" 300 || fail "a review still due after 24 hours was not raised again"
      assert_equals "$expected" "$(cat "$out")" "a review still due after 24 hours is raised again"
      ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge the repeated lesson wake"
      set_mtime "$(( $(date +%s) - 30 ))" "$state/.last-heartbeat"
      PATH="$HOME_DIR/fakebin:$PATH" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$state" FM_BACKEND=tmux \
        FM_LESSONS_NOW="$now" FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=1 "$WATCH" > "$out" &
      pid=$!

      out_pairs=$(FM_LESSONS_NOW=$T0 lessons digest --new | sed -n 's/^   Review pairs: //p')
      read -r a_pair b_pair <<< "$out_pairs"
      FM_LESSONS_NOW=$((T0 - 7 * DAY)) lessons mark-reviewed "$a_pair" "$b_pair" >/dev/null \
        || fail "could not acknowledge the first episode"
      i=0
      while [ -e "$state/.seen-lessons-wake" ] && [ "$i" -lt 100 ]; do
        sleep 0.1
        i=$((i + 1))
      done
      assert_absent "$state/.seen-lessons-wake" "a cleared review ends the lesson wake episode"
      journal c "$(entry 'fixture drifted' 'no refresh' 'regenerate fixtures' 'fixtures')"
      journal d "$(entry 'fixture drifted' 'no refresh' 'regenerate fixtures' 'fixtures')"
      finish c --note 'local main'
      finish d --note 'local main'
      wait_for_exit "$pid" 300 || fail "a recurring review in a new episode did not surface"
      assert_contains "$(cat "$out")" "check: lessons due: 1 recurring lesson theme with unreviewed evidence; last review" \
        "a new lesson episode surfaces again"
    fi
  done
  pass "due lessons and scan errors surface alongside eligible heartbeat wakes"
}

test_check_accepts_only_usable_blocks
test_empty_home_and_usage
test_vault_template_embeds_a_fillable_lessons_block
test_vault_classifies_work_narrative
if command -v tasks-axi >/dev/null 2>&1; then
  test_digest_ranks_separate_canonical_tags
  test_scan_stays_within_its_home
  test_only_completed_backlog_outcomes_count
  test_review_ledger_acknowledges_only_displayed_evidence
  test_unreadable_ledger_cannot_be_replaced
  test_reused_task_id_has_new_review_evidence
  test_lessons_wake_preserves_fleet_heartbeat
else
  printf '%s\n' 'ok - skipped backlog and watcher cases (tasks-axi is not installed)'
fi
