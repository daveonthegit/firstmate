#!/usr/bin/env bash
# fm-skill-curator.sh - deterministic usage tracking, staleness listing, and
# recoverable archival for user-owned local skills. No model calls.
#
# Usage:
#   fm-skill-curator.sh list
#   fm-skill-curator.sh stale
#   fm-skill-curator.sh used <name>
#   fm-skill-curator.sh pin <name>
#   fm-skill-curator.sh unpin <name>
#   fm-skill-curator.sh archive --stale
#   fm-skill-curator.sh restore <name>
#   fm-skill-curator.sh --help
#
# A local skill is an untracked, ignored directory under .agents/skills/.
# list reports idle days, pin status, and last-use source (file or ledger).
# Last use is the later of the SKILL.md mtime and the latest recorded event.
# used records an actual load or use. stale lists unpinned skills idle for
#   at least 30 days. archive --stale moves that set into private state.
# restore moves the newest archive for the exact name back into place.
# bin/fm-local-skill-lib.sh owns the private record layout.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_LOCAL_SKILL_PROG=skill-curator

# shellcheck source=bin/fm-local-skill-lib.sh
. "$SCRIPT_DIR/fm-local-skill-lib.sh"

ROOT_DIR=$(fm_local_skill_home_root)
SKILL_STATE="$ROOT_DIR/state/local-skills"
PINS="$SKILL_STATE/pinned"
ARCHIVE="$SKILL_STATE/archive"
STALE_DAYS=30

usage() {
  sed -n '2,/^set /{ /^set /d; s/^# \{0,1\}//;p; }' "$0"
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
    return 1
  fi
}

is_pinned() {
  [ -f "$PINS" ] && grep -qxF -- "$1" "$PINS"
}

