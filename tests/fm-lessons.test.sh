#!/usr/bin/env bash
# Behavior tests for bin/fm-lessons.sh: the lessons loop's Lessons-block check,
# deterministic theme clustering, tag vocabulary, and review ledger.
# Every case runs against a temp firstmate home; nothing here reads or writes a
# real home.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-lessons)
LESSONS_SH="$ROOT/bin/fm-lessons.sh"
DAY=86400
T0=1790000000

# new_home <name>: fresh home; sets HOME_DIR.
new_home() {
  HOME_DIR="$TMP_ROOT/$1"
  mkdir -p "$HOME_DIR/data"
}

lessons() {
  FM_HOME="$HOME_DIR" "$LESSONS_SH" "$@"
}

# entry <went> <cause> <prevention> <tags>: one structured Lessons entry.
entry() {
  printf -- '- Went wrong: %s\n  Root cause: %s\n  Prevention: %s\n  Tags: %s\n' "$1" "$2" "$3" "$4"
}

# journal <task> [body...]: write data/<task>/journal.md with a Lessons
# section holding the given lines.
journal() {
  local task=$1
  shift
  mkdir -p "$HOME_DIR/data/$task"
  {
    printf -- '---\ntitle: %s\n---\n\n## Outcome\n- shipped\n\n## Lessons\n' "$task"
    printf '%s\n' "$@"
    printf '\n## Role: captain vs AI workers\n- **Captain:** set the goal\n'
  } > "$HOME_DIR/data/$task/journal.md"
}

test_check_accepts_filled_and_none_blocks_only() {
  local out rc j
  new_home check
  j="$HOME_DIR/data/t-template/journal.md"
  mkdir -p "$(dirname "$j")"
  lessons template > "$j"
  out=$(lessons check "$j" 2>&1); rc=$?
  expect_code 1 "$rc" "check on the unfilled template"
  assert_contains "$out" "entry 1 needs a real Went wrong" "the unfilled template is named as a placeholder entry"

  journal t-filled \
    '<!-- guidance' '- Went wrong: hidden inside a comment' '-->' \
    '- **Went wrong:** a stale assertion cost a fix round' \
    '  **Root cause:** wording changed' \
    '  without its test' \
    '  **Prevention:** grep tests for changed wording' \
    '  **Tags:** stale-test'
  out=$(lessons check "$HOME_DIR/data/t-filled/journal.md" 2>&1); rc=$?
  expect_code 0 "$rc" "check on a filled bold-key block"
  assert_equals "ok: 1 lesson entry" "$out" "a commented-out entry is ignored and the filled one counted"

  journal t-none '- None.'
  out=$(lessons check "$HOME_DIR/data/t-none/journal.md" 2>&1); rc=$?
  expect_code 0 "$rc" "check on a none block"
  assert_equals "ok: none" "$out" "a none block passes"

  journal t-untagged "$(entry 'ci broke' 'skipped lint' 'run lint' '')"
  out=$(lessons check "$HOME_DIR/data/t-untagged/journal.md" 2>&1); rc=$?
  expect_code 1 "$rc" "check on an untagged entry"
  assert_contains "$out" "entry 1 has no Tags" "an untagged entry is refused by name"

  journal t-legacy '- a reusable insight, not a mistake'
  out=$(lessons check "$HOME_DIR/data/t-legacy/journal.md" 2>&1); rc=$?
  expect_code 1 "$rc" "check on a legacy free-form block"
  assert_contains "$out" "not in the format" "legacy bullets are refused"

  journal t-mixed "$(entry 'ci broke' 'skipped lint' 'run lint' 'lint')" '- a stray free-form bullet'
  out=$(lessons check "$HOME_DIR/data/t-mixed/journal.md" 2>&1); rc=$?
  expect_code 1 "$rc" "check on an entry plus a stray bullet"
  assert_contains "$out" "neither an entry nor" "a stray bullet beside entries is refused"

  journal t-empty
  out=$(lessons check "$HOME_DIR/data/t-empty/journal.md" 2>&1); rc=$?
  expect_code 1 "$rc" "check on an empty section"
  assert_contains "$out" "has no entries" "an empty section is refused"

  printf '## Outcome\n- shipped\n' > "$HOME_DIR/data/t-empty/journal.md"
  out=$(lessons check "$HOME_DIR/data/t-empty/journal.md" 2>&1); rc=$?
  expect_code 1 "$rc" "check on a journal without a Lessons section"
  assert_contains "$out" "no ## Lessons section" "a missing section is refused"

  out=$(lessons check "$HOME_DIR/data/absent/journal.md" 2>&1); rc=$?
  expect_code 1 "$rc" "check on a missing file"
  pass "fm-lessons: check accepts only a filled or none Lessons block"
}

