#!/usr/bin/env bash
# fm-skill-distill.sh - stage a local skill distilled from a finished task, and
# install it only on the captain's approval.
#
# Usage:
#   fm-skill-distill.sh draft <task-id> <name> --description <text> [--body-file <path>]
#   fm-skill-distill.sh list
#   fm-skill-distill.sh show <name>
#   fm-skill-distill.sh approve <name>
#   fm-skill-distill.sh reject <name>
#   fm-skill-distill.sh --help
#
# draft requires data/<task-id>/report.md or data/<task-id>/journal.md and
#   writes an agentskills.io-compatible data/skill-drafts/<name>/SKILL.md
#   (frontmatter: name, description, metadata.distilled-from,
#   metadata.distilled-at) plus data/skill-drafts/<name>.source provenance.
#   --description is the skill's whole load trigger, one line, 1-1024 chars.
#   --body-file supplies the distilled procedure; without it the body is a
#   scaffold whose fm-distill:todo markers block approval until replaced.
#   It prints the source paths to distill from. It never touches a skill path.
# list prints each staged draft: name, source task, and ready or todo.
# show prints a draft's SKILL.md for the captain to review.
# approve is run only after the captain's explicit approval of that named
#   draft. It re-validates the draft, refuses a name tracked in the home clone
#   or already present under .agents/skills/, appends /.agents/skills/<name>/
#   to the home clone's repository-local exclude file (never .gitignore),
#   verifies the path is ignored, then places the skill and records
#   `installed` in data/local-skills/usage.tsv. Any failure leaves neither
#   content nor an exclude line behind. The draft is removed once installed.
# reject moves a draft to data/skill-drafts/.rejected/<name>-<stamp>/.
#
# home_root is $FM_HOME when set, otherwise the Firstmate code root.
# bin/fm-local-skill-lib.sh owns the record layout and the install order;
# bin/fm-skill-curator.sh owns usage, staleness, and archival.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-}"
DATA="${FM_DATA_OVERRIDE:-${FM_HOME:-$FM_ROOT}/data}"
FM_LOCAL_SKILL_PROG=skill-distill

# shellcheck source=bin/fm-local-skill-lib.sh
. "$SCRIPT_DIR/fm-local-skill-lib.sh"

DRAFTS="$DATA/skill-drafts"

usage() {
  sed -n '2,32{s/^# \{0,1\}//;p;}' "$0"
}

need_name() {
  if ! fm_local_skill_valid_name "$1"; then
    fm_local_skill_err "invalid skill name '$1' (1-64 of a-z 0-9 -, no leading, trailing, or doubled hyphen)"
    exit 2
  fi
}

need_draft() {
  if [ ! -d "$DRAFTS/$1" ] || [ -L "$DRAFTS/$1" ]; then
    fm_local_skill_err "no staged draft named '$1'"
    exit 1
  fi
}

