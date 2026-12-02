# shellcheck shell=bash
# shellcheck source=bin/fm-brief-heading-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-brief-heading-lib.sh"

FM_STANDING_HEADING='# Project standing knowledge'
FM_STANDING_EMPTY_SECTION="$FM_STANDING_HEADING"$'\n\n'"There are no standing entries for this project now. Replace any earlier standing directions with this empty set."

fm_standing_project_valid() {
  case "$1" in
    '' | . | .. | */* | *[[:cntrl:]]*) return 1 ;;
  esac
}

fm_standing_section_digest() { # <section on stdin, or a brief file>
  local marker
  marker=$(fm_brief_heading_parse "${1:--}" "$FM_STANDING_HEADING" last-first-line '<!-- fm-standing digest=sha256:') || return 1
  sed -n 's/^<!-- fm-standing digest=sha256:\([0-9a-f]\{64\}\) project=[0-9a-f]* -->$/\1/p' <<< "$marker"
}

fm_standing_receipt() { # <task data directory> <digest or empty>
  local tmp
  [ -n "$2" ] || { rm -f -- "$1/standing.delivered"; return; }
  tmp=$(mktemp "$1/.standing.delivered.XXXXXX") || return 1
  if ! printf '%s\n' "$2" > "$tmp" || ! mv -f -- "$tmp" "$1/standing.delivered"; then
    rm -f -- "$tmp"
    return 1
  fi
}
