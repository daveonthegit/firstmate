# shellcheck shell=bash
# shellcheck source=bin/fm-brief-heading-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-brief-heading-lib.sh"

FM_STANDING_HEADING='# Project standing knowledge'
# shellcheck disable=SC2034 # Consumed by bin/fm-standing.sh, which sources this library.
FM_STANDING_LOCAL_SOURCES="Read each entry's cited source files directly, resolving relative paths against your Firstmate home. If your task cannot read a source, report the access problem to Firstmate. For sources marked **needs rechecking**, report what changed before relying on the source."
# shellcheck disable=SC2034 # Consumed by bin/fm-standing.sh, which sources this library.
FM_STANDING_PLACED_SOURCES="The cited paths belong to the initiating Firstmate home. Use this complete, authoritative set of directions on the worker host. The initiating Firstmate home checks source digests and resolves any **needs rechecking** flags. Ask Firstmate about flagged sources before relying on them."

fm_standing_project_valid() {
  case "$1" in
    '' | . | .. | */* | *[[:cntrl:]]*) return 1 ;;
  esac
}

fm_standing_registered_checkout() { # <projects-root> <name> [checkout]
  local root path checkout
  fm_standing_project_valid "$2" || return 1
  root=$(CDPATH='' cd -P -- "$1" 2>/dev/null && pwd -P) || return 1
  path="$root/$2"
  [ -d "$path" ] && [ ! -L "$path" ] || return 1
  checkout=$(CDPATH='' cd -P -- "${3:-$path}" 2>/dev/null && pwd -P) || return 1
  [ "$checkout" = "$path" ] || return 1
  [ "$(git -C "$path" rev-parse --show-toplevel 2>/dev/null)" = "$path" ] || return 1
  printf '%s\n' "$path"
}

fm_standing_project_hex() {
  printf '%s' "$1" | od -An -v -tx1 | tr -d '[:space:]'
}

fm_standing_empty_section() {
  printf '%s\n' "$FM_STANDING_HEADING" "<!-- fm-standing digest=empty project=$(fm_standing_project_hex "$1") -->" \
    '' "There are no standing entries for this project now. Replace any earlier standing directions with this empty set."
}

fm_standing_without_generated() {
  fm_brief_heading_parse "$1" "$FM_STANDING_HEADING" without-marked \
    '^<!-- fm-standing digest=(empty|sha256:[0-9a-f]+) project=[0-9a-f]+ -->$'
}

fm_standing_section_digest() { # <project>, section on stdin
  local marker hex
  hex=$(fm_standing_project_hex "$1") || return 1
  marker=$(fm_brief_heading_parse - "$FM_STANDING_HEADING" last-first-line '<!-- fm-standing digest=') || return 1
  if [[ $marker =~ ^'<!-- fm-standing digest='(empty|sha256:[0-9a-f]{64})' project='"$hex"' -->'$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]#sha256:}"
  else
    return 1
  fi
}

fm_standing_recipient() { # <data-dir> <projects-root> <project> <meta>
  local data=$1 projects=$2 name=$3 meta=$4 home host kind
  fm_standing_project_valid "$name" || return 1
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  kind=$(fm_task_route_key "$meta" kind)
  case "$kind" in ship|scout) ;; *) return 1 ;; esac
  fm_task_route "$meta" || return 1
  case "$FM_TASK_ROUTE" in
    worker-host)
      host=$FM_TASK_ROUTE_HOST
      worker_host_lookup "$data" "$host" || return 1
      home=$(fm_task_route_key "$meta" remote_home)
      [ "$home" = "$WORKER_HOST_HOME" ] &&
        [ "$(fm_task_route_key "$meta" remote_root)" = "$WORKER_HOST_ROOT" ] &&
        [ "$(fm_task_route_key "$meta" remote_project)" = "${home%/}/projects/$name" ]
      ;;
    local)
      home=$(fm_task_route_key "$meta" project)
      [ -n "$home" ] && fm_standing_registered_checkout "$projects" "$name" "$home" >/dev/null
      ;;
    *) return 1 ;;
  esac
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
