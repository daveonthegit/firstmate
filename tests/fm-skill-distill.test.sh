#!/usr/bin/env bash
# Behavioral coverage for bin/fm-skill-distill.sh: staging a local skill from a
# finished task's records, parsed frontmatter and byte-bound review, and the
# approval install into an excluded, untracked .agents/skills/<name>/.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-skill-distill)
DISTILL="$ROOT/bin/fm-skill-distill.sh"

new_home() {
  local home="$TMP_ROOT/$1"
  fm_git_init_commit "$home" >/dev/null
  printf '/state/\n/data/\n' > "$home/.gitignore"
  fm_git_init_commit "$home/data" >/dev/null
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

draft() {
  local home=$1 name=$2
  distill "$home" draft task-a "$name" --description 'Load when publishing: Rojo # places.' --body-file "$TMP_ROOT/body.md"
}

review_digest() {
  distill "$1" show "$2" | sed -n 's/^approval_digest=//p'
}

test_draft_stages_valid_private_frontmatter() {
  local home out skill description blank
  home=$(new_home draft)
  skill="$home/state/local-skills/drafts/123/SKILL.md"
  description='Load when publishing: Rojo # places.'

  if out=$(distill "$home" draft task-a 123 --description "$description" 2>&1); then
    fail "draft without a body succeeded"
  fi
  assert_contains "$out" "--body-file" "missing body requirement not reported"
  blank="$TMP_ROOT/blank.md"
  printf ' \t\n' > "$blank"
  if out=$(distill "$home" draft task-a 123 --description "$description" --body-file "$blank" 2>&1); then
    fail "draft with a whitespace-only procedure succeeded"
  fi
  assert_contains "$out" "procedure body must contain" "blank procedure rejection not reported"
  assert_absent "$skill" "blank draft entered the queue"
  if out=$(distill "$home" draft task-a 123 --description $'bad\rdescription' --body-file "$TMP_ROOT/body.md" 2>&1); then
    fail "description with a carriage return was accepted"
  fi
  assert_absent "$skill" "invalid draft left content behind"
  if out=$(distill "$home" draft missing-task 123 --description "$description" --body-file "$TMP_ROOT/body.md" 2>&1); then
    fail "draft without source records succeeded"
  fi
  assert_contains "$out" "neither data/missing-task/report.md" "missing source not named"

  out=$(draft "$home" 123)
  assert_contains "$out" "source=data/task-a/report.md" "draft did not name its source"
  ruby -rpsych -e '
    _, yaml, body = File.binread(ARGV[0]).split(/^---\n/, 3)
    fields = Psych.safe_load(yaml)
    abort "wrong skill fields" unless fields == { "name" => "123", "description" => ARGV[1] }
    abort "staging changed the body fixture" unless body == "\n" + File.binread(ARGV[2])
  ' "$skill" "$description" "$TMP_ROOT/body.md"
  assert_equals 'draft=123 task=task-a' "$(distill "$home" list)" "staged draft not listed"
  assert_absent "$home/.agents/skills/123" "draft touched a skill path"
  git -C "$home/data" add -A -- .
  assert_equals 'task-a/report.md' "$(git -C "$home/data" diff --cached --name-only)" "private draft entered the records index"
  git -C "$home" check-ignore -q -- "state/local-skills/drafts/123/SKILL.md" || fail "draft is not ignored"
  if draft "$home" 123; then fail "duplicate draft succeeded"; fi
  pass "staging requires source and body and emits private, typed YAML"
}

test_approval_installs_only_reviewed_bytes_and_can_retry() {
  local home draft_dir dest digest out reviewed expected ledger
  home=$(new_home approve)
  draft_dir="$home/state/local-skills/drafts/rojo-publish"
  dest="$home/.agents/skills/rojo-publish"
  ledger="$home/state/local-skills/usage.tsv"
  reviewed="$TMP_ROOT/reviewed.md"
  draft "$home" rojo-publish >/dev/null
  expected="$TMP_ROOT/before-review.md"
  cp "$draft_dir/SKILL.md" "$expected"
  distill "$home" show rojo-publish > "$reviewed"
  digest=$(sed -n 's/^approval_digest=//p' "$reviewed")
  ruby -rdigest -e '
    bytes = File.binread(ARGV[0])
    body, digest = bytes.split(/\napproval_digest=(?=[0-9a-f]{64}\n\z)/, 2)
    expected = File.binread(ARGV[1])
    abort "show dropped or changed the staged bytes" unless body == expected
    abort "show did not bind its exact content" unless Digest::SHA256.hexdigest(expected) == digest.chomp
  ' "$reviewed" "$expected"
  printf '\nNew steps the captain did not review.\n' >> "$draft_dir/SKILL.md"
  if out=$(distill "$home" approve rojo-publish "$digest" 2>&1); then
    fail "approval installed a changed draft"
  fi
  assert_contains "$out" "draft changed since review" "digest mismatch not reported"
  assert_absent "$dest" "changed draft was installed"

  cp "$expected" "$draft_dir/SKILL.md"
  cp "$expected" "$draft_dir/SKILL.md.bak"
  mkdir "$ledger"
  if out=$(distill "$home" approve rojo-publish "$digest" 2>&1); then
    fail "approval succeeded without recording usage"
  fi
  assert_contains "$out" "could not record installed" "usage failure not reported"
  assert_absent "$dest" "failed approval left a colliding install"
  assert_present "$draft_dir/SKILL.md" "failed approval lost the draft"
  rmdir "$ledger"

  out=$(distill "$home" approve rojo-publish "$digest")
  assert_contains "$out" "installed skill=.agents/skills/rojo-publish/SKILL.md" "approve did not report install"
  cmp "$expected" "$dest/SKILL.md" || fail "installed bytes differ from review"
  assert_absent "$dest/SKILL.md.bak" "approval installed an unreviewed backup"
  assert_absent "$dest/source" "approval installed provenance alongside the skill"
  assert_absent "$draft_dir" "draft left behind after install"
  assert_grep $'\tinstalled\trojo-publish\ttask-a' "$ledger" "install not recorded"
  assert_equals '' "$(git -C "$home" status --porcelain -- .agents state)" "private content shows in git status"
  pass "approval binds reviewed bytes, excludes sidecars, and can retry a usage failure"
}

assert_invalid_review() {
  local home=$1 file=$2 digest
  if distill "$home" show typed >/dev/null 2>&1; then fail "show accepted an invalid draft"; fi
  digest=$(ruby -rdigest -e 'puts Digest::SHA256.file(ARGV[0]).hexdigest' "$file")
  if distill "$home" approve typed "$digest" 2>/dev/null; then
    fail "approval accepted an invalid draft with a matching digest"
  fi
  assert_absent "$home/.agents/skills/typed" "invalid draft reached the skills directory"
}

test_review_and_approval_reject_invalid_parsed_fields() {
  local home file fields
  home=$(new_home yaml)
  draft "$home" typed >/dev/null
  file="$home/state/local-skills/drafts/typed/SKILL.md"
  for fields in $'name: typed\ndescription: [procedure]' $'name: typed\ndescription: null' \
    $'name: typed\ndescription: first\ndescription: second' $'name: other\ndescription: procedure' \
    $'name: typed\ndescription: procedure\nmetadata: {edition: "2"}' \
    $'name: typed\ndescription: procedure\ncompatibility: []' \
    $'name: typed\ndescription: procedure\ncustom: value' \
    $'name: typed\ndescription: |-\n  one\n  two'; do
    printf -- '---\n%s\n---\n\nSteps.\n' "$fields" > "$file"
    assert_invalid_review "$home" "$file"
  done
  printf -- '---\nname: typed\ndescription: procedure\n---\n \t\n' > "$file"
  assert_invalid_review "$home" "$file"
  pass "review and approval validate parsed YAML even with a matching digest"
}

test_approval_refuses_git_collisions_and_rejection_clears_queue() {
  local home out digest
  home=$(new_home collide)
  mkdir -p "$home/.agents/skills/tracked-skill"
  printf 'tracked skill\n' > "$home/.agents/skills/tracked-skill/SKILL.md"
  git -C "$home" add .agents
  if draft "$home" tracked-skill; then fail "draft over a tracked skill succeeded"; fi

  printf '!/.agents/skills/neg-skill/\n/.agents/skills/neg-skill/SKILL.md\n' >> "$home/.gitignore"
  draft "$home" neg-skill >/dev/null
  digest=$(review_digest "$home" neg-skill)
  if out=$(distill "$home" approve neg-skill "$digest" 2>&1); then
    fail "approve into a partially ignored directory succeeded"
  fi
  assert_contains "$out" "is not ignored" "ignore failure not reported"
  assert_absent "$home/.agents/skills/neg-skill" "failed approve left content"
  distill "$home" reject neg-skill >/dev/null
  assert_equals '' "$(distill "$home" list)" "rejected draft still listed"
  assert_equals '' "$(ls -A "$home/state/local-skills/drafts")" "rejected draft still retained"
  pass "Git collisions and partially ignored directories are refused and rejection clears the draft"
}

test_failed_rollback_filter_preserves_exclude_rules() {
  local home digest out shim actual_grep
  home=$(new_home filter)
  printf '/.agents/skills/existing/\n' >> "$home/.git/info/exclude"
  printf '!/.agents/skills/neg-skill/\n' >> "$home/.gitignore"
  draft "$home" neg-skill >/dev/null
  digest=$(review_digest "$home" neg-skill)
  actual_grep=$(command -v grep)
  shim="$TMP_ROOT/filter-bin"
  mkdir "$shim"
  cat > "$shim/grep" <<'BASH'
#!/usr/bin/env bash
[ "$1" != -vxF ] || exit 2
exec "$REAL_GREP" "$@"
BASH
  chmod +x "$shim/grep"
  if out=$(PATH="$shim:$PATH" REAL_GREP="$actual_grep" distill "$home" approve neg-skill "$digest" 2>&1); then
    fail "approval succeeded in a re-included directory"
  fi
  assert_contains "$out" "could not remove the unused rule" "rollback read error was hidden"
  git -C "$home" check-ignore -q -- .agents/skills/existing/SKILL.md || fail "rollback lost another skill's ignore rule"
  assert_absent "$home/.agents/skills/neg-skill" "failed install left content"
  pass "rollback filter errors preserve other skills' effective Git exclusion"
}

set -e
write_body "$TMP_ROOT/body.md"
fm_test_run \
  test_draft_stages_valid_private_frontmatter \
  test_approval_installs_only_reviewed_bytes_and_can_retry \
  test_review_and_approval_reject_invalid_parsed_fields \
  test_approval_refuses_git_collisions_and_rejection_clears_queue \
  test_failed_rollback_filter_preserves_exclude_rules
