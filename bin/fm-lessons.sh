#!/usr/bin/env bash
# fm-lessons.sh - turn recurring mistakes from completed ship and scout tasks
# into review evidence for firstmate.
#
# Usage:
#   fm-lessons.sh template
#   fm-lessons.sh check <journal-file>
#   fm-lessons.sh digest [--new]
#   fm-lessons.sh tags
#   fm-lessons.sh due
#   fm-lessons.sh mark-reviewed <theme:task:digest>...
#   fm-lessons.sh --help
#
# template prints the Lessons block for a worker's own journal.
# check requires a single ## Lessons section containing either the sole line
# "- none" or one or more entries in the template format. Each entry starts
# with "- Went wrong:" and has indented Root cause, Prevention, and Tags
# fields. Indented text can continue a prose field. HTML comments are ignored.
# Tags are one to three comma-separated lowercase kebab names, each 1-48
# characters. Spaces around commas are allowed.
#
# Firstmate uses the remaining commands. The journal scan includes tasks with
# a completed backlog outcome (including archived Done rows, excluding discard).
# digest ranks explicit tags reported by at least two distinct tasks, by task
# count, then entry count, then tag. --new keeps themes with unseen evidence,
# marks each unseen source, and prints its theme:task:digest acknowledgement token.
# tags prints explicit tags by distinct task count, then tag.
# due prints a line and returns 0 when there is unseen recurring evidence and
# the last review was at least seven days ago or never happened. Otherwise a
# successful scan returns 1 silently.
# mark-reviewed acknowledges only the exact theme:task:digest tokens supplied. An
# unknown pair fails the whole request. Repeating a reviewed pair leaves the
# review date unchanged.
#
# Files: data/<task>/journal.md and data/lessons-reviewed.tsv. The ledger records
# tab-separated epoch, theme, task, and parsed lesson SHA-256 rows. The latest
# recorded epoch is the last review. Acknowledgement does not approve or apply
# a proposal.
#
# Exit codes: 0 success, 1 check failed or not due, 2 usage error,
# 3 scan or ledger error.
#
# Environment: FM_HOME and FM_DATA_OVERRIDE select the home; FM_LESSONS_NOW
# pins the current epoch for tests.
set -u
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
LEDGER="$DATA/lessons-reviewed.tsv"
TAG_PATTERN="[a-z0-9]+(-[a-z0-9]+)*"
export LC_ALL=C

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

usage_error() {
  printf 'fm-lessons: usage error: %s (see fm-lessons.sh --help)\n' "$*" >&2
  exit 2
}

fail() {
  local code=$1
  shift
  printf 'fm-lessons: %s\n' "$*" >&2
  exit "$code"
}

now_epoch() {
  local now=${FM_LESSONS_NOW:-}
  if [ -z "$now" ]; then
    date +%s
    return
  fi
  case "$now" in
    ''|*[!0-9]*|0*) fail 3 "invalid FM_LESSONS_NOW" ;;
  esac
  [ "$now" -gt 0 ] 2>/dev/null || fail 3 "invalid FM_LESSONS_NOW"
  printf '%s\n' "$now"
}

print_template() {
  cat <<'EOF'
## Lessons
<!--
Add one entry for each thing that went wrong or cost an extra round.
When nothing did, replace all entries with the single line "- none".
Prevention names the cheapest deterministic check or rule that would have
caught the problem, such as a test, lint rule, script check, or brief requirement.
Use 1-3 comma-separated lowercase-kebab theme tags. Validate with bin/fm-lessons.sh check.
Generalise client and partner names by industry. Exclude customer data, private
mail, email addresses, phone numbers, personal data, secrets, tokens, keys,
credentials, env values, account IDs, and client or partner commercial terms.
-->
- Went wrong: <what went wrong or cost an extra round>
  Root cause: <why it happened>
  Prevention: <the cheapest deterministic check or rule that would have prevented it>
  Tags: <1-3 lowercase-kebab theme tags>
EOF
}

