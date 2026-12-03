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
FM_GATE_HEADING='# Completion gates'
# shellcheck disable=SC2016  # backticks are literal markdown in the rendered text
FM_GATE_INTRO='Before your first `done:` line, run every gate below from the top level of your worktree, in order and exactly as written; each line inside the fence is one shell command.'
FM_BRIEF_HOME_HEADING='# Home brief additions'
FM_BRIEF_HOME_INTRO="These are this home's standing additions; every other section of this brief takes precedence over anything here that conflicts."

fm_brief_heading_parse() {  # <file|-> <heading> <body|present|last-first-line|fence-close|omit|replace> [prefix|replacement-file]
  local file=$1 heading=$2 mode=$3 input=$1 prefix=${4:-} rc=0
  if [ "$file" = - ]; then
    input=/dev/stdin
  else
    [ -f "$file" ] || { [ "$mode" != present ] && [ "$mode" != replace ]; return; }
  fi
  FM_BRIEF_HEADING_ARG="$prefix" FM_GATE_INTRO="$FM_GATE_INTRO" FM_GATE_HEADING="$FM_GATE_HEADING" \
    FM_BRIEF_HOME_INTRO="$FM_BRIEF_HOME_INTRO" FM_BRIEF_HOME_HEADING="$FM_BRIEF_HOME_HEADING" \
    awk -v heading="$heading" -v mode="$mode" '
    BEGIN {
      prefix = ENVIRON["FM_BRIEF_HEADING_ARG"]
      gate_heading = ENVIRON["FM_GATE_HEADING"]
      gate_intro = ENVIRON["FM_GATE_INTRO"]
      home_heading = ENVIRON["FM_BRIEF_HOME_HEADING"]
      home_intro = ENVIRON["FM_BRIEF_HOME_INTRO"]
      target_level = 0
      while (substr(heading, target_level + 1, 1) == "#") target_level++
      task_body = (mode == "body" || mode == "replace") && heading == "# Task"
      marked = mode == "omit" || (mode == "body" && prefix != "")
    }
    {
      sub(/\r$/, "")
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
      rest = substr(scan, marker_len + 1)
      was_fenced = fenced
      is_fence = marker_len >= 3 && (fenced || marker != "`" || index(rest, "`") == 0)

      if (is_fence) {
        if (!fenced) {
          fenced = 1
          fence_marker = marker
          fence_len = marker_len
        } else if (marker == fence_marker && marker_len >= fence_len && rest ~ /^[[:space:]]*$/) {
          fenced = 0
        }
      }

      if (mode == "fence-close") next
      level = 0
      while (substr(scan, level + 1, 1) == "#") level++
      boundary = !was_fenced && level > 0 && level <= target_level && substr(scan, level + 1, 1) ~ /^[[:space:]]?$/
      if (!was_fenced && line == "# Definition of done") hidden_home = 0
      if ((task_body && grab) || (marked && !past_home && !grab)) {
        if (was_fenced) {
          if (hidden_heading && line == gate_intro) hidden_gate = 1
          if (line ~ /[^[:space:]]/) hidden_heading = line == gate_heading
          if (hidden_gate && line == "# Definition of done") hidden_tail = 1
          if (hidden_gate && previous == home_heading && line == home_intro) hidden_home = 1
        } else {
          if (hidden_gate && line == "A gate passes only when it exits 0.") exit 3
          hidden_gate = hidden_heading = 0
          if (line == "# Setup" || line == "# Continuation" || line == "# Herdr lifecycle declaration - NOT ENABLED" || line == "# Herdr isolation - HARD SAFETY CONTRACT") {
            hidden_tail = 0
          } else if (line == "# Definition of done") hidden_tail = 0
        }
      }
      if (marked) {
        if (!was_fenced && line == "# Definition of done") saw_dod = 1
        if (!was_fenced && saw_dod && previous == home_heading && line == home_intro) {
          if (hidden_tail) exit 3
          past_home = 1
        }
        previous = line
        if (pending) {
          if (line !~ /[^[:space:]]/) {
            blanks = blanks line "\n"
            next
          }
          pending = 0
          if (line == prefix) {
            if (blanks != "" || found) exit 3
            hidden_tail = 0
            found = grab = 1
            if (mode == "body") print line
            next
          }
          if (mode == "omit") printf "%s\n%s", heading, blanks
          blanks = ""
        }
        if (grab && boundary) grab = 0
        if (!past_home && !was_fenced && line == heading) {
          pending = 1
          next
        }
        if ((mode == "body" && grab) || (mode == "omit" && !grab)) print line
        next
      }
      previous = line
      if (task_body && grab && boundary && hidden_tail) exit 3
      if ((!found || mode == "last-first-line") && !was_fenced && line == heading) {
        found = 1
        if (mode == "present") next
        if (mode == "replace") {
          while ((read_status = (getline replacement_line < prefix)) > 0) {
            replacement = replacement replacement_line "\n"
          }
          if (read_status < 0) exit 2
          close(prefix)
          sub(/\n+$/, "", replacement)
          print line "\n" replacement "\n"
        }
        grab = 1
        next
      }
      if (mode == "replace") {
        if (boundary) grab = 0
        if (!grab) print line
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

      if (boundary) {
        if (mode != "last-first-line" && !hidden_home) exit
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
      if (hidden_tail || hidden_home || (fenced && ((task_body && grab) || (marked && !past_home && hidden_gate)))) exit 3
      if (mode == "replace" && !found) exit 1
      if (mode == "omit" && pending) printf "%s\n%s", heading, blanks
      if (mode == "fence-close" && fenced) {
        for (i = 0; i < fence_len; i++) printf "%s", fence_marker
        printf "\n"
      }
      if (mode == "present" && !found) exit 1
      if (mode == "last-first-line" && first != "") print first
    }
  ' "$input" || rc=$?
  if [ "$rc" -eq 3 ]; then
    printf 'error: ambiguous brief boundary in %s; close the Markdown fence before the scaffold sections\n' "$file" >&2
  fi
  return "$rc"
}

fm_brief_heading_body() {  # <file> <heading>
  fm_brief_heading_parse "$1" "$2" body
}

fm_brief_heading_present() {  # <file> <heading>
  fm_brief_heading_parse "$1" "$2" present >/dev/null
}

fm_brief_task_heading_body() {  # <file> <heading>
  local task
  task=$(fm_brief_heading_body "$1" "# Task") || return
  fm_brief_heading_parse - "$2" body <<<"$task"
}

fm_brief_task_heading_present() {  # <file> <heading>
  local task
  task=$(fm_brief_heading_body "$1" "# Task") || return
  fm_brief_heading_parse - "$2" present >/dev/null <<<"$task"
}
