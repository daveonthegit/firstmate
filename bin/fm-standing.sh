#!/usr/bin/env bash
# Per-project standing knowledge: the captain's approved designs and assets
# and standing rules for one project, kept in this firstmate home (never in the
# project) at data/projects/<project>/standing.md, and delivered WHOLE to every
# ship and scout worker on that project.
# Usage:
#   fm-standing.sh path <project>
#   fm-standing.sh digest <path>
#   fm-standing.sh approve <project> --name <title> --quote <captain words> --source <path> [--source <path>]... [--date YYYY-MM-DD] [--wired <status>]
#   fm-standing.sh rule <project> --name <title> --quote <captain words> [--source <path>]... [--date YYYY-MM-DD]
#   fm-standing.sh wired <project> --name <title> --status <status>
#   fm-standing.sh render <project> [--task <task-id>]
#   fm-standing.sh check <project>
#   fm-standing.sh resend <project> [--force] [<task-id>...]
#
# <project> is the project's registry name, the same name bin/fm-brief.sh is
# given and the basename of its clone under projects/. A name that cannot key a
# file (empty, a path, or starting with '.') has no standing file: render
# prints nothing for it and every writing subcommand refuses it.
#
# File format. The file holds two level-2 sections, "## Approved designs and
# assets" and "## Standing rules". Each entry is a level-3 "### <title>"
# heading followed by field lines:
#   - date: YYYY-MM-DD
#   - captain: "<the captain's own words>"
#   - source: <path> @sha256:<hex>      (zero or more; approvals need one)
#   - wired: <status>                   (approvals only; "not yet" until it is in the game or product)
# Entries are written only from the captain's actual words: approve and rule
# require --quote, and the file is for directions the captain gave, never for
# firstmate's inferences. A source path is absolute or relative to FM_HOME; its
# digest is sha256 of a file's bytes, or for a directory of the sorted
# "<sha256>  <relative path>" lines of every regular file under it (skipping
# .git). Hand edits are allowed as long as the structure rules below hold.
#
# approve / rule append one entry to the end of their section, creating the
# file and section when absent, and record each --source with its current
# digest. They refuse a duplicate title, a missing source, a date that is not
# YYYY-MM-DD, and a result that render would refuse, so the file never grows
# past the cap. approve defaults --wired to "not yet". wired rewrites one
# approval's wired line. Every write is atomic (temp file plus rename) and ends
# by naming the live tasks still holding an older copy (see check).
#
# render prints the bounded "# Project standing knowledge" brief section, or
# nothing when the file is absent or blank. bin/fm-brief.sh embeds it in every
# ship and scout brief, and resend sends it. The section opens with a
#   <!-- fm-standing project=<project> digest=sha256:<hex> -->
# marker whose digest covers the rendered entries (recheck flags included),
# then the worker instructions - follow the entries, work from their sources,
# recheck flagged ones, and write a "Sources used:" line (a scout ends its
# report with it; a ship writes it to data/<task-id>/sources-used.md) - then
# the file between <!-- fm-standing:begin --> and <!-- fm-standing:end -->.
# Each source line whose file changed or vanished since its digest was
# recorded, or that carries no digest, gains a "**needs rechecking**" note,
# and the instructions list those entries by title. render refuses, rather than
# truncating or corrupting the brief: a file over the byte cap
# (FM_STANDING_MAX_BYTES, default 16384), a level-1 heading (it would end the
# section early), a "Delivery contract: mode=" line, an unclosed code fence,
# or a line carrying the fm-standing markers.
#
# check lists every live ship or scout task of the project recorded in this
# home's state/<id>.meta (project= or remote_project= basename) as
# "current <id>" or "stale <id>", comparing the digest last delivered to it -
# data/<id>/standing.delivered, else the marker in data/<id>/brief.md - with
# the current render. A task placed on a worker host (remote_project=) never
# counts its brief marker, because the host re-renders the brief with only the
# Task carried over, so it stays stale until resend reaches it. An absent file
# lists nothing.
# resend steers each stale task (or each named task; --force sends even when
# current) the current section through bin/fm-send.sh and records the
# delivered digest in data/<id>/standing.delivered. It prints "sent <id>" or
# "failed <id>" and exits 1 when any send failed. Run it after every change to
# the file, and for one task with --force after that worker reports a context
# compaction or restart.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
MAX_BYTES="${FM_STANDING_MAX_BYTES:-16384}"
APPROVALS_HEADING='## Approved designs and assets'
RULES_HEADING='## Standing rules'

# shellcheck source=bin/fm-brief-heading-lib.sh
. "$SCRIPT_DIR/fm-brief-heading-lib.sh"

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

