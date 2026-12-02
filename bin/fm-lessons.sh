#!/usr/bin/env bash
# fm-lessons.sh - turn recurring mistakes from completed ship and scout tasks
# into review evidence for firstmate.
#
# Usage:
#   fm-lessons.sh template
#   fm-lessons.sh check <journal-file>
#   fm-lessons.sh digest [--new]
#   fm-lessons.sh due
#   fm-lessons.sh mark-reviewed <theme:task:digest>...
#   fm-lessons.sh --help
#
# template prints the Lessons block for a worker's own journal.
# check requires a single ## Lessons section containing either the sole line
# "- none" or one or more entries in the template format. Each entry starts
# with "- Went wrong:" and has indented Root cause, Prevention, and Tags
# fields. Indented text can continue a prose field. HTML comments are ignored.
# The Tags field holds one lowercase kebab name of 1-48 characters.
#
# Firstmate uses the remaining commands. The scan includes Done backlog rows,
# including the configured markdown archive, for tasks without a live record
# or a discard marker. Eligible journals must resolve inside the home's data
# directory.
# digest ranks explicit tags reported by at least two distinct tasks, by task
# count, then entry count, then tag. --new keeps themes with unseen evidence,
# marks each unseen source, and prints its theme:task:digest acknowledgement token.
# due prints a line and returns 0 when there is unseen recurring evidence and
# the last review was at least seven days ago or never happened. Otherwise a
# successful scan returns 1 silently.
# mark-reviewed acknowledges only the exact theme:task:digest tokens supplied. An
# unknown pair fails the whole request. Repeating a reviewed pair leaves the
# review date unchanged.
#
# Files: data/<task>/journal.md and data/lessons-reviewed.tsv. The ledger records
# tab-separated epoch, theme, task, and completed-attempt/theme SHA-256 rows. The latest
# recorded epoch is the last review. Acknowledgement does not approve or apply
# a proposal.
#
# Exit codes: 0 success, 1 check failed or not due, 2 usage error,
# 3 scan or ledger error.
#
# Environment: FM_HOME selects the home; FM_DATA_OVERRIDE and FM_STATE_OVERRIDE
# override its data and state directories. FM_LESSONS_NOW pins the current
# epoch for tests.
set -u
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
LEDGER="$DATA/lessons-reviewed.tsv"
TAG_PATTERN="[a-z0-9]+(-[a-z0-9]+)*"
TASK_PATTERN="[A-Za-z0-9_-][A-Za-z0-9._-]*"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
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
  [ "${#now}" -le 10 ] || fail 3 "invalid FM_LESSONS_NOW"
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
Use one canonical lowercase-kebab theme tag. Validate with bin/fm-lessons.sh check.
Generalise client and partner names by industry. Exclude customer data, private
mail, email addresses, phone numbers, personal data, secrets, tokens, keys,
credentials, env values, account IDs, and client or partner commercial terms.
-->
- Went wrong: <what went wrong or cost an extra round>
  Root cause: <why it happened>
  Prevention: <the cheapest deterministic check or rule that would have prevented it>
  Tags: <one lowercase-kebab theme tag>
EOF
}

