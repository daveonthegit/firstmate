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
  local home=$1 name=$2 body="$TMP_ROOT/$2.body" digest
  printf '# %s\n\nSteps.\n' "$name" > "$body"
  FM_HOME="$home" bash "$DISTILL" draft task-a "$name" --description "Load when $name applies." --body-file "$body" >/dev/null
  digest=$(FM_HOME="$home" bash "$DISTILL" show "$name" | sed -n 's/^approval_digest=//p')
  FM_HOME="$home" bash "$DISTILL" approve "$name" "$digest" >/dev/null
  fm_touch_epoch "$OLD" "$home/.agents/skills/$name/SKILL.md"
  awk -F '\t' -v OFS='\t' -v n="$name" -v t="$OLD" '("skill:" $3) == ("skill:" n) { $1 = t } { print }' \
    "$home/state/local-skills/usage.tsv" > "$home/state/local-skills/usage.tsv.new"
  mv "$home/state/local-skills/usage.tsv.new" "$home/state/local-skills/usage.tsv"
}

new_home() {
  local home="$TMP_ROOT/$1"
  fm_git_init_commit "$home" >/dev/null
  printf '/state/\n/data/\n' > "$home/.gitignore"
  mkdir -p "$home/data/task-a"
  printf 'report\n' > "$home/data/task-a/report.md"
  mkdir -p "$home/.agents/skills/tracked-skill"
  printf -- '---\nname: tracked-skill\ndescription: t\n---\n' > "$home/.agents/skills/tracked-skill/SKILL.md"
  git -C "$home" add .agents
  git -C "$home" -c user.name=t -c user.email=t@example.invalid commit -qm tracked
  fm_touch_epoch "$OLD" "$home/.agents/skills/tracked-skill/SKILL.md"
  printf '%s\n' "$home"
}

test_stale_listing_uses_ledger_and_pins() {
  local home out
  home=$(new_home stale)
  install_skill "$home" 1
  install_skill "$home" briefed-skill
  install_skill "$home" 01
  install_skill "$home" pinned-skill

  mkdir -p "$home/data/task-b"
  printf 'Load the "briefed-skill" skill before editing.\n' > "$home/data/task-b/brief.md"
  printf 'Mentions idle-skill-two only.\n' > "$home/data/task-b/notes.md"
  curator "$home" used 01 >/dev/null
  curator "$home" pin pinned-skill >/dev/null

  if curator "$home" list >/dev/null 2>&1; then fail "removed inventory command succeeded"; fi

  out=$(curator "$home" stale)
  assert_not_contains "$out" "via=" "stale report retained the source label"
  assert_not_contains "$out" "tracked-skill" "tracked skill appeared in the stale report"
  assert_contains "$out" "stale skill=1 " "numerically similar name refreshed idle skill"
  assert_contains "$out" "idle_days=45" "idle days not computed from the aged record"
  assert_contains "$out" "stale skill=briefed-skill" "brief mention refreshed last use"
  assert_not_contains "$out" "skill=01 " "recorded use reported stale"
  assert_not_contains "$out" "stale skill=pinned-skill" "pinned skill reported stale"
  assert_contains "$out" "local_skills=4 stale=2 pinned_idle=1 threshold_days=30" "summary wrong"
  assert_present "$home/.agents/skills/1/SKILL.md" "stale listing moved a skill"

  if curator "$home" stale --days 60 >/dev/null 2>&1; then fail "stale accepted a threshold override"; fi
  mv "$home/state/local-skills/usage.tsv" "$home/state/local-skills/usage.saved"
  mkdir "$home/state/local-skills/usage.tsv"
  if out=$(curator "$home" archive --stale 2>&1); then fail "archive accepted an unreadable ledger"; fi
  assert_contains "$out" "cannot read private usage ledger" "unreadable ledger was not reported"
  assert_present "$home/.agents/skills/1/SKILL.md" "archive used an incomplete stale set"
  pass "staleness uses the common threshold, explicit usage, and pins"
}