case "$MAX_BYTES" in
  '' | *[!0-9]*) die "FM_STANDING_MAX_BYTES must be a positive integer (got '$MAX_BYTES')" ;;
esac

valid_project() {
  case "$1" in
    '' | .* | */* | *[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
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
      cd "$p" || exit 1
      find . -name .git -prune -o -type f -print | LC_ALL=C sort | while IFS= read -r f; do
        printf '%s  %s\n' "$(sha256_stdin < "$f")" "$f"
      done
    ) | sha256_stdin
  else
    return 1
  fi
}

# Refuse a file that cannot be embedded intact. Prints the reason.
validate_file() {
  local file=$1 bytes
  bytes=$(wc -c < "$file" | tr -d ' ')
  if [ "$bytes" -gt "$MAX_BYTES" ]; then
    echo "$file is $bytes bytes, over the $MAX_BYTES-byte cap for standing knowledge; trim or retire entries (the whole file is delivered to every worker, so it is never truncated)"
    return 1
  fi
  if awk '
    /^ *(```|~~~)/ { fenced = !fenced; next }
    !fenced && /^ ? ? ?#([[:space:]]|$)/ { found = 1 }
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
  local file=$1 line title='(untitled)' path recorded current
  local re_digest='^- source: (.+) @sha256:([0-9a-f]{64})[[:space:]]*$'
  local re_source='^- source:[[:space:]]'
  FLAGGED=()
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      '### '*) title=${line#'### '} ;;
    esac
    if [[ $line =~ $re_digest ]]; then
      path=${BASH_REMATCH[1]}
      recorded=${BASH_REMATCH[2]}
      if current=$(digest_path "$(resolve_source "$path")"); then
        if [ "$current" != "$recorded" ]; then
          line+=" - **needs rechecking**: this source changed after it was recorded"
          flag_title "$title"
        fi
      else
        line+=" - **needs rechecking**: this source is missing"
        flag_title "$title"
      fi
    elif [[ $line =~ $re_source ]]; then
      line+=" - **needs rechecking**: no digest was recorded for this source"
      flag_title "$title"
    fi
    printf '%s\n' "$line"
  done < "$file"
}

has_content() {
  [ -f "$1" ] && [ -n "$(tr -d '[:space:]' < "$1")" ]
}

# Current digest of a project's rendered entries; empty when no file.
current_digest() {
  local file
  file=$(standing_file "$1")
  has_content "$file" || return 0
  validate_file "$file" >/dev/null || return 1
  flagged_body "$file" | sha256_stdin
}

cmd_render() {
  local project=${1:-} task='' file body body_file digest sources_dest reason t list=''
  shift || true
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --task) [ "$#" -ge 2 ] || die "--task requires a value"; task=$2; shift 2 ;;
      *) die "render: unknown argument '$1'" ;;
    esac
  done
  valid_project "$project" || return 0
  file=$(standing_file "$project")
  has_content "$file" || return 0
  reason=$(validate_file "$file") || die "$reason"
  # Run in this shell, not a command substitution, so FLAGGED survives.
  body_file=$(mktemp "${TMPDIR:-/tmp}/fm-standing.XXXXXX")
  flagged_body "$file" > "$body_file"
  body=$(cat "$body_file")
  digest=$(sha256_stdin < "$body_file")
  rm -f "$body_file"
  if [ -n "$task" ]; then
    sources_dest="\`$DATA/$task/sources-used.md\`"
  else
    sources_dest="\`$DATA/<task-id>/sources-used.md\`"
  fi
  printf '%s\n' \
    '# Project standing knowledge' \
    "<!-- fm-standing project=$project digest=sha256:$digest -->" \
    "These are the captain's standing directions for $project, recorded in firstmate's home from the captain's own words and delivered whole to every worker on this project: approved designs and assets, with their sources and whether each is wired in yet, and standing rules." \
    "Follow them as the captain's instructions; where the \`# Task\` above says otherwise, its newer words win, and say so in your report." \
    "Work from each entry's cited source files themselves, never from a summary of them." \
    "An entry marked **needs rechecking** cites a source that changed or vanished after it was recorded: read the current source and report the difference before relying on it." \
    "Never edit the standing file yourself; report anything wrong or missing in it to firstmate." \
    "Before your first \`done:\` line, record one \`Sources used:\` line naming the standing entries (by title) and the source files you relied on, or \`Sources used: none\`: a scout ends its report with it, and a ship writes it to $sources_dest."
  if [ "${#FLAGGED[@]}" -gt 0 ]; then
    for t in "${FLAGGED[@]}"; do
      list+="${list:+; }$t"
    done
    printf 'Needs rechecking now: %s.\n' "$list"
  fi
  printf '\n%s\n%s\n%s\n' '<!-- fm-standing:begin -->' "$body" '<!-- fm-standing:end -->'
}

one_line() {
  # Collapse newlines so a quote or title stays on its field line.
  printf '%s' "$1" | tr '\n\r' '  '
}

valid_date() {
  [[ $1 =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]
}

# Append an entry to a section and install the result atomically.
write_entry() {  # <project> <section-heading> <entry-text>
  local project=$1 heading=$2 entry=$3 file dir tmp reason
  file=$(standing_file "$project")
  dir=$(dirname "$file")
  mkdir -p "$dir"
  tmp=$(mktemp "$dir/.standing.XXXXXX")
  if [ -f "$file" ]; then
    cat "$file" > "$tmp"
  else
    printf '%s\n\n%s\n' "$APPROVALS_HEADING" "$RULES_HEADING" > "$tmp"
  fi
  if ! grep -qxF -- "$heading" "$tmp"; then
    printf '\n%s\n' "$heading" >> "$tmp"
  fi
  ENTRY="$entry" awk -v heading="$heading" '
    function emit() {
      print ""
      printf "%s\n", ENVIRON["ENTRY"]
      done = 1
    }
    {
      if (in_section && !done && $0 ~ /^## /) { emit(); print ""; in_section = 0 }
      if ($0 == heading) in_section = 1
      print
    }
    END { if (!done) { print ""; printf "%s\n", ENVIRON["ENTRY"] } }
  ' "$tmp" | awk '
    # Squeeze runs of blank lines to one so repeated appends stay tidy.
    /^[[:space:]]*$/ { if (blank) next; blank = 1; print; next }
    { blank = 0; print }
  ' > "$tmp.new"
  mv "$tmp.new" "$tmp"
  if ! reason=$(validate_file "$tmp"); then
    rm -f "$tmp"
    die "refusing the write: ${reason/$tmp/$file}"
  fi
  mv "$tmp" "$file"
}

report_live() {
  local project=$1 stale
  stale=$(cmd_check "$project" | awk '$1 == "stale" {print $2}' | tr '\n' ' ')
  if [ -n "$stale" ]; then
    echo "live tasks holding an older copy: ${stale% } - run: bin/fm-standing.sh resend $project"
  fi
}

cmd_add() {  # <approve|rule> <project> args...
  local kind=$1 project=${2:-} name='' quote='' date wired='not yet' entry src abs digest sources=()
  shift 2 || die "$kind requires a project"
  valid_project "$project" || die "'$project' is not a project registry name"
  date=$(date +%Y-%m-%d)
  while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] || die "$1 requires a value"
    case "$1" in
      --name) name=$(one_line "$2") ;;
      --quote) quote=$(one_line "$2") ;;
      --source) sources+=("$2") ;;
      --date) date=$2 ;;
      --wired) [ "$kind" = approve ] || die "--wired applies only to approve"; wired=$(one_line "$2") ;;
      *) die "$kind: unknown argument '$1'" ;;
    esac
    shift 2
  done
  [ -n "${name//[[:space:]]/}" ] || die "$kind requires --name <title>"
  [ -n "${quote//[[:space:]]/}" ] || die "$kind requires --quote with the captain's own words; standing entries are written only from what the captain said"
  valid_date "$date" || die "--date must be YYYY-MM-DD (got '$date')"
  [ "$kind" = rule ] || [ "${#sources[@]}" -gt 0 ] || die "approve requires at least one --source naming the approved design or asset files"
  if [ -f "$(standing_file "$project")" ] && grep -qxF -- "### $name" "$(standing_file "$project")"; then
    die "an entry titled '$name' already exists in $(standing_file "$project")"
  fi
  entry="### $name"$'\n'"- date: $date"$'\n'"- captain: \"$quote\""
  for src in "${sources[@]+"${sources[@]}"}"; do
    abs=$(resolve_source "$src")
    digest=$(digest_path "$abs") || die "source not found: $abs"
    entry+=$'\n'"- source: $src @sha256:$digest"
  done
  if [ "$kind" = approve ]; then
    entry+=$'\n'"- wired: $wired"
    write_entry "$project" "$APPROVALS_HEADING" "$entry"
  else
    write_entry "$project" "$RULES_HEADING" "$entry"
  fi
  echo "recorded: $name in $(standing_file "$project")"
  report_live "$project"
}

cmd_wired() {
  local project=${1:-} name='' status='' file tmp reason
  shift || die "wired requires a project"
  valid_project "$project" || die "'$project' is not a project registry name"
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
  { [ -f "$file" ] && grep -qxF -- "### $name" "$file"; } || die "no entry titled '$name' in $file"
  tmp=$(mktemp "$(dirname "$file")/.standing.XXXXXX")
  NAME="### $name" STATUS="- wired: $status" awk '
    function finish() { if (in_entry && !written) print ENVIRON["STATUS"]; in_entry = 0 }
    /^#+ / { finish() }
    $0 == ENVIRON["NAME"] { print; in_entry = 1; written = 0; next }
    in_entry && /^- wired:/ { if (!written) print ENVIRON["STATUS"]; written = 1; next }
    in_entry && /^[[:space:]]*$/ { finish() }
    { print }
    END { finish() }
  ' "$file" > "$tmp"
  if ! reason=$(validate_file "$tmp"); then
    rm -f "$tmp"
    die "refusing the write: ${reason/$tmp/$file}"
  fi
  mv "$tmp" "$file"
  echo "wired: $name -> $status"
  report_live "$project"
}

meta_value() {  # <meta> <key>
  sed -n "s/^$2=//p" "$1" | tail -n 1
}

delivered_digest() {  # <task-id>
  local id=$1
  if [ -f "$DATA/$id/standing.delivered" ]; then
    head -n 1 "$DATA/$id/standing.delivered"
  elif grep -q '^remote_project=' "$STATE/$id.meta" 2>/dev/null; then
    # A worker-host brief is re-rendered there with only the Task carried
    # over, so this home's brief marker proves nothing was delivered.
    return 0
  elif [ -f "$DATA/$id/brief.md" ]; then
    sed -n 's/^<!-- fm-standing project=[^ ]* digest=sha256:\([0-9a-f]*\) -->$/\1/p' "$DATA/$id/brief.md" | tail -n 1
  fi
}

project_tasks() {  # <project>: live ship/scout task ids
  local meta id kind proj
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    id=$(basename "$meta" .meta)
    kind=$(meta_value "$meta" kind)
    case "$kind" in ship | scout | '') ;; *) continue ;; esac
    proj=$(meta_value "$meta" project)
    [ -n "$proj" ] || proj=$(meta_value "$meta" remote_project)
    [ -n "$proj" ] && [ "$(basename "$proj")" = "$1" ] || continue
    printf '%s\n' "$id"
  done
}

cmd_check() {
  local project=${1:-} current id
  valid_project "$project" || die "'$project' is not a project registry name"
  current=$(current_digest "$project") || die "$(validate_file "$(standing_file "$project")")"
  [ -n "$current" ] || return 0
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    if [ "$(delivered_digest "$id")" = "$current" ]; then
      echo "current $id"
    else
      echo "stale $id"
    fi
  done < <(project_tasks "$project")
}

cmd_resend() {
  local project=${1:-} force=0 ids=() id section digest failed=0
  shift || die "resend requires a project"
  valid_project "$project" || die "'$project' is not a project registry name"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --force) force=1 ;;
      -*) die "resend: unknown flag '$1'" ;;
      *) ids+=("$1") ;;
    esac
    shift
  done
  digest=$(current_digest "$project") || die "$(validate_file "$(standing_file "$project")")"
  [ -n "$digest" ] || die "no standing knowledge recorded for $project at $(standing_file "$project")"
  if [ "${#ids[@]}" -eq 0 ]; then
    while IFS= read -r id; do
      [ -n "$id" ] && ids+=("$id")
    done < <(cmd_check "$project" | awk '$1 == "stale" || f {print $2}' f="$force")
  fi
  for id in "${ids[@]+"${ids[@]}"}"; do
    [ -f "$STATE/$id.meta" ] || { echo "failed $id (no task record in $STATE)"; failed=1; continue; }
    if [ "$force" -eq 0 ] && [ "$(delivered_digest "$id")" = "$digest" ]; then
      echo "current $id"
      continue
    fi
    section=$(cmd_render "$project" --task "$id")
    if FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-send.sh" "$id" \
      "Firstmate re-sent the project standing knowledge for $project. It replaces the \`# Project standing knowledge\` section of your brief; follow this copy from now on."$'\n\n'"$section" >/dev/null; then
      mkdir -p "$DATA/$id"
      printf '%s\n' "$digest" > "$DATA/$id/standing.delivered"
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
  path)
    valid_project "${1:-}" || die "'${1:-}' is not a project registry name"
    standing_file "$1"
    ;;
  digest)
    [ -n "${1:-}" ] || die "digest requires a path"
    d=$(digest_path "$(resolve_source "$1")") || die "not a file or directory: $(resolve_source "$1")"
    printf 'sha256:%s\n' "$d"
    ;;
  approve | rule) cmd_add "$cmd" "$@" ;;
  wired) cmd_wired "$@" ;;
  render) cmd_render "$@" ;;
  check) cmd_check "$@" ;;
  resend) cmd_resend "$@" ;;
  *) usage >&2; exit 2 ;;
esac
