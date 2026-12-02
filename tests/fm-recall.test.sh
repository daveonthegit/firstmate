#!/usr/bin/env bash
# Behavior tests for bin/fm-recall.sh: the zero-LLM FTS5 recall index.
# Every case runs against a temp firstmate home and a temp vault.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-recall)
RECALL_SH="$ROOT/bin/fm-recall.sh"

# new_case <name>: fresh home with data/, state/, config/; sets HOME_DIR, DATA.
new_case() {
  HOME_DIR="$TMP_ROOT/$1/home"
  DATA="$HOME_DIR/data"
  mkdir -p "$DATA" "$HOME_DIR/state" "$HOME_DIR/config"
}

recall() {
  FM_HOME="$HOME_DIR" "$RECALL_SH" "$@"
}

seed_home() {
  mkdir -p "$DATA/scout-a" "$DATA/ship-b" "$DATA/other"
  printf '# Findings\n\nIntro line.\n\n## Rojo quirk\n\nThe zanzibar plugin drops sourcemaps.\n' \
    > "$DATA/scout-a/report.md"
  printf '# Task\nBuild the quetzal exporter.\n' > "$DATA/ship-b/brief.md"
  printf '# Journal\nShipped the marmoset cache.\n' > "$DATA/ship-b/journal.md"
  printf '# Notes\nThe walrus note is not an indexed record.\n' > "$DATA/other/notes.md"
  printf '# Learnings\n- Selene flags the ocelot global.\n' > "$DATA/learnings.md"
  printf '# Captain\n- Prefers the narwhal format.\n' > "$DATA/captain.md"
  printf '# Archive\n- Retired the pangolin trick.\n' > "$DATA/memory-archive.md"
  cat > "$DATA/backlog.md" <<'EOF'
# Backlog
## In flight
- [ ] live-task - Open work about the axolotl migration (kind: ship)
## Queued
- [ ] queued-task - Later work about the axolotl rollout (kind: ship)
## Done
- [x] old-task - Finished the capybara rewrite (kind: ship) (merged 2026-11-01)
  Captain decision: keep the capybara schema.
- [x] other-task - Unrelated closed item (kind: scout)
EOF
  printf '# Done archive\n\n## Archived 2026-07-22\n- [x] ancient - The okapi decision (kind: captain)\n  Captain decision: okapi wins.\n' \
    > "$DATA/done-archive.md"
}

test_usage_and_exit_codes() {
  local out rc
  new_case usage
  out=$("$RECALL_SH" --help); rc=$?
  expect_code 0 "$rc" "--help"
  assert_contains "$out" "fm-recall.sh query" "help shows the query usage"
  rc=0; recall >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "no command"
  rc=0; out=$(recall bogus 2>&1) || rc=$?
  expect_code 2 "$rc" "unknown command"
  assert_contains "$out" "unknown command" "unknown command is named"
  rc=0; recall query >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "query without words"
  rc=0; out=$(recall query '!!!' 2>&1) || rc=$?
  expect_code 2 "$rc" "query with only punctuation"
  rc=0; out=$(recall query --limit 0 word 2>&1) || rc=$?
  expect_code 2 "$rc" "non-positive limit"
  rc=0; out=$(recall query nothingmatches 2>&1) || rc=$?
  expect_code 1 "$rc" "no hits exits 1"
  assert_equals "" "$out" "no hits prints nothing"
  pass "fm-recall: usage errors exit 2 and an empty result exits 1"
}

test_indexes_every_record_kind_with_path_and_line() {
  local out
  new_case kinds
  seed_home
  out=$(recall refresh)
  assert_contains "$out" "8 files indexed" "refresh counts the indexed sources"
  assert_present "$HOME_DIR/state/recall-index.sqlite3" "the index lives under state/"

  out=$(recall query zanzibar)
  assert_contains "$out" "$DATA/scout-a/report.md:7  [report]  Rojo quirk" "report hit names its path, line, and section"
  assert_contains "$out" "[zanzibar]" "the snippet marks the matched term"
  assert_contains "$(recall query quetzal)" "$DATA/ship-b/brief.md:2  [brief]" "brief indexed"
  assert_contains "$(recall query marmoset)" "$DATA/ship-b/journal.md:2  [journal]" "journal indexed"
  assert_contains "$(recall query ocelot)" "$DATA/learnings.md:2  [learnings]" "learnings indexed"
  assert_contains "$(recall query narwhal)" "$DATA/captain.md:2  [captain]" "captain preferences indexed"
  assert_contains "$(recall query pangolin)" "$DATA/memory-archive.md:2  [memory-archive]" "cold archive indexed"
  out=$(recall query capybara schema)
  assert_contains "$out" "$DATA/backlog.md:7  [backlog-done]  old-task - Finished the capybara rewrite" "closed backlog item indexed"
  out=$(recall query okapi)
  assert_contains "$out" "$DATA/done-archive.md:4  [backlog-done]" "archived decision indexed"

  local rc=0
  recall query axolotl >/dev/null || rc=$?
  expect_code 1 "$rc" "open and queued backlog items are not indexed"
  rc=0
  recall query walrus >/dev/null || rc=$?
  expect_code 1 "$rc" "unlisted data files are not indexed"
  pass "fm-recall: every record kind is searchable with path, line, and snippet"
}

