#!/usr/bin/env bash
# fm-lessons.sh - firstmate's lessons loop: collect the structured Lessons
# blocks finished ship and scout workers leave in data/<task-id>/journal.md,
# cluster recurring themes deterministically (tags, then keywords; no model
# call, no network), and remember which theme evidence firstmate has already
# reviewed so a theme resurfaces only when a new task reports it again.
#
# Usage:
#   fm-lessons.sh template
#   fm-lessons.sh check <journal-file>
#   fm-lessons.sh digest [--new] [--min <n>]
#   fm-lessons.sh tags
#   fm-lessons.sh due [--days <n>] [--min <n>]
#   fm-lessons.sh mark-reviewed [--min <n>] [<theme>...]
#   fm-lessons.sh --help
#
# template prints the `## Lessons` block a worker fills in. It is the single
#   owner of the block format; bin/fm-vault.sh's journal template embeds it and
#   bin/fm-brief.sh points workers at it.
# check validates one journal's Lessons block and exits 0 when it is usable:
#   either the single line `- none`, or one or more entries that each carry a
#   non-placeholder Went wrong, Root cause, Prevention, and Tags field.
#   Otherwise it prints one `fm-lessons: ...` reason per problem and exits 1.
# digest prints recurring themes, ranked by distinct source tasks, then entry
#   count, then theme name, each with its source tasks, what went wrong, and
#   the proposed prevention check. A theme is recurring when at least --min
#   distinct tasks (default 2) report it. --new keeps only themes with at
#   least one source task not yet in the review ledger, marks those tasks
#   `(new)`, and names the last review date of a theme seen before, which
#   means the theme recurred after it was reviewed.
# tags prints every explicit tag with its distinct-task count, most used
#   first, so a worker can reuse an existing tag instead of coining a variant.
# due exits 0 and prints one line when a review is due: some recurring theme
#   has unreviewed evidence and the last review is at least --days (default 7)
#   days old or never happened. Otherwise it exits 1 silently, so a heartbeat
#   can run it every time at the cost of one directory scan.
# mark-reviewed appends every unreviewed (theme, task) pair of the named
#   themes, or of every recurring theme `digest --new` would print when none is
#   named, to the review ledger, plus one review-time stamp. A named theme no
#   journal reports is refused before anything is written. It never edits a
#   journal and never applies anything a theme proposes.
#
# Lessons block format (what `template` prints): under a `## Lessons` heading,
# each entry is a bullet whose first line is `- Went wrong: <text>`, followed
# by `Root cause:`, `Prevention:`, and `Tags:` lines; a `**` bold key and a
# leading bullet on the field lines are tolerated, an unrecognised indented
# line continues the previous field, and HTML comments are ignored. The
# section ends at the next level-1 or level-2 heading. Tags are 1-3 theme
# names; each is lowercased with every run of other characters folded to `-`,
# and a tag list is split on commas or semicolons when it has any, else on
# whitespace.
#
# Clustering. An entry's themes are its normalized tags. An entry with no
# usable tags (check refuses it, but older or hand-written journals may hold
# one) falls back to keywords from its Went wrong and Root cause text: words of
# at least 4 characters, lowercased, minus a fixed stopword list. Tags and
# keywords share one theme namespace. An entry with an empty or placeholder
# Went wrong, Root cause, or Prevention field is incomplete and never
# clustered. Free-form bullets in a Lessons section (the journal template's
# earlier "reusable lessons" shape) are counted as legacy and never clustered,
# because they record insights rather than mistakes.
#
# Files. Journals are read from data/*/journal.md of the active home. The
# review ledger is data/lessons-reviewed.tsv, created on the first
# mark-reviewed: `#` comment lines, then tab-separated `<epoch> <theme> <task>`
# records, where a `-` theme and task is a review-time stamp. The newest
# epoch is the last review. The ledger only records what was reviewed; the
# proposals themselves live in the backlog (see the lessons-loop skill).
#
# Exit codes: 0 success (or check passed, or due), 1 check failed or not due,
# 2 usage error.
#
# Environment: FM_HOME and FM_DATA_OVERRIDE select the home; FM_LESSONS_NOW
# pins the current epoch for tests.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
LEDGER="$DATA/lessons-reviewed.tsv"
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
  printf 'fm-lessons: %s\n' "$*" >&2
  exit 1
}