# The parser emits tab-separated summaries (S) and entries (E).
# shellcheck disable=SC2016 # awk field references are literal.
PARSE_AWK='
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
function clean(s) { gsub(/\t/, " ", s); return trim(s) }
function is_placeholder(s) { return (s == "" || s ~ /^<[^>]*>$/) }
function flush(   status, tag) {
  if (!have) return
  tag = values["Tags"]
  if (is_placeholder(values["Went wrong"]) || is_placeholder(values["Root cause"]) ||
      is_placeholder(values["Prevention"])) status = "incomplete"
  else if (tag !~ TAG || length(tag) > 48) status = "bad-tag"
  else status = "ok"
  n++
  if (status == "ok") usable++
  printf "E\t%s\t%d\t%s\t%s\t%s\t%s\t%s\n", journal_task, n, status, values["Went wrong"], values["Prevention"], tag, values["Root cause"]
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
function parse(line,   t, key, value, marker) {
  sub(/\r$/, "", line)
  if (fence == "") line = uncomment(line)
  if (match(line, /^ ? ? ?(```+|~~~+)/)) {
    marker = trim(substr(line, 1, RLENGTH))
    if (fence == "") {
      flush()
      if (insec) extra++
      fence = marker
      return
    }
    if (substr(fence, 1, 1) == substr(marker, 1, 1) &&
        length(marker) >= length(fence) && trim(substr(line, RLENGTH + 1)) == "") fence = ""
    return
  }
  if (fence != "") return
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
function journal(file, task, attempt,   line, rc, state) {
  sections = insec = incomment = none = extra = n = have = usable = 0
  fence = ""
  journal_task = task
  while ((rc = (getline line < file)) > 0) parse(line)
  if (rc < 0) exit 1
  close(file)
  flush()
  if (!sections) state = "missing"
  else if (sections > 1 || extra || (none && (none != 1 || n))) state = "invalid"
  else if (none) state = "none"
  else if (n) state = "structured"
  else state = "empty"
  printf "S\t%s\t%s\t%s\t%d\n", task, state, attempt, (state == "structured" ? usable : 0)
}
BEGIN {
  if (CHECK) journal(ENVIRON["LESSONS_JOURNAL"], "-", "-")
  else while ((input = getline) > 0) {
    split($0, row, "\t")
    journal(row[3], row[1], row[2])
  }
  if (input < 0) exit 1
  exit
}
'

WORK=
LEDGER_TEMP=
LEDGER_LOCK=
cleanup() {
  [ -z "$LEDGER_TEMP" ] || rm -f -- "$LEDGER_TEMP"
  if [ -n "$LEDGER_LOCK" ]; then fm_lock_release "$LEDGER_LOCK"; fi
  [ -z "$WORK" ] || rm -rf "$WORK"
}
trap cleanup EXIT

make_work() {
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-lessons.XXXXXX") || fail 3 "cannot create a temp directory"
}

markdown_rows() {
  sed -E "s/^(- \[.\] )($TASK_PATTERN)( - )/\1L\2\3/" "$1" > "$WORK/scan.md" || return 1
  (cd "$WORK" && TASKS_AXI_BACKEND=markdown fm_tasks_axi list --fields closed --file "$WORK/scan.md")
}

completed_tasks() {
  local archive archive_root data root rows="$WORK/backlog-rows" backlog_file
  # shellcheck source=bin/fm-tasks-axi-lib.sh disable=SC1091
  . "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
  # shellcheck source=bin/fm-backlog-transition-lib.sh disable=SC1091
  . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
  local FM_TASKS_AXI_TIMEOUT=5
  fm_backlog_record_parent_authorized "$DATA/backlog.md" "backlog data directory" "$DATA" parent-only || return 1
  data=$(fm_backlog_data_absolute "$DATA") || return 1
  root=$(fm_backlog_root "$data") || return 1
  fm_backlog_config_present "$root" "$(fm_backlog_authorized_root "$DATA")" || return 1
  fm_backlog_tasks_axi_addressing "$data" || return 1
  backlog_file=$FM_BACKLOG_AXI_FILE
  : > "$WORK/archived-counts" || return 1
  : > "$rows" || return 1
  if [ -z "$backlog_file" ]; then
    fm_backlog_row_list "$data" --fields closed > "$rows" || { cat "$rows" >&2; return 1; }
  else
    printf 'backend = "markdown"\n[markdown]\narchive = "archive.md"\n' > "$WORK/.tasks.toml" || return 1
    if [ -e "$backlog_file" ] || [ -L "$backlog_file" ]; then
      fm_backlog_record_present "$backlog_file" "backlog file" "$DATA" || return 1
      markdown_rows "$backlog_file" > "$rows" || return 1
    fi
    archive=$(fm_backlog_markdown_archive_path "$data") || return 1
    if [ -e "$archive" ] || [ -L "$archive" ]; then
      archive_root=$DATA
      if [ -n "$(fm_backlog_markdown_archive_setting "$root")" ]; then
        archive_root=${archive%/*}
        archive_root=$(fm_backlog_canonical_existing "${archive_root:-/}") || return 1
      fi
      fm_backlog_record_present "$archive" "backlog archive" "$archive_root" || return 1
      fm_backlog_markdown_archive_rows "$archive" "" "$WORK/archived-counts" > "$WORK/backlog.md" || return 1
      markdown_rows "$WORK/backlog.md" > "$WORK/archived-rows" || return 1
    fi
  fi
  [ -e "$WORK/archived-rows" ] || : > "$WORK/archived-rows" || return 1
  LESSONS_DATA="$data" LESSONS_STATE="$STATE" LESSONS_TASK_PATTERN="$TASK_PATTERN" LESSONS_MARKDOWN="$backlog_file" perl -MCwd=realpath -ne '
    BEGIN {
      ($ARGV_counts, $ARGV_live) = @ARGV;
      $journal_root = $ENV{LESSONS_DATA} =~ s{/?$}{/}r;
    }
    if ($ARGV eq $ARGV_counts) {
      my ($id, $count) = split;
      $archived{$id} = $count;
      next;
    }
    chomp;
    my $field = qr/(?:"(?:[^"\\]|\\.)*"|[^,]*)/;
    my $prefix = length($ENV{LESSONS_MARKDOWN}) ? "L" : "";
    my ($id, $state, $closed) = /^  $prefix($ENV{LESSONS_TASK_PATTERN}),([^,]+),(?:$field,){3}($field)$/;
    next unless defined($id);
    next if $seen{$id}++ || $state ne "done";
    next if -e "$ENV{LESSONS_STATE}/$id.meta" || -l "$ENV{LESSONS_STATE}/$id.meta";
    next if -e "$ENV{LESSONS_STATE}/$id.lessons-discarded";
    my $journal = realpath("$ENV{LESSONS_DATA}/$id/journal.md");
    next unless defined($journal) && index($journal, $journal_root) == 0 && $journal !~ /[\t\r\n]/ && -f $journal;
    my $attempt = ($archived{$id} // 0) + ($ARGV eq $ARGV_live);
    print "$id\t$attempt:$closed\t$journal\n";
  ' "$WORK/archived-counts" "$rows" "$WORK/archived-rows" | sort
}

collect() {
  local file
  : > "$WORK/records.tsv" || fail 3 "cannot stage lessons"
  for file in "$DATA"/*/journal.md; do
    [ ! -f "$file" ] || break
  done
  [ -f "$file" ] || return 0
  completed_tasks > "$WORK/completed" || fail 3 "cannot read completed backlog tasks"
  awk -v TAG="^$TAG_PATTERN$" "$PARSE_AWK" < "$WORK/completed" \
    > "$WORK/records.tsv" || fail 3 "cannot read lesson journals"
}

valid_ledger() {
  LESSONS_TAG_PATTERN="$TAG_PATTERN" LESSONS_TASK_PATTERN="$TASK_PATTERN" perl -e '
    my ($path) = @ARGV;
    if (!lstat $path) {
      exit 0 if $!{ENOENT};
      die "cannot inspect review ledger $path: $!\n";
    }
    open my $ledger, "<", $path or die "cannot open review ledger $path: $!\n";
    while (1) {
      $! = 0;
      my $line = <$ledger>;
      die "cannot read review ledger $path: $!\n" if $!;
      last unless defined $line;
      if ($line =~ /\A[1-9][0-9]{0,9}\t(?=[^\t]{1,48}\t)$ENV{LESSONS_TAG_PATTERN}\t$ENV{LESSONS_TASK_PATTERN}\t[a-f0-9]{64}\n\z/) {
        print $line or die "cannot write validated review ledger: $!\n";
      }
    }
    close STDOUT or die "cannot write validated review ledger: $!\n";
  ' "$LEDGER"
}

themes() {
  valid_ledger > "$WORK/valid-ledger" || fail 3 "cannot read review ledger"
  perl -MDigest::SHA=sha256_hex -ne '
    BEGIN { $ledger = $ARGV[0] }
    chomp;
    my @fields = split /\t/;
    if ($ARGV eq $ledger) {
      my ($epoch, @key) = @fields;
      my $key = join "\t", @key;
      $reviewed{$key} = $epoch if $epoch > ($reviewed{$key} // 0);
    } elsif ($fields[0] eq "E" && $fields[3] eq "ok") {
      my ($symptom, $prevention, $tag, $cause) = @fields[4..7];
      push @{$entries{$tag}}, [$symptom, $prevention, $cause];
    } elsif ($fields[0] eq "S") {
      my (undef, $task, undef, $attempt, $usable) = @fields;
      if ($usable > 0) {
        for my $tag (sort keys %entries) {
          my @evidence = map { join "\t", @$_ } @{$entries{$tag}};
          my $digest = sha256_hex(join "\n", $attempt, @evidence);
          my $key = join "\t", $tag, $task, $digest;
          print join("\t", $tag, $task, $reviewed{$key} // 0, $_, $digest), "\n" for @evidence;
        }
      }
      %entries = ();
    }
  ' "$WORK/valid-ledger" "$WORK/records.tsv" > "$WORK/pairs.tsv" || fail 3 "cannot collect lesson themes"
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
  valid_ledger | awk -F '\t' '$1 + 0 > m + 0 { m = $1 } END { print (m == "" ? 0 : m) }'
}

cmd_check() {
  local file=$1 out
  [ -f "$file" ] || fail 1 "$file: no such journal file"
  out=$(LESSONS_JOURNAL="$file" awk -v TAG="^$TAG_PATTERN$" -v CHECK=1 "$PARSE_AWK" </dev/null) || fail 1 "$file: cannot read journal"
  printf '%s\n' "$out" | awk -F '\t' -v FILE="$file" '
    function issue(s) { print "fm-lessons: " FILE ": " s; bad++ }
    $1 == "E" {
      entries++
      if ($4 == "incomplete") issue("entry " $3 " needs a real Went wrong, Root cause, and Prevention")
      if ($4 == "bad-tag") issue("entry " $3 " needs one lowercase-kebab tag in Tags")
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
    $1 == "S" {
      journals[$3]++
      if ($5 > 0) { entries += $5; contributing++ }
    }
    $1 == "E" && $4 != "ok" { incomplete++ }
    END {
      printf "fm-lessons digest: %d %srecurring theme%s (seen in 2+ tasks) from %d lesson entr%s in %d journal%s\n",
        N, (NEW ? "new " : ""), (N == 1 ? "" : "s"), entries + 0, (entries == 1 ? "y" : "ies"),
        contributing + 0, (contributing == 1 ? "" : "s")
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
      evidence[th] = evidence[th] sprintf("   - %s%s: %s\n     root cause: %s\n     prevention: %s\n",
        $2, (new_task ? " (new)" : ""), short($4), short($6), short($5))
      if (new_task && !shown[key]++) tokens[th] = tokens[th] " " th ":" $2 ":" $7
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
    last=$(last_review) || fail 3 "cannot read review ledger"
    if [ "$last" != 0 ]; then
      printf '\nlast review: %s\n' "$(epoch_date "$last")"
    else
      printf '\nlast review: never\n'
    fi
  fi
}

cmd_due() {
  local count last now
  last=$(last_review) || fail 3 "cannot read review ledger"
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
  local pair tag now counts marked theme_count
  local token_pattern="^$TAG_PATTERN:$TASK_PATTERN:[a-f0-9]{64}$"
  for pair in "$@"; do
    tag=${pair%%:*}
    if [ "${#tag}" -gt 48 ] || ! [[ "$pair" =~ $token_pattern ]]; then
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
      k = $1 ":" $2 ":" $7
      if (!(k in wanted) || found[k]++) next
      if ($3 + 0 == 0) {
        printf "%s\t%s\t%s\t%s\n", NOW, $1, $2, $7 > APPEND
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
      if (marked && close(APPEND) != 0) exit 3
      print marked + 0, count + 0
    }
  ' "$WORK/requested" "$WORK/selected" "$WORK/pairs.tsv") || {
    [ "$?" = 1 ] && fail 1 "nothing was marked"
    fail 3 "cannot stage review acknowledgements"
  }
  read -r marked theme_count <<< "$counts"
  if [ "$marked" -gt 0 ]; then
    LEDGER_TEMP=$(mktemp "$LEDGER.XXXXXX") || fail 3 "cannot stage $LEDGER"
    cat "$WORK/valid-ledger" "$WORK/append" > "$LEDGER_TEMP" &&
      mv -f -- "$LEDGER_TEMP" "$LEDGER" || fail 3 "cannot publish $LEDGER"
    LEDGER_TEMP=''
  fi
  printf 'marked %d theme-task pair%s reviewed across %d theme%s\n' \
    "$marked" "$([ "$marked" = 1 ] || printf s)" \
    "$theme_count" "$([ "$theme_count" = 1 ] || printf s)"
}

[ "$#" -gt 0 ] || { usage; exit 2; }
cmd=$1
shift
case "$cmd" in
  -h|--help) usage ;;
  template|due)
    [ "$#" -eq 0 ] || usage_error "$cmd takes no arguments"
    case "$cmd" in
      template) print_template ;;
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
