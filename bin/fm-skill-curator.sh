#!/usr/bin/env bash
# fm-skill-curator.sh - deterministic usage tracking, staleness listing, and
# recoverable archival for user-owned local skills. No model calls.
#
# Usage:
#   fm-skill-curator.sh list
#   fm-skill-curator.sh stale [--days N]
#   fm-skill-curator.sh used <name>
#   fm-skill-curator.sh pin <name>
#   fm-skill-curator.sh unpin <name>
#   fm-skill-curator.sh archive <name>... | archive --stale [--days N]
#   fm-skill-curator.sh restore <name>
#   fm-skill-curator.sh --help
#
# A local skill is an untracked, ignored .agents/skills/<name>/ in the home
# clone (bin/fm-local-skill-lib.sh); tracked skills are never listed or moved.
# Last use is the newest of: the skill's SKILL.md mtime, its latest
#   installed/used/restored entry in data/local-skills/usage.tsv, and the
#   mtime of the newest data/<task>/brief.md that names the skill as a whole
#   token. A brief mention only ever keeps a skill alive longer.
# list prints every local skill: last use, idle days, the source of that last
#   use (file, ledger, or brief), and whether it is pinned.
# stale lists unpinned local skills idle at least N days (default 30), then a
#   summary line. It only reads; nothing moves until archive is requested.
# used appends a `used` ledger entry; run it when a skill is put to work
#   outside a brief, such as loading it in a supervisor session.
# pin and unpin edit data/local-skills/pinned; archive refuses pinned skills.
# archive moves each named skill (or, with --stale, every skill stale lists)
#   to data/local-skills/archive/<name>-<stamp>/, removes its exact
#   /.agents/skills/<name>/ exclude line, and records `archived`. Nothing is
#   ever deleted.
# restore reinstalls the newest archive of <name> through the same checked
#   install path the distill approval uses and records `restored`; the
#   archived copy stays in place.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-}"
DATA="${FM_DATA_OVERRIDE:-${FM_HOME:-$FM_ROOT}/data}"
FM_LOCAL_SKILL_PROG=skill-curator

# shellcheck source=bin/fm-local-skill-lib.sh
. "$SCRIPT_DIR/fm-local-skill-lib.sh"

ROOT_DIR=$(fm_local_skill_home_root)
PINS="$DATA/local-skills/pinned"
ARCHIVE="$DATA/local-skills/archive"
DEFAULT_DAYS=30

usage() {
  sed -n '2,36{s/^# \{0,1\}//;p;}' "$0"
}

need_name() {
  if ! fm_local_skill_valid_name "$1"; then
    fm_local_skill_err "invalid skill name '$1'"
    exit 2
  fi
}

need_local() {
  need_name "$1"
  if ! fm_local_skill_is_local "$ROOT_DIR" "$1"; then
    fm_local_skill_err "'$1' is not a local skill (untracked and ignored under .agents/skills/)"
    exit 1
  fi
}

parse_days() {
  case "$1" in
    ''|*[!0-9]*) fm_local_skill_err "--days needs a whole number"; exit 2 ;;
  esac
  printf '%s\n' "$1"
}

is_pinned() {
  [ -f "$PINS" ] && grep -qxF -- "$1" "$PINS"
}

