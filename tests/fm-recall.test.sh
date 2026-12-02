#!/usr/bin/env bash
# Behavior tests for bin/fm-recall.sh: the zero-LLM FTS5 recall index.
# Every case runs against a temp firstmate home and a temp vault.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-recall)
RECALL_SH="$ROOT/bin/fm-recall.sh"
RECALL_TEST_PYTHON=
for candidate in python3 python3.14 python3.13 python3.12 python3.11; do
  if command -v "$candidate" >/dev/null 2>&1 &&
    "$candidate" -c 'import sys; sys.exit(sys.version_info < (3, 11))' >/dev/null 2>&1; then
    RECALL_TEST_PYTHON=$(command -v "$candidate")
    break
  fi
done
[ -n "$RECALL_TEST_PYTHON" ] || fail "Python 3.11+ is required for the recall fixtures"
export RECALL_TEST_PYTHON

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
  printf '\n[markdown]\narchive = "state/relocated # done.md"\n' >> "$HOME_DIR/.tasks.toml"
  printf '# Done archive\n\n## Archived 2026-07-22\n- [x] ancient - A historical decision\n  Resolution recorded by fm-decision-hold.\n  Captain decision: okapi wins.\n- [x] ordinary - Unrelated ibis work\n' \
    > "$HOME_DIR/state/relocated # done.md"
}

