#!/usr/bin/env bash
# Per-project standing knowledge: the captain's approved designs and assets
# and standing rules for one project, kept in this firstmate home (never in the
# project) at data/projects/<project>/standing.md, and delivered WHOLE to every
# ship and scout worker on that project.
# Usage:
#   fm-standing.sh approve <project> --name <title> --quote <captain words> --source <path> [--source <path>]...
#   fm-standing.sh rule <project> --name <title> --quote <captain words> [--source <path>]...
#   fm-standing.sh wired <project> --name <title> --status <status>
#   fm-standing.sh render <project> [--kind ship|scout]
#   fm-standing.sh resend <project> [--force] [<task-id>...]
#
# <project> is the project's registered clone directory name.
# The ledger has two level-2 sections, "Approved designs and assets" and
# "Standing rules", with level-3 entry titles and these field lines:
#   - captain: "<the captain's own words>"
#   - source: <path> @sha256:<hex>      (zero or more; approvals need one)
#   - wired: <status>                   (approvals only, initially "not yet")
# Source paths are absolute or relative to FM_HOME. Directory digests hash
# the sorted "<sha256>  <relative path>" lines of regular files, skipping .git.
# Hand edits may include fenced examples. A top-level heading, delivery
# contract line, standing marker, or unclosed fence prevents embedding.
#
# render prints the whole section with recheck flags, or nothing for an empty
# ledger. Its marker encodes the project name as hex and hashes the rendered
# entries, including recheck flags. The receiving worker's role determines
# where it declares its sources.
#
# resend sends one snapshot to the project's stale ship and scout tasks.
# It sends an empty replacement after withdrawal to previous recipients.
# --force also sends to current recipients, such as after known compaction.
# Successful delivery updates data/<id>/standing.delivered.
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
APPROVALS_HEADING='## Approved designs and assets'
RULES_HEADING='## Standing rules'

# shellcheck source=bin/fm-standing-lib.sh
. "$SCRIPT_DIR/fm-standing-lib.sh"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

die() {
  echo "error: $*" >&2
  exit 1
}

standing_file() {
  printf '%s\n' "$DATA/projects/$1/standing.md"
}

sha256_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  else
    shasum -a 256 | awk '{print $1}'
  fi
}