last_use() {
  local name=$1 best src=file t ledger="$SKILL_STATE/usage.tsv"
  best=$(fm_local_skill_mtime "$ROOT_DIR/.agents/skills/$name/SKILL.md") || return 1
  if [ -L "$ledger" ] || { [ -e "$ledger" ] && [ ! -f "$ledger" ]; }; then
    fm_local_skill_err "cannot read private usage ledger"
    return 1
  fi
  if [ -f "$ledger" ]; then
    t=$(awk -F '\t' -v n="$name" '
      ("skill:" $3) == ("skill:" n) && ($2 == "installed" || $2 == "used" || $2 == "restored") && $1 + 0 > m { m = $1 + 0 }
      END { printf "%.0f\n", m }
    ' "$ledger") || return 1
    if [ "$t" -gt "$best" ]; then best=$t; src=ledger; fi
  fi
  printf '%s %s\n' "$best" "$src"
}

rows() {
  local now name epoch src last
  now=$(date +%s) || return 1
  fm_local_skill_list "$ROOT_DIR" | while IFS= read -r name; do
    last=$(last_use "$name") || return 1
    read -r epoch src <<< "$last"
    printf '%s %s %s %s %s\n' "$name" "$epoch" "$src" "$(( (now - epoch) / 86400 ))" \
      "$(is_pinned "$name" && echo yes || echo no)"
  done
}

cmd_list() {
  local name epoch src idle pinned day
  rows | while read -r name epoch src idle pinned; do
    day=$(fm_local_skill_date "$epoch") || return 1
    printf 'skill=%s last_used=%s idle_days=%s via=%s pinned=%s\n' \
      "$name" "$day" "$idle" "$src" "$pinned"
  done
}

cmd_stale() {
  local name epoch src idle pinned day total=0 stale=0 held=0 out
  out=$(rows) || return 1
  if [ -n "$out" ]; then
    while read -r name epoch src idle pinned; do
      total=$((total + 1))
      [ "$idle" -ge "$STALE_DAYS" ] || continue
      if [ "$pinned" = yes ]; then
        held=$((held + 1))
        continue
      fi
      stale=$((stale + 1))
      day=$(fm_local_skill_date "$epoch") || return 1
      printf 'stale skill=%s last_used=%s idle_days=%s via=%s\n' "$name" "$day" "$idle" "$src"
    done <<< "$out"
  fi
  printf 'local_skills=%s stale=%s pinned_idle=%s threshold_days=%s\n' "$total" "$stale" "$held" "$STALE_DAYS"
}

archive_one() {
  local name=$1 dest stamp last epoch now
  need_local "$name" || return 1
  if is_pinned "$name"; then return 0; fi
  last=$(last_use "$name") || return 1
  epoch=${last%% *}
  now=$(date +%s) || return 1
  [ "$(( (now - epoch) / 86400 ))" -ge "$STALE_DAYS" ] || return 0
  stamp=$(fm_local_skill_stamp) || return 1
  dest="$ARCHIVE/$name-$stamp"
  mkdir -p "$ARCHIVE" || return 1
  fm_local_skill_rename "$ROOT_DIR/.agents/skills/$name" "$dest" || return 1
  printf 'archived skill=%s kept=%s\n' "$name" "${dest#"$ROOT_DIR"/}"
}

cmd_archive() {
  local out name epoch src idle pinned result moved=0 rc=0
  out=$(rows) || return 1
  if [ -n "$out" ]; then
    while read -r name epoch src idle pinned; do
      [ "$pinned" = no ] && [ "$idle" -ge "$STALE_DAYS" ] || continue
      if result=$(archive_one "$name"); then
        if [ -n "$result" ]; then
          printf '%s\n' "$result"
          moved=1
        fi
      else
        rc=1
      fi
    done <<< "$out"
  fi
  if [ "$moved" -eq 0 ] && [ "$rc" -eq 0 ]; then
    printf 'archived none: no unpinned local skill idle %s days or more\n' "$STALE_DAYS"
  fi
  return "$rc"
}

cmd_restore() {
  local name=$1 dir src='' LC_ALL=C
  need_name "$name"
  for dir in "$ARCHIVE/$name"-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z; do
    [ -d "$dir" ] && [ ! -L "$dir" ] && src=$dir
  done
  if [ -z "$src" ] || ! fm_local_skill_has_file "$src"; then
    fm_local_skill_err "no recoverable archived copy of '$name'"
    exit 1
  fi
  fm_local_skill_install "$src" "$name" restored "${src#"$ROOT_DIR"/}" || return 1
  printf 'restored skill=.agents/skills/%s/SKILL.md from=%s\n' "$name" "${src#"$ROOT_DIR"/}"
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
    grep -vxF -- "$name" "$PINS" > "$tmp" || [ "$?" -eq 1 ]
    mv -f "$tmp" "$PINS"
  fi
  printf 'unpinned skill=%s\n' "$name"
}

case "${1:-}" in
  -h|--help|help) usage; exit 0 ;;
esac

fm_local_skill_private_state || exit 1
case "${1:-}" in
  used|pin|unpin|archive|restore) fm_local_skill_lock || exit 1 ;;
esac
if [ -L "$PINS" ] || { [ -e "$PINS" ] && { [ ! -f "$PINS" ] || [ ! -r "$PINS" ]; }; }; then
  fm_local_skill_err "cannot read private pin records"
  exit 1
fi

case "${1:-}" in
  list) [ "$#" -eq 1 ] || { usage >&2; exit 2; }; cmd_list ;;
  stale) [ "$#" -eq 1 ] || { usage >&2; exit 2; }; cmd_stale ;;
  used) [ "$#" -eq 2 ] || { usage >&2; exit 2; }; need_local "$2"; fm_local_skill_record used "$2"; printf 'recorded use skill=%s\n' "$2" ;;
  pin) [ "$#" -eq 2 ] || { usage >&2; exit 2; }; cmd_pin "$2" ;;
  unpin) [ "$#" -eq 2 ] || { usage >&2; exit 2; }; cmd_unpin "$2" ;;
  archive) [ "$#" -eq 2 ] && [ "$2" = --stale ] || { usage >&2; exit 2; }; cmd_archive ;;
  restore) [ "$#" -eq 2 ] || { usage >&2; exit 2; }; cmd_restore "$2" ;;
  *) usage >&2; exit 2 ;;
esac
