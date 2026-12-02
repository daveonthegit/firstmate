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
  if out=$(FM_DATA_OVERRIDE="$home/custom-records" distill "$home" draft missing-task 123 --description "$description" --body-file "$TMP_ROOT/body.md" 2>&1); then
    fail "draft without source records succeeded"
  fi
  assert_contains "$out" "$home/custom-records/missing-task/report.md" "configured records root not named"

  draft "$home" 123 >/dev/null
  ruby -rpsych -e '
    _, yaml, body = File.binread(ARGV[0]).split(/^---\n/, 3)
    fields = Psych.safe_load(yaml)
    abort "wrong skill fields" unless fields == { "name" => "123", "description" => ARGV[1] }
    abort "staging changed the body fixture" unless body == "\n" + File.binread(ARGV[2])
  ' "$skill" "$description" "$TMP_ROOT/body.md"
  ruby -e '
    abort "draft directory must have mode 0700" unless (File.stat(File.dirname(ARGV[0])).mode & 0777) == 0700
    ARGV.each { |path| abort "draft file must have mode 0600" unless (File.stat(path).mode & 0777) == 0600 }
  ' "$skill" "${skill%/*}/source"
  assert_equals 'task=task-a' "$(cat "${skill%/*}/source")" "draft provenance fields differ"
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
  ruby -e '
    abort "installed directory must have mode 0700" unless (File.stat(ARGV[0]).mode & 0777) == 0700
    abort "installed file must have mode 0600" unless (File.stat(ARGV[1]).mode & 0777) == 0600
  ' "$dest" "$dest/SKILL.md"
  assert_absent "$dest/SKILL.md.bak" "approval installed an unreviewed backup"
  assert_absent "$dest/source" "approval installed provenance alongside the skill"
  assert_absent "$draft_dir" "draft left behind after install"
  grep -Exq $'[0-9]+\tinstalled\trojo-publish' "$ledger" || fail "install not recorded with exactly three fields"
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

test_body_path_is_literal() {
  local home
  home=$(new_home literal-body)
  (
    cd "$home"
    printf 'Use the selected file.\n' > ./-
    printf 'Read stdin by mistake.\n' | distill "$home" draft task-a literal-body --description 'File test' --body-file - >/dev/null
  )
  assert_contains "$(distill "$home" show literal-body)" "Use the selected file." "draft used stdin instead of the selected path"
  pass "a literal dash body filename supplies procedure bytes"
}

test_stow_and_linked_exclusions_share_the_rollback_boundary() {
  local home linked file shim digest actual_grep abandoned_pid rollback_pid hook_pid offload_pid attempt
  home=$(new_home shared-exclude)
  linked="$TMP_ROOT/linked"
  git -C "$home" worktree add -q -b linked "$linked"
  printf '/.agents/skills/existing/\n' >> "$home/.git/info/exclude"
  printf '!/.agents/skills/neg-skill/\n' >> "$home/.gitignore"
  draft "$home" neg-skill >/dev/null
  digest=$(review_digest "$home" neg-skill)
  file="$TMP_ROOT/stow.md"
  printf -- '---\nname: Legacy\ndescription: Stow fixture.\n---\n\nApproved stow bytes.\n' > "$file"
  actual_grep=$(command -v grep)
  shim="$TMP_ROOT/shared-shim"
  mkdir "$shim"
  cat > "$shim/grep" <<'BASH'
#!/usr/bin/env bash
if [ "$1" != -vxF ]; then exec "$REAL_GREP" "$@"; fi
"$REAL_GREP" "$@" || exit "$?"
lock="${@: -1}.fm-local-skills.lock.d"
if mkdir "$lock" 2>/dev/null; then
  rmdir "$lock"
  exit 2
fi
touch "$COORDINATION/rollback-ready"
for ((n=0; n<100; n++)); do
  [ ! -f "$COORDINATION/release" ] || exit 0
  sleep 0.05
done
exit 2
BASH
  printf '#!/usr/bin/env bash\nexit 127\n' > "$shim/perl"
  chmod +x "$shim/grep" "$shim/perl"
  PATH="$shim:$PATH" REAL_GREP="$actual_grep" bash -c '
    set -e
    . "$1"
    exclude=$(fm_git_exclude_file "$2")
    fm_git_exclude_lock "$exclude"
    touch "$3"
    exec sleep 30
  ' _ "$ROOT/bin/fm-git-exclude-lib.sh" "$linked" "$shim/holder-ready" &
  abandoned_pid=$!
  for ((attempt=0; attempt<100; attempt++)); do
    [ ! -f "$shim/holder-ready" ] || break
    sleep 0.05
  done
  kill -KILL "$abandoned_pid" 2>/dev/null || true
  wait "$abandoned_pid" 2>/dev/null || true
  assert_present "$shim/holder-ready" "interrupted writer did not acquire the linked exclusion lock"

  PATH="$shim:$PATH" REAL_GREP="$actual_grep" COORDINATION="$shim" \
    distill "$home" approve neg-skill "$digest" > "$shim/approve.log" 2>&1 &
  rollback_pid=$!
  for ((attempt=0; attempt<100; attempt++)); do
    [ ! -f "$shim/rollback-ready" ] || break
    sleep 0.05
  done
  if [ ! -f "$shim/rollback-ready" ]; then
    fail "approval rollback did not reach the locked filter: $(cat "$shim/approve.log")"
  fi
  (
    export PATH="$shim:$PATH" REAL_GREP="$actual_grep"
    # shellcheck source=bin/fm-git-exclude-lib.sh
    . "$ROOT/bin/fm-git-exclude-lib.sh"
    exclude=$(fm_git_exclude_file "$linked")
    touch "$shim/hook-ready"
    fm_git_exclude_lock "$exclude"
    fm_git_exclude_append "$exclude" '.fm-test-hook' >/dev/null
  ) &
  hook_pid=$!
  distill "$home" offload 'Legacy[stow]' "$file" > "$shim/stow.log" 2>&1 &
  offload_pid=$!
  for ((attempt=0; attempt<100; attempt++)); do
    [ ! -f "$shim/hook-ready" ] || break
    sleep 0.05
  done
  touch "$shim/release"
  assert_present "$shim/hook-ready" "linked hook writer did not reach the shared boundary"
  if wait "$rollback_pid"; then fail "approval succeeded in a re-included directory"; fi
  wait "$hook_pid" || fail "linked hook exclusion failed"
  wait "$offload_pid" || fail "$(cat "$shim/stow.log")"
  assert_absent "$home/.git/info/exclude.fm-local-skills.lock.d" "finished writers left the exclusion lock behind"
  assert_not_contains "$(cat "$shim/approve.log")" "could not remove" "rollback failed to remove its own rule"
  git -C "$linked" check-ignore -q -- .fm-test-hook || fail "rollback lost the linked hook exclusion"
  git -C "$home" check-ignore -q -- '.agents/skills/Legacy[stow]/SKILL.md' || fail "stow skill is stageable"
  cmp "$file" "$home/.agents/skills/Legacy[stow]/SKILL.md" || fail "stow altered the approved bytes"
  if distill "$home" offload 'Legacy[stow]' "$TMP_ROOT/body.md" >/dev/null 2>&1; then
    fail "stow overwrote a published skill"
  fi
  pass "writers recover interrupted locks and preserve concurrent exclusions through rollback"
}

test_offload_works_without_ruby_or_node() {
  local home shim file out
  home=$(new_home ruby-free)
  shim="$TMP_ROOT/no-ruby"
  mkdir "$shim"
  printf '#!/usr/bin/env bash\nexit 127\n' > "$shim/ruby"
  cp "$shim/ruby" "$shim/node"
  chmod +x "$shim/ruby" "$shim/node"
  file="$TMP_ROOT/ruby-free-skill.md"
  printf -- '---\nname: ruby-free\ndescription: Offload fixture.\n---\n\nProcedure bytes.\n' > "$file"
  PATH="$shim:$PATH" distill "$home" offload ruby-free "$file" >/dev/null
  cmp "$file" "$home/.agents/skills/ruby-free/SKILL.md" || fail "offload lost skill bytes without Ruby or Node"
  if out=$(PATH="$shim:$PATH" draft "$home" another-skill 2>&1); then
    fail "draft unexpectedly worked without a YAML parser"
  fi
  assert_contains "$out" "require Ruby with Psych and Digest" "missing YAML prerequisite was not reported"
  pass "offload needs neither Ruby nor Node and drafting names its YAML prerequisite"
}

test_home_updates_refuse_private_skill_collisions() (
  local primary incoming secondmate sidecar_target target revision home before out rel sidecar file
  # shellcheck source=bin/fm-ff-lib.sh
  . "$ROOT/bin/fm-ff-lib.sh"
  primary=$(new_home update-collision)
  incoming="$TMP_ROOT/incoming"
  secondmate="$TMP_ROOT/diverged"
  rel=".agents/skills/deploy-check/SKILL.md"
  sidecar="${rel%/*}/references/reference.md"
  file="$TMP_ROOT/private-skill.md"
  printf -- '---\nname: deploy-check\ndescription: Private fixture.\n---\n\nSole approved private copy.\n' > "$file"

  git -C "$primary" add .gitignore
  git -C "$primary" -c user.name=Test -c user.email=test@example.com commit -qm 'Ignore local state'
  git -C "$primary" worktree add -q -b incoming "$incoming"
  git -C "$primary" worktree add -q --detach "$secondmate"
  git -C "$secondmate" -c user.name=Test -c user.email=test@example.com commit -q --allow-empty -m 'Redundant local commit'
  mkdir -p "$incoming/${sidecar%/*}"
  printf 'upstream reference\n' > "$incoming/$sidecar"
  git -C "$incoming" add "$sidecar"
  git -C "$incoming" -c user.name=Test -c user.email=test@example.com commit -qm 'Add tracked reference'
  sidecar_target=$(git -C "$incoming" rev-parse HEAD)
  printf 'upstream tracked skill\n' > "$incoming/$rel"
  git -C "$incoming" add "$rel"
  git -C "$incoming" -c user.name=Test -c user.email=test@example.com commit -qm 'Add tracked skill'
  target=$(git -C "$incoming" rev-parse HEAD)

  for home in "$primary" "$secondmate"; do
    set --
    if [ "$home" = "$secondmate" ]; then
      set -- yes yes secondmate "$primary/state"
    fi
    distill "$home" offload deploy-check "$file" >/dev/null
    before=$(git -C "$home" rev-parse HEAD)
    for revision in "$sidecar_target" "$target"; do
      out=$(ff_target "$home" test-home "$revision" "$@")
      assert_equals "$before" "$(git -C "$home" rev-parse HEAD)" "refused update moved HEAD"
      cmp "$file" "$home/$rel" || fail "refused update changed the private skill"
      assert_absent "$home/$sidecar" "refused update installed a tracked reference"
      assert_contains "$out" "conflicts with private local skill" "update did not explain the private skill collision"
    done
    mv "$home/${rel%/*}" "$TMP_ROOT/saved-${home##*/}"
    ff_target "$home" test-home "$target" "$@" >/dev/null
    assert_equals "$target" "$(git -C "$home" rev-parse HEAD)" "update with the obstruction removed did not advance"
    assert_equals "upstream tracked skill" "$(cat "$home/$rel")" "update did not install upstream skill"
    assert_equals "upstream reference" "$(cat "$home/$sidecar")" "update did not install upstream reference"
  done
  pass "both home update transitions preserve private collisions and advance without them"
)

set -e
umask 022
write_body "$TMP_ROOT/body.md"
fm_test_run \
  test_draft_stages_valid_private_frontmatter \
  test_approval_installs_only_reviewed_bytes_and_can_retry \
  test_review_and_approval_reject_invalid_parsed_fields \
  test_approval_refuses_git_collisions_and_rejection_clears_queue \
  test_failed_rollback_filter_preserves_exclude_rules \
  test_body_path_is_literal \
  test_stow_and_linked_exclusions_share_the_rollback_boundary \
  test_offload_works_without_ruby_or_node \
  test_home_updates_refuse_private_skill_collisions