# The parser emits tab-separated summaries (S) and entries (E).
# shellcheck disable=SC2016 # awk field references are literal.
PARSE_AWK='
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
function clean(s) { gsub(/\t/, " ", s); return trim(s) }
function is_placeholder(s) { return (s == "" || s ~ /^<[^>]*>$/) }
function checked_tags(s,   count, parts, i, tag, result, seen) {
  count = split(s, parts, ",")
  if (count == 0 || count > 3) return ""
  for (i = 1; i <= count; i++) {
    tag = trim(parts[i])
    if (tag !~ TAG || length(tag) > 48) return ""
    if (!(tag in seen)) result = result (result == "" ? "" : " ") tag
    seen[tag] = 1
  }
  return result
}
function flush(   status, tags) {
  if (!have) return
  tags = checked_tags(values["Tags"])
  if (is_placeholder(values["Went wrong"]) || is_placeholder(values["Root cause"]) ||
      is_placeholder(values["Prevention"])) status = "incomplete"
  else if (tags == "") status = "bad-tags"
  else status = "ok"
  n++
  printf "E\t%s\t%d\t%s\t%s\t%s\t%s\t%s\n", task, n, status, values["Went wrong"], values["Prevention"], tags, values["Root cause"]
  split("", values)
  have = 0; last = ""
}
function uncomment(line,   out, i) {
  out = ""
  while (1) {
    if (incomment) {
      i = index(line, "-->")
      if (!i) return out
      line = substr(line, i + 3)
      incomment = 0
    }
    i = index(line, "<!--")
    if (!i) return out line
    out = out substr(line, 1, i - 1)
    line = substr(line, i + 4)
    incomment = 1
  }
}
function parse(line,   t, key, value) {
  sub(/\r$/, "", line)
  line = uncomment(line)
  if (line ~ /^##?[ \t]/) {
    flush()
    insec = (line == "## Lessons")
    if (insec) sections++
    return
  }
  if (!insec) return
  t = trim(line)
  if (t == "") return
  if (line ~ /^- Went wrong:/) {
    flush()
    have = 1
    last = "Went wrong"
    values[last] = clean(substr(line, index(line, ":") + 1))
    return
  }
  if (line == "- none") {
    flush()
    none++
    return
  }
  if (have && line ~ /^[ \t]/ && t ~ /^(Root cause|Prevention|Tags):/) {
    key = substr(t, 1, index(t, ":") - 1)
    if (key in values) extra++
    values[key] = clean(substr(t, index(t, ":") + 1))
    last = key
    return
  }
  if (have && last != "Tags" && line ~ /^[ \t]/ && t !~ /^[#*+-][ \t]/) {
    value = values[last]
    values[last] = clean(value " " t)
    return
  }
  flush()
  extra++
}
BEGIN {
  for (arg = 1; arg < ARGC; arg++) {
    file = ARGV[arg]
    task = file
    sub(/\/journal\.md$/, "", task)
    sub(/.*\//, "", task)
    sections = insec = incomment = none = extra = n = have = 0
    while ((rc = (getline line < file)) > 0) parse(line)
    if (rc < 0) exit 1
    close(file)
    flush()
    if (!sections) state = "missing"
    else if (sections > 1 || extra || (none && (none != 1 || n))) state = "invalid"
    else if (none) state = "none"
    else if (n) state = "structured"
    else state = "empty"
    printf "S\t%s\t%s\n", task, state
  }
}
'

WORK=
LEDGER_LOCK=
cleanup() {
  if [ -n "$LEDGER_LOCK" ]; then fm_lock_release "$LEDGER_LOCK"; fi
  [ -z "$WORK" ] || rm -rf "$WORK"
}
trap cleanup EXIT

make_work() {
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-lessons.XXXXXX") || fail 3 "cannot create a temp directory"
}

completed_tasks() {
  local archive rows="$WORK/backlog-rows" backlog_file
  # shellcheck source=bin/fm-tasks-axi-lib.sh disable=SC1091
  . "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
  # shellcheck source=bin/fm-backlog-transition-lib.sh disable=SC1091
  . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
  local FM_TASKS_AXI_TIMEOUT=5
  fm_backlog_tasks_axi_addressing "$DATA" || return 1
  backlog_file=$FM_BACKLOG_AXI_FILE
  : > "$rows" || return 1
  if [ -z "$backlog_file" ] || [ -f "$backlog_file" ]; then
    fm_backlog_row_list "$DATA" --fields body > "$rows" || { cat "$rows" >&2; return 1; }
  fi
  if [ -n "$backlog_file" ]; then
    archive=$(fm_backlog_markdown_archive_path "$DATA") || return 1
    if [ -f "$archive" ]; then
      fm_backlog_markdown_archive_rows "$archive" > "$WORK/backlog.md" || return 1
      printf 'backend = "markdown"\n[markdown]\narchive = "archive.md"\n' > "$WORK/.tasks.toml" || return 1
      (cd "$WORK" && TASKS_AXI_BACKEND=markdown fm_tasks_axi list --fields body --file "$WORK/backlog.md") \
        >> "$rows" || return 1
    fi
  fi
  perl -MJSON::PP -ne '
    my ($id, $state, $body) = /^  ([A-Za-z0-9][A-Za-z0-9._-]*),([^,]+),(?:(?:"(?:[^"\\]|\\.)*"|[^,]*),){3}(.*)$/;
    next unless defined($id);
    next if $seen{$id}++ || $state ne "done";
    $body = JSON::PP->new->allow_nonref->decode($body) if $body =~ /^"/;
    next if $body =~ /^(?:Deliverable of the finished work: )?discarded$/m;
    print "$id\n";
  ' "$rows" | sort
}

collect() {
  local files=() file id
  : > "$WORK/records.tsv" || fail 3 "cannot stage lessons"
  for file in "$DATA"/*/journal.md; do
    [ ! -f "$file" ] || break
  done
  [ -f "$file" ] || return 0
  completed_tasks > "$WORK/completed" || fail 3 "cannot read completed backlog tasks"
  while IFS= read -r id; do
    file="$DATA/$id/journal.md"
    if [ -f "$file" ]; then files+=("$file"); fi
  done < "$WORK/completed"
  [ "${#files[@]}" -gt 0 ] || return 0
  awk -v TAG="^$TAG_PATTERN$" "$PARSE_AWK" "${files[@]}" |
    perl -MDigest::SHA=sha256_hex -ne '
      if (/^E\t/) {
        $entries .= $_;
        print;
      } else {
        chomp;
        print "$_\t", sha256_hex($entries // ""), "\n";
        $entries = "";
      }
    ' > "$WORK/records.tsv" || fail 3 "cannot read or hash lesson journals"
}

themes() {
  local ledger="$LEDGER"
  if [ ! -e "$ledger" ]; then
    ledger="$WORK/empty-ledger"
    : > "$ledger" || fail 3 "cannot stage the review ledger"
  fi
  awk -F '\t' '
    FILENAME == ARGV[1] {
      if (NF == 4 && $1 ~ /^[1-9][0-9]*$/ && $1 + 0 > rev[$2 SUBSEP $3 SUBSEP $4] + 0)
        rev[$2 SUBSEP $3 SUBSEP $4] = $1
      next
    }
    $1 == "E" && $4 == "ok" { entries[++n] = $0 }
    $1 == "S" && $3 == "structured" { digest[$2] = $4 }
    END {
      for (j = 1; j <= n; j++) {
        split(entries[j], e, "\t")
        if (!(e[2] in digest)) continue
        m = split(e[7], tags, " ")
        for (i = 1; i <= m; i++) {
          th = tags[i]
          key = th SUBSEP e[2] SUBSEP digest[e[2]]
          printf "%s\t%s\t%s\t%s\t%s\t%s\n", th, e[2], (key in rev ? rev[key] : 0), e[5], e[6], digest[e[2]]
        }
      }
    }
  ' "$ledger" "$WORK/records.tsv" > "$WORK/pairs.tsv" || fail 3 "cannot collect lesson themes"
  awk -F '\t' '
    {
      key = $1 SUBSEP $2
      entries[$1]++
      if (!seen[key]++) {
        tasks[$1]++
        if ($3 + 0 == 0) unseen[$1]++
      }
      if ($3 + 0 > latest[$1] + 0) latest[$1] = $3
    }
    END {
      for (th in tasks)
        printf "%s\t%d\t%d\t%d\t%s\n", th, tasks[th], entries[th], unseen[th] + 0, (th in latest ? latest[th] : 0)
    }
  ' "$WORK/pairs.tsv" | sort -t "$(printf '\t')" -k2,2nr -k3,3nr -k1,1 > "$WORK/themes.tsv" \
    || fail 3 "cannot rank lesson themes"
}

selected() {
  awk -F '\t' -v NEW="$1" '$2 >= 2 && (!NEW || $4 > 0)' "$WORK/themes.tsv"
}

epoch_date() {
  date -u -r "$1" +%Y-%m-%d 2>/dev/null || date -u -d "@$1" +%Y-%m-%d 2>/dev/null || printf '%s\n' "$1"
}

last_review() {
  [ -e "$LEDGER" ] || { printf '0\n'; return; }
  awk -F '\t' 'NF == 4 && $1 ~ /^[1-9][0-9]*$/ && $1 + 0 > m + 0 { m = $1 } END { print (m == "" ? 0 : m) }' "$LEDGER"
}

cmd_check() {
  local file=$1 out
  [ -f "$file" ] || fail 1 "$file: no such journal file"
  out=$(awk -v TAG="^$TAG_PATTERN$" "$PARSE_AWK" "$file") || fail 1 "$file: cannot read journal"
  printf '%s\n' "$out" | awk -F '\t' -v FILE="$file" '
    function issue(s) { print "fm-lessons: " FILE ": " s; bad++ }
    $1 == "E" {
      entries++
      if ($4 == "incomplete") issue("entry " $3 " needs a real Went wrong, Root cause, and Prevention")
      if ($4 == "bad-tags") issue("entry " $3 " needs 1-3 comma-separated lowercase-kebab Tags")
    }
    $1 == "S" { state = $3 }
    END {
      if (state == "missing") issue("no ## Lessons section; use fm-lessons.sh template")
      else if (state == "empty") issue("Lessons section has no entries; use the single line \"- none\" if appropriate")
      else if (state != "none" && (state != "structured" || !entries))
        issue("Lessons block is not in the format printed by fm-lessons.sh template")
      if (bad) exit 1
      if (state == "none") print "ok: none"
      else printf "ok: %d lesson entr%s\n", entries, (entries == 1 ? "y" : "ies")
    }
  '
}

cmd_digest() {
  local new_only=$1 last count
  make_work
  collect
  themes
  selected "$new_only" > "$WORK/selected" || fail 3 "cannot select lesson themes"
  count=$(wc -l < "$WORK/selected")
  awk -F '\t' -v NEW="$new_only" -v N="$count" '
    $1 == "S" { journals[$3]++ }
    $1 == "E" { entries++; if ($4 != "ok") incomplete++ }
    END {
      printf "fm-lessons digest: %d %srecurring theme%s (seen in 2+ tasks) from %d lesson entr%s in %d journal%s\n",
        N, (NEW ? "new " : ""), (N == 1 ? "" : "s"), entries + 0, (entries == 1 ? "y" : "ies"),
        journals["structured"] + 0, (journals["structured"] == 1 ? "" : "s")
      printf "journals: %d structured, %d none, %d without Lessons entries, %d malformed; %d incomplete entr%s skipped\n",
        journals["structured"], journals["none"], journals["missing"] + journals["empty"],
        journals["invalid"], incomplete, (incomplete == 1 ? "y" : "ies")
    }
  ' "$WORK/records.tsv" || fail 3 "cannot summarize lesson journals"
  awk -F '\t' -v NEW="$new_only" '
    function short(s) { return (length(s) > 200) ? substr(s, 1, 197) "..." : s }
    function day(e,   cmd, d) {
      cmd = "date -u -r " e " +%Y-%m-%d 2>/dev/null || date -u -d @" e " +%Y-%m-%d"
      cmd | getline d
      close(cmd)
      return d
    }
    FILENAME == ARGV[1] { order[++n] = $1; meta[$1] = $0; next }
    $1 in meta {
      th = $1
      key = th SUBSEP $2
      new_task = (NEW && $3 + 0 == 0)
      evidence[th] = evidence[th] sprintf("   - %s%s: %s\n     prevention: %s\n",
        $2, (new_task ? " (new)" : ""), short($4), short($5))
      if (new_task && !shown[key]++) tokens[th] = tokens[th] " " th ":" $2 ":" $6
    }
    END {
      for (i = 1; i <= n; i++) {
        th = order[i]
        split(meta[th], m, "\t")
        printf "\n%d. %s - %d tasks, %d entries", i, th, m[2], m[3]
        if (NEW) printf ", %d new", m[4]
        if (m[5] + 0 > 0) printf "; last reviewed %s", day(m[5])
        printf "\n%s", evidence[th]
        if (NEW) printf "   Review pairs:%s\n", tokens[th]
      }
    }
  ' "$WORK/selected" "$WORK/pairs.tsv" || fail 3 "cannot render lesson themes"
  if [ "$new_only" = 1 ]; then
    last=$(last_review) || fail 3 "cannot read review date"
    if [ "$last" != 0 ]; then
      printf '\nlast review: %s\n' "$(epoch_date "$last")"
    else
      printf '\nlast review: never\n'
    fi
  fi
}

cmd_tags() {
  make_work
  collect
  themes
  awk -F '\t' '{ print $2 "\t" $1 }' "$WORK/themes.tsv" \
    | sort -t "$(printf '\t')" -k1,1nr -k2,2
}

cmd_due() {
  local count last now
  last=$(last_review) || fail 3 "cannot read review date"
  now=$(now_epoch) || fail 3 "cannot read current time"
  if [ "$last" != 0 ] && [ "$((now - last))" -lt "$((7 * 86400))" ]; then
    return 1
  fi

  make_work
  collect
  themes
  count=$(selected 1 | wc -l | tr -d '[:space:]') || fail 3 "cannot count due lesson themes"
  [ "$count" -gt 0 ] || return 1
  if [ "$last" != 0 ]; then
    printf 'due: %d recurring lesson theme%s with unreviewed evidence; last review %s\n' \
      "$count" "$([ "$count" = 1 ] || printf s)" "$(epoch_date "$last")"
  else
    printf 'due: %d recurring lesson theme%s with unreviewed evidence; never reviewed\n' \
      "$count" "$([ "$count" = 1 ] || printf s)"
  fi
}

cmd_mark_reviewed() {
  local pair now counts marked theme_count
  local token_pattern="^$TAG_PATTERN:[A-Za-z0-9][A-Za-z0-9._-]*:[a-f0-9]{64}$"
  for pair in "$@"; do
    if ! [[ "$pair" =~ $token_pattern ]]; then
      usage_error "expected theme:task:digest, got $pair"
    fi
  done
  make_work
  collect
  mkdir -p "$DATA" || fail 3 "cannot create $DATA"
  # shellcheck source=bin/fm-wake-lib.sh disable=SC1091
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  fm_lock_acquire_wait_max "$LEDGER.lock" 5 || fail 3 "cannot lock the review ledger"
  LEDGER_LOCK="$LEDGER.lock"
  themes
  selected 0 > "$WORK/selected" || fail 3 "cannot select lesson themes"
  printf '%s\n' "$@" > "$WORK/requested" || fail 3 "cannot stage requested pairs"
  now=$(now_epoch) || fail 3 "cannot read current time"
  counts=$(awk -F '\t' -v NOW="$now" -v APPEND="$WORK/append" '
    FILENAME == ARGV[1] { wanted[$1] = 1; next }
    FILENAME == ARGV[2] { recurring[$1] = 1; next }
    $1 in recurring {
      k = $1 ":" $2 ":" $6
      if (!(k in wanted) || found[k]++) next
      if ($3 + 0 == 0) {
        printf "%s\t%s\t%s\t%s\n", NOW, $1, $2, $6 > APPEND
        marked++
        if (!themes[$1]++) count++
      }
    }
    END {
      for (k in wanted) if (!(k in found)) {
        print "fm-lessons: unknown recurring lesson pair " k > "/dev/stderr"
        bad = 1
      }
      if (bad) exit 1
      print marked + 0, count + 0
    }
  ' "$WORK/requested" "$WORK/selected" "$WORK/pairs.tsv") || fail 1 "nothing was marked"
  read -r marked theme_count <<< "$counts"
  if [ "$marked" -gt 0 ]; then
    cat "$WORK/append" >> "$LEDGER" || fail 3 "cannot append to $LEDGER"
  fi
  printf 'marked %d theme-task pair%s reviewed across %d theme%s\n' \
    "$marked" "$([ "$marked" = 1 ] || printf s)" \
    "$theme_count" "$([ "$theme_count" = 1 ] || printf s)"
}

[ "$#" -gt 0 ] || { usage; exit 2; }
cmd=$1
shift
case "$cmd" in
  -h|--help|help) usage ;;
  template|tags|due)
    [ "$#" -eq 0 ] || usage_error "$cmd takes no arguments"
    case "$cmd" in
      template) print_template ;;
      tags) cmd_tags ;;
      due) cmd_due ;;
    esac ;;
  check)
    [ "$#" -eq 1 ] || usage_error "check takes one journal file"
    cmd_check "$1" ;;
  digest)
    case "$#:${1:-}" in
      0:) cmd_digest 0 ;;
      1:--new) cmd_digest 1 ;;
      *) usage_error "digest accepts only --new" ;;
    esac ;;
  mark-reviewed)
    [ "$#" -gt 0 ] || usage_error "mark-reviewed needs at least one theme:task:digest token"
    cmd_mark_reviewed "$@" ;;
  *) usage_error "unknown subcommand '$cmd'" ;;
esac