test_usage_and_exit_codes() {
  local out rc
  new_case usage
  out=$("$RECALL_SH" --help); rc=$?
  expect_code 0 "$rc" "--help"
  assert_contains "$out" "fm-recall.sh query" "help shows the query usage"
  rc=0; recall -h >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "--help is the sole help option"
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

test_interpreter_and_config_errors() {
  local restricted out rc=0
  new_case config
  restricted="$HOME_DIR/restricted-bin"
  mkdir "$restricted" "$TMP_ROOT/user/.tasks-axi"
  ln -s "$(command -v bash)" "$restricted/bash"
  ln -s "$(command -v dirname)" "$restricted/dirname"
  printf '#!/bin/bash\nexit 1\n' > "$restricted/python3"
  chmod +x "$restricted/python3"
  out=$(PATH="$restricted" recall query word 2>&1) || rc=$?
  expect_code 2 "$rc" "an incompatible default Python is a dependency error"
  assert_contains "$out" "Python 3.11+" "the dependency error names the requirement"

  seed_home
  ln -s absent "$TMP_ROOT/user/.tasks-axi/config.toml"
  assert_contains "$(recall query zanzibar)" "$DATA/scout-a/report.md:7" "local backend and archive settings take precedence"
  rm "$TMP_ROOT/user/.tasks-axi/config.toml"
  printf 'backend = "elsewhere"\n[markdown]\narchive = "state/relocated # done.md"\n' > "$TMP_ROOT/user/.tasks-axi/config.toml"
  printf 'backend = "markdown"\n' > "$HOME_DIR/.tasks.toml"
  assert_contains "$(recall query okapi)" "$HOME_DIR/state/relocated # done.md:6" "the user archive setting does not override the local backend"
  rm "$TMP_ROOT/user/.tasks-axi/config.toml" "$HOME_DIR/.tasks.toml"
  mkfifo "$HOME_DIR/.tasks.toml"
  rc=0; out=$(recall query zanzibar 2>&1) || rc=$?
  expect_code 2 "$rc" "a nonregular local config is refused"
  assert_contains "$out" "not a regular file" "the home-bound config check diagnoses the FIFO"
  pass "fm-recall: interpreter and configuration failures have explicit diagnostics"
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
  assert_equals "$DATA/backlog.md:15  [backlog-done]  Finished the capybara rewrite" "${out%%$'\n'*}" "the matched resolution displays the task title alone"
  out=$(recall query okapi)
  assert_contains "$out" "$HOME_DIR/state/relocated # done.md:6  [backlog-done]" "configured archive outside data is searchable"
  assert_contains "$(recall query kestrel)" "$DATA/backlog.md:11  [backlog-done]" "queued released decision indexed"

  local rc term
  for term in axolotl wombat ibis walrus rewrite; do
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
  "$RECALL_TEST_PYTHON" - "$db" <<'PY' || fail "invalid recall index"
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
  {
    printf '# Porcupine porcupine porcupine\n'
    for ((i=0; i<740; i++)); do
      printf 'detail\n'
    done
  } > "$DATA/a/report.md"
  printf 'A porcupine crossed the path.\n' > "$DATA/b/report.md"
  out=$(recall query porcupine)
  assert_equals 2 "$(printf '%s\n' "$out" | grep -c '\[report\]')" "each source line consumes only one result slot"
  assert_contains "$out" "$DATA/b/report.md:1" "repeated headings leave room for other files"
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
  "$RECALL_TEST_PYTHON" - "$db" <<'PY' || fail "cache is accessible to other users"
from pathlib import Path
import stat
import sys

assert stat.S_IMODE(Path(sys.argv[1]).stat().st_mode) == 0o600
PY
  pass "fm-recall: overlapping queries use the same home and repair existing cache permissions"
}

test_relocated_data() {
  local relocated out rc=0
  new_case relocated
  seed_home
  recall query zanzibar >/dev/null || fail "could not prime the default data index"

  relocated="$TMP_ROOT/relocated/workspace"
  DATA="$relocated/private data"
  mkdir -p "$DATA/scout-b"
  printf 'The kingfisher finding.\n' > "$DATA/scout-b/report.md"
  printf '%s\n' '- [x] settled - Relocated decision' \
    '  Resolution recorded by fm-decision-hold.' '  Captain decision: avocet' > "$DATA/backlog.md"
  printf '%s\n' '- [x] retained - Relocated archive decision' \
    '  Resolution recorded by fm-decision-hold.' '  Captain decision: bittern' > "$DATA/done-archive.md"
  printf 'backend = "markdown"\n' > "$relocated/.tasks.toml"
  printf 'backend = "unused"\n' > "$HOME_DIR/.tasks.toml"

  out=$(cd "$TMP_ROOT/relocated" && FM_DATA_OVERRIDE='workspace/private data' recall query kingfisher)
  assert_contains "$out" "$DATA/scout-b/report.md:1" "relative data override resolves from the caller"
  FM_DATA_OVERRIDE="$DATA" recall query zanzibar >/dev/null || rc=$?
  expect_code 1 "$rc" "switching data directories removes stale cached hits"
  assert_contains "$(FM_DATA_OVERRIDE="$DATA" recall query avocet)" "$DATA/backlog.md:3" "live backlog follows the override"
  assert_contains "$(FM_DATA_OVERRIDE="$DATA" recall query bittern)" "$DATA/done-archive.md:3" "default archive follows the override"

  mv "$DATA/done-archive.md" "$relocated/retained.md"
  printf '\n[markdown]\narchive = "retained.md"\n' >> "$relocated/.tasks.toml"
  assert_contains "$(FM_DATA_OVERRIDE="$DATA" recall query bittern)" "$relocated/retained.md:3" "configured archive is relative to the relocated backlog root"
  [ ! -e "$relocated/state/recall-index.sqlite3" ] || fail "the cache moved to the relocated backlog root"
  pass "fm-recall: valid data overrides replace the default corpus"
}

test_relocated_data_rejects_home_escape() {
  local sibling override out rc
  new_case data-escape
  seed_home
  sibling="$TMP_ROOT/data-escape/sibling"
  mkdir -p "$sibling/data/scout-b"
  printf 'backend = "markdown"\n' > "$sibling/.tasks.toml"
  printf 'The kingfisher finding.\n' > "$sibling/data/scout-b/report.md"
  ln -s "$sibling" "$HOME_DIR/bridge"
  ln -s "$HOME_DIR" "$TMP_ROOT/data-escape/current"

  for override in "$HOME_DIR/bridge/data" ./home/bridge/data "$TMP_ROOT/data-escape/current/bridge/data" ./current/bridge/data; do
    rc=0
    out=$(cd "$TMP_ROOT/data-escape" && HOME="$TMP_ROOT/user" FM_HOME=./current \
      FM_DATA_OVERRIDE="$override" "$RECALL_SH" query kingfisher) || rc=$?
    expect_code 1 "$rc" "an in-home override cannot expose a sibling home's report"
    assert_equals "" "$out" "the query emits no sibling-home content"
  done
  out=$(cd "$TMP_ROOT/data-escape" && HOME="$TMP_ROOT/user" FM_HOME=./current \
    FM_DATA_OVERRIDE=./current/bridge/data "$RECALL_SH" query zanzibar)
  assert_contains "$out" \
    "$DATA/scout-a/report.md:7" "an escaping override falls back to the selected home's data"
  mkdir -p "$HOME_DIR/relocated/scout-c"
  printf 'The goldfinch finding.\n' > "$HOME_DIR/relocated/scout-c/report.md"
  out=$(cd "$TMP_ROOT/data-escape" && HOME="$TMP_ROOT/user" FM_HOME=./current \
    FM_DATA_OVERRIDE=./current/relocated "$RECALL_SH" query goldfinch)
  assert_contains "$out" "$HOME_DIR/relocated/scout-c/report.md:1" "an aliased in-home override remains usable"
  pass "fm-recall: data overrides cannot escape the home through a parent symlink"
}

test_large_archive_and_beads_resolutions() {
  local rc backlog_root
  new_case large
  "$RECALL_TEST_PYTHON" - "$DATA/memory-archive.md" <<'PY'
from pathlib import Path
import sys

Path(sys.argv[1]).write_text("retired platypus workaround\n" + (" " * 80 + "\n") * 110000)
PY
  assert_contains "$(recall query platypus)" "$DATA/memory-archive.md:1" "an archive over eight MiB remains searchable"

  new_case beads
  backlog_root="$TMP_ROOT/beads/workspace"
  local FM_DATA_OVERRIDE="$backlog_root/data"
  export FM_DATA_OVERRIDE
  mkdir -p "$FM_DATA_OVERRIDE"
  printf 'backend = "beads"\n[markdown]\narchive = "captain-done.md"\n' > "$backlog_root/.tasks.toml"
  printf '%s\n' '- [x] legacy - Retained after migration' \
    '  Resolution recorded by fm-decision-hold.' '  Captain decision: redpoll' \
    > "$backlog_root/captain-done.md"
  printf 'caribou\n' > "$backlog_root/tail"
  mkdir "$HOME_DIR/mock-bin"
  cat > "$HOME_DIR/mock-bin/tasks-axi" <<'SH'
#!/usr/bin/env bash
[ "$PWD" = "${FM_HOME%/*}/workspace" ] || exit 2
[ -z "${TASKS_AXI_FILE+x}" ] || exit 2
case "$*" in
  'list --fields body')
    [ ! -e failed-listing ] || exit 2
    cat <<'TOON'
count: 4
tasks[4]{id,state,kind,repo,title,body}:
  ready-1,queued,ship,-,"Short list title","Captain hold set…"
  done-2,done,ship,-,Archive,"Resolution recorded by fm-captain-hold.…"
  done-3,done,ship,-,Routine,"Routine muskox rollout."
  pending-4,queued,ship,-,Pending,"Captain hold set…"
TOON
    ;;
  'show ready-1 --full'|'show done-2 --full'|'show pending-4 --full')
    "$RECALL_TEST_PYTHON" - "$2" <<'PY'
