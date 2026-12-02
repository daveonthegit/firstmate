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
# worktree. It may not contain a newline or a carriage return, and it may not
# be a standalone comment, which would exit 0 without checking anything.
#
# Completion contract: the same task kinds may also carry an opt-in
# `# Completion contract` section, rendered before the gates from up to five
# single-line fields given as repeatable `--contract <field>=<text>`: outcome,
# verification, constraints, boundaries, and stop_when. A brief without any
# field has no section. This file renders the section and reads it back.
# Contract text is as private as gate text: it crosses to a worker host only
# on stdin and stays out of the adapter launch prompt.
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
FM_CONTRACT_HEADING='# Completion contract'
# shellcheck disable=SC2016 # Literal brief text.
FM_CONTRACT_INTRO='Before your first `done:` line, check your final work against every field of this completion contract, exactly as written.'
FM_CONTRACT_FIELDS=(outcome verification constraints boundaries stop_when)
FM_CONTRACT_LABELS=(Outcome Verification Constraints Boundaries 'Stop when')
FM_CONTRACT=('' '' '' '' '')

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
  if [ -z "$FM_GATE_ERROR" ]; then
    case "${cmd#"${cmd%%[![:space:]]*}"}" in
      '#'*) FM_GATE_ERROR="a gate must be a command, not a comment" ;;
    esac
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
  section=$(fm_brief_heading_parse "$1" "$FM_GATE_HEADING" body "$FM_GATE_INTRO") || return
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

# Print a brief without its `# Completion gates` and `# Completion contract`
# sections.
fm_brief_without_completion() {  # <brief>
  (
    set -o pipefail
    fm_brief_heading_parse "$1" "$FM_GATE_HEADING" omit "$FM_GATE_INTRO" |
      fm_brief_heading_parse - "$FM_CONTRACT_HEADING" omit "$FM_CONTRACT_INTRO"
  )
}

# Set one FM_CONTRACT field from <field>=<text>. A field already set is an
# error, or is kept unchanged with carry. On failure set FM_GATE_ERROR and
# return 1.
fm_contract_set() {  # <field>=<text> [carry]
  local spec=$1 carry=${2:-} field text i cr=$'\r'
  FM_GATE_ERROR=
  field=${spec%%=*}
  text=${spec#*=}
  for i in 0 1 2 3 4; do
    [ "$spec" != "$field" ] && [ "${FM_CONTRACT_FIELDS[$i]}" = "$field" ] || continue
    if [ -n "${FM_CONTRACT[$i]}" ]; then
      [ -n "$carry" ] && return 0
      FM_GATE_ERROR="contract field $field is given twice"
      return 1
    fi
    case "$text" in
      *$'\n'* | *"$cr"*) FM_GATE_ERROR="contract field $field must be a single line"; return 1 ;;
    esac
    [ -n "$(printf '%s' "$text" | tr -d '[:space:]')" ] || {
      FM_GATE_ERROR="contract field $field must not be blank"
      return 1
    }
    FM_CONTRACT[i]=$text
    return 0
  done
  FM_GATE_ERROR="a contract field must be <field>=<text> with field outcome, verification, constraints, boundaries, or stop_when (got '$field')"
  return 1
}

# Render the brief's `# Completion contract` section from FM_CONTRACT; nothing
# when no field is set.
fm_contract_section() {
  local i lines=()
  for i in 0 1 2 3 4; do
    [ -z "${FM_CONTRACT[$i]}" ] || lines+=("- ${FM_CONTRACT_LABELS[$i]}: ${FM_CONTRACT[$i]}")
  done
  [ "${#lines[@]}" -gt 0 ] || return 0
  printf '%s\n' "$FM_CONTRACT_HEADING" "$FM_CONTRACT_INTRO" "${lines[@]}"
  printf '%s\n' "Report \`done:\` only when every field above holds for your final work; if one cannot hold for a reason outside your work, append \`blocked [at=<epoch>]: {why}\` instead and stop."
  [ -z "${FM_CONTRACT[4]}" ] ||
    printf '%s\n' "Once the Stop when condition is met, do no further work: report \`done:\` if every other field holds, or \`blocked\` as above otherwise."
}

# Print the fields recorded in a brief's `# Completion contract` section as
# <field>=<text> lines in section order. A brief without it prints nothing.
fm_brief_contract() {  # <brief>
  local section
  section=$(fm_brief_heading_parse "$1" "$FM_CONTRACT_HEADING" body "$FM_CONTRACT_INTRO") || return
  [ -n "$section" ] || return 0
  if ! FM_CONTRACT_LABEL_LIST="$(printf '%s\n' "${FM_CONTRACT_LABELS[@]}")" \
    FM_CONTRACT_FIELD_LIST="$(printf '%s\n' "${FM_CONTRACT_FIELDS[@]}")" awk '
    BEGIN {
      n = split(ENVIRON["FM_CONTRACT_FIELD_LIST"], field, "\n")
      split(ENVIRON["FM_CONTRACT_LABEL_LIST"], label, "\n")
    }
    NR == 1 { next }
    {
      for (i = 1; i <= n; i++) {
        p = "- " label[i] ": "
        if (index($0, p) == 1 && !seen[i]) {
          seen[i] = 1
          printf "%s=%s\n", field[i], substr($0, length(p) + 1)
          count++
          next
        }
      }
      exit
    }
    END { if (!count) exit 1 }
  ' <<<"$section"; then
    printf 'error: invalid completion contract in %s\n' "$1" >&2
    return 1
  fi
}