test_digest_clusters_by_normalized_tags_and_ranks_deterministically() {
  local out
  new_home digest
  journal a "$(entry 'shellcheck failed in CI' 'no local lint' 'run fm-lint before done' 'Lint, Brief Wording')"
  journal b "$(entry 'lint failed again' 'skipped lint' 'pre-push lint hook' 'lint; ci')"
  journal c "$(entry 'lint broke the build' 'no hook' 'install the hook' 'lint')" \
    "$(entry 'stale test text' 'wording drift' 'run brief tests' 'stale-test')"
  journal d "$(entry 'stale assertion' 'docs changed alone' 'grep tests' 'stale-test')" \
    "$(entry 'second stale assertion' 'same drift' 'grep tests' 'stale-test')"
  journal e '- an older free-form insight'
  journal f "$(entry 'brief wording unclear' '<why it happened>' 'x' 'brief-wording')"
  journal g '- none'

  out=$(lessons digest)
  assert_contains "$out" "fm-lessons digest: 2 recurring themes (seen in 2+ tasks) from 7 lesson entries in 5 journals" \
    "the header counts groups, entries, and structured journals"
  assert_contains "$out" "1 none, 1 legacy unstructured (not clustered)" "none and legacy journals are counted, not clustered"
  assert_contains "$out" "1 incomplete entry skipped" "a placeholder entry is skipped"
  assert_contains "$out" "1. lint - 3 tasks, 3 entries" "the most widespread theme ranks first"
  assert_contains "$out" "2. stale-test - 2 tasks, 3 entries" "a two-task theme ranks second"
  assert_contains "$out" "prevention: pre-push lint hook" "each source shows its proposed prevention"
  assert_not_contains "$out" "brief-wording" "a theme from one complete task is not recurring"
  assert_not_contains "$out" "ci -" "a one-task tag is not recurring"

  out=$(lessons digest --min 3)
  assert_contains "$out" "1 recurring theme (seen in 3+ tasks)" "--min raises the recurrence threshold"
  assert_not_contains "$out" "stale-test" "--min drops themes below it"

  out=$(lessons tags)
  assert_equals "$(printf '3\tlint\n2\tstale-test\n1\tbrief-wording\n1\tci')" "$out" \
    "tags lists normalized explicit tags by distinct-task count, then name"
  pass "fm-lessons: digest clusters normalized tags and ranks themes deterministically"
}

test_untagged_entries_fall_back_to_grouped_keywords() {
  local out
  new_home keywords
  journal k1 "$(entry 'the merge conflict resolution dropped a hunk' 'rushed rebase' 'diff check' '')"
  journal k2 "$(entry 'another conflict resolution mistake' 'hurried rebase' 'diff check' '')"
  out=$(lessons digest)
  assert_contains "$out" "1. conflict, rebase, resolution - 2 tasks, 2 entries" \
    "keywords with identical evidence print as one group"
  assert_contains "$out" "k1 [keyword]: the merge conflict resolution dropped a hunk" \
    "keyword-derived evidence is labelled"
  assert_not_contains "$out" "another -" "stopwords never become themes"
  pass "fm-lessons: untagged entries cluster by keywords, grouped by identical evidence"
}