resolve_source() {
  case "$1" in
    /*) printf '%s\n' "$1" ;;
    *) printf '%s\n' "$FM_HOME/$1" ;;
  esac
}

# Print the sha256 of a file, or of a directory's file listing; fail when the
# path is neither.
digest_path() {
  local p=$1
  if [ -f "$p" ]; then
    sha256_stdin < "$p"
  elif [ -d "$p" ]; then
    (
      cd -- "$p" || exit 1
      local digest
      find . -name .git -prune -o -type f -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' f; do
        digest=$(sha256_stdin < "$f") || exit 1
        printf '%s  %s\n' "$digest" "$f"
      done
    ) | sha256_stdin
  else
    return 1
  fi
}

# Refuse a file that cannot be embedded intact. Prints the reason.
validate_file() {
  local file=$1
  if awk "$FM_BRIEF_AWK_SCAN"'
    { scan_brief_line(); if (!is_fence && !was_fenced && level == 1) found = 1 }
    END { exit !found }
  ' "$file"; then
    echo "$file has a level-1 heading, which would end its brief section early; use ## sections and ### entries"
    return 1
  fi
  if grep -q '^Delivery contract: mode=' "$file"; then
    echo "$file must not carry a 'Delivery contract: mode=' line; the delivery mode is a per-task decision"
    return 1
  fi
  if grep -q '<!-- fm-standing' "$file"; then
    echo "$file must not contain the fm-standing section markers"
    return 1
  fi
  if [ -n "$(fm_brief_heading_parse "$file" '#' fence-close)" ]; then
    echo "$file has an unclosed code fence, which would swallow the rest of the brief"
    return 1
  fi
  return 0
}

# Print the file with recheck notes; collect flagged titles in FLAGGED.
FLAGGED=()
flag_title() {
  local t
  for t in "${FLAGGED[@]+"${FLAGGED[@]}"}"; do
    [ "$t" = "$1" ] && return 0
  done
  FLAGGED+=("$1")
}

flagged_body() {
  local file=$1 indexed line title='' path recorded current records
  local re_digest='^- source: (.+) @sha256:([0-9a-f]{64})[[:space:]]*$'
  local re_source='^- source:[[:space:]]'
  FLAGGED=()
  records=$(fm_brief_heading_parse "$file" "" indexed) || return 1
  while IFS= read -r indexed; do
    line=${indexed#*$'\t'}
    case "${indexed%%$'\t'*}" in
      -1) printf '%s\n' "$line"; continue ;;
      2) title='' ;;
      3) title=${line#*'### '} ;;
    esac
    if [[ -n $title && $line =~ $re_digest ]]; then
      path=${BASH_REMATCH[1]}
      recorded=${BASH_REMATCH[2]}
      if current=$(digest_path "$(resolve_source "$path")"); then
        if [ "$current" != "$recorded" ]; then
          line+=" - **needs rechecking**: this source changed after it was recorded"
          flag_title "$title"
        fi
      else
        line+=" - **needs rechecking**: this source is missing or unreadable"
        flag_title "$title"
      fi
    elif [[ -n $title && $line =~ $re_source ]]; then
      line+=" - **needs rechecking**: no digest was recorded for this source"
      flag_title "$title"
    fi
    printf '%s\n' "$line"
  done <<< "$records"
}

cmd_render() (
  local project=${1:-} kind='' file snapshot body_file digest reason t list='' declaration project_hex
  shift || true
  if [ "$#" -ne 0 ]; then
    [ "$#" -eq 2 ] && [ "$1" = --kind ] || die "render expects --kind ship or scout"
    kind=$2
  fi
  case "$kind" in
    ship) declaration='Write it to `sources-used.md` beside this task’s `brief.md` in your Firstmate home.' ;;
    scout) declaration='End your scout report with it.' ;;
    '') declaration='End your scout report with it, or for a ship write it to `sources-used.md` beside this task’s `brief.md` in your Firstmate home.' ;;
    *) die "unknown worker kind '$kind'" ;;
  esac
  fm_standing_project_valid "$project" || return 0
  file=$(standing_file "$project")
  [ -e "$file" ] || return 0
  snapshot=$(mktemp "${TMPDIR:-/tmp}/fm-standing.XXXXXX") || return 1
  body_file="$snapshot.body"
  trap 'rm -f -- "$snapshot" "$body_file"' EXIT
  cat "$file" > "$snapshot" || die "could not read $file"
  grep -qxvE '[[:space:]]*|## (Approved designs and assets|Standing rules)' "$snapshot" || return 0
  reason=$(validate_file "$snapshot") || die "${reason/$snapshot/$file}"
  flagged_body "$snapshot" > "$body_file" || return 1
  digest=$(sha256_stdin < "$body_file") || return 1
  project_hex=$(printf '%s' "$project" | od -An -v -tx1 | tr -d '[:space:]') || return 1
  printf '%s\n' \
    "$FM_STANDING_HEADING" \
    "<!-- fm-standing digest=sha256:$digest project=$project_hex -->" \
    "These are the captain's standing directions for $project, recorded in firstmate's home from the captain's own words and delivered whole to every worker on this project." \
    "This section replaces any earlier copy of the project standing knowledge." \
    "Follow these directions unless the captain gives a newer explicit instruction that overrides them within its scope." \
    "Work from each entry's cited source files themselves, never from a summary of them." \
    "An entry marked **needs rechecking** cites a missing, unreadable, changed, or undigested source. Check the current source and report the difference before relying on it." \
    "Never edit the standing file yourself; report anything wrong or missing in it to firstmate." \
    "Before your first \`done:\` line, record one \`Sources used:\` line naming the standing entries (by title) and the source files you relied on, or \`Sources used: none\`. $declaration"
  if [ "${#FLAGGED[@]}" -gt 0 ]; then
    for t in "${FLAGGED[@]}"; do
      list+="${list:+; }$t"
    done
    printf 'Needs rechecking now: %s.\n' "$list"
  fi
  printf '\n%s\n' '<!-- fm-standing:begin -->'
  cat "$body_file" || return 1
  printf '%s\n' '<!-- fm-standing:end -->'
)

one_line() {
  # Collapse newlines so a quote or title stays on its field line.
  printf '%s' "$1" | tr '\n\r' '  '
}

write_entry() {  # <project> <section-heading> <title> <entry-text>
  local project=$1 heading=$2 name=$3 entry=$4 file dir tmp input=/dev/null reason rc=0
  file=$(standing_file "$project")
  dir=$(dirname "$file")
  mkdir -p "$dir"
  tmp=$(mktemp "$dir/.standing.XXXXXX")
  [ ! -e "$file" ] || input=$file
  HEADING="$heading" NAME="### $name" ENTRY="$entry" APPROVALS="$APPROVALS_HEADING" RULES="$RULES_HEADING" awk "$FM_BRIEF_AWK_SCAN"'
    function emit() { printf "\n%s\n\n", ENVIRON["ENTRY"]; done = 1 }
    {
      scan_brief_line()
      if (!is_fence && !was_fenced) {
        if (line == ENVIRON["NAME"]) duplicate = 1
        if (level == 2) {
          if (in_section && !done) emit()
          in_section = line == ENVIRON["HEADING"]
        }
      }
      print
    }
    END {
      if (duplicate) exit 2
      if (!NR) {
        print ENVIRON["APPROVALS"]
        if (ENVIRON["HEADING"] == ENVIRON["APPROVALS"]) emit()
        print ENVIRON["RULES"]
        if (!done) emit()
      } else if (!done) {
        if (!in_section) printf "\n%s\n", ENVIRON["HEADING"]
        emit()
      }
    }
  ' "$input" > "$tmp" || rc=$?
  if [ "$rc" -ne 0 ]; then
    rm -f -- "$tmp"
    [ "$rc" -ne 2 ] || die "an entry titled '$name' already exists in $file"
    die "could not update $file"
  fi
  if ! reason=$(validate_file "$tmp"); then
    rm -f -- "$tmp"
    die "refusing the write: ${reason/$tmp/$file}"
  fi
  mv -f -- "$tmp" "$file"
}

report_live() {
  local project=$1 stale section digest
  section=$(cmd_render "$project") || return 1
  digest=$(fm_standing_section_digest <<< "$section") || return 1
  stale=$(stale_tasks "$project" "${digest:-empty}" | paste -sd ' ' -)
  if [ -n "$stale" ]; then
    printf 'live tasks holding an older copy: %s - run: bin/fm-standing.sh resend %q\n' "$stale" "$project"
  fi
}

cmd_add() {  # <approve|rule> <project> args...
  local kind=$1 project=${2:-} name='' quote='' entry src abs digest sources=()
  shift 2 || die "$kind requires a project"
  fm_standing_project_valid "$project" || die "'$project' is not a project registry name"
  while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] || die "$1 requires a value"
    case "$1" in
      --name) name=$(one_line "$2") ;;
      --quote) quote=$(one_line "$2") ;;
      --source) sources+=("$2") ;;
      *) die "$kind: unknown argument '$1'" ;;
    esac
    shift 2
  done
  [ -n "${name//[[:space:]]/}" ] || die "$kind requires --name <title>"
  [ -n "${quote//[[:space:]]/}" ] || die "$kind requires --quote with the captain's own words; standing entries are written only from what the captain said"
  [ "$kind" = rule ] || [ "${#sources[@]}" -gt 0 ] || die "approve requires at least one --source naming the approved design or asset files"
  entry="### $name"$'\n'"- captain: \"$quote\""
  for src in "${sources[@]+"${sources[@]}"}"; do
    case "$src" in *[[:cntrl:]]*) die "a source path must fit on one line" ;; esac
    abs=$(resolve_source "$src")
    digest=$(digest_path "$abs") || die "source missing or unreadable: $abs"
    entry+=$'\n'"- source: $src @sha256:$digest"
  done
  if [ "$kind" = approve ]; then
    entry+=$'\n''- wired: not yet'
    write_entry "$project" "$APPROVALS_HEADING" "$name" "$entry"
  else
    write_entry "$project" "$RULES_HEADING" "$name" "$entry"
  fi
  echo "recorded: $name in $(standing_file "$project")"
  report_live "$project"
}

cmd_wired() {
  local project=${1:-} name='' status='' file tmp reason
  shift || die "wired requires a project"
  fm_standing_project_valid "$project" || die "'$project' is not a project registry name"
  while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] || die "$1 requires a value"
    case "$1" in
      --name) name=$(one_line "$2") ;;
      --status) status=$(one_line "$2") ;;
      *) die "wired: unknown argument '$1'" ;;
    esac
    shift 2
  done
  [ -n "$name" ] && [ -n "${status//[[:space:]]/}" ] || die "wired requires --name <title> and --status <status>"
  file=$(standing_file "$project")
  [ -f "$file" ] || die "no approval titled '$name' in $file"
  tmp=$(mktemp "$(dirname "$file")/.standing.XXXXXX")
  if ! NAME="### $name" STATUS="- wired: $status" APPROVALS="$APPROVALS_HEADING" awk "$FM_BRIEF_AWK_SCAN"'
    function finish() { if (in_entry && !written) print ENVIRON["STATUS"]; in_entry = 0 }
    {
      scan_brief_line()
      if (!is_fence && !was_fenced) {
        if (level && level <= 3) finish()
        if (level == 2) in_approvals = line == ENVIRON["APPROVALS"]
        if (in_approvals && line == ENVIRON["NAME"]) {
          found++
          in_entry = 1
          written = 0
        }
        if (in_entry && /^- wired:/) {
          if (!written) print ENVIRON["STATUS"]
          written = 1
          next
        }
      }
      print
    }
    END { finish(); if (found != 1) exit 1 }
  ' "$file" > "$tmp"; then
    rm -f -- "$tmp"
    die "expected one approval titled '$name' in $file"
  fi
  if ! reason=$(validate_file "$tmp"); then
    rm -f "$tmp"
    die "refusing the write: ${reason/$tmp/$file}"
  fi
  mv "$tmp" "$file"
  echo "wired: $name -> $status"
  report_live "$project"
}

recipient() { # <project> <task-id>
  local meta="$STATE/$2.meta"
  case "$2" in '' | [-.]* | *[!A-Za-z0-9._-]*) return 1 ;; esac
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  PROJECT="$1" awk '
    /^kind=/ { kind = substr($0, 6) }
    /^project=/ { project = substr($0, 9) }
    /^remote_project=/ { remote = substr($0, 16) }
    /^spawn_gen=/ { generation = substr($0, 11) }
    END {
      if (remote != "") project = remote
      sub(/^.*\//, "", project)
      if ((kind != "ship" && kind != "scout") || project != ENVIRON["PROJECT"]) exit 1
      print generation
    }
  ' "$meta"
}

delivered_digest() {
  if [ -f "$DATA/$1/standing.delivered" ]; then
    head -n 1 "$DATA/$1/standing.delivered"
  fi
}

stale_tasks() {
  local project=$1 digest=$2 meta id delivered
  for meta in "$STATE"/*.meta; do
    id=${meta##*/}
    id=${id%.meta}
    recipient "$project" "$id" >/dev/null || continue
    delivered=$(delivered_digest "$id")
    if [ "$delivered" != "$digest" ] && { [ "$digest" != empty ] || [ -n "$delivered" ]; }; then
      printf '%s\n' "$id"
    fi
  done
  return 0
}