from hashlib import sha256
import json
from pathlib import Path
import sys

key = sys.argv[1]
leader = "Resolution recorded by fm-captain-hold."
decision = "Detail " * 180 + "\n\nUse the " + Path("tail").read_text().strip() + ' design, with "quotes".'
digest = sha256(decision.encode()).hexdigest()
earlier = "Use the curlew interface."
earlier_digest = sha256(earlier.encode()).hexdigest()
records = {
    "ready-1": ("Chosen, yes", "queued", "-",
                "Captain hold set: 2026-12-02\n\n" + leader +
                "\nResolution mode: released\n"
                f"Decision digest: {digest}\n\nCaptain decision:\n{decision}\n"
                "Selected answer: omitted from recall\n\n"
                f"{leader}\nDecision digest: {earlier_digest}\nResolution mode: released\n"
                f"\nCaptain decision:\n{earlier}\n\nOld vicuna implementation."),
    "done-2": ("Archive", "done", "captain", leader + "\nReconciliation evidence:\nSnowshoe hare evidence."),
    "pending-4": ("Pending", "done", "captain",
                  "Captain hold set: 2026-12-02\n\n" + leader +
                  "\nResolution mode: released\nCaptain decision:\nDo not surface a wildebeest."),
}
title, state, kind, body = records[key]
print("task:")
for name, value in zip(("id", "title", "state", "hold_kind", "body"), (key, title, state, kind, body)):
    print(f"  {name}: {json.dumps(value)}")
PY
    ;;
  *) exit 2 ;;
esac
SH
  chmod +x "$HOME_DIR/mock-bin/tasks-axi"
  local PATH="$HOME_DIR/mock-bin:$PATH" TASKS_AXI_FILE="$TMP_ROOT/another-home"
  export TASKS_AXI_FILE
  assert_contains "$(recall query caribou)" "beads:ready-1:10  [backlog-done]  Chosen, yes" "Beads recall uses decoded body lines from the full home-bound detail record"
  assert_contains "$(recall query curlew)" "beads:ready-1:" "an earlier settled Beads decision remains searchable"
  assert_contains "$(recall query snowshoe)" "beads:done-2:3  [backlog-done]" "closed Beads evidence is searchable"
  assert_contains "$(recall query redpoll)" "$backlog_root/captain-done.md:3" "migration retains the configured Markdown archive"
  printf 'reindeer\n' > "$backlog_root/tail"
  assert_contains "$(recall query reindeer)" "beads:ready-1:10" "tail-only changes invalidate the cached decision"
  local term
  for term in muskox vicuna wildebeest caribou chosen omitted; do
    rc=0; recall query "$term" >/dev/null || rc=$?
    expect_code 1 "$rc" "unrelated, pending, and replaced Beads text is excluded"
  done
  touch "$backlog_root/failed-listing"
  rc=0; recall query reindeer > "$TMP_ROOT/beads.out" 2>/dev/null || rc=$?
  expect_code 2 "$rc" "a backend failure propagates"
  assert_equals "" "$(cat "$TMP_ROOT/beads.out")" "a failed backend read cannot serve cached results"
  pass "fm-recall: large archives and Beads decisions remain searchable"
}

