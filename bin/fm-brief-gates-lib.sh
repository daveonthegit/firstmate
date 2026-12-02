# shellcheck shell=bash
# Completion gates: runnable shell commands a worker must pass before `done:`.
# Usage: . bin/fm-brief-gates-lib.sh
#
# This file is the single owner of the gate format: which commands are valid,
# the per-project preset file, the brief's `# Completion gates` section, and
# reading that section back. bin/fm-brief.sh renders it from repeatable
# --gate flags and the preset; bin/fm-handoff.sh and bin/fm-spawn.sh --host
# read it back so a continuation or a worker-host brief carries the same gates.
#
# Gates apply to direct-PR and local-only ships and to scouts only: a
# no-mistakes ship already runs its validation pipeline, and a secondmate
# charter is not a task. The rendered section instructs the worker to run gates.
#
# A gate is one nonblank line of shell, run from the top level of the task's
# worktree. It may not contain a newline or a carriage return.
#
# Preset: the optional local, gitignored config/brief-gates/<repo-name> file
# holds one gate per line, preserving surrounding whitespace; blank lines and
# lines whose first nonblank character is `#` are ignored. Its gates come first, then each --gate in
# order. A repo name that is not a plain file name has no preset.

if ! declare -F fm_brief_heading_body >/dev/null; then
  # shellcheck source=bin/fm-brief-heading-lib.sh
  . "$(dirname "${BASH_SOURCE[0]}")/fm-brief-heading-lib.sh"
fi

FM_GATE_ERROR=
FM_GATE_PRESET=()
FM_GATE_HEADING='# Completion gates'
FM_GATE_INTRO='Before your first `done:` line, run every gate below from the top level of your worktree, in order and exactly as written; each line inside the fence is one shell command.'

# Validate one gate command; on failure set FM_GATE_ERROR and return 1.
fm_gate_valid() {  # <command>
  local cmd=$1 cr=$'\r'
  FM_GATE_ERROR=
  case "$cmd" in
    *$'\n'* | *"$cr"*) FM_GATE_ERROR="a gate must be a single line" ;;
  esac
  if [ -z "$FM_GATE_ERROR" ] && [ -z "$(printf '%s' "$cmd" | tr -d '[:space:]')" ]; then
    FM_GATE_ERROR="a gate must not be blank"
  fi
  [ -z "$FM_GATE_ERROR" ]
}

# The preset path for a repo name, or nothing when the name cannot name one.
fm_gate_preset_path() {  # <config-dir> <repo-name>
  case "$2" in
    '' | . | .. | */* | *\\* | *$'\n'* | *$'\r'*) return 0 ;;
  esac
  printf '%s\n' "$1/brief-gates/$2"
}

# Load the preset's gates into the FM_GATE_PRESET array, in file order. An
# absent preset loads nothing; a present path that is not a readable regular
# file, or holds an invalid gate, sets FM_GATE_ERROR and returns 1. It assigns
# globals, so call it directly rather than in a command substitution.
fm_gate_preset_read() {  # <config-dir> <repo-name>
  local path line body first
  FM_GATE_ERROR=
  FM_GATE_PRESET=()
  path=$(fm_gate_preset_path "$1" "$2")
  [ -n "$path" ] || return 0
  [ -e "$path" ] || [ -L "$path" ] || return 0
  { [ -f "$path" ] && body=$(cat "$path" 2>/dev/null); } || {
    FM_GATE_ERROR="$path must be a readable regular file"
    return 1
  }
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    first=${line#"${line%%[![:space:]]*}"}
    case "$first" in '' | '#'*) continue ;; esac
    fm_gate_valid "$line" || { FM_GATE_ERROR="$path: $FM_GATE_ERROR"; return 1; }
    FM_GATE_PRESET+=("$line")
  done <<<"$body"
}

# Render the brief's `# Completion gates` section for the given gates.
fm_gate_section() {  # <command>...
  local cmd fence='```'
  for cmd in "$@"; do
    while [[ "$cmd" == *"$fence"* ]]; do fence=$fence'`'; done
  done
  printf '%s\n' "$FM_GATE_HEADING" "$FM_GATE_INTRO" "${fence}sh" "$@" "$fence"
  printf '%s\n' "A gate passes only when it exits 0."
  printf '%s\n' "Report \`done:\` only after one run in which every gate passed against your final work; if the work changes after a passing run, run them all again."
  printf '%s\n' "If a gate fails because of your work, fix the work and rerun every gate."
  printf '%s\n' "Never edit, skip, reorder, or weaken a gate, and never change the project only to silence one."
  printf '%s\n' "If a gate cannot pass for a reason outside your work - a missing tool, a broken environment, or a failure already present where your work started - append \`blocked [at=<epoch>]: gate {ordinal} failed: {redacted one-line cause}\` instead of \`done:\` and stop."
  printf '%s\n' "Number the gates from 1 in the order listed and keep raw commands, output, and credentials out of status lines."
}

# Print the gates recorded in a brief's `# Completion gates` section, one per
# line, in order. A brief without the section prints nothing.
fm_brief_gates() {  # <brief>
  local section
  section=$(fm_brief_heading_parse "$1" "$FM_GATE_HEADING" body "$FM_GATE_INTRO" '# Home brief additions') || return
  [ -n "$section" ] || return 0
  if ! awk '
    NR == 2 && /^```+sh$/ { fence = substr($0, 1, length($0) - 2); next }
    fence != "" && $0 == fence && commands != "" { printf "%s", commands; closed = 1; exit }
    fence != "" && index($0, fence) { exit }
    fence != "" && /[^[:space:]]/ { commands = commands $0 "\n"; next }
    NR >= 2 { exit }
    END { if (!closed) exit 1 }
  ' <<<"$section"; then
    printf 'error: invalid completion gate fence in %s\n' "$1" >&2
    return 1
  fi
}

fm_brief_without_gates() {  # <brief>
  fm_brief_heading_parse "$1" "$FM_GATE_HEADING" omit "$FM_GATE_INTRO" '# Home brief additions'
}
