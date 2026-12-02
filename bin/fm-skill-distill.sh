#!/usr/bin/env bash
# fm-skill-distill.sh - stage a local skill distilled from a finished task, and
# install it only on the captain's approval.
#
# Usage:
#   fm-skill-distill.sh draft <task-id> <name> --description <text> --body-file <path>
#   fm-skill-distill.sh list
#   fm-skill-distill.sh show <name>
#   fm-skill-distill.sh approve <name> <sha256>
#   fm-skill-distill.sh reject <name>
#   fm-skill-distill.sh offload <name> <skill-file>
#   fm-skill-distill.sh --help
#
# draft reads source paths under data/<task-id>/ and stages the complete
#   procedure as SKILL.md with separate provenance in private local state.
#   --description is the one-line load trigger, 1-1024 characters.
#   Draft frontmatter contains only name and description.
# show prints the draft and the SHA-256 digest of the displayed file.
# approve requires the digest from the captain's review and installs that
#   SKILL.md alone as an ignored local skill. It clears the staged draft
#   after installation and usage recording succeed.
# reject clears a draft without installing it.
# offload installs a complete SKILL.md from an approved stow proposal.
#
# bin/fm-local-skill-lib.sh owns the private record layout and dependencies.
# bin/fm-skill-curator.sh owns usage, staleness, and archival.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-}"
DATA="${FM_DATA_OVERRIDE:-${FM_HOME:-$FM_ROOT}/data}"
FM_LOCAL_SKILL_PROG=skill-distill

# shellcheck source=bin/fm-git-exclude-lib.sh
. "$SCRIPT_DIR/fm-git-exclude-lib.sh"
# shellcheck source=bin/fm-local-skill-lib.sh
. "$SCRIPT_DIR/fm-local-skill-lib.sh"

ROOT_DIR=$(fm_local_skill_home_root)
SKILL_STATE="$ROOT_DIR/state/local-skills"
DRAFTS="$SKILL_STATE/drafts"

usage() {
  sed -n '2,/^set /{ /^set /d; s/^# \{0,1\}//;p; }' "$0"
}

need_name() {
  if ! fm_local_skill_valid_name "$1"; then
    fm_local_skill_err "invalid skill name '$1' (1-64 of a-z 0-9 -, no leading, trailing, or doubled hyphen)"
    exit 2
  fi
}

need_draft() {
  if ! fm_local_skill_has_file "$DRAFTS/$1"; then
    fm_local_skill_err "no staged draft named '$1'"
    exit 1
  fi
}

cmd_draft() (
  local task=${1:-} name=${2:-} desc='' body='' sources='' f tmp rel tracked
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
  if [ ! -r "$body" ] || [ ! -f "$body" ] || [ ! -s "$body" ]; then
    fm_local_skill_err "--body-file must name a readable, non-empty file"
    exit 2
  fi
  for f in report.md journal.md; do
    [ -f "$DATA/$task/$f" ] && sources="$sources data/$task/$f"
  done
  if [ -z "$sources" ]; then
    fm_local_skill_err "task '$task' has neither data/$task/report.md nor data/$task/journal.md to distill from"
    exit 1
  fi
  if [ -e "$DRAFTS/$name" ] || [ -L "$DRAFTS/$name" ]; then
    fm_local_skill_err "a draft named '$name' is already staged"
    exit 1
  fi
  rel=".agents/skills/$name"
  tracked=$(git -C "$ROOT_DIR" ls-files -- "$rel") || exit 1
  if [ -e "$ROOT_DIR/$rel" ] || [ -L "$ROOT_DIR/$rel" ] || [ -n "$tracked" ]; then
    fm_local_skill_err "$rel already exists or is tracked; pick another name"
    exit 1
  fi
  mkdir -p "$SKILL_STATE"
  umask 077
  mkdir -p "$DRAFTS"
  tmp=$(mktemp -d "$DRAFTS/.draft.XXXXXX")
  trap 'rm -rf "$tmp"' EXIT
  {
    ruby -rpsych -e '
      name, description = ARGV
      description = description.dup.force_encoding(Encoding::UTF_8)
      unless description.valid_encoding?
        warn "--description must be UTF-8"
        exit 2
      end
      print Psych.dump({ "name" => name, "description" => description })
      puts "---", ""
    ' -- "$name" "$desc"
    cat < "$body"
  } > "$tmp/SKILL.md"
  fm_local_skill_review "$tmp/SKILL.md" "$name" >/dev/null
  printf 'task=%s\nsources=%s\ndrafted_at=%s\n' "$task" "${sources# }" "$(date +%s)" > "$tmp/source"
  fm_local_skill_rename "$tmp" "$DRAFTS/$name"
  printf 'staged draft=%s/%s/SKILL.md\n' "${DRAFTS#"$ROOT_DIR"/}" "$name"
  for f in $sources; do
    printf 'source=%s\n' "$f"
  done
)