test_settlement_lifecycle() {
  local real rc out
  if ! real=$(command -v tasks-axi); then
    printf 'ok - settlement lifecycle # SKIP tasks-axi is unavailable\n'
    return
  fi
  new_case settlement
  mkdir "$HOME_DIR/mock-bin"
  cat > "$HOME_DIR/mock-bin/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "$1" = unhold ] && [ -e "$FM_HOME/fail-release" ]; then
  exit 1
fi
if [ "$1" = update ] && [ "${2:-}" = design ] && [ -e "$FM_HOME/fail-normalize" ]; then
  case " $* " in
    *" --archive-body "*) ;;
    *) exit 1 ;;
  esac
fi
exec "$REAL_TASKS_AXI" "$@"
SH
  chmod +x "$HOME_DIR/mock-bin/tasks-axi"
  local PATH="$HOME_DIR/mock-bin:$PATH" REAL_TASKS_AXI="$real"
  export REAL_TASKS_AXI
  local captain="$ROOT/bin/fm-captain-hold.sh" answer="$HOME_DIR/answer"
  printf '# Backlog\n\n## Queued\n- [ ] design - Interface choice\n  Old chinchilla implementation.\n' > "$DATA/backlog.md"
  printf 'Use the grouse interface.\r\n\r\nKeep the shoebill exception.\r\n' > "$answer"
  HOME="$TMP_ROOT/user" FM_HOME="$HOME_DIR" "$captain" hold design --reason "Which interface?" >/dev/null ||
    fail "could not open a real captain call"
  touch "$HOME_DIR/fail-normalize"
  if out=$(HOME="$TMP_ROOT/user" FM_HOME="$HOME_DIR" "$captain" answer design --decision-file "$answer" --release 2>&1); then
    fail "the injected failure did not interrupt normalization"
  fi
  assert_contains "$out" "could not restore the resolution record ordering" "the failure happened during normalization"
  assert_contains "$(recall query shoebill)" "$DATA/backlog.md:" "the backend release settles the CRLF answer before body normalization"
  rm "$HOME_DIR/fail-normalize"
  HOME="$TMP_ROOT/user" FM_HOME="$HOME_DIR" "$captain" answer design --decision-file "$answer" --release >/dev/null ||
    fail "could not settle the first call"
  assert_contains "$(recall query shoebill)" "$DATA/backlog.md:" "normalization preserves multiline CRLF answer text"
  HOME="$TMP_ROOT/user" FM_HOME="$HOME_DIR" "$captain" hold design --reason "Which schema?" >/dev/null ||
    fail "could not re-hold the work"
  printf 'Use the starling schema.\n' > "$answer"
  touch "$HOME_DIR/fail-release"
  if HOME="$TMP_ROOT/user" FM_HOME="$HOME_DIR" "$captain" answer design --decision-file "$answer" --release >/dev/null 2>&1; then
    fail "the injected failure did not interrupt the release"
  fi
  rc=0; recall query starling >/dev/null || rc=$?
  expect_code 1 "$rc" "a staged but interrupted resolution is absent"
  rm "$HOME_DIR/fail-release"
  HOME="$TMP_ROOT/user" FM_HOME="$HOME_DIR" "$captain" answer design --decision-file "$answer" --release >/dev/null ||
    fail "the release retry did not complete"
  assert_contains "$(recall query starling)" "$DATA/backlog.md:" "a retry makes the newly settled resolution searchable"
  assert_contains "$(recall query shoebill)" "$DATA/backlog.md:" "settling a second call preserves the first decision in recall"
  rc=0; recall query chinchilla >/dev/null || rc=$?
  expect_code 1 "$rc" "historic implementation notes are outside the decision corpus"
  pass "fm-recall: real backend transitions determine release eligibility"
}

fm_test_run \
  test_usage_and_exit_codes \
  test_interpreter_and_config_errors \
  test_indexes_every_record_kind_with_path_and_line \
  test_vault_journal_and_symlinks \
  test_incremental_refresh \
  test_ranking_and_tokenization \
  test_private_absolute_home_index \
  test_relocated_data \
  test_relocated_data_rejects_home_escape \
  test_large_archive_and_beads_resolutions \
  test_settlement_lifecycle