cmd_resend() {
  local project=${1:-} force=0 ids=() meta id section digest='' delivered generation failed=0
  shift || die "resend requires a project"
  fm_standing_project_valid "$project" || die "'$project' is not a project registry name"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --force) force=1 ;;
      -*) die "resend: unknown flag '$1'" ;;
      *) ids+=("$1") ;;
    esac
    shift
  done
  if [ "${#ids[@]}" -eq 0 ]; then
    for meta in "$STATE"/*.meta; do
      id=${meta##*/}
      id=${id%.meta}
      if recipient "$project" "$id" >/dev/null; then ids+=("$id"); fi
    done
  fi
  for id in "${ids[@]+"${ids[@]}"}"; do
    if ! generation=$(recipient "$project" "$id"); then
      echo "failed $id (not a ship or scout on $project)"
      failed=1
      continue
    fi
    if [ -z "$digest" ]; then
      section=$(cmd_render "$project") || return 1
      if [ -n "$section" ]; then
        digest=$(fm_standing_section_digest <<< "$section") || return 1
      else
        digest=empty
        section=$FM_STANDING_EMPTY_SECTION
      fi
    fi
    delivered=$(delivered_digest "$id")
    if { [ "$digest" = empty ] && [ -z "$delivered" ]; } ||
      { [ "$force" -eq 0 ] && [ "$delivered" = "$digest" ]; }; then
      [ "$digest" = empty ] && [ -z "$delivered" ] || echo "current $id"
      continue
    fi
    if FM_HOME="$FM_HOME" FM_SEND_EXPECTED_SPAWN_GEN="$generation" "$SCRIPT_DIR/fm-send.sh" "$id" --stdin >/dev/null <<EOF_SEND
Firstmate re-sent the project standing knowledge for $project. It replaces the project standing section of your brief. Follow this copy from now on.

$section
EOF_SEND
    then
      mkdir -p "$DATA/$id"
      fm_standing_receipt "$DATA/$id" "$digest"
      echo "sent $id"
    else
      echo "failed $id"
      failed=1
    fi
  done
  return "$failed"
}

cmd=${1:-}
shift || true
case "$cmd" in
  -h | --help | help) usage ;;
  approve | rule) cmd_add "$cmd" "$@" ;;
  wired) cmd_wired "$@" ;;
  render) cmd_render "$@" ;;
  resend) cmd_resend "$@" ;;
  *) usage >&2; exit 2 ;;
esac