test_vault_journal_and_symlinks() {
  local out rc vault
  new_case vault
  seed_home
  vault="$TMP_ROOT/vault/My Vault"
  mkdir -p "$vault/Journal/Tasks/2026" "$vault/Private"
  printf '%s\n' "$vault" > "$HOME_DIR/config/obsidian-vault"
  printf -- '---\nid: t1\n---\n# Task\nThe gharial export landed.\n' > "$vault/Journal/Tasks/2026/t1.md"
  printf '# Private\nThe gharial diary stays private.\n' > "$vault/Private/diary.md"
  printf '# Outside\nThe tapir secret.\n' > "$TMP_ROOT/vault/outside.md"
  ln -s "$TMP_ROOT/vault/outside.md" "$DATA/scout-a/journal.md"

  out=$(recall query gharial)
  assert_contains "$out" "$vault/Journal/Tasks/2026/t1.md:5  [vault]  Task" "vault Journal note indexed"
  assert_not_contains "$out" "diary.md" "vault content outside Journal/ is not indexed"
  rc=0
  recall query tapir >/dev/null || rc=$?
  expect_code 1 "$rc" "symlinked records are skipped"

  printf 'off\n' > "$HOME_DIR/config/obsidian-vault"
  rc=0
  recall query gharial >/dev/null || rc=$?
  expect_code 1 "$rc" "turning the vault off drops its notes from the index"
  pass "fm-recall: the vault Journal is indexed only when configured, and symlinks are skipped"
}

test_incremental_refresh() {
  local out rc
  new_case incremental
  seed_home
  recall refresh >/dev/null
  out=$(recall refresh)
  assert_contains "$out" "(0 refreshed, 0 removed)" "an unchanged home re-reads nothing"

  printf '# Learnings\n- Selene flags the lemur global.\n' > "$DATA/learnings.md"
  fm_touch_epoch 2000000000 "$DATA/learnings.md"
  rm "$DATA/ship-b/journal.md"
  out=$(recall refresh)
  assert_contains "$out" "(1 refreshed, 1 removed)" "only the changed file is re-read and the deleted one dropped"
  assert_contains "$(recall query lemur)" "$DATA/learnings.md:2" "changed content is searchable"
  rc=0
  recall query ocelot >/dev/null || rc=$?
  expect_code 1 "$rc" "replaced content is gone"
  rc=0
  recall query marmoset >/dev/null || rc=$?
  expect_code 1 "$rc" "deleted file content is gone"

  printf '# New\nThe quokka finding.\n' > "$DATA/other/report.md"
  assert_contains "$(recall query quokka)" "$DATA/other/report.md:2" "query refreshes before searching"
  printf '# New\nThe dugong finding.\n' > "$DATA/other/brief.md"
  rc=0
  recall query --no-refresh dugong >/dev/null || rc=$?
  expect_code 1 "$rc" "--no-refresh searches the existing index only"
  pass "fm-recall: refresh re-reads only changed files and drops removed ones"
}

test_ranking_any_and_operator_safety() {
  local out rc first
  new_case ranking
  mkdir -p "$DATA/a" "$DATA/b" "$DATA/c"
  printf '# Notes\nbilby bilby bilby wombat\n' > "$DATA/a/report.md"
  printf '# Notes\nbilby once among many other words here\n' > "$DATA/b/report.md"
  printf '# Notes\nonly a numbat\n' > "$DATA/c/report.md"

  out=$(recall query bilby)
  first=$(printf '%s\n' "$out" | head -n 1)
  assert_contains "$first" "$DATA/a/report.md" "denser match ranks first"
  assert_equals 1 "$(recall query --limit 1 bilby | grep -c '\[report\]')" "--limit bounds the hits"

  rc=0
  recall query bilby numbat >/dev/null || rc=$?
  expect_code 1 "$rc" "all words must match by default"
  out=$(recall query --any bilby numbat)
  assert_contains "$out" "$DATA/c/report.md" "--any matches either word"

  rc=0
  out=$(recall query 'bilby" OR numbat*' 2>&1) || rc=$?
  expect_code 1 "$rc" "FTS5 operators in the query are treated as plain words"
  out=$(recall query 'wombat)' 2>&1)
  assert_contains "$out" "$DATA/a/report.md" "punctuation is ignored"
  pass "fm-recall: hits are ranked, bounded, and immune to FTS5 query syntax"
}

fm_test_run \
  test_usage_and_exit_codes \
  test_indexes_every_record_kind_with_path_and_line \
  test_vault_journal_and_symlinks \
  test_incremental_refresh \
  test_ranking_any_and_operator_safety