# last_use <name>: prints "<epoch> <source>".
last_use() {
  local name=$1 best src t ledger brief
  best=$(fm_local_skill_mtime "$ROOT_DIR/.agents/skills/$name/SKILL.md")
  src='file'
  ledger=$(fm_local_skill_ledger)
  if [ -f "$ledger" ]; then
    t=$(awk -F '\t' -v n="$name" '$3 == n && ($2 == "installed" || $2 == "used" || $2 == "restored") && $1 + 0 > m { m = $1 + 0 } END { print m + 0 }' "$ledger")
    if [ "$t" -gt "$best" ]; then best=$t; src=ledger; fi
  fi
  for brief in "$DATA"/*/brief.md; do
    [ -f "$brief" ] || continue
    grep -qE -- "(^|[^A-Za-z0-9_-])$name([^A-Za-z0-9_-]|\$)" "$brief" || continue
    t=$(fm_local_skill_mtime "$brief")
    if [ "$t" -gt "$best" ]; then best=$t; src=brief; fi
  done
  printf '%s %s\n' "$best" "$src"
}

# rows: "<name> <epoch> <source> <idle-days> <pinned>"
rows() {
  local now name epoch src
  now=$(date +%s)
  fm_local_skill_list "$ROOT_DIR" | while IFS= read -r name; do
    read -r epoch src <<EOF
$(last_use "$name")
EOF
    printf '%s %s %s %s %s\n' "$name" "$epoch" "$src" "$(( (now - epoch) / 86400 ))" \
      "$(is_pinned "$name" && echo yes || echo no)"
  done
}

cmd_list() {
  local name epoch src idle pinned
  rows | while read -r name epoch src idle pinned; do
    printf 'skill=%s last_used=%s idle_days=%s via=%s pinned=%s\n' \
      "$name" "$(fm_local_skill_date "$epoch")" "$idle" "$src" "$pinned"
  done
}

stale_names() {
  local days=$1 name epoch src idle pinned
  rows | while read -r name epoch src idle pinned; do
    [ "$pinned" = no ] && [ "$idle" -ge "$days" ] && printf '%s\n' "$name"
  done
  return 0
}

cmd_stale() {
  local days=$1 name epoch src idle pinned total=0 stale=0 held=0 out
  out=$(rows)
  if [ -n "$out" ]; then
    while read -r name epoch src idle pinned; do
      total=$((total + 1))
      [ "$idle" -ge "$days" ] || continue
      if [ "$pinned" = yes ]; then
        held=$((held + 1))
        continue
      fi
      stale=$((stale + 1))
      printf 'stale skill=%s last_used=%s idle_days=%s via=%s\n' \
        "$name" "$(fm_local_skill_date "$epoch")" "$idle" "$src"
    done <<EOF
$out
EOF
  fi
  printf 'local_skills=%s stale=%s pinned_idle=%s threshold_days=%s\n' "$total" "$stale" "$held" "$days"
}

archive_one() {
  local name=$1 dest exclude
  need_local "$name"
  if is_pinned "$name"; then
    fm_local_skill_err "'$name' is pinned; unpin it before archiving"
    return 1
  fi
  dest="$ARCHIVE/$name-$(fm_local_skill_stamp)"
  if [ -e "$dest" ]; then
    fm_local_skill_err "archive slot $dest already exists; retry in a second"
    return 1
  fi
  mkdir -p "$ARCHIVE"
  if ! mv "$ROOT_DIR/.agents/skills/$name" "$dest"; then
    fm_local_skill_err "could not move .agents/skills/$name to $dest"
    return 1
  fi
  exclude=$(fm_local_skill_exclude_file "$ROOT_DIR") \
    && fm_local_skill_exclude_remove "$exclude" "$(fm_local_skill_exclude_line "$name")"
  fm_local_skill_record archived "$name" "${dest#"$DATA"/}"
  printf 'archived skill=%s kept=data/%s\n' "$name" "${dest#"$DATA"/}"
}

cmd_archive() {
  local days=$DEFAULT_DAYS names='' name rc=0
  if [ "${1:-}" = --stale ]; then
    shift
    if [ "${1:-}" = --days ]; then
      [ "$#" -eq 2 ] || { usage >&2; exit 2; }
      days=$(parse_days "$2")
    else
      [ "$#" -eq 0 ] || { usage >&2; exit 2; }
    fi
    names=$(stale_names "$days")
    if [ -z "$names" ]; then
      printf 'archived none: no unpinned local skill idle %s days or more\n' "$days"
      return 0
    fi
    # Names come from stale_names, which emits only validated skill names.
    # shellcheck disable=SC2086
    set -- $names
  fi
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  for name in "$@"; do
    need_name "$name"
  done
  for name in "$@"; do
    archive_one "$name" || rc=1
  done
  return "$rc"
}

cmd_restore() {
  local name=$1 src
  need_name "$name"
  src=$(find "$ARCHIVE" -mindepth 1 -maxdepth 1 -type d -name "$name-[0-9]*T[0-9]*Z" 2>/dev/null | LC_ALL=C sort | tail -n 1)
  if [ -z "$src" ]; then
    fm_local_skill_err "no archived copy of '$name'"
    exit 1
  fi
  fm_local_skill_validate "$src" "$name" || exit 1
  fm_local_skill_install "$ROOT_DIR" "$src" "$name" || exit 1
  fm_local_skill_record restored "$name" "${src#"$DATA"/}"
  printf 'restored skill=.agents/skills/%s/SKILL.md from=data/%s\n' "$name" "${src#"$DATA"/}"
}

cmd_pin() {
  local name=$1
  need_local "$name"
  mkdir -p "$(dirname "$PINS")"
  is_pinned "$name" || printf '%s\n' "$name" >> "$PINS"
  printf 'pinned skill=%s\n' "$name"
}

cmd_unpin() {
  local name=$1 tmp
  need_name "$name"
  if is_pinned "$name"; then
    tmp="$PINS.$$"
    grep -vxF -- "$name" "$PINS" > "$tmp" || true
    mv -f "$tmp" "$PINS"
  fi
  printf 'unpinned skill=%s\n' "$name"
}

if [ "${1:-}" != --help ] && [ "${1:-}" != -h ] && [ "${1:-}" != help ] && [ -n "${1:-}" ]; then
  fm_local_skill_require_git "$ROOT_DIR" || exit 1
fi

case "${1:-}" in
  list) [ "$#" -eq 1 ] || { usage >&2; exit 2; }; cmd_list ;;
  stale)
    case "$#" in
      1) cmd_stale "$DEFAULT_DAYS" ;;
      3) [ "$2" = --days ] || { usage >&2; exit 2; }; cmd_stale "$(parse_days "$3")" ;;
      *) usage >&2; exit 2 ;;
    esac
    ;;
  used) [ "$#" -eq 2 ] || { usage >&2; exit 2; }; need_local "$2"; fm_local_skill_record used "$2"; printf 'recorded use skill=%s\n' "$2" ;;
  pin) [ "$#" -eq 2 ] || { usage >&2; exit 2; }; cmd_pin "$2" ;;
  unpin) [ "$#" -eq 2 ] || { usage >&2; exit 2; }; cmd_unpin "$2" ;;
  archive) shift; cmd_archive "$@" ;;
  restore) [ "$#" -eq 2 ] || { usage >&2; exit 2; }; cmd_restore "$2" ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
