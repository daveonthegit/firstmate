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
  mkdir -p "$DATA" "$HOME_DIR/state" "$HOME_DIR/config" "$TMP_ROOT/user"
  printf 'backend = "markdown"\n' > "$HOME_DIR/.tasks.toml"
}

recall() {
  HOME="$TMP_ROOT/user" FM_HOME="$HOME_DIR" "$RECALL_SH" "$@"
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
- [ ] released - Ready for implementation (kind: ship)
  Resolution recorded by fm-captain-hold.
  Resolution mode: released

  Captain decision:
  Keep the kestrel interface.
## Done
- [x] old-task - Finished the capybara rewrite (kind: ship) (merged 2026-11-01)
  Resolution recorded by fm-captain-hold.
  Captain decision: keep the capybara schema.
- [x] other-task - Wombat implementation shipped (kind: scout)
EOF
  printf '\n[markdown]\narchive = "data/relocated # done.md"\n' >> "$HOME_DIR/.tasks.toml"
  printf '# Done archive\n\n## Archived 2026-07-22\n- [x] ancient - A historical decision\n  Resolution recorded by fm-decision-hold.\n  Captain decision: okapi wins.\n- [x] ordinary - Unrelated ibis work\n' \
    > "$DATA/relocated # done.md"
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
  rc=0; out=$(recall query '_' 2>&1) || rc=$?
  expect_code 2 "$rc" "underscore alone contains no search term"
  assert_contains "$out" "no searchable words" "SQLite's tokenizer rejects separator-only input"
  rc=0; recall refresh >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "refresh is internal"
  local option
  for option in --limit --any --no-refresh --home; do
    rc=0; recall query "$option" word >/dev/null 2>&1 || rc=$?
    expect_code 2 "$rc" "$option is not a query option"
  done
  rc=0; out=$(recall query nothingmatches 2>&1) || rc=$?
  expect_code 1 "$rc" "no hits exits 1"
  assert_equals "" "$out" "no hits prints nothing"
  pass "fm-recall: usage errors exit 2 and an empty result exits 1"
}

test_indexes_every_record_kind_with_path_and_line() {
  local out
  new_case kinds
  seed_home
  out=$(recall query zanzibar)
  assert_present "$HOME_DIR/state/recall-index.sqlite3" "the index lives under state/"
  assert_contains "$out" "$DATA/scout-a/report.md:7  [report]  Rojo quirk" "report hit names its path, line, and section"
  assert_contains "$out" "[zanzibar]" "the snippet marks the matched term"
  assert_contains "$(recall query quetzal)" "$DATA/ship-b/brief.md:2  [brief]" "brief indexed"
  assert_contains "$(recall query marmoset)" "$DATA/ship-b/journal.md:2  [journal]" "journal indexed"
  assert_contains "$(recall query ocelot)" "$DATA/learnings.md:2  [learnings]" "learnings indexed"
  assert_contains "$(recall query narwhal)" "$DATA/captain.md:2  [captain]" "captain preferences indexed"
  assert_contains "$(recall query pangolin)" "$DATA/memory-archive.md:2  [memory-archive]" "cold archive indexed"
  out=$(recall query capybara schema)
  assert_contains "$out" "$DATA/backlog.md:13  [backlog-done]  old-task - Finished the capybara rewrite" "closed backlog decision indexed"
  out=$(recall query okapi)
  assert_contains "$out" "$DATA/relocated # done.md:6  [backlog-done]" "configured archive decision indexed"
  assert_contains "$(recall query kestrel)" "$DATA/backlog.md:11  [backlog-done]" "queued released decision indexed"

  local rc term
  for term in axolotl wombat ibis walrus; do
    rc=0; recall query "$term" >/dev/null || rc=$?
    expect_code 1 "$rc" "ordinary rows and unlisted files stay outside recall"
  done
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
  local rc db
  new_case incremental
  seed_home
  db="$HOME_DIR/state/recall-index.sqlite3"
  recall query ocelot >/dev/null || fail "initial query failed"
  recall query ocelot >/dev/null || fail "unchanged query failed"

  printf '# Learnings\n- Selene flags the lemur global.\n' > "$DATA/learnings.md"
  fm_touch_epoch 2000000000 "$DATA/learnings.md"
  rm "$DATA/ship-b/journal.md"
  assert_contains "$(recall query lemur)" "$DATA/learnings.md:2" "changed content is searchable"
  rc=0
  recall query ocelot >/dev/null || rc=$?
  expect_code 1 "$rc" "replaced content is gone"
  rc=0
  recall query marmoset >/dev/null || rc=$?
  expect_code 1 "$rc" "deleted file content is gone"

  printf '# New\nThe quokka finding.\n' > "$DATA/other/report.md"
  assert_contains "$(recall query quokka)" "$DATA/other/report.md:2" "query refreshes before searching"
  if [ "$(id -u)" -ne 0 ]; then
    chmod 000 "$DATA/learnings.md"
    rc=0; recall query lemur > "$TMP_ROOT/inaccessible.out" 2>/dev/null || rc=$?
    chmod 600 "$DATA/learnings.md"
    expect_code 2 "$rc" "permission-only changes must surface an access error"
    assert_equals "" "$(cat "$TMP_ROOT/inaccessible.out")" "failed refresh cannot return cached content"
  fi
  python3 - "$db" <<'PY' || fail "invalid recall index"
import sqlite3
import sys

with sqlite3.connect(sys.argv[1]) as db:
    assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
PY
  pass "fm-recall: queries track new, changed, removed, and unreadable sources"
}

