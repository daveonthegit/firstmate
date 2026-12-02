#!/usr/bin/env bash
# Behavioral coverage for bin/fm-skill-distill.sh: staging a local skill from a
# finished task's records, the placeholder and frontmatter gates, and the
# approval install into an excluded, untracked .agents/skills/<name>/.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-skill-distill)
DISTILL="$ROOT/bin/fm-skill-distill.sh"

new_home() {
  local home="$TMP_ROOT/$1"
  fm_git_init_commit "$home" >/dev/null
  mkdir -p "$home/data/task-a"
  printf 'Findings: run rojo build before publish.\n' > "$home/data/task-a/report.md"
  printf '%s\n' "$home"
}

distill() {
  local home=$1
  shift
  FM_HOME="$home" bash "$DISTILL" "$@"
}

write_body() {
  printf '# rojo-publish\n\n## Procedure\n\n1. Run rojo build.\n2. Publish.\n' > "$1"
}

test_draft_stages_spec_frontmatter_without_touching_skills() {
  local home out rc
  home=$(new_home draft)
  set +e
  out=$(distill "$home" draft missing-task rojo-publish --description 'Load when publishing a Rojo place.' 2>&1)
  rc=$?
  set -e
  expect_code 1 "$rc" "draft without task records"
  assert_contains "$out" "neither data/missing-task/report.md" "missing source not named"

  set +e
  out=$(distill "$home" draft task-a Bad_Name --description 'x' 2>&1)
  rc=$?
  set -e
  expect_code 2 "$rc" "invalid skill name"
  set +e
  out=$(distill "$home" draft task-a rojo-publish 2>&1)
  rc=$?
  set -e
  expect_code 2 "$rc" "missing description"

  out=$(distill "$home" draft task-a rojo-publish --description 'Load when publishing a Rojo place.')
  assert_contains "$out" "source=data/task-a/report.md" "draft did not name its source"
  local skill="$home/data/skill-drafts/rojo-publish/SKILL.md"
  assert_present "$skill" "draft SKILL.md not staged"
  assert_equals '---' "$(sed -n 1p "$skill")" "draft does not open with frontmatter"
  assert_grep 'name: rojo-publish' "$skill" "frontmatter name missing"
  assert_grep 'Load when publishing a Rojo place.' "$skill" "description missing"
  assert_grep 'distilled-from: "task-a"' "$skill" "provenance metadata missing"
  assert_absent "$home/.agents/skills/rojo-publish" "draft touched a skill path"
  assert_equals 'draft=rojo-publish task=task-a state=todo' "$(distill "$home" list)" "scaffold draft not listed as todo"

  set +e
  out=$(distill "$home" draft task-a rojo-publish --description 'again' 2>&1)
  rc=$?
  set -e
  expect_code 1 "$rc" "duplicate draft"
  pass "draft stages agentskills.io frontmatter from task records and never touches a skill path"
}