test_review_ledger_surfaces_only_new_evidence() {
  local out rc
  new_home ledger
  journal a "$(entry 'lint failed' 'no hook' 'hook' 'lint')"
  journal b "$(entry 'lint failed' 'no hook' 'hook' 'lint')"
  journal c "$(entry 'stale text' 'drift' 'tests' 'stale-test')"
  journal d "$(entry 'stale text' 'drift' 'tests' 'stale-test')"

  out=$(FM_LESSONS_NOW=$T0 lessons due); rc=$?
  expect_code 0 "$rc" "due before any review"
  assert_equals "due: 2 recurring lesson themes with unreviewed evidence; never reviewed" "$out" "due names the backlog of themes"

  out=$(lessons mark-reviewed nosuch 2>&1); rc=$?
  expect_code 1 "$rc" "mark-reviewed with an unknown theme"
  assert_absent "$HOME_DIR/data/lessons-reviewed.tsv" "an unknown theme writes nothing"

  out=$(FM_LESSONS_NOW=$T0 lessons mark-reviewed lint); rc=$?
  expect_code 0 "$rc" "mark-reviewed lint"
  assert_equals "marked 2 theme-task pairs reviewed across 1 theme" "$out" "only the named theme is marked"
  out=$(lessons digest --new)
  assert_contains "$out" "1 new recurring theme" "a reviewed theme leaves --new"
  assert_contains "$out" "1. stale-test - 2 tasks, 2 entries, 2 new" "the unreviewed theme stays"
  assert_contains "$out" "c (new): stale text" "unreviewed sources are marked new"

  out=$(FM_LESSONS_NOW=$((T0 + DAY)) lessons due); rc=$?
  expect_code 1 "$rc" "due inside the review interval"
  [ -z "$out" ] || fail "a not-due check printed: $out"
  out=$(FM_LESSONS_NOW=$((T0 + 7 * DAY)) lessons due); rc=$?
  expect_code 0 "$rc" "due once the interval has passed"
  out=$(FM_LESSONS_NOW=$((T0 + 2 * DAY)) lessons due --days 2); rc=$?
  expect_code 0 "$rc" "--days shortens the interval"

  out=$(FM_LESSONS_NOW=$((T0 + 7 * DAY)) lessons mark-reviewed); rc=$?
  expect_code 0 "$rc" "mark-reviewed with no names"
  assert_equals "marked 2 theme-task pairs reviewed across 1 theme" "$out" "every new recurring theme is marked"
  out=$(FM_LESSONS_NOW=$((T0 + 30 * DAY)) lessons due); rc=$?
  expect_code 1 "$rc" "nothing new means nothing due, however old the last review"
  out=$(lessons digest --new)
  assert_contains "$out" "0 new recurring themes" "--new is empty once everything is reviewed"
  out=$(FM_LESSONS_NOW=$((T0 + 30 * DAY)) lessons mark-reviewed)
  assert_equals "marked 0 theme-task pairs reviewed across 0 themes" "$out" "repeating mark-reviewed adds no pairs"
  [ "$(grep -c "	lint	" "$HOME_DIR/data/lessons-reviewed.tsv")" = 2 ] \
    || fail "repeated reviews must not duplicate theme-task pairs"

  journal e "$(entry 'lint failed after the fix' 'hook not installed' 'bootstrap installs the hook' 'lint')"
  out=$(lessons digest --new)
  assert_contains "$out" "1. lint - 3 tasks, 3 entries, 1 new; last reviewed" "a theme that recurs after review returns with its review date"
  assert_contains "$out" "e (new): lint failed after the fix" "only the new source is marked new"
  assert_not_contains "$out" "a (new)" "reviewed sources stay unmarked"
  pass "fm-lessons: the review ledger resurfaces a theme only on new evidence"
}

test_empty_home_and_usage() {
  local out rc
  HOME_DIR="$TMP_ROOT/no-data"
  mkdir -p "$HOME_DIR"
  out=$(lessons digest); rc=$?
  expect_code 0 "$rc" "digest with no data directory"
  assert_contains "$out" "0 recurring themes" "an empty home has no themes"
  lessons due >/dev/null 2>&1 && fail "an empty home is never due"
  out=$(lessons tags); rc=$?
  expect_code 0 "$rc" "tags with no data directory"
  [ -z "$out" ] || fail "an empty home printed tags: $out"

  lessons bogus >/dev/null 2>&1; expect_code 2 "$?" "unknown subcommand"
  lessons digest --min 0 >/dev/null 2>&1; expect_code 2 "$?" "non-positive --min"
  lessons due --days x >/dev/null 2>&1; expect_code 2 "$?" "non-numeric --days"
  lessons check >/dev/null 2>&1; expect_code 2 "$?" "check without a file"
  lessons --help | grep -Fq "fm-lessons.sh digest" || fail "--help prints the header usage"
  pass "fm-lessons: an empty home is quiet and bad usage exits 2"
}

test_vault_template_embeds_the_lessons_block() {
  local vault_tpl lessons_tpl
  vault_tpl=$("$ROOT/bin/fm-vault.sh" template)
  lessons_tpl=$("$LESSONS_SH" template)
  assert_contains "$vault_tpl" "$lessons_tpl" "the vault journal template carries the lessons block verbatim"
  assert_contains "$vault_tpl" "## Role: captain vs AI workers" "the vault template keeps its sections after the lessons block"
  pass "fm-lessons: the vault journal template embeds the single-owner lessons block"
}

test_check_accepts_filled_and_none_blocks_only
test_digest_clusters_by_normalized_tags_and_ranks_deterministically
test_untagged_entries_fall_back_to_grouped_keywords
test_review_ledger_surfaces_only_new_evidence
test_empty_home_and_usage
test_vault_template_embeds_the_lessons_block
