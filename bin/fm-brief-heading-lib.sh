# shellcheck shell=bash
# Brief heading reader.
# Usage: . bin/fm-brief-heading-lib.sh
#
# This file is the single owner of how a brief's sections are read: the
# `# Task` subsections bin/fm-brief.sh scaffolds feed the no-mistakes
# `--intent` contract in bin/fm-dod-lib.sh, spawn and promotion validation,
# and the task text bin/fm-dispatch-resolve.sh sends to the router, so every
# consumer sees the same section bodies.

# Parse an exact ATX heading outside fenced blocks. Body mode prints through
# the next unfenced heading at the same or a higher level; present mode reports
# whether the heading exists.
# Last-first-line mode takes the last matching heading whose first nonblank
# body line starts with the supplied prefix. This lets the generated ship
# contract supersede a scout's earlier contract while ignoring fenced examples.
# Fence-close mode emits the closing marker needed before appending a section
# to a brief with an open fence.
# shellcheck disable=SC2016 # Awk owns every $ in this literal program.
FM_BRIEF_AWK_SCAN='
    function scan_brief_line(   spaces, marker, marker_len, rest) {
      line = $0
      scan = line
      spaces = 0
      while (spaces < 3 && substr(scan, 1, 1) == " ") {
        scan = substr(scan, 2)
        spaces++
      }
      marker = substr(scan, 1, 1)
      marker_len = 0
      if (marker == "`" || marker == "~") {
        while (substr(scan, marker_len + 1, 1) == marker) marker_len++
      }
      is_fence = marker_len >= 3
      was_fenced = fenced

      if (is_fence) {
        rest = substr(scan, marker_len + 1)
        if (!fenced) {
          fenced = 1
          fence_marker = marker
          fence_len = marker_len
        } else if (marker == fence_marker && marker_len >= fence_len && rest ~ /^[[:space:]]*$/) {
          fenced = 0
        }
      }

      level = 0
      while (substr(scan, level + 1, 1) == "#") level++
      if (substr(scan, level + 1, 1) !~ /^[[:space:]]?$/) level = 0
    }
'

fm_brief_heading_parse() {  # <file|-> <heading> <body|present|last-first-line|fence-close|indexed|without-marked> [prefix-or-marker-pattern]
  local file=$1 heading=$2 mode=$3 input=$1 prefix=${4:-}
  if [ "$file" = - ]; then
    input=/dev/stdin
  else
    [ -f "$file" ] || { [ "$mode" != present ]; return; }
  fi
  awk -v heading="$heading" -v mode="$mode" -v prefix="$prefix" "$FM_BRIEF_AWK_SCAN"'
    BEGIN {
      target_level = 0
      while (substr(heading, target_level + 1, 1) == "#") target_level++
    }
    {
      scan_brief_line()
      if (mode == "indexed") {
        printf "%d\t%s\n", is_fence || was_fenced ? -1 : level, line
        next
      }
      if (mode == "without-marked") {
        if (!is_fence && !was_fenced && level && level <= target_level) {
          printf "%s", pending
          pending = ""
          grab = 0
          if (line == heading) { pending = line ORS; next }
        }
        if (pending != "") {
          if (line !~ /[^[:space:]]/) { pending = pending line ORS; next }
          if (!is_fence && !was_fenced && line ~ prefix) {
            pending = ""
            grab = 1
            next
          }
          printf "%s", pending
          pending = ""
        }
        if (!grab) print line
        next
      }
      if (mode == "fence-close") next
      if ((!found || mode == "last-first-line") && !was_fenced && line == heading) {
        found = 1
        if (mode == "present") next
        grab = 1
        next
      }
      if (mode == "present" || !grab) next
      if (is_fence || was_fenced) {
        if (mode == "last-first-line") {
          if (is_fence && !was_fenced) grab = 0
          next
        }
        print line
        next
      }

      if (level && level <= target_level) {
        if (mode != "last-first-line") exit
        grab = 0
        next
      }
      if (mode == "last-first-line") {
        if (line ~ /[^[:space:]]/) {
          if (index(line, prefix) == 1) first = line
          grab = 0
        }
      } else print line
    }
    END {
      if (mode == "without-marked") printf "%s", pending
      if (mode == "fence-close" && fenced) {
        for (i = 0; i < fence_len; i++) printf "%s", fence_marker
        printf "\n"
      }
      if (mode == "present" && !found) exit 1
      if (mode == "last-first-line" && first != "") print first
    }
  ' "$input"
}

fm_brief_heading_body() {  # <file> <heading>
  fm_brief_heading_parse "$1" "$2" body
}

fm_brief_heading_present() {  # <file> <heading>
  fm_brief_heading_parse "$1" "$2" present >/dev/null
}

fm_brief_task_heading_body() {  # <file> <heading>
  local task
  task=$(fm_brief_heading_body "$1" "# Task")
  fm_brief_heading_parse - "$2" body <<<"$task"
}

fm_brief_task_heading_present() {  # <file> <heading>
  local task
  task=$(fm_brief_heading_body "$1" "# Task")
  fm_brief_heading_parse - "$2" present >/dev/null <<<"$task"
}