cmd_draft() {
  local task=${1:-} name=${2:-} desc='' body='' root sources='' f
  [ -n "$task" ] && [ -n "$name" ] || { usage >&2; exit 2; }
  shift 2
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --description) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; desc=$2; shift 2 ;;
      --body-file) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; body=$2; shift 2 ;;
      *) usage >&2; exit 2 ;;
    esac
  done
  need_name "$name"
  case "$task" in
    ''|.*|*[!A-Za-z0-9._-]*) fm_local_skill_err "invalid task id '$task'"; exit 2 ;;
  esac
  case "$desc" in
    *$'\n'*|'') fm_local_skill_err "--description must be one non-empty line"; exit 2 ;;
  esac
  if [ "${#desc}" -gt 1024 ]; then
    fm_local_skill_err "--description exceeds 1024 characters"
    exit 2
  fi
  for f in report.md journal.md; do
    [ -f "$DATA/$task/$f" ] && sources="$sources data/$task/$f"
  done
  if [ -z "$sources" ]; then
    fm_local_skill_err "task '$task' has neither data/$task/report.md nor data/$task/journal.md to distill from"
    exit 1
  fi
  if [ -n "$body" ] && [ ! -f "$body" ]; then
    fm_local_skill_err "--body-file $body is not a readable file"
    exit 2
  fi
  root=$(fm_local_skill_home_root)
  if [ -e "$DRAFTS/$name" ] || [ -L "$DRAFTS/$name" ]; then
    fm_local_skill_err "a draft named '$name' is already staged"
    exit 1
  fi
  if [ -e "$root/.agents/skills/$name" ] || { git -C "$root" rev-parse >/dev/null 2>&1 && fm_local_skill_tracked "$root" "$name"; }; then
    fm_local_skill_err ".agents/skills/$name already exists or is tracked; pick another name"
    exit 1
  fi
  mkdir -p "$DRAFTS/$name"
  {
    printf -- '---\nname: %s\ndescription: >-\n  %s\nmetadata:\n' "$name" "$desc"
    printf '  distilled-from: "%s"\n  distilled-at: "%s"\n---\n\n' "$task" "$(date -u +%Y-%m-%d)"
    if [ -n "$body" ]; then
      cat "$body"
    else
      printf '# %s\n\n' "$name"
      printf '## When to use\n\n<!-- fm-distill:todo: the situations that call for this procedure -->\n\n'
      printf '## Procedure\n\n<!-- fm-distill:todo: the reusable steps, without task chronology or private evidence -->\n'
    fi
  } > "$DRAFTS/$name/SKILL.md"
  printf 'task=%s\nsources=%s\ndrafted_at=%s\n' "$task" "${sources# }" "$(date +%s)" > "$DRAFTS/$name.source"
  printf 'staged draft=data/skill-drafts/%s/SKILL.md\n' "$name"
  for f in $sources; do
    printf 'source=%s\n' "$f"
  done
  printf 'next: fill the draft, then ask the captain to approve it before running approve\n'
}

cmd_list() {
  local dir name task state
  [ -d "$DRAFTS" ] || return 0
  for dir in "$DRAFTS"/*/; do
    [ -d "$dir" ] || continue
    name=$(basename "$dir")
    task=$(sed -n 's/^task=//p' "$DRAFTS/$name.source" 2>/dev/null || true)
    if fm_local_skill_validate "$DRAFTS/$name" "$name" 2>/dev/null; then
      state=ready
    else
      state=todo
    fi
    printf 'draft=%s task=%s state=%s\n' "$name" "${task:-unknown}" "$state"
  done
}

cmd_approve() {
  local name=$1 root task
  need_name "$name"
  need_draft "$name"
  fm_local_skill_validate "$DRAFTS/$name" "$name" || exit 1
  root=$(fm_local_skill_home_root)
  fm_local_skill_install "$root" "$DRAFTS/$name" "$name" || exit 1
  task=$(sed -n 's/^task=//p' "$DRAFTS/$name.source" 2>/dev/null || true)
  fm_local_skill_record installed "$name" "${task:-unknown}"
  rm -rf "${DRAFTS:?}/$name"
  rm -f "$DRAFTS/$name.source"
  printf 'installed skill=.agents/skills/%s/SKILL.md exclude=%s\n' "$name" "$(fm_local_skill_exclude_line "$name")"
}

cmd_reject() {
  local name=$1 dest
  need_name "$name"
  need_draft "$name"
  dest="$DRAFTS/.rejected/$name-$(fm_local_skill_stamp)"
  mkdir -p "$dest"
  mv "$DRAFTS/$name" "$dest/$name"
  [ ! -f "$DRAFTS/$name.source" ] || mv "$DRAFTS/$name.source" "$dest/"
  printf 'rejected draft=%s kept=data/%s\n' "$name" "${dest#"$DATA"/}"
}

case "${1:-}" in
  draft) shift; cmd_draft "$@" ;;
  list) [ "$#" -eq 1 ] || { usage >&2; exit 2; }; cmd_list ;;
  show) [ "$#" -eq 2 ] || { usage >&2; exit 2; }; need_name "$2"; need_draft "$2"; cat "$DRAFTS/$2/SKILL.md" ;;
  approve) [ "$#" -eq 2 ] || { usage >&2; exit 2; }; cmd_approve "$2" ;;
  reject) [ "$#" -eq 2 ] || { usage >&2; exit 2; }; cmd_reject "$2" ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