test_ranking_and_tokenization() {
  local out rc first i
  new_case ranking
  mkdir -p "$DATA/a" "$DATA/b" "$DATA/c"
  printf '# Notes\nbilby bilby bilby wombat\n' > "$DATA/a/report.md"
  printf '# Notes\nbilby once among many other words here\n' > "$DATA/b/report.md"
  printf '# Notes\nonly a numbat\n' > "$DATA/c/report.md"

  out=$(recall query bilby)
  first=$(printf '%s\n' "$out" | head -n 1)
  assert_contains "$first" "$DATA/a/report.md" "denser match ranks first"

  rc=0
  recall query bilby numbat >/dev/null || rc=$?
  expect_code 1 "$rc" "all words must match"

  rc=0
  out=$(recall query 'bilby" OR numbat*' 2>&1) || rc=$?
  expect_code 1 "$rc" "FTS5 operators in the query are treated as plain words"
  out=$(recall query 'wombat)' 2>&1)
  assert_contains "$out" "$DATA/a/report.md" "punctuation is ignored"

  printf '# Notes\nconcatenate\nThe cat is a bright blue.\nCafé runners.\n' > "$DATA/a/brief.md"
  assert_contains "$(recall query cat_blue)" "$DATA/a/brief.md:3  [brief]" "underscore separates non-adjacent search terms"
  assert_contains "$(recall query CAFÉ)" "$DATA/a/brief.md:4  [brief]" "accents follow the FTS tokenizer"
  assert_contains "$(recall query cat)" "$DATA/a/brief.md:3  [brief]" "the first reported line contains an actual match"
  printf '# Raccoon\n' > "$DATA/a/journal.md"
  for ((i=0; i<65; i++)); do
    printf '\n' >> "$DATA/a/journal.md"
  done
  printf 'The capercaillie is here.\n' >> "$DATA/a/journal.md"
  assert_contains "$(recall query raccoon capercaillie)" "$DATA/a/journal.md:67  [journal]" "a later window matches an inherited heading and body"
  for ((i=0; i<12; i++)); do
    mkdir "$DATA/extra-$i"
    printf 'woodchuck\n' > "$DATA/extra-$i/report.md"
  done
  assert_equals 10 "$(recall query woodchuck | grep -c '\[report\]')" "the query prints at most ten hits"
  pass "fm-recall: hits are ranked, bounded, and immune to FTS5 query syntax"
}