cmd_list() {
  local dir name task
  for dir in "$DRAFTS"/*; do
    name=${dir##*/}
    fm_local_skill_valid_name "$name" && fm_local_skill_has_file "$dir" || continue
    task=$(sed -n 's/^task=//p' "$dir/source")
    printf 'draft=%s task=%s\n' "$name" "$task"
  done
}

cmd_approve() {
  local name=$1 digest=$2 task
  need_name "$name"
  need_draft "$name"
  if [[ ! "$digest" =~ ^[0-9a-f]{64}$ ]]; then
    fm_local_skill_err "approve needs the SHA-256 digest from show"
    exit 2
  fi
  task=$(sed -n 's/^task=//p' "$DRAFTS/$name/source")
  fm_local_skill_install "$DRAFTS/$name/SKILL.md" "$name" installed "$task" "$digest"
  rm -rf "${DRAFTS:?}/$name"
  printf 'installed skill=.agents/skills/%s/SKILL.md exclude=%s\n' "$name" "$(fm_local_skill_exclude_line "$name")"
}

cmd_offload() {
  local name=$1 file=$2
  case "$name" in
    ''|.|..|*/*|*$'\r'*|*$'\n'*)
      fm_local_skill_err "offload name must be a single directory name"; return 2 ;;
  esac
  if [ ! -f "$file" ] || [ ! -r "$file" ] || [ ! -s "$file" ]; then
    fm_local_skill_err "offload requires a readable, non-empty SKILL.md"
    return 2
  fi
  fm_local_skill_install "$file" "$name" '' '' || return 1
  printf 'installed skill=.agents/skills/%s/SKILL.md\n' "$name"
}

case "${1:-}" in
  -h|--help|help) usage; exit 0 ;;
esac

fm_local_skill_private_state || exit 1
case "${1:-}" in
  draft|approve|reject|offload) fm_local_skill_lock || exit 1 ;;
esac

case "${1:-}" in
  draft) shift; cmd_draft "$@" ;;
  list) [ "$#" -eq 1 ] || { usage >&2; exit 2; }; cmd_list ;;
  show) [ "$#" -eq 2 ] || { usage >&2; exit 2; }; need_name "$2"; need_draft "$2"; fm_local_skill_review "$DRAFTS/$2/SKILL.md" "$2" ;;
  approve) [ "$#" -eq 3 ] || { usage >&2; exit 2; }; cmd_approve "$2" "$3" ;;
  offload) [ "$#" -eq 3 ] || { usage >&2; exit 2; }; cmd_offload "$2" "$3" ;;
  reject)
    [ "$#" -eq 2 ] || { usage >&2; exit 2; }
    need_name "$2"
    [ -d "$DRAFTS/$2" ] && [ ! -L "$DRAFTS/$2" ] || { fm_local_skill_err "no staged draft named '$2'"; exit 1; }
    rm -rf "${DRAFTS:?}/$2"
    printf 'rejected draft=%s\n' "$2"
    ;;
  *) usage >&2; exit 2 ;;
esac