positive_int() {
  case "$1" in
    ''|*[!0-9]*|0) return 1 ;;
  esac
  return 0
}

now_epoch() {
  if [ -n "${FM_LESSONS_NOW:-}" ]; then
    printf '%s\n' "$FM_LESSONS_NOW"
  else
    date +%s
  fi
}

print_template() {
  cat <<'EOF'
## Lessons
<!--
Lessons for firstmate's learning loop (bin/fm-lessons.sh). Add one entry for
each thing that went wrong or cost an extra round: a review or fix round, a
failed check, rework, a wrong assumption, a steer, or a blocker. When nothing
did, replace every entry with the single line "- none".
Prevention names the cheapest deterministic check or rule that would have
caught it: a test, a lint rule, a script check, a brief requirement.
Tags are 1-3 lowercase-kebab theme names; reuse one printed by
`bin/fm-lessons.sh tags` when it fits. Validate with `bin/fm-lessons.sh check`.
-->
- Went wrong: <what went wrong or cost an extra round>
  Root cause: <why it happened>
  Prevention: <the cheapest deterministic check or rule that would have prevented it>
  Tags: <1-3 lowercase-kebab theme tags>
EOF
}

# The journal parser. Reads journal files and prints, per Lessons entry,
#   E <task> <n> <status> <went> <cause> <prevention> <tags>
# with status ok, untagged, or incomplete, and per file
#   S <task> <state> <entries> <legacy-bullets>
# with state structured, none, legacy, empty, or missing.
# shellcheck disable=SC2016 # an awk program: $ fields are awk's, not the shell's.
PARSE_AWK='
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
function clean(s) { gsub(/\t/, " ", s); gsub(/\*\*/, "", s); return trim(s) }
function val(s,   i) { i = index(s, ":"); return clean(substr(s, i + 1)) }
function isph(s) { return (s ~ /^<[^>]*>$/) }
function flush(   st) {
  if (!have) return
  if (went == "" || cause == "" || prev == "" || isph(went) || isph(cause) || isph(prev)) st = "incomplete"
  else if (tags == "" || isph(tags)) st = "untagged"
  else st = "ok"
  n++
  printf "E\t%s\t%d\t%s\t%s\t%s\t%s\t%s\n", task, n, st, went, cause, prev, tags
  have = 0; went = ""; cause = ""; prev = ""; tags = ""; last = ""
}
function start() { flush(); have = 1 }
function finish(   state) {
  flush()
  if (!seen) state = "missing"
  else if (n > 0) state = "structured"
  else if (none) state = "none"
  else if (legacy > 0) state = "legacy"
  else state = "empty"
  printf "S\t%s\t%s\t%d\t%d\n", task, state, n, legacy
}
FNR == 1 {
  if (started) finish()
  started = 1
  task = FILENAME
  sub(/\/journal\.md$/, "", task)
  sub(/.*\//, "", task)
  seen = 0; insec = 0; incomment = 0; none = 0; legacy = 0; n = 0; have = 0
  went = ""; cause = ""; prev = ""; tags = ""; last = ""
}
{
  line = $0
  sub(/\r$/, "", line)
  out = ""
  while (1) {
    if (incomment) {
      i = index(line, "-->")
      if (i == 0) { line = ""; break }
      line = substr(line, i + 3)
      incomment = 0
    }
    i = index(line, "<!--")
    if (i == 0) { out = out line; break }
    out = out substr(line, 1, i - 1)
    line = substr(line, i + 4)
    incomment = 1
  }
  line = out
  if (line ~ /^#+[ \t]/) {
    lvl = match(line, /[^#]/) - 1
    h = tolower(trim(substr(line, lvl + 1)))
    if (lvl == 2 && h ~ /^lessons([^a-z]|$)/) {
      flush(); seen = 1; insec = 1; next
    }
    if (insec && lvl <= 2) { flush(); insec = 0 }
    next
  }
  if (!insec) next
  t = trim(line)
  if (t == "") next
  bullet = 0
  body = t
  if (body ~ /^[-*+][ \t]+/) { bullet = 1; sub(/^[-*+][ \t]+/, "", body) }
  k = tolower(body)
  gsub(/[*`]/, "", k)
  if (k ~ /^(what )?went wrong[ \t]*:/) { start(); went = val(body); last = "went"; next }
  if (k ~ /^root cause[ \t]*:/) { if (!have) start(); cause = val(body); last = "cause"; next }
  if (k ~ /^prevention[ \t]*:/) { if (!have) start(); prev = val(body); last = "prev"; next }
  if (k ~ /^tags?[ \t]*:/) { if (!have) start(); tags = val(body); last = "tags"; next }
  if (bullet) {
    flush()
    if (k ~ /^none([^a-z]|$)/) none = 1
    else legacy++
    next
  }
  if (have && last != "") {
    c = clean(t)
    if (last == "went") went = went " " c
    else if (last == "cause") cause = cause " " c
    else if (last == "prev") prev = prev " " c
    else tags = tags " " c
  }
}
END { if (started) finish() }
'

# Words never treated as a keyword theme.
STOPWORDS="about above after again against also another because been before being below between both cannot could didn does doing done down during each else even ever every from further have having here into itself just know like made make makes many more most much must need needed needs never only other ours over same should since some still such than that their them then there these they this those through under until upon used uses using very want were what when where which while will with within without would your task tasks work worked worker workers firstmate round rounds instead first last time"

# The theme extractor. Reads the review ledger, then E records, and prints
#   <theme> <task> <entry> <review-epoch-or-0> <origin>
# where origin is tag or keyword.
# shellcheck disable=SC2016 # an awk program: $ fields are awk's, not the shell's.
THEME_AWK='
function addtheme(th, origin) {
  if (length(th) == 0 || length(th) > 48 || (th in seenk)) return
  seenk[th] = 1
  rk = th SUBSEP task
  printf "%s\t%s\t%s\t%s\t%s\n", th, task, n, ((rk in rev) ? rev[rk] : 0), origin
}
function normtag(s) {
  s = tolower(s)
  gsub(/[^a-z0-9]+/, "-", s)
  gsub(/^-+|-+$/, "", s)
  return s
}
BEGIN {
  FS = "\t"
  nsw = split(STOP, sw, " ")
  for (i = 1; i <= nsw; i++) stop[sw[i]] = 1
}
FILENAME == LEDGER {
  if ($0 ~ /^#/ || NF < 3 || $2 == "-") next
  rk = $2 SUBSEP $3
  if (!(rk in rev) || $1 + 0 > rev[rk] + 0) rev[rk] = $1
  next
}
$1 != "E" || $4 == "incomplete" { next }
{
  task = $2; n = $3
  split("", seenk)
  if ($4 == "ok") {
    tl = $8
    if (tl ~ /[,;]/) m = split(tl, parts, /[,;]/)
    else m = split(tl, parts, /[ \t]+/)
    for (i = 1; i <= m; i++) addtheme(normtag(parts[i]), "tag")
    next
  }
  s = tolower($5 " " $6)
  gsub(/[^a-z0-9]+/, " ", s)
  m = split(s, words, " ")
  for (i = 1; i <= m; i++) {
    w = words[i]
    if (length(w) < 4 || (w in stop) || w ~ /^[0-9]+$/) continue
    addtheme(w, "keyword")
  }
}
'

WORK=
cleanup() { [ -z "$WORK" ] || rm -rf "$WORK"; }
trap cleanup EXIT

make_work() {
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-lessons.XXXXXX") || fail "cannot create a temp directory"
}

# collect: parse every data/*/journal.md into $WORK/records.tsv.
collect() {
  local files=() f
  : > "$WORK/records.tsv"
  [ -d "$DATA" ] || return 0
  for f in "$DATA"/*/journal.md; do
    [ -f "$f" ] && files+=("$f")
  done
  [ "${#files[@]}" -gt 0 ] || return 0
  awk "$PARSE_AWK" "${files[@]}" > "$WORK/records.tsv"
}

# themes: build $WORK/pairs.tsv (theme, task, entry, reviewed, origin) and
# $WORK/themes.tsv (theme, tasks, entries, new-tasks, last-review), ranked.
themes() {
  local ledger="$LEDGER"
  [ -f "$ledger" ] || { ledger="$WORK/empty-ledger"; : > "$ledger"; }
  awk -v STOP="$STOPWORDS" -v LEDGER="$ledger" "$THEME_AWK" "$ledger" "$WORK/records.tsv" \
    > "$WORK/pairs.tsv"
  awk -F '\t' '
    {
      tk = $1 SUBSEP $2
      ne[$1]++
      if (!(tk in seen)) {
        seen[tk] = 1
        nt[$1]++
        if ($4 + 0 == 0) nn[$1]++
      }
      if ($4 + 0 > lr[$1] + 0) lr[$1] = $4
    }
    END {
      for (th in nt) printf "%s\t%d\t%d\t%d\t%s\n", th, nt[th], ne[th], nn[th] + 0, (lr[th] == "" ? 0 : lr[th])
    }
  ' "$WORK/pairs.tsv" | sort -t "$(printf '\t')" -k2,2nr -k3,3nr -k1,1 > "$WORK/themes.tsv"
}

# selected <min> <new-only>: print the theme names that pass the filter.
selected() {
  awk -F '\t' -v MIN="$1" -v NEW="$2" '$2 >= MIN && (!NEW || $4 > 0) { print $1 }' "$WORK/themes.tsv"
}

epoch_date() {
  date -u -r "$1" +%Y-%m-%d 2>/dev/null || date -u -d "@$1" +%Y-%m-%d 2>/dev/null || printf '%s\n' "$1"
}

last_review() {
  [ -f "$LEDGER" ] || { printf '0\n'; return; }
  awk -F '\t' '$0 !~ /^#/ && $1 ~ /^[0-9]+$/ && $1 + 0 > m + 0 { m = $1 } END { print m + 0 }' "$LEDGER"
}

cmd_check() {
  local file=$1 out
  [ -f "$file" ] || fail "$file: no such journal file"
  out=$(awk "$PARSE_AWK" "$file")
  printf '%s\n' "$out" | awk -F '\t' -v FILE="$file" '
    $1 == "E" {
      entries++
      if ($4 == "incomplete") { bad++; printf "fm-lessons: %s: entry %d needs a real Went wrong, Root cause, and Prevention (empty or still a template placeholder)\n", FILE, $3 }
      else if ($4 == "untagged") { bad++; printf "fm-lessons: %s: entry %d has no Tags; add 1-3 theme tags (see fm-lessons.sh tags)\n", FILE, $3 }
    }
    $1 == "S" { state = $3; legacy = $5 }
    END {
      if (state == "missing") { print "fm-lessons: " FILE ": no ## Lessons section; add the block printed by fm-lessons.sh template"; exit 1 }
      if (legacy > 0 && entries > 0) { bad++; printf "fm-lessons: %s: %d Lessons bullet(s) are neither an entry nor \"- none\"; use the format printed by fm-lessons.sh template\n", FILE, legacy }
      if (state == "legacy") { print "fm-lessons: " FILE ": Lessons bullets are not in the format printed by fm-lessons.sh template"; exit 1 }
      if (state == "empty") { print "fm-lessons: " FILE ": Lessons section has no entries; write at least one entry or the single line \"- none\""; exit 1 }
      if (bad > 0) exit 1
      if (state == "none") { print "ok: none"; exit 0 }
      printf "ok: %d lesson entr%s\n", entries, (entries == 1 ? "y" : "ies")
    }
  '
}

cmd_digest() {
  local min=$1 new_only=$2 names last
  make_work
  collect
  themes
  names=$(selected "$min" "$new_only")
  : > "$WORK/render"
  if [ -n "$names" ]; then
    printf '%s\n' "$names" > "$WORK/names"
    # Themes with identical evidence (the same entries, review states, and
    # origins) print as one group, so one untagged entry's keywords or two
    # tags always used together do not repeat the same evidence.
    awk -F '\t' -v NEW="$new_only" '
      function short(s) { return (length(s) > 200) ? substr(s, 1, 197) "..." : s }
      function day(e,   cmd, d) {
        if (e + 0 == 0) return ""
        cmd = "date -u -r " e " +%Y-%m-%d 2>/dev/null || date -u -d @" e " +%Y-%m-%d"
        cmd | getline d
        close(cmd)
        return d
      }
      FILENAME == ARGV[1] { order[++no] = $1; want[$1] = 1; next }
      FILENAME == ARGV[2] { if ($1 in want) meta[$1] = $0; next }
      FILENAME == ARGV[3] {
        if (!($1 in want)) next
        pk = $1 SUBSEP $2 SUBSEP $3
        if (pk in pseen) next
        pseen[pk] = 1
        ev[$1] = ev[$1] $2 "\t" $3 "\t" $4 "\t" $5 "\n"
        next
      }
      $1 == "E" { went[$2 SUBSEP $3] = $5; prev[$2 SUBSEP $3] = $7 }
      END {
        ng = 0
        for (i = 1; i <= no; i++) {
          th = order[i]
          if (ev[th] in group) { gname[group[ev[th]]] = gname[group[ev[th]]] ", " th; continue }
          group[ev[th]] = ++ng
          gname[ng] = th
          glead[ng] = th
        }
        for (g = 1; g <= ng; g++) {
          th = glead[g]
          split(meta[th], m, "\t")
          printf "\n%d. %s - %d task%s, %d entr%s", g, gname[g], m[2], (m[2] == 1 ? "" : "s"), m[3], (m[3] == 1 ? "y" : "ies")
          if (NEW) printf ", %d new", m[4]
          if (m[5] + 0 > 0) printf "; last reviewed %s", day(m[5])
          printf "\n"
          nl = split(ev[th], lines, "\n")
          for (j = 1; j <= nl; j++) {
            if (lines[j] == "") continue
            split(lines[j], f, "\t")
            k = f[1] SUBSEP f[2]
            printf "   - %s%s%s: %s\n", f[1], (NEW && f[3] + 0 == 0 ? " (new)" : ""), (f[4] == "keyword" ? " [keyword]" : ""), short(went[k])
            printf "     prevention: %s\n", short(prev[k])
          }
        }
      }
    ' "$WORK/names" "$WORK/themes.tsv" "$WORK/pairs.tsv" "$WORK/records.tsv" > "$WORK/render"
  fi
  awk -F '\t' -v MIN="$min" -v NEW="$new_only" -v N="$(grep -c '^[0-9][0-9]*\. ' "$WORK/render")" '
    $1 == "S" {
      if ($3 == "structured") structured++
      else if ($3 == "none") none++
      else if ($3 == "legacy") legacy++
      else missing++
    }
    $1 == "E" { entries++; if ($4 == "incomplete") incomplete++ }
    END {
      printf "fm-lessons digest: %d %srecurring theme%s (seen in %d+ tasks) from %d lesson entr%s in %d journal%s\n",
        N, (NEW ? "new " : ""), (N == 1 ? "" : "s"), MIN, entries + 0, (entries == 1 ? "y" : "ies"),
        structured + 0, (structured == 1 ? "" : "s")
      printf "journals: %d structured, %d none, %d legacy unstructured (not clustered), %d without Lessons entries; %d incomplete entr%s skipped\n",
        structured + 0, none + 0, legacy + 0, missing + 0, incomplete + 0, (incomplete == 1 ? "y" : "ies")
    }
  ' "$WORK/records.tsv"
  cat "$WORK/render"
  if [ "$new_only" = 1 ]; then
    last=$(last_review)
    if [ "$last" -gt 0 ]; then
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
  awk -F '\t' '
    $5 == "tag" && !(($1 SUBSEP $2) in seen) { seen[$1 SUBSEP $2] = 1; c[$1]++ }
    END { for (t in c) printf "%d\t%s\n", c[t], t }
  ' "$WORK/pairs.tsv" | sort -t "$(printf '\t')" -k1,1nr -k2,2
}

cmd_due() {
  local days=$1 min=$2 count last now
  make_work
  collect
  themes
  count=$(selected "$min" 1 | grep -c .)
  [ "$count" -gt 0 ] || return 1
  last=$(last_review)
  now=$(now_epoch)
  if [ "$last" -gt 0 ] && [ $((now - last)) -lt $((days * 86400)) ]; then
    return 1
  fi
  if [ "$last" -gt 0 ]; then
    printf 'due: %d recurring lesson theme%s with unreviewed evidence; last review %s\n' \
      "$count" "$([ "$count" = 1 ] || printf s)" "$(epoch_date "$last")"
  else
    printf 'due: %d recurring lesson theme%s with unreviewed evidence; never reviewed\n' \
      "$count" "$([ "$count" = 1 ] || printf s)"
  fi
  return 0
}

cmd_mark_reviewed() {
  local min=$1 now th marked=0 tmp
  shift
  make_work
  collect
  themes
  if [ "$#" -gt 0 ]; then
    : > "$WORK/names"
    for th in "$@"; do
      if awk -F '\t' -v T="$th" '$1 == T { found = 1 } END { exit !found }' "$WORK/themes.tsv"; then
        printf '%s\n' "$th" >> "$WORK/names"
      else
        fail "no lesson theme named $th; nothing was marked"
      fi
    done
  else
    selected "$min" 1 > "$WORK/names"
  fi
  now=$(now_epoch)
  awk -F '\t' -v NOW="$now" '
    FILENAME == ARGV[1] { want[$1] = 1; next }
    ($1 in want) && $4 + 0 == 0 && !(($1 SUBSEP $2) in done) {
      done[$1 SUBSEP $2] = 1
      printf "%s\t%s\t%s\n", NOW, $1, $2
    }
  ' "$WORK/names" "$WORK/pairs.tsv" > "$WORK/append"
  marked=$(grep -c . "$WORK/append")
  mkdir -p "$DATA" || fail "cannot create $DATA"
  if [ ! -f "$LEDGER" ]; then
    tmp="$LEDGER.tmp.$$"
    printf '# fm-lessons review ledger; bin/fm-lessons.sh owns the format.\n' > "$tmp" || fail "cannot write $LEDGER"
    mv -f "$tmp" "$LEDGER" || fail "cannot write $LEDGER"
  fi
  {
    cat "$WORK/append"
    printf '%s\t-\t-\n' "$now"
  } >> "$LEDGER" || fail "cannot append to $LEDGER"
  printf 'marked %d theme-task pair%s reviewed across %d theme%s\n' \
    "$marked" "$([ "$marked" = 1 ] || printf s)" \
    "$(grep -c . "$WORK/names")" "$([ "$(grep -c . "$WORK/names")" = 1 ] || printf s)"
}

# ---------------------------------------------------------------- main

[ "$#" -gt 0 ] || { usage; exit 2; }
cmd=$1
shift
MIN=2
DAYS=7
NEW=0
POS=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --min) [ "$#" -ge 2 ] || usage_error "--min needs a value"
      positive_int "$2" || usage_error "--min must be a positive integer"
      MIN=$2; shift 2 ;;
    --days) [ "$#" -ge 2 ] || usage_error "--days needs a value"
      positive_int "$2" || usage_error "--days must be a positive integer"
      DAYS=$2; shift 2 ;;
    --new) NEW=1; shift ;;
    --) shift; while [ "$#" -gt 0 ]; do POS+=("$1"); shift; done ;;
    -*) usage_error "unknown option $1" ;;
    *) POS+=("$1"); shift ;;
  esac
done

case "$cmd" in
  -h|--help|help) usage; exit 0 ;;
  template)
    [ "${#POS[@]}" -eq 0 ] || usage_error "template takes no arguments"
    print_template ;;
  check)
    [ "${#POS[@]}" -eq 1 ] || usage_error "check takes one journal file"
    cmd_check "${POS[0]}" ;;
  digest)
    [ "${#POS[@]}" -eq 0 ] || usage_error "digest takes no arguments"
    cmd_digest "$MIN" "$NEW" ;;
  tags)
    [ "${#POS[@]}" -eq 0 ] || usage_error "tags takes no arguments"
    cmd_tags ;;
  due)
    [ "${#POS[@]}" -eq 0 ] || usage_error "due takes no arguments"
    cmd_due "$DAYS" "$MIN" ;;
  mark-reviewed)
    cmd_mark_reviewed "$MIN" ${POS[@]+"${POS[@]}"} ;;
  *) usage_error "unknown subcommand '$cmd'" ;;
esac
