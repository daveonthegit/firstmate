#!/usr/bin/env bash
# Behavioral coverage for bin/fm-skill-curator.sh: deterministic last-use
# accounting, the read-only staleness listing, pins, and recoverable archival
# and restore of user-owned local skills.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-skill-curator)
DISTILL="$ROOT/bin/fm-skill-distill.sh"
CURATOR="$ROOT/bin/fm-skill-curator.sh"
NOW=$(date +%s)
OLD=$((NOW - 45 * 86400))

curator() {
  local home=$1
  shift
  FM_HOME="$home" bash "$CURATOR" "$@"
}

# install_skill <home> <name>: install through the public approve path, then
# age the skill file and its install record to OLD.
install_skill() {
  local home=$1 name=$2 body="$TMP_ROOT/$2.body"
  printf '# %s\n\nSteps.\n' "$name" > "$body"
  FM_HOME="$home" bash "$DISTILL" draft task-a "$name" --description "Load when $name applies." --body-file "$body" >/dev/null
  FM_HOME="$home" bash "$DISTILL" approve "$name" >/dev/null
  fm_touch_epoch "$OLD" "$home/.agents/skills/$name/SKILL.md"
  awk -F '\t' -v OFS='\t' -v n="$name" -v t="$OLD" '$3 == n { $1 = t } { print }' \
    "$home/data/local-skills/usage.tsv" > "$home/data/local-skills/usage.tsv.new"
  mv "$home/data/local-skills/usage.tsv.new" "$home/data/local-skills/usage.tsv"
}

new_home() {
  local home="$TMP_ROOT/$1"
  fm_git_init_commit "$home" >/dev/null
  mkdir -p "$home/data/task-a"
  printf 'report\n' > "$home/data/task-a/report.md"
  mkdir -p "$home/.agents/skills/tracked-skill"
  printf -- '---\nname: tracked-skill\ndescription: t\n---\n' > "$home/.agents/skills/tracked-skill/SKILL.md"
  git -C "$home" add .agents
  git -C "$home" -c user.name=t -c user.email=t@example.invalid commit -qm tracked
  fm_touch_epoch "$OLD" "$home/.agents/skills/tracked-skill/SKILL.md"
  printf '%s\n' "$home"
}

test_stale_listing_uses_ledger_briefs_and_pins() {
  local home out
  home=$(new_home stale)
  install_skill "$home" idle-skill
  install_skill "$home" briefed-skill
  install_skill "$home" used-skill
  install_skill "$home" pinned-skill

  mkdir -p "$home/data/task-b"
  printf 'Load the "briefed-skill" skill before editing.\n' > "$home/data/task-b/brief.md"
  printf 'Mentions idle-skill-two only.\n' > "$home/data/task-b/notes.md"
  curator "$home" used used-skill >/dev/null
  curator "$home" pin pinned-skill >/dev/null

  out=$(curator "$home" list)
  assert_not_contains "$out" "tracked-skill" "tracked skill listed as local"
  assert_contains "$out" "skill=briefed-skill" "local skill missing from list"
  assert_contains "$out" "idle_days=0 via=brief pinned=no" "brief mention not counted as use"
  assert_contains "$out" "skill=pinned-skill" "pinned skill missing from list"
  assert_contains "$out" "pinned=yes" "pin not shown"

  out=$(curator "$home" stale)
  assert_contains "$out" "stale skill=idle-skill" "idle skill not stale"
  assert_contains "$out" "idle_days=45" "idle days not computed from the aged record"
  assert_not_contains "$out" "briefed-skill" "brief-mentioned skill reported stale"
  assert_not_contains "$out" "used-skill" "recorded use reported stale"
  assert_not_contains "$out" "stale skill=pinned-skill" "pinned skill reported stale"
  assert_contains "$out" "local_skills=4 stale=1 pinned_idle=1 threshold_days=30" "summary wrong"
  assert_present "$home/.agents/skills/idle-skill/SKILL.md" "stale listing moved a skill"

  out=$(curator "$home" stale --days 60)
  assert_contains "$out" "stale=0" "threshold not honored"
  pass "stale lists only unpinned skills idle past the threshold, counting ledger use and brief mentions"
}

test_archive_and_restore_are_recoverable_and_refuse_unsafe_targets() {
  local home out rc
  home=$(new_home archive)
  install_skill "$home" idle-skill
  install_skill "$home" pinned-skill
  curator "$home" pin pinned-skill >/dev/null

  set +e
  out=$(curator "$home" archive tracked-skill 2>&1)
  rc=$?
  set -e
  expect_code 1 "$rc" "archive of a tracked skill"
  assert_present "$home/.agents/skills/tracked-skill/SKILL.md" "tracked skill moved"
  set +e
  out=$(curator "$home" archive pinned-skill 2>&1)
  rc=$?
  set -e
  expect_code 1 "$rc" "archive of a pinned skill"
  assert_contains "$out" "is pinned" "pin refusal not named"

  out=$(curator "$home" archive --stale)
  assert_contains "$out" "archived skill=idle-skill kept=data/local-skills/archive/idle-skill-" "stale archive not reported"
  assert_not_contains "$out" "pinned-skill" "stale archive touched a pinned skill"
  assert_absent "$home/.agents/skills/idle-skill" "archived skill still installed"
  assert_no_grep '/.agents/skills/idle-skill/' "$home/.git/info/exclude" "exclude line kept after archive"
  assert_grep '/.agents/skills/pinned-skill/' "$home/.git/info/exclude" "unrelated exclude line removed"
  [ -n "$(find "$home/data/local-skills/archive" -path '*idle-skill-*' -name SKILL.md)" ] \
    || fail "archived copy missing"
  assert_grep $'\tarchived\tidle-skill\t' "$home/data/local-skills/usage.tsv" "archive not recorded"

  out=$(curator "$home" restore idle-skill)
  assert_contains "$out" "restored skill=.agents/skills/idle-skill/SKILL.md" "restore not reported"
  git -C "$home" check-ignore -q -- .agents/skills/idle-skill/SKILL.md || fail "restored skill not ignored"
  out=$(curator "$home" stale)
  assert_not_contains "$out" "skill=idle-skill" "restored skill still stale"
  [ -n "$(find "$home/data/local-skills/archive" -path '*idle-skill-*' -name SKILL.md)" ] \
    || fail "restore consumed the archived copy"

  set +e
  out=$(curator "$home" restore idle-skill 2>&1)
  rc=$?
  set -e
  expect_code 1 "$rc" "restore over an installed skill"
  assert_contains "$out" "already exists" "collision not named"

  curator "$home" unpin pinned-skill >/dev/null
  out=$(curator "$home" archive pinned-skill)
  assert_contains "$out" "archived skill=pinned-skill" "unpinned skill not archivable"
  pass "archive and restore move skills recoverably and refuse tracked, pinned, or colliding targets"
}

set -e
fm_test_run \
  test_stale_listing_uses_ledger_briefs_and_pins \
  test_archive_and_restore_are_recoverable_and_refuse_unsafe_targets