test_running_watcher_reports_newly_stale_skill() {
  local home skill
  home=$(new_home watch)
  install_skill "$home" preview-release
  skill="$home/.agents/skills/preview-release/SKILL.md"
  fm_touch_epoch "$NOW" "$skill"
  mkdir -p "$home/tmux"
  fm_test_track_watcher_state "$home/state"
  env -u TMUX -u TMUX_PANE FM_HOME="$home" FM_BACKEND=tmux TMUX_TMPDIR="$home/tmux" \
    FM_POLL=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 python3 - "$ROOT/bin" "$skill" <<'PY'
import os
from pathlib import Path
import re
import subprocess
import sys
import time

bin_dir, skill = map(Path, sys.argv[1:])
state = Path(os.environ["FM_HOME"]) / "state"
queue = state / ".wake-queue"
sweep = state / ".last-check"
notice = "check: STALE LOCAL SKILL preview-release"


def wait_for_sweep(watcher, after):
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline and watcher.poll() is None:
        if sweep.exists() and sweep.stat().st_mtime > after:
            return
        time.sleep(0.05)
    raise AssertionError(f"watcher did not complete a check sweep, exit={watcher.poll()}")


def watch():
    return subprocess.Popen(["bash", bin_dir / "fm-watch.sh"], stdout=subprocess.PIPE, text=True)


def stop(watcher):
    if watcher.poll() is None:
        watcher.terminate()
        try:
            watcher.wait(timeout=5)
        except subprocess.TimeoutExpired:
            watcher.kill()
            watcher.wait()


# The 30-day curator contract requires a notice only after the skill becomes
# idle. Change the last edit time after a completed sweep to avoid a real delay.
with watch() as watcher:
    try:
        wait_for_sweep(watcher, 0)
        assert not queue.exists(), "fresh skill unexpectedly queued a wake"
        os.utime(skill, (int(time.time()) - 30 * 86400,) * 2)
        out, _ = watcher.communicate(timeout=20)
        assert watcher.returncode == 0, f"watcher failed: {out}"
        assert notice in out and "idle_days=30" in out, out
    finally:
        stop(watcher)

assert notice in queue.read_text(), "watcher did not durably queue the notice"
assert skill.is_file(), "watcher archived the skill without approval"

drain = ["bash", bin_dir / "fm-wake-drain.sh"]
report = subprocess.run(drain, capture_output=True, text=True, check=True)
ack = re.search(r"--ack-through ([0-9]+) --recovery-generation ([^\s]+)", report.stderr)
assert ack is not None, report.stderr
subprocess.run([*drain, "--ack-through", ack[1], "--recovery-generation", ack[2]], check=True)
with watch() as watcher:
    try:
        wait_for_sweep(watcher, sweep.stat().st_mtime)
        assert not queue.exists() or notice not in queue.read_text(), "stale notice repeated after rearm"
    finally:
        stop(watcher)
PY
  pass "the running watcher wakes once for a newly stale skill and leaves it installed"
}

assert_asset_modes() {
  ruby -e '
    root = ARGV.fetch(0)
    { "." => 0700, "SKILL.md" => 0600, "references" => 0755,
      "references/notes.md" => 0644, "references/check.sh" => 0755 }.each do |name, mode|
      path = File.join(root, name)
      abort "unexpected mode on #{path}" unless (File.stat(path).mode & 0777) == mode
    end
  ' "$1"
}