test_private_absolute_home_index() {
  local out db i rc pid
  local -a pids=()
  new_case private
  seed_home
  db="$HOME_DIR/state/recall-index.sqlite3"
  out=$(cd "$TMP_ROOT/private" && umask 022 &&
    HOME="$TMP_ROOT/user" FM_HOME=home FM_DATA_OVERRIDE=/missing FM_STATE_OVERRIDE=/missing \
      FM_CONFIG_OVERRIDE=/missing "$RECALL_SH" query ocelot)
  assert_contains "$out" "$DATA/learnings.md:2" "the effective home supplies absolute hit paths"
  chmod 644 "$db"
  for ((i=0; i<4; i++)); do
    recall query ocelot > "$TMP_ROOT/parallel-$i.out" &
    pids+=("$!")
  done
  rc=0
  for pid in "${pids[@]}"; do
    wait "$pid" || rc=$?
  done
  expect_code 0 "$rc" "overlapping queries all find the indexed source"
  python3 - "$db" <<'PY' || fail "cache is accessible to other users"
from pathlib import Path
import stat
import sys

assert stat.S_IMODE(Path(sys.argv[1]).stat().st_mode) == 0o600
PY
  pass "fm-recall: overlapping queries use the same home and repair existing cache permissions"
}

test_large_archive_and_beads_resolutions() {
  local rc
  new_case large
  python3 - "$DATA/memory-archive.md" <<'PY'
from pathlib import Path
import sys

Path(sys.argv[1]).write_text("retired platypus workaround\n" + (" " * 80 + "\n") * 110000)
PY
  assert_contains "$(recall query platypus)" "$DATA/memory-archive.md:1" "an archive over eight MiB remains searchable"

  new_case beads
  printf 'backend = "beads"\n' > "$HOME_DIR/.tasks.toml"
  mkdir "$HOME_DIR/mock-bin"
  cat > "$HOME_DIR/mock-bin/tasks-axi" <<'SH'
#!/usr/bin/env bash
[ "$*" = 'list --backend beads --fields body' ] || exit 2
[ "$PWD" = "$FM_HOME" ] || exit 2
[ ! -e failed-listing ] || exit 2
cat <<'TOON'
count: 3
tasks[3]{id,state,kind,repo,title,body}:
  ready-1,queued,ship,-,"Chosen, yes","Resolution recorded by fm-captain-hold.\nResolution mode: released\n\nCaptain decision:\nUse the caribou design, with \"quotes\"."
  done-2,done,ship,-,Archive,"Resolution recorded by fm-captain-hold.\nReconciliation evidence:\nSnowshoe hare evidence."
  done-3,done,ship,-,Routine,"Routine muskox rollout."
TOON
SH
  chmod +x "$HOME_DIR/mock-bin/tasks-axi"
  local PATH="$HOME_DIR/mock-bin:$PATH"
  assert_contains "$(recall query caribou)" "beads:ready-1:6  [backlog-done]" "Beads release remains searchable while queued"
  assert_contains "$(recall query snowshoe)" "beads:done-2:4  [backlog-done]" "closed Beads evidence is searchable"
  rc=0; recall query muskox >/dev/null || rc=$?
  expect_code 1 "$rc" "ordinary completed Beads rows are skipped"
  touch "$HOME_DIR/failed-listing"
  rc=0; recall query caribou > "$TMP_ROOT/beads.out" 2>/dev/null || rc=$?
  expect_code 2 "$rc" "a backend failure propagates"
  assert_equals "" "$(cat "$TMP_ROOT/beads.out")" "a failed backend read cannot serve cached results"
  pass "fm-recall: large archives and Beads decisions remain searchable"
}

fm_test_run \
  test_usage_and_exit_codes \
  test_indexes_every_record_kind_with_path_and_line \
  test_vault_journal_and_symlinks \
  test_incremental_refresh \
  test_ranking_and_tokenization \
  test_private_absolute_home_index \
  test_large_archive_and_beads_resolutions