test_approve_gates_placeholders_and_installs_excluded_skill() {
  local home out rc body exclude
  home=$(new_home approve)
  distill "$home" draft task-a rojo-publish --description 'Load when publishing a Rojo place.' >/dev/null
  set +e
  out=$(distill "$home" approve rojo-publish 2>&1)
  rc=$?
  set -e
  expect_code 1 "$rc" "approve of a scaffold draft"
  assert_contains "$out" "fm-distill:todo" "placeholder gate not named"
  assert_absent "$home/.agents/skills/rojo-publish" "placeholder draft was installed"

  distill "$home" reject rojo-publish >/dev/null
  body="$TMP_ROOT/body.md"
  write_body "$body"
  distill "$home" draft task-a rojo-publish --description 'Load when publishing a Rojo place.' --body-file "$body" >/dev/null
  assert_equals 'draft=rojo-publish task=task-a state=ready' "$(distill "$home" list)" "filled draft not ready"
  out=$(distill "$home" approve rojo-publish)
  assert_contains "$out" "installed skill=.agents/skills/rojo-publish/SKILL.md" "approve did not report install"
  assert_present "$home/.agents/skills/rojo-publish/SKILL.md" "skill not installed"
  assert_grep '1. Run rojo build.' "$home/.agents/skills/rojo-publish/SKILL.md" "body not carried"
  exclude="$home/.git/info/exclude"
  assert_grep '/.agents/skills/rojo-publish/' "$exclude" "exclude line missing"
  assert_absent "$home/.gitignore" "approve wrote a .gitignore"
  git -C "$home" check-ignore -q -- .agents/skills/rojo-publish/SKILL.md || fail "installed skill is not ignored"
  assert_equals '' "$(git -C "$home" status --porcelain -- .agents)" "installed skill shows in git status"
  assert_absent "$home/data/skill-drafts/rojo-publish" "draft left behind after install"
  assert_grep $'\tinstalled\trojo-publish\ttask-a' "$home/data/local-skills/usage.tsv" "install not recorded"

  distill "$home" draft task-a other-skill --description 'Load when x.' --body-file "$body" >/dev/null
  sed -i.bak 's/^name: other-skill$/name: renamed/' "$home/data/skill-drafts/other-skill/SKILL.md"
  set +e
  out=$(distill "$home" approve other-skill 2>&1)
  rc=$?
  set -e
  expect_code 1 "$rc" "approve with mismatched frontmatter name"
  assert_contains "$out" "does not match directory name" "name mismatch not named"
  pass "approve refuses placeholder or mismatched drafts and installs an excluded, untracked skill"
}

test_approve_refuses_tracked_collision_and_rolls_back_unignorable_path() {
  local home out rc body before
  home=$(new_home collide)
  body="$TMP_ROOT/body2.md"
  write_body "$body"
  mkdir -p "$home/.agents/skills/tracked-skill"
  printf -- '---\nname: tracked-skill\ndescription: t\n---\n' > "$home/.agents/skills/tracked-skill/SKILL.md"
  git -C "$home" add .agents && git -C "$home" -c user.name=t -c user.email=t@example.invalid commit -qm tracked
  set +e
  out=$(distill "$home" draft task-a tracked-skill --description 'Load when y.' --body-file "$body" 2>&1)
  rc=$?
  set -e
  expect_code 1 "$rc" "draft over a tracked skill"

  printf '!/.agents/skills/neg-skill/\n' > "$home/.gitignore"
  distill "$home" draft task-a neg-skill --description 'Load when z.' --body-file "$body" >/dev/null
  before=$(cat "$home/.git/info/exclude")
  set +e
  out=$(distill "$home" approve neg-skill 2>&1)
  rc=$?
  set -e
  expect_code 1 "$rc" "approve where a negation re-includes the path"
  assert_contains "$out" "is not ignored" "ignore verification failure not named"
  assert_equals "$before" "$(cat "$home/.git/info/exclude")" "failed approve left its exclude line"
  assert_absent "$home/.agents/skills/neg-skill" "failed approve left content"
  assert_present "$home/data/skill-drafts/neg-skill/SKILL.md" "failed approve lost the draft"
  pass "approve refuses tracked names and leaves nothing behind when the path cannot be ignored"
}

test_reject_keeps_the_draft_recoverable() {
  local home out
  home=$(new_home reject)
  distill "$home" draft task-a rojo-publish --description 'Load when publishing.' >/dev/null
  out=$(distill "$home" reject rojo-publish)
  assert_contains "$out" "kept=data/skill-drafts/.rejected/rojo-publish-" "reject did not report the kept copy"
  assert_absent "$home/data/skill-drafts/rojo-publish" "rejected draft still staged"
  [ -n "$(find "$home/data/skill-drafts/.rejected" -name SKILL.md -path '*rojo-publish*')" ] \
    || fail "rejected draft was not kept"
  assert_equals '' "$(distill "$home" list)" "rejected draft still listed"
  pass "reject moves the draft aside without deleting it"
}

set -e
fm_test_run \
  test_draft_stages_spec_frontmatter_without_touching_skills \
  test_approve_gates_placeholders_and_installs_excluded_skill \
  test_approve_refuses_tracked_collision_and_rolls_back_unignorable_path \
  test_reject_keeps_the_draft_recoverable