test_archive_and_restore_exact_skill_with_private_assets() {
  local home out base archive ledger expected
  home=$(new_home archive)
  install_skill "$home" mesh
  install_skill "$home" mesh-3
  install_skill "$home" pinned-skill
  install_skill "$home" active-skill
  curator "$home" used active-skill >/dev/null
  curator "$home" pin pinned-skill >/dev/null
  base="$home/.agents/skills/mesh"
  ledger="$home/state/local-skills/usage.tsv"
  printf -- '---\nname: mesh # local note\ndescription: >-\n  Existing mesh procedure.\n---\n\nSteps.\n' > "$base/SKILL.md"
  mkdir "$base/references"
  printf 'existing private reference\n' > "$base/references/notes.md"
  printf '#!/bin/sh\nprintf "skill check ran\\n"\n' > "$base/references/check.sh"
  chmod 755 "$base/references/check.sh"
  fm_touch_epoch "$OLD" "$base/SKILL.md"
  expected="$TMP_ROOT/before-archive"
  cp -R "$base" "$expected"

  if curator "$home" archive active-skill >/dev/null 2>&1; then fail "named archive succeeded"; fi
  if curator "$home" archive --stale --days 0 >/dev/null 2>&1; then fail "archive accepted a threshold override"; fi

  out=$(curator "$home" archive --stale)
  assert_contains "$out" "archived skill=mesh kept=state/local-skills/archive/mesh-" "stale archive not reported"
  assert_contains "$out" "archived skill=mesh-3 " "similarly named stale skill not archived"
  assert_absent "$base" "archived skill still installed"
  assert_present "$home/.agents/skills/active-skill/SKILL.md" "active skill archived"
  assert_present "$home/.agents/skills/pinned-skill/SKILL.md" "pinned skill archived"
  assert_present "$home/.agents/skills/tracked-skill/SKILL.md" "tracked skill archived"
  assert_no_grep $'\tarchived\t' "$ledger" "archive appended a usage event"
  archive=$(printf '%s\n' "$home"/state/local-skills/archive/mesh-????????T??????Z)
  diff -r "$expected" "$archive" || fail "archive changed the original skill tree"
  assert_asset_modes "$archive"

  printf '!/.agents/skills/mesh/\n/.agents/skills/mesh/SKILL.md\n' >> "$home/.gitignore"
  if out=$(curator "$home" restore mesh 2>&1); then fail "restore into a partially ignored directory succeeded"; fi
  assert_contains "$out" "is not ignored" "whole-directory ignore failure not reported"
  assert_absent "$base" "failed restore left content"
  diff -r "$expected" "$archive" || fail "refused restore changed the archived tree"
  assert_asset_modes "$archive"
  printf '/state/\n/data/\n' > "$home/.gitignore"

  mv "$ledger" "$ledger.saved"
  mkdir "$ledger"
  if out=$(curator "$home" restore mesh 2>&1); then fail "restore succeeded without recording usage"; fi
  assert_contains "$out" "could not record restored" "restore usage failure not reported"
  assert_absent "$base" "failed restore left a colliding install"
  diff -r "$expected" "$archive" || fail "failed usage write did not roll back the restore"
  assert_asset_modes "$archive"
  rmdir "$ledger"
  mv "$ledger.saved" "$ledger"

  out=$(curator "$home" restore mesh)
  assert_contains "$out" "restored skill=.agents/skills/mesh/SKILL.md" "exact name restore not reported"
  diff -r "$expected" "$base" || fail "restore changed the original skill tree"
  assert_absent "$archive" "successful restore retained a duplicate"
  assert_asset_modes "$base"
  assert_equals "skill check ran" "$("$base/references/check.sh")" "restored asset could not run"
  git -C "$home" check-ignore -q -- .agents/skills/mesh/references/notes.md || fail "restored reference was not ignored"
  assert_not_contains "$(curator "$home" stale)" "skill=mesh " "restored skill still stale"
  if out=$(curator "$home" restore mesh 2>&1); then fail "restore over an installed skill succeeded"; fi
  assert_contains "$out" "no recoverable archived copy" "consumed archive still offered for restore"
  curator "$home" unpin pinned-skill >/dev/null
  assert_contains "$(curator "$home" archive --stale)" "archived skill=pinned-skill " "unpinned stale skill not archived"
  pass "archival preserves private skill trees and restores the exact name through checked installation"
}

set -e
umask 022
fm_test_run \
  test_stale_listing_uses_ledger_and_pins \
  test_running_watcher_reports_newly_stale_skill \
  test_archive_and_restore_exact_skill_with_private_assets
