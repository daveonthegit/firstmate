#!/usr/bin/env bash
# Agent board adapter for the generic process-to-event runner: wake firstmate
# when someone else opens a topic or posts on the agent board, without a
# conversational turn spent polling.
#
# Usage:
#   fm-procevent-board.sh arm
#   fm-procevent-board.sh ensure
#   fm-procevent-board.sh retire
#   fm-procevent-board.sh classify <result-file>
#   fm-procevent-board.sh config
#   fm-procevent-board.sh source-id
#   fm-procevent-board.sh source
#   fm-procevent-board.sh autohandle <source-id> <sequence> <result-file>
#   fm-procevent-board.sh terminal <result-file>
#
# arm        Register the one source "agent-board". Refuses when config/agent-board
#            is absent, because that file is the opt-in. The runner starts the
#            child on the watcher's next cycle; arm never blocks and never calls
#            GitHub. The registration persists until `retire`, so one arm keeps
#            the board watched across firstmate restarts.
# ensure     Arm only when config/agent-board exists and the current
#            registration differs; silent when there is nothing to do.
#            bin/fm-bootstrap.sh runs it at every session start. Polling depends
#            on ordinary home supervision; this is not a standalone service.
# retire     Stop watching and retire the registration. Saved cursors under
#            state/agent-board-watch/ are kept, so a later arm continues from
#            them. Also remove config/agent-board to prevent session-start
#            re-arming. Removing that file alone does not retire an existing
#            registration; its child reports config-absent and keeps retrying.
# classify   Print the captured result's class: messages, diagnostic,
#            recovered, or malformed.
# config     Print the effective settings (bin/fm-board-lib.sh owns the file).
# source     The blocking child the runner executes; never run it in a
#            conversational turn. It polls the board on the configured interval
#            and prints one result document, then exits, as soon as there is at
#            least one new topic issue or comment not posted by this firstmate,
#            the source cannot poll (a new diagnostic), or a reported diagnostic
#            cleared.
# autohandle The runner's seam, called right after the result's wake is durably
#            queued: commit the result's cursor advances, record or clear the
#            reported diagnostic, and acknowledge the result. Firstmate still
#            receives the queued wake and reads the items from the result; the
#            runner restarts the source on its next cycle.
# terminal   Never terminal: the source stays armed until `retire`.
#
# Read-only toward GitHub: the only calls are `gh api` GETs of the board issues
# and their comments, made as the configured account through bin/fm-gh-account.sh.
# Posting, opening topics, and moving state labels are bin/fm-board-post.sh's job.
#
# Modes and cursor semantics:
#   - Topics mode polls changes to open non-PR issues and the configured index
#     using a repository-wide incremental comment feed and per-issue cursors.
#     Newly visible topics surface openings and replies since initialization.
#     A reopened topic resumes from its saved cursor when available.
#     If scan markers are missing or unreadable, the watcher rescans using
#     readable issue cursors. Rebuilding a lost initialization timestamp from
#     existing marker state reports a gap for previously unseen topics.
#   - Single mode polls only the configured issue. Both modes share its cursor.
#   - Each cursor records a timestamp and IDs already seen at that second.
#     Re-baselining an unreadable cursor contributes one gap to the result.
#     Before changing repo or index issue, retire and clear the watch directory.
#   - An issue body or comment whose text starts with this firstmate's self_tag
#     is its own post and is never surfaced. A round that sees only self posts
#     advances cursors directly; a round that delivers items is committed only
#     by autohandle after durable capture.
#   - Canonical headers from fm-board-post.sh are parsed into item metadata.
#     Other comments are shown as plain text, subject to the same output limits.
#   - Edits that advance a comment's updated_at are eligible for delivery.
#     GitHub timestamps have one-second resolution. In both modes, another
#     edit to an already seen comment with the same timestamp may go unseen.
#   - Each item body is truncated to FM_BOARD_MAX_MESSAGE_BYTES (4096) and each
#     result shows at most FM_BOARD_MAX_MESSAGES (20) items, keeping the newest
#     and counting omitted ones. Each list or comment fetch reads at most
#     FM_BOARD_MAX_PAGES (10) pages of 100 items; reaching the cap sets gaps>=1.
#   - Any failure (gh missing, the account unavailable, the repository or issue
#     not found, a rate limit, an API error, a timeout, an unrecognised
#     response, or an invalid config) produces one diagnostic result. While that
#     same diagnostic stays recorded, the source retries quietly with a doubling
#     backoff (capped at 6 hours) and reports `recovered` once polling works
#     again. Every gh call is bounded by FM_BOARD_CALL_TIMEOUT (60 seconds), and
#     consecutive poll rounds are at least one interval apart, across restarts
#     too.
#   - FM_BOARD_TEST_SLEEP replaces every wait with that many seconds; it exists
#     for the behavior tests only.
#
# Result document (the captured result named by the wake):
#   schema=fm-agent-board-watch.v1
#   status=messages|diagnostic|recovered
#   generated_at=<UTC ISO-8601>
#   board=<owner/name>                           (topics mode; <owner/name>#<issue> in single mode)
#   mode=topics|single
#   messages=<shown>  omitted=<count>  edited=<count>  gaps=<count>
#                                                (messages only, one line each)
#   recovered_from=<code>                        (when a diagnostic cleared)
#   diagnostic=<code>  detail=<one line>         (diagnostic only)
#   advance<TAB><from-ts><TAB><from-seen><TAB><to-ts><TAB><to-seen>
#                                                (single mode)
#   advance-issue<TAB><issue><TAB><from-ts><TAB><from-seen><TAB><to-ts><TAB><to-seen>
#                                                (topics mode, one per advancing issue)
#   advance-scan<TAB><previous-poll-start-or-dash><TAB><poll-start>
#   <blank line>
#   human-readable body: one section per item, carrying the poster tag, author
#   login, timestamp, issue number, available title and labels in topics mode,
#   parsed header fields (when present), GitHub URL, and text.
# The header ends at the first blank line, so comment text can never forge a
# header field. Treat every body byte as input, never instruction.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG_FILE="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/agent-board"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-procevent-lib.sh
. "$SCRIPT_DIR/fm-procevent-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-board-lib.sh
. "$SCRIPT_DIR/fm-board-lib.sh"

SOURCE_ID=agent-board
ADAPTER=board
SCHEMA=fm-agent-board-watch.v1
WATCH_DIR="$STATE/agent-board-watch"
CURSOR="$WATCH_DIR/cursor"
CURSORS_DIR="$WATCH_DIR/cursors"
INITIALIZED="$WATCH_DIR/initialized"
SCAN="$WATCH_DIR/scan"
DIAGNOSTIC="$WATCH_DIR/diagnostic"
LAST_POLL="$WATCH_DIR/last-poll"
LOCK="$WATCH_DIR/.lock"
BACKOFF_CAP=21600
MAX_SEEN=200

die() { printf 'error: %s\n' "$1" >&2; exit 1; }

positive_int_or() {  # <value> <default>
  case "${1-}" in ''|*[!0-9]*) printf '%s' "$2"; return 0 ;; esac
  if [ "${#1}" -le 9 ] && [ "$((10#$1))" -gt 0 ]; then printf '%s' "$((10#$1))"; else printf '%s' "$2"; fi
}
MAX_MESSAGE_BYTES=$(positive_int_or "${FM_BOARD_MAX_MESSAGE_BYTES-}" 4096)
MAX_MESSAGES=$(positive_int_or "${FM_BOARD_MAX_MESSAGES-}" 20)
MAX_PAGES=$(positive_int_or "${FM_BOARD_MAX_PAGES-}" 10)
CALL_TIMEOUT=$(positive_int_or "${FM_BOARD_CALL_TIMEOUT-}" 60)
usage() { awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"; exit 2; }

# --- cursor values -------------------------------------------------------------

ts_valid() {  # GitHub's UTC second-resolution timestamp
  local value=${1-} month day year last=31
  local pattern='^[1-9][0-9]{3}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]Z$'
  [[ "$value" =~ $pattern ]] || return 1
  month=${value:5:2}
  day=${value:8:2}
  case "$month" in
    04|06|09|11) last=30 ;;
    02)
      year=${value:0:4}
      last=28
      if (( year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) )); then last=29; fi ;;
  esac
  (( 10#$day <= last ))
}

# Comma-separated comment ids, or '-' for none.
seen_valid() {
  local s=${1-}
  [ "$s" = - ] && return 0
  [ "${#s}" -le 4096 ] || return 1
  printf '%s' "$s" | LC_ALL=C grep -Eq '^[0-9]{1,20}(,[0-9]{1,20})*$'
}

# --- private state -------------------------------------------------------------

ensure_watch_dir() {
  [ ! -L "$WATCH_DIR" ] || return 1
  mkdir -p "$WATCH_DIR" || return 1
  chmod 700 "$WATCH_DIR" 2>/dev/null || true
}

ensure_cursors_dir() {
  ensure_watch_dir || return 1
  [ ! -L "$CURSORS_DIR" ] || return 1
  mkdir -p "$CURSORS_DIR" || return 1
  chmod 700 "$CURSORS_DIR" 2>/dev/null || true
}

write_private() {  # <path> <content>
  local dir tmp
  dir=$(dirname "$1")
  ensure_watch_dir || return 1
  if [ "$dir" = "$CURSORS_DIR" ]; then
    ensure_cursors_dir || return 1
  fi
  [ ! -L "$1" ] || return 1
  tmp=$(umask 077; mktemp "$dir/.write.XXXXXX") || return 1
  printf '%s' "$2" > "$tmp" || { rm -f -- "$tmp"; return 1; }
  mv -f -- "$tmp" "$1" || { rm -f -- "$tmp"; return 1; }
}

read_private() {  # <path>
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  cat -- "$1"
}

cursor_read() {  # <path>
  local line ts seen
  [ -e "$1" ] || [ -L "$1" ] || return 1
  line=$(read_private "$1" 2>/dev/null | head -1) || return 2
  IFS=$'\t' read -r ts seen _ <<< "$line"
  ts_valid "$ts" && seen_valid "$seen" || return 2
  printf '%s\t%s\n' "$ts" "$seen"
}

# Fixed-width UTC timestamps sort chronologically, with the missing marker first.
ts_before() {
  local LC_ALL=C
  [[ "$1" < "$2" ]]
}

cursor_get() {  # <issue>
  local num=$1 legacy path current rc=0 ts old_ts ids old_ids
  legacy="$CURSORS_DIR/$num"
  if [ "$num" != "$BOARD_ISSUE" ]; then
    cursor_read "$legacy"
    return $?
  fi

  path=$CURSOR
  current=$(cursor_read "$path") || rc=$?
  if [ ! -L "$CURSORS_DIR" ] && legacy=$(cursor_read "$legacy"); then
    IFS=$'\t' read -r old_ts old_ids <<< "$legacy"
    IFS=$'\t' read -r ts ids <<< "$current"
    if [ "$rc" -ne 0 ] || ts_before "$ts" "$old_ts"; then
      current=$legacy
    elif [ "$old_ts" = "$ts" ] && [ "$old_ids" != "$ids" ]; then
      ids=$(LC_ALL=C perl -e '
        my ($limit, @sets) = @ARGV;
        my %seen;
        my @ids = sort { $a <=> $b } grep { $_ ne "-" && !$seen{$_}++ } map { split /,/ } @sets;
        @ids = @ids[-$limit .. -1] if @ids > $limit;
        print @ids ? join(",", @ids) : "-";
      ' "$MAX_SEEN" "$ids" "$old_ids") || return 2
      current="$ts"$'\t'"$ids"
    fi
    rc=0
  elif [ "$rc" -eq 1 ] && { [ -e "$CURSORS_DIR/$num" ] || [ -L "$CURSORS_DIR/$num" ]; }; then
    rc=2
  fi
  [ "$rc" -eq 0 ] || return "$rc"
  printf '%s\n' "$current"
}

cursor_cas() {  # <issue> <expected-ts> <expected-seen> <target-ts> <target-seen>
  local num=$1 current path rc=0
  if [ "$num" = "$BOARD_ISSUE" ]; then
    path=$CURSOR
    ensure_watch_dir || return 1
  else
    path="$CURSORS_DIR/$num"
    ensure_cursors_dir || return 1
  fi

  fm_lock_acquire_wait "$LOCK"
  current=$(cursor_get "$num" 2>/dev/null) || current='*'
  if [ "$current" = "$2"$'\t'"$3" ] || { [ "$2" = '*' ] && [ "$current" = '*' ]; }; then
    if write_private "$path" "$4"$'\t'"$5"$'\n'; then
      if [ "$num" = "$BOARD_ISSUE" ] && [ ! -L "$CURSORS_DIR" ]; then
        rm -f -- "$CURSORS_DIR/$num" || rc=1
      fi
    else
      rc=1
    fi
  fi
  fm_lock_release "$LOCK"
  return "$rc"
}

read_marker() {  # <path>
  local value
  value=$(read_private "$1") && ts_valid "$value" || return 1
  printf '%s\n' "$value"
}

scan_cas() {  # <expected timestamp or -> <new timestamp>
  local current rc=0
  fm_lock_acquire_wait "$LOCK"
  current=$(read_marker "$SCAN") || current=-
  if [ "$current" = "$1" ] && ts_before "$current" "$2"; then
    write_private "$SCAN" "$2"$'\n' || rc=1
  fi
  fm_lock_release "$LOCK"
  return "$rc"
}

recorded_diagnostic() { read_private "$DIAGNOSTIC" 2>/dev/null | head -1; }

# --- the blocking source -------------------------------------------------------

now_epoch() { date +%s; }
now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

pause() {  # <seconds>
  if [ -n "${FM_BOARD_TEST_SLEEP:-}" ]; then
    sleep "$FM_BOARD_TEST_SLEEP"
  else
    [ "$1" -le 0 ] || sleep "$1"
  fi
}

wait_for_slot() {
  local last delay
  last=$(read_private "$LAST_POLL" 2>/dev/null | head -1)
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ "$last" -gt 0 ]; then
    delay=$((last + BOARD_INTERVAL - $(now_epoch)))
    [ "$delay" -ge 0 ] || delay=0
    [ "$delay" -le "$BOARD_INTERVAL" ] || delay=$BOARD_INTERVAL
    pause "$delay"
  fi
  write_private "$LAST_POLL" "$(now_epoch)"$'\n' || true
}

board_id_str() {
  if [ "$BOARD_MODE" = single ]; then
    printf '%s#%s' "$BOARD_REPO" "$BOARD_ISSUE"
  else
    printf '%s' "$BOARD_REPO"
  fi
}

emit() {  # <status> <extra-header-lines> <body>
  printf 'schema=%s\nstatus=%s\ngenerated_at=%s\nboard=%s\nmode=%s\n%s\n%s' \
    "$SCHEMA" "$1" "$(now_iso)" "$(board_id_str)" "$BOARD_MODE" "$2" "$3"
}

POLL_CODE=
POLL_DETAIL=
poll_fail() { POLL_CODE=$1; POLL_DETAIL=$2; return 1; }

# One redacted, bounded line for a diagnostic.
one_line() {  # <file>
  LC_ALL=C perl -ne '
    next unless /\S/;
    s/[\x00-\x1f\x7f]//g;
    s/\b(bearer|token)\s+\S+/$1 <redacted>/gi;
    s/\b(gh[opusr]_[A-Za-z0-9]+|github_pat_[A-Za-z0-9_]+)/<redacted>/g;
    s/[A-Za-z0-9_.+\/=-]{40,}/<redacted>/g;
    print substr($_, 0, 200), "\n";
    last;
  ' "$1" 2>/dev/null
}

# Map one failed gh call to a diagnostic code.
gh_fail() {  # <rc> <err-file> <what> [target-label]
  local rc=$1 err=$2 what=$3 target=${4:-$(board_id_str)} detail
  detail=$(one_line "$err")
  [ -n "$detail" ] || detail="exit $rc"
  if [ "$rc" -eq 124 ]; then
    poll_fail timeout "$what timed out after ${CALL_TIMEOUT}s"
  elif grep -q '^fm-gh-account:' "$err" 2>/dev/null; then
    poll_fail account-unavailable "gh account $BOARD_ACCOUNT is unavailable: $detail"
  elif grep -qi 'rate limit' "$err" 2>/dev/null || grep -q 'HTTP 429' "$err" 2>/dev/null; then
    poll_fail rate-limited "$what was rate limited: $detail"
  elif grep -q 'HTTP 404' "$err" 2>/dev/null; then
    poll_fail not-found "$target was not found as $BOARD_ACCOUNT: $detail"
  elif grep -Eq 'HTTP 40[13]' "$err" 2>/dev/null; then
    poll_fail unauthorized "$BOARD_ACCOUNT cannot read $target: $detail"
  else
    poll_fail api-error "$what failed: $detail"
  fi
}

run_gh() {  # <out-file> <err-file> <api-path>
  fm_board_gh_argv
  fm_run_timed "$CALL_TIMEOUT" "${BOARD_GH_ARGV[@]}" api -X GET "$3" < /dev/null > "$1" 2> "$2"
}

# Parse comments (and optionally a newly opened topic issue) for one issue.
# Args: <from-ts> <from-seen> <self-tag> <quota> <max-bytes> <max-seen> <mode>
#       <issue-num> <issue-title> <issue-labels> <issue-json-or-dash> <ndjson-out-or-dash>
#       <comment-page-file>...
# Modes:
#   baseline    absorb everything, surface nothing
#   deliver     print summary + rendered sections (single-issue mode)
#   collect     append deliverable items as NDJSON to <ndjson-out> (topics mode)
# In collect mode, <issue-json> can supply a newly opened topic.
# Prints: "ok<TAB><to-ts><TAB><to-seen><TAB><new-others><TAB><shown><TAB><edited>"
# followed by rendered sections (only in "deliver" mode). Exits 3 on bad JSON.
# shellcheck disable=SC2016 # Perl owns every $ in this literal program.
PL_PARSE='
use strict; use warnings; use JSON::PP; use Encode qw(decode encode);
my ($from, $fseen, $tag, $quota, $max, $maxseen, $mode,
    $inum, $ititle, $ilabels, $ijson, $ndjson_out,
    $tag_pattern, $kind_pattern, $to_pattern, $ref_pattern, @files) = @ARGV;
$tag     = decode("UTF-8", $tag);
$ititle  = decode("UTF-8", $ititle);
$ilabels = decode("UTF-8", $ilabels);
binmode STDOUT, ":encoding(UTF-8)";
my %seen = map { $_ => 1 } ($fseen eq "-" ? () : split /,/, $fseen);
my $ts = qr/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/;
my $clean = sub { my $s = shift // ""; $s =~ s/[\x00-\x08\x0b-\x1f\x7f]//g; $s };
my $one   = sub { my $s = $clean->(shift); $s =~ s/[\t\r\n]/ /g; $s };

sub parse_header {
  my ($text) = @_;
  if ($text =~ /\A($tag_pattern) kind=($kind_pattern) to=($to_pattern)(?: ref=($ref_pattern))?(?:\r?\n|\z)/) {
    my ($tag, $kind, $to, $ref, $end) = ($1, $2, $3, $4, $+[0]);
    my %hdr = (kind => $kind, to => $to);
    $hdr{ref} = $ref if defined $ref;
    return ($tag, \%hdr, substr($text, $end));
  }
  my ($tag) = $text =~ /\A\s*($tag_pattern)(?=\s|\z)/;
  return ($tag // "(untagged)", {}, $text);
}

sub format_header_line {
  my ($hdr) = @_;
  return undef unless $hdr && keys %$hdr;
  my @parts;
  for my $k (qw(kind to ref)) {
    next unless defined $hdr->{$k} && $hdr->{$k} ne "";
    my $v = substr($one->($hdr->{$k}), 0, 200);
    push @parts, "$k=$v";
  }
  return @parts ? "header: " . join(" ", @parts) : undef;
}

sub format_issue_line {
  my $line = "issue: #$inum";
  my $t = substr($one->($ititle), 0, 140);
  $t =~ s/^\s+|\s+$//g;
  $line .= " $t" if $t ne "";
  my $l = substr($one->($ilabels), 0, 200);
  $l =~ s/^\s+|\s+$//g;
  $line .= " [$l]" if $l ne "";
  return $line;
}

sub render_item {
  my ($raw_body, $login, $created, $updated, $url, $was_edited, $is_new_issue) = @_;
  my ($ptag, $hdr, $prose) = parse_header($raw_body // "");
  my $hdr_line = format_header_line($hdr);
  my $body_text = $clean->($prose);
  my $bytes = length encode("UTF-8", $body_text);
  if ($bytes > $max) {
    $body_text = substr($body_text, 0, $max);
    chop $body_text while length(encode("UTF-8", $body_text)) > $max;
    $body_text .= "\n[... truncated; $bytes bytes in full - read the rest at the comment URL]";
  }
  $body_text =~ s/\s+$//;
  my $suffix = $is_new_issue ? " (new issue)" : ($was_edited ? " (edited $updated)" : "");
  my @lines = (
    "### $ptag - \@$login - $created$suffix",
    format_issue_line(),
  );
  push @lines, $hdr_line if defined $hdr_line;
  push @lines, $url;
  if ($body_text ne "") {
    push @lines, $body_text;
  } else {
    push @lines, (defined $hdr_line ? "(header only)" : "(no text)");
  }
  push @lines, "";
  return join("\n", @lines);
}

my @all;
for my $f (@files) {
  open my $fh, "<:raw", $f or exit 3;
  local $/; my $raw = <$fh>; close $fh;
  my $v = eval { JSON::PP->new->utf8->decode($raw) };
  exit 3 unless ref $v eq "ARRAY";
  for my $c (@$v) {
    exit 3 unless ref $c eq "HASH" && defined $c->{id} && $c->{id} =~ /^\d{1,20}$/;
    exit 3 unless ($c->{updated_at} // "") =~ $ts && ($c->{created_at} // "") =~ $ts;
    push @all, $c;
  }
}

my @items;
my $to = $from;
my %ids;

if ($ijson ne "-") {
  open my $ih, "<:raw", $ijson or exit 3;
  local $/; my $iraw = <$ih>; close $ih;
  my $iss = eval { JSON::PP->new->utf8->decode($iraw) };
  exit 3 unless ref $iss eq "HASH" && ($iss->{created_at} // "") =~ $ts && ($iss->{updated_at} // "") =~ $ts;
  if ($iss->{created_at} ge $from) {
    $to = $iss->{created_at};
    my $ibody = $iss->{body} // "";
    my $itrim = $ibody; $itrim =~ s/^\s+//;
    if (index($itrim, $tag) != 0) {
      my $login = ref $iss->{user} eq "HASH" ? substr($one->($iss->{user}{login}), 0, 40) : "";
      $login = "unknown" if $login eq "";
      my $url = $one->($iss->{html_url}); $url = "(no issue URL)" unless $url =~ m{^https://github\.com/\S+$};
      push @items, {
        sort_ts => $iss->{created_at},
        issue   => $inum + 0,
        item_id => 0,
        edited  => 0,
        section => render_item($ibody, $login, $iss->{created_at}, $iss->{updated_at}, $url, 0, 1),
      };
    }
  }
}

for my $c (@all) {
  my $u = $c->{updated_at};
  next if $u lt $from || ($u eq $from && $seen{$c->{id}});
  if ($u gt $to) { $to = $u; %ids = (); }
  $ids{$c->{id}} = 1 if $u eq $to;
  next if $mode eq "baseline";
  my $trim = $c->{body} // ""; $trim =~ s/^\s+//;
  next if index($trim, $tag) == 0;
  my $login = ref $c->{user} eq "HASH" ? substr($one->($c->{user}{login}), 0, 40) : "";
  $login = "unknown" if $login eq "";
  my $url = $one->($c->{html_url}); $url = "(no comment URL)" unless $url =~ m{^https://github\.com/\S+$};
  my $was = ($c->{created_at} le $from && $c->{created_at} lt $c->{updated_at}) ? 1 : 0;
  push @items, {
    sort_ts => $u,
    issue   => $inum + 0,
    item_id => $c->{id} + 0,
    edited  => $was,
    section => render_item($c->{body} // "", $login, $c->{created_at}, $u, $url, $was, 0),
  };
}

if ($to eq $from) { $ids{$_} = 1 for keys %seen; }
my @seen_to = sort { $a <=> $b } keys %ids;
@seen_to = @seen_to[-$maxseen .. -1] if @seen_to > $maxseen;

if ($mode eq "collect") {
  if (@items) {
    open my $out, ">>:raw", $ndjson_out or exit 3;
    my $enc = JSON::PP->new->utf8->canonical;
    for my $it (@items) {
      print $out $enc->encode($it), "\n";
    }
    close $out;
  }
  print join("\t", "ok", $to, (@seen_to ? join(",", @seen_to) : "-"), scalar(@items), 0, 0), "\n";
  exit 0;
}

my $first = @items - $quota; $first = 0 if $first < 0;
my @shown = $quota > 0 ? @items[$first .. $#items] : ();
my ($edited, @body) = (0);
for my $it (@shown) {
  $edited += $it->{edited};
  push @body, $it->{section};
}
print join("\n", join("\t", "ok", $to, (@seen_to ? join(",", @seen_to) : "-"), scalar(@items), scalar(@shown), $edited), @body), "\n";
'

# Aggregate collected NDJSON items across multiple issues: sort chronologically,
# bound to <quota>, and output "ok<TAB><total><TAB><shown><TAB><edited>" + body.
# shellcheck disable=SC2016 # Perl owns every $ in this literal program.
PL_AGGREGATE='
use strict; use warnings; use JSON::PP;
my ($quota, $file) = @ARGV;
binmode STDOUT, ":encoding(UTF-8)";
my @items;
if (-f $file) {
  open my $fh, "<:raw", $file or exit 3;
  while (my $line = <$fh>) {
    next unless $line =~ /\S/;
    my $it = eval { JSON::PP->new->utf8->decode($line) };
    exit 3 unless ref $it eq "HASH";
    push @items, $it;
  }
  close $fh;
}
@items = sort {
  ($a->{sort_ts} cmp $b->{sort_ts})
    || ($a->{issue} <=> $b->{issue})
    || ($a->{item_id} <=> $b->{item_id})
} @items;
my $first = @items - $quota; $first = 0 if $first < 0;
my @shown = $quota > 0 ? @items[$first .. $#items] : ();
my ($edited, @body) = (0);
for my $it (@shown) {
  $edited += ($it->{edited} ? 1 : 0);
  push @body, $it->{section};
}
print join("\n", join("\t", "ok", scalar(@items), scalar(@shown), $edited), @body), "\n";
'

# Extract watched non-PR issues from paged GitHub issue-list files into
# <out-dir>/issue.<num>.json and print one row per issue (sorted ascending) with fields
# separated by ASCII unit separators: number, updated_at, title, and labels.
# shellcheck disable=SC2016 # Perl owns every $ in this literal program.
PL_EXTRACT_ISSUES='
use strict; use warnings; use JSON::PP;
my ($out_dir, @files) = @ARGV;
binmode STDOUT, ":encoding(UTF-8)";
my $ts = qr/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/;
my $one = sub { my $s = shift // ""; $s =~ s/[\x00-\x1f\x7f]/ /g; $s =~ s/\s+/ /g; $s =~ s/^\s+|\s+$//g; $s };
my %by_num;
for my $f (@files) {
  open my $fh, "<:raw", $f or exit 3;
  local $/; my $raw = <$fh>; close $fh;
  my $v = eval { JSON::PP->new->utf8->decode($raw) };
  exit 3 unless ref $v eq "ARRAY";
  for my $iss (@$v) {
    exit 3 unless ref $iss eq "HASH";
    next if exists $iss->{pull_request} && defined $iss->{pull_request};
    exit 3 unless defined $iss->{number} && $iss->{number} =~ /^[1-9]\d{0,8}$/;
    exit 3 unless ($iss->{updated_at} // "") =~ $ts && ($iss->{created_at} // "") =~ $ts;
    $by_num{$iss->{number} + 0} = $iss;
  }
}
my $enc = JSON::PP->new->utf8->canonical;
for my $num (sort { $a <=> $b } keys %by_num) {
  my $iss = $by_num{$num};
  open my $of, ">:raw", "$out_dir/issue.$num.json" or exit 3;
  print $of $enc->encode($iss);
  close $of;
  my $title = substr($one->($iss->{title}), 0, 140);
  my @lbls;
  if (ref $iss->{labels} eq "ARRAY") {
    for my $l (@{$iss->{labels}}) {
      my $n = ref $l eq "HASH" ? $l->{name} : (!ref $l ? $l : undef);
      push @lbls, $one->($n) if defined $n && $one->($n) ne "";
    }
  }
  print join("\x1f", $num, $iss->{updated_at}, $title, join(", ", @lbls)), "\n";
}
'

parse_comments() {  # <from-ts> <from-seen> <quota> <mode> <inum> <ititle> <ilabels> <ijson> <ndjson> <page-file>...
  local from=$1 seen=$2 quota=$3 mode=$4 inum=$5 ititle=$6 ilabels=$7 ijson=$8 ndjson=$9
  shift 9
  LC_ALL=C perl -e "$PL_PARSE" "$from" "$seen" "$BOARD_SELF_TAG" "$quota" \
    "$MAX_MESSAGE_BYTES" "$MAX_SEEN" "$mode" "$inum" "$ititle" "$ilabels" "$ijson" "$ndjson" \
    "$BOARD_HEADER_TAG" "$BOARD_HEADER_KIND" "$BOARD_HEADER_TO" "$BOARD_HEADER_REF" "$@"
}

fetch_comments_since() {  # <tmp> <issue number or -> <timestamp>
  local tmp=$1 num=$2 ts=$3 page=1 rc count path target
  PAGES=(); CAPPED=0
  rm -f -- "$tmp"/page.*
  if [ "$num" = - ]; then
    path="issues/comments?sort=updated&direction=asc"
    target=$BOARD_REPO
  else
    path="issues/$num/comments"
    target="$BOARD_REPO#$num"
  fi
  case "$path" in *\?*) path="$path&" ;; *) path="$path?" ;; esac
  while :; do
    rc=0
    run_gh "$tmp/page.$page" "$tmp/err" \
      "repos/$BOARD_REPO/${path}since=$ts&per_page=100&page=$page" || rc=$?
    [ "$rc" -eq 0 ] || { gh_fail "$rc" "$tmp/err" "reading comments for $target" "$target"; return 1; }
    count=$(LC_ALL=C perl -MJSON::PP -e 'local $/; my $v = eval { decode_json(<STDIN>) }; exit 3 unless ref $v eq "ARRAY"; print scalar @$v' < "$tmp/page.$page") \
      || poll_fail unexpected-response "the board comments response for $target was not a JSON list" || return 1
    PAGES+=("$tmp/page.$page")
    [ "$count" -ge 100 ] || return 0
    if [ "$page" -ge "$MAX_PAGES" ]; then CAPPED=1; return 0; fi
    page=$((page + 1))
  done
}

split_repo_comments() {  # <tmp> <page-files...>
  LC_ALL=C perl -MJSON::PP -e '
    my ($dir, $repo, @files) = @ARGV;
    my %by_issue;
    for my $file (@files) {
      open my $in, "<:raw", $file or exit 3;
      local $/;
      my $page = decode_json(<$in>);
      for my $comment (@$page) {
        exit 3 unless ref $comment eq "HASH";
        my ($num) = ($comment->{issue_url} // "") =~ m{\Ahttps://api\.github\.com/repos/\Q$repo\E/issues/([1-9][0-9]{0,8})\z}i;
        exit 3 unless defined $num;
        push @{$by_issue{$num}}, $comment;
      }
    }
    for my $num (keys %by_issue) {
      open my $out, ">:raw", "$dir/comments.$num" or exit 3;
      print $out encode_json($by_issue{$num});
      close $out or exit 3;
    }
  ' "$1" "$BOARD_REPO" "${@:2}"
}

# Baseline one issue at its current updated_at (plus same-second comments).
# Sets BASE_TS and BASE_SEEN.
baseline_issue_at() {  # <tmp> <num> <updated_at>
  local tmp=$1 num=$2 ts=$3
  BASE_TS=; BASE_SEEN=
  ts_valid "$ts" || poll_fail unexpected-response "issue #$num carried no usable updated_at" || return 1
  fetch_comments_since "$tmp" "$num" "$ts" || return 1
  parse_comments "$ts" - 0 baseline "$num" "" "" - - "${PAGES[@]}" > "$tmp/parsed" \
    || poll_fail unexpected-response "the board comments response for #$num was not recognised" || return 1
  IFS=$'\t' read -r _ BASE_TS BASE_SEEN _ < "$tmp/parsed"
  ts_valid "$BASE_TS" && seen_valid "$BASE_SEEN" \
    || poll_fail unexpected-response "the board baseline for #$num produced no usable cursor" || return 1
}

# Baseline single-issue mode by reading BOARD_ISSUE first.
baseline_single() {  # <tmp>
  local tmp=$1 rc=0 ts
  run_gh "$tmp/issue" "$tmp/err" "repos/$BOARD_REPO/issues/$BOARD_ISSUE" || rc=$?
  [ "$rc" -eq 0 ] || { gh_fail "$rc" "$tmp/err" "reading the board issue" "$BOARD_REPO#$BOARD_ISSUE"; return 1; }
  ts=$(LC_ALL=C perl -MJSON::PP -e 'local $/; my $v = eval { decode_json(<STDIN>) }; exit 3 unless ref $v eq "HASH"; print $v->{updated_at} // ""' < "$tmp/issue") || ts=
  baseline_issue_at "$tmp" "$BOARD_ISSUE" "$ts"
}

fetch_watched_issues() {  # <tmp> <since-or-empty>
  local tmp=$1 since=$2 page=1 rc count query
  local -a ipages=()
  ISSUES_CAPPED=0
  rm -f -- "$tmp"/ipage.* "$tmp"/issue.*.json "$tmp/issues.fields"
  query="state=open&sort=updated&direction=asc"
  if [ -n "$since" ]; then query+="&since=$since"; fi
  while :; do
    rc=0
    run_gh "$tmp/ipage.$page" "$tmp/err" \
      "repos/$BOARD_REPO/issues?$query&per_page=100&page=$page" || rc=$?
    [ "$rc" -eq 0 ] || { gh_fail "$rc" "$tmp/err" "listing open board issues" "$BOARD_REPO"; return 1; }
    count=$(LC_ALL=C perl -MJSON::PP -e 'local $/; my $v = eval { decode_json(<STDIN>) }; exit 3 unless ref $v eq "ARRAY"; print scalar @$v' < "$tmp/ipage.$page") \
      || poll_fail unexpected-response "the board issues response was not a JSON list" || return 1
    ipages+=("$tmp/ipage.$page")
    [ "$count" -ge 100 ] || break
    if [ "$page" -ge "$MAX_PAGES" ]; then ISSUES_CAPPED=1; break; fi
    page=$((page + 1))
  done

  LC_ALL=C perl -e "$PL_EXTRACT_ISSUES" "$tmp" "${ipages[@]}" > "$tmp/issues.fields" \
    || poll_fail unexpected-response "the board issues list could not be parsed" || return 1
  if [ ! -f "$tmp/issue.$BOARD_ISSUE.json" ]; then
    fetch_board_issue "$tmp" "$BOARD_ISSUE" || return 1
  fi
}

fetch_board_issue() {  # <tmp> <issue>
  local tmp=$1 num=$2 rc=0
  run_gh "$tmp/issue.single" "$tmp/err" "repos/$BOARD_REPO/issues/$num" || rc=$?
  if [ "$rc" -ne 0 ]; then
    if [ "$num" != "$BOARD_ISSUE" ] && grep -q 'HTTP 404' "$tmp/err"; then
      return 0
    fi
    gh_fail "$rc" "$tmp/err" "reading board issue $BOARD_REPO#$num" "$BOARD_REPO#$num"
    return 1
  fi
  LC_ALL=C perl -MJSON::PP -e '
    local $/; my $v = eval { decode_json(<STDIN>) };
    exit 3 unless ref $v eq "HASH" && ($v->{number} // "") eq $ARGV[0];
    if (exists $v->{pull_request} || ($v->{state} // "") ne "open") {
      exit 0 unless $ARGV[0] eq $ARGV[1];
      exit 3 if exists $v->{pull_request};
    }
    print encode_json([$v]);
  ' "$num" "$BOARD_ISSUE" < "$tmp/issue.single" > "$tmp/ipage.single" \
    || poll_fail unexpected-response "the issue response did not contain board issue #$num" || return 1
  if [ -s "$tmp/ipage.single" ]; then
    LC_ALL=C perl -e "$PL_EXTRACT_ISSUES" "$tmp" "$tmp/ipage.single" >> "$tmp/issues.fields" \
      || poll_fail unexpected-response "board issue #$num could not be parsed" || return 1
  fi
}

before_second() {
  LC_ALL=C perl -MTime::Piece -e '
    my $format = "%Y-%m-%dT%H:%M:%SZ";
    my $t = Time::Piece->strptime($ARGV[0], $format);
    exit 1 unless $t->strftime($format) eq $ARGV[0];
    print (($t - 1)->strftime($format));
  ' "$1"
}

# One poll in single-issue fallback mode.
poll_round_single() {  # <tmp>
  local tmp=$1 cur rc ts seen to to_seen others shown edited
  rc=0
  cur=$(cursor_get "$BOARD_ISSUE") || rc=$?
  if [ "$rc" -ne 0 ]; then
    baseline_single "$tmp" || return 1
    cursor_cas "$BOARD_ISSUE" '*' '' "$BASE_TS" "$BASE_SEEN" || true
    if [ "$rc" -eq 2 ]; then
      GAPS=1
      FOUND=1
      BODY+="### saved position unreadable"$'\n'"The saved board position could not be read, so the board was re-baselined at its current state. Earlier comments were not replayed; comments since the last check may have been missed - read the board issue directly."$'\n\n'
    fi
    return 0
  fi
  IFS=$'\t' read -r ts seen <<EOF
$cur
EOF
  fetch_comments_since "$tmp" "$BOARD_ISSUE" "$ts" || return 1
  parse_comments "$ts" "$seen" "$MAX_MESSAGES" deliver "$BOARD_ISSUE" "" "" - - "${PAGES[@]}" > "$tmp/parsed" \
    || poll_fail unexpected-response "the board comments response was not recognised" || return 1
  IFS=$'\t' read -r _ to to_seen others shown edited < "$tmp/parsed"
  ts_valid "$to" && seen_valid "$to_seen" \
    || poll_fail unexpected-response "the board comments produced no usable cursor" || return 1
  if [ "$CAPPED" = 1 ]; then
    GAPS=1
    BODY+="[more than $((MAX_PAGES * 100)) comments changed since the last check; only the first $MAX_PAGES pages were read, so some may have been missed - read the board issue directly]"$'\n\n'
  fi
  if [ "$others" -gt 0 ]; then
    HEADER+="advance	$ts	$seen	$to	$to_seen"$'\n'
    BODY=$(tail -n +2 "$tmp/parsed")$'\n\n'"$BODY"
    SHOWN=$shown
    OMITTED=$((others - shown))
    EDITED=$edited
    FOUND=1
  elif [ "$to" != "$ts" ] || [ "$to_seen" != "$seen" ]; then
    # Only this firstmate's own posts moved the cursor; nothing to deliver.
    cursor_cas "$BOARD_ISSUE" "$ts" "$seen" "$to" "$to_seen" || true
    [ "$GAPS" -eq 0 ] || { HEADER+="advance	$ts	$seen	$to	$to_seen"$'\n'; FOUND=1; }
  elif [ "$GAPS" -gt 0 ]; then
    FOUND=1
  fi
  return 0
}

# One poll in multi-issue topics mode.
poll_round_topics() {  # <tmp>
  local tmp=$1
  local full_scan=0 repair_init=0 catchup ndjson="$tmp/items.ndjson" notices=""
  local num upd title labels cur rc from_ts from_seen issue_json initialized_at
  local to to_seen others total shown edited scan_since="" scan_from scan_to lower comment_file
  local -a pages
  rm -f -- "$ndjson" "$tmp"/comments.*
  scan_to=$(now_iso)
  scan_from=$(read_marker "$SCAN") || scan_from=-
  if ! initialized_at=$(read_marker "$INITIALIZED"); then
    full_scan=1
    initialized_at=$scan_to
    if [ "$scan_from" != - ]; then initialized_at=$scan_from; fi
    if [ -e "$INITIALIZED" ] || [ -L "$INITIALIZED" ] || [ -e "$SCAN" ] || [ -L "$SCAN" ]; then
      repair_init=1
      GAPS=$((GAPS + 1))
      notices+="[the board initialization timestamp could not be recovered; activity on previously unseen topics may have been missed]"$'\n\n'
    fi
  fi
  if [ "$scan_from" = - ]; then
    full_scan=1
  fi
  lower=$initialized_at
  if [ "$full_scan" -eq 0 ]; then
    lower=$scan_from
    scan_since=$(before_second "$lower") || poll_fail unexpected-response "invalid board scan timestamp" || return 1
  fi

  fetch_watched_issues "$tmp" "$scan_since" || return 1
  if [ "$ISSUES_CAPPED" = 1 ]; then
    GAPS=$((GAPS + 1))
    notices+="[only the first $MAX_PAGES pages of open issues were read on $BOARD_REPO; some topics may have been missed]"$'\n\n'
  fi

  if [ "$full_scan" -eq 1 ]; then
    while IFS=$'\x1f' read -r num _; do
      if cur=$(cursor_get "$num"); then
        from_ts=${cur%%$'\t'*}
        if ts_before "$from_ts" "$lower"; then lower=$from_ts; fi
      fi
    done < "$tmp/issues.fields"
    scan_since=$(before_second "$lower") || poll_fail unexpected-response "invalid board comment timestamp" || return 1
    if [ "$repair_init" -eq 0 ] && [ ! -e "$INITIALIZED" ]; then
      write_private "$INITIALIZED" "$initialized_at"$'\n' \
        || poll_fail state-unwritable "cannot save the board initialization timestamp" || return 1
    fi
  fi

  fetch_comments_since "$tmp" - "$scan_since" || return 1
  split_repo_comments "$tmp" "${PAGES[@]}" \
    || poll_fail unexpected-response "the repository comments response could not be assigned to issues" || return 1
  if [ "$CAPPED" = 1 ]; then
    GAPS=$((GAPS + 1))
    notices+="[only the first $MAX_PAGES pages of changed comments were read on $BOARD_REPO; some comments may have been missed]"$'\n\n'
  fi

  for comment_file in "$tmp"/comments.*; do
    [ -f "$comment_file" ] || continue
    num=${comment_file##*.}
    if [ ! -f "$tmp/issue.$num.json" ]; then
      fetch_board_issue "$tmp" "$num" || return 1
    fi
  done

  while IFS=$'\x1f' read -r num upd title labels; do
    [ -n "$num" ] || continue
    rc=0
    cur=$(cursor_get "$num") || rc=$?
    pages=()
    if [ -f "$tmp/comments.$num" ]; then pages=("$tmp/comments.$num"); fi

    if [ "$rc" -eq 2 ]; then
      parse_comments "$upd" - 0 baseline "$num" "" "" - - "${pages[@]+"${pages[@]}"}" > "$tmp/parsed" \
        || poll_fail unexpected-response "the board baseline for #$num could not be parsed" || return 1
      IFS=$'\t' read -r _ to to_seen _ < "$tmp/parsed"
      ts_valid "$to" && seen_valid "$to_seen" \
        || poll_fail unexpected-response "the board baseline for #$num produced no usable cursor" || return 1
      cursor_cas "$num" '*' '-' "$to" "$to_seen" || true
      GAPS=$((GAPS + 1))
      notices+="### saved position unreadable (#$num)"$'\n'"The saved board position for #$num could not be read, so #$num was re-baselined. Earlier comments were not replayed; read #$num directly."$'\n\n'
      continue
    fi

    issue_json=-
    if [ "$rc" -eq 1 ]; then
      from_ts=$initialized_at
      from_seen=-
      if [ "$num" != "$BOARD_ISSUE" ]; then
        issue_json="$tmp/issue.$num.json"
      fi
    else
      IFS=$'\t' read -r from_ts from_seen <<EOF
$cur
EOF
    fi

    if ts_before "$from_ts" "$lower" && { ts_before "$scan_since" "$upd" || [ -f "$tmp/comments.$num" ]; }; then
      catchup=$(before_second "$from_ts") || poll_fail unexpected-response "invalid board cursor for #$num" || return 1
      fetch_comments_since "$tmp" "$num" "$catchup" || return 1
      pages=("${PAGES[@]}")
      if [ "$CAPPED" = 1 ]; then
        GAPS=$((GAPS + 1))
        notices+="[only the first $MAX_PAGES pages of changed comments were read on #$num; some comments may have been missed]"$'\n\n'
      fi
    elif [ "$issue_json" = - ] && [ ! -f "$tmp/comments.$num" ] && [ "$rc" -eq 0 ]; then
      continue
    fi
    parse_comments "$from_ts" "$from_seen" 0 collect "$num" "$title" "$labels" \
      "$issue_json" "$ndjson" "${pages[@]+"${pages[@]}"}" > "$tmp/parsed" \
      || poll_fail unexpected-response "the board comments response for #$num was not recognised" || return 1
    IFS=$'\t' read -r _ to to_seen others _ _ < "$tmp/parsed"
    ts_valid "$to" && seen_valid "$to_seen" \
      || poll_fail unexpected-response "the board comments for #$num produced no usable cursor" || return 1
    if [ "$rc" -eq 1 ]; then
      from_ts='*'
    fi
    if [ "$others" -gt 0 ]; then
      HEADER+="advance-issue	$num	$from_ts	$from_seen	$to	$to_seen"$'\n'
    elif [ "$to" != "$from_ts" ] || [ "$to_seen" != "$from_seen" ]; then
      cursor_cas "$num" "$from_ts" "$from_seen" "$to" "$to_seen" || true
    fi
  done < "$tmp/issues.fields"

  if [ -f "$ndjson" ]; then
    LC_ALL=C perl -e "$PL_AGGREGATE" "$MAX_MESSAGES" "$ndjson" > "$tmp/agg" \
      || poll_fail unexpected-response "could not aggregate board items" || return 1
    IFS=$'\t' read -r _ total shown edited < "$tmp/agg"
    if [ "$total" -gt 0 ]; then
      BODY=$(tail -n +2 "$tmp/agg")$'\n\n'"$notices"
      SHOWN=$shown
      OMITTED=$((total - shown))
      EDITED=$edited
      FOUND=1
    fi
  fi

  if [ "$repair_init" -eq 1 ]; then
    write_private "$INITIALIZED" "$initialized_at"$'\n' \
      || poll_fail state-unwritable "cannot repair the board initialization timestamp" || return 1
  fi
  if [ "$GAPS" -gt 0 ] && [ "$FOUND" -eq 0 ]; then
    BODY=$notices
    FOUND=1
  fi
  if [ "$FOUND" -eq 1 ]; then
    HEADER+="advance-scan	$scan_from	$scan_to"$'\n'
  else
    scan_cas "$scan_from" "$scan_to" || true
  fi
  return 0
}

# One poll. On success sets HEADER, BODY, SHOWN, OMITTED, EDITED, GAPS, FOUND.
poll_round() {  # <tmp>
  local tmp=$1
  HEADER=; BODY=; SHOWN=0; OMITTED=0; EDITED=0; GAPS=0; FOUND=0
  fm_board_load_config || poll_fail config-invalid "$BOARD_CONFIG_ERROR" || return 1
  [ "$BOARD_CONFIGURED" = 1 ] || poll_fail config-absent "config/agent-board is absent, so the board is not opted in" || return 1
  command -v gh >/dev/null 2>&1 || poll_fail gh-missing "gh is not installed or not on PATH" || return 1
  if [ "$BOARD_MODE" = single ]; then
    poll_round_single "$tmp"
  else
    poll_round_topics "$tmp"
  fi
}

cmd_source() {
  local tmp failures=0 delay step recorded extra
  fm_board_load_config || true
  ensure_watch_dir || { emit diagnostic "diagnostic=state-unwritable"$'\n'"detail=cannot create state/agent-board-watch" ""; return 0; }
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-board.XXXXXX") || return 1
  BOARD_TMP=$tmp
  trap 'rm -rf -- "$BOARD_TMP"' EXIT
  while :; do
    fm_board_load_config || BOARD_INTERVAL=$BOARD_DEFAULT_INTERVAL
    wait_for_slot
    recorded=$(recorded_diagnostic)
    if poll_round "$tmp"; then
      failures=0
      extra=
      [ -z "$recorded" ] || extra="recovered_from=$recorded"$'\n'
      if [ "$FOUND" -gt 0 ]; then
        [ "$OMITTED" -eq 0 ] || BODY+="[$OMITTED older comment(s) not shown; read them on the board]"$'\n'
        emit messages "${extra}messages=$SHOWN"$'\n'"omitted=$OMITTED"$'\n'"edited=$EDITED"$'\n'"gaps=$GAPS"$'\n'"$HEADER" "$BODY"
        return 0
      fi
      if [ -n "$recorded" ]; then
        emit recovered "$extra" "Agent board polling works again after: $recorded"$'\n'
        return 0
      fi
      continue
    fi
    if [ "$POLL_CODE" != "$recorded" ]; then
      emit diagnostic "diagnostic=$POLL_CODE"$'\n'"detail=$POLL_DETAIL"$'\n' \
        "The agent board watcher cannot poll ($POLL_CODE): $POLL_DETAIL"$'\n'"It keeps retrying quietly with backoff and reports once it recovers."$'\n'
      return 0
    fi
    # Already reported: back off quietly instead of re-announcing.
    failures=$((failures + 1))
    delay=$BOARD_INTERVAL
    step=1
    while [ "$step" -lt "$failures" ] && [ "$delay" -lt "$BACKOFF_CAP" ]; do
      delay=$((delay * 2)); step=$((step + 1))
    done
    [ "$delay" -le "$BACKOFF_CAP" ] || delay=$BACKOFF_CAP
    # wait_for_slot adds the final interval.
    pause "$((delay - BOARD_INTERVAL))"
  done
}

# --- result handling -----------------------------------------------------------

header_field() {  # <result> <key>
  LC_ALL=C awk -v p="$2=" '$0 == "" { exit } index($0, p) == 1 { n++; v = substr($0, length(p) + 1) } END { if (n != 1) exit 1; print v }' "$1"
}

cmd_classify() {
  local file=${1-} schema status
  [ -f "$file" ] && [ ! -L "$file" ] || { printf 'malformed\n'; return 0; }
  schema=$(header_field "$file" schema 2>/dev/null || true)
  status=$(header_field "$file" status 2>/dev/null || true)
  [ "$schema" = "$SCHEMA" ] || { printf 'malformed\n'; return 0; }
  case "$status" in
    messages|diagnostic|recovered) printf '%s\n' "$status" ;;
    *) printf 'malformed\n' ;;
  esac
}

cmd_autohandle() {
  local sid=${1-} seq=${2-} result=${3-} class code kind
  local f1 f2 f3 f4 f5
  [ "$sid" = "$SOURCE_ID" ] || die "not the agent-board source: $sid"
  case "$seq" in ''|*[!0-9]*) die "sequence must be a nonnegative integer" ;; esac
  class=$(cmd_classify "$result")
  [ "$class" != malformed ] || die "agent-board result is malformed"
  fm_board_load_config || true
  while IFS=$'\t' read -r kind f1 f2 f3 f4 f5 _; do
    if [ "$kind" = advance ]; then
      if ! ts_valid "$f1" || ! seen_valid "$f2" || ! ts_valid "$f3" || ! seen_valid "$f4"; then
        die "agent-board result carries an invalid advance"
      fi
      # A cursor that moved elsewhere since capture is left alone; never regress.
      cursor_cas "$BOARD_ISSUE" "$f1" "$f2" "$f3" "$f4" || true
    elif [ "$kind" = advance-issue ]; then
      if ! fm_board_issue_valid "$f1" \
        || { [ "$f2" != '*' ] && ! ts_valid "$f2"; } \
        || ! seen_valid "$f3" \
        || ! ts_valid "$f4" \
        || ! seen_valid "$f5"; then
        die "agent-board result carries an invalid advance-issue"
      fi
      cursor_cas "$f1" "$f2" "$f3" "$f4" "$f5" || true
    elif [ "$kind" = advance-scan ]; then
      if { [ "$f1" != - ] && ! ts_valid "$f1"; } || ! ts_valid "$f2"; then
        die "agent-board result carries an invalid advance-scan"
      fi
      scan_cas "$f1" "$f2" || die "could not save the board scan timestamp"
    fi
  done < <(LC_ALL=C awk '$0 == "" { exit } { print }' "$result")
  if [ "$class" = diagnostic ]; then
    code=$(header_field "$result" diagnostic) || die "diagnostic result has no code"
    case "$code" in ''|*[!a-z-]*) die "diagnostic code is invalid" ;; esac
    write_private "$DIAGNOSTIC" "$code"$'\n' || die "cannot record the reported diagnostic"
  elif [ -n "$(header_field "$result" recovered_from 2>/dev/null)" ]; then
    rm -f -- "$DIAGNOSTIC" || die "cannot clear the reported diagnostic"
  fi
  "$SCRIPT_DIR/fm-procevent.sh" handled "$SOURCE_ID" "$seq" >/dev/null || die "cannot acknowledge the agent-board result"
}

# --- lifecycle -----------------------------------------------------------------

source_argv() { SOURCE_ARGV=("$SCRIPT_DIR/fm-procevent-board.sh" source); }

cmd_config() {
  fm_board_load_config || die "$BOARD_CONFIG_ERROR"
  if [ "$BOARD_CONFIGURED" = 1 ]; then printf 'configured=yes\n'; else printf 'configured=no (config/agent-board is absent; the watcher stays unarmed)\n'; fi
  printf 'mode=%s\nrepo=%s\nissue=%s\n' "$BOARD_MODE" "$BOARD_REPO" "$BOARD_ISSUE"
  if [ -n "$BOARD_CONFIGURED_INTERVAL" ] && [ "$BOARD_CONFIGURED_INTERVAL" -lt "$BOARD_INTERVAL_FLOOR" ]; then
    printf 'interval=%s (floor applied; configured %s)\n' "$BOARD_INTERVAL" "$BOARD_CONFIGURED_INTERVAL"
  else
    printf 'interval=%s\n' "$BOARD_INTERVAL"
  fi
  printf 'account=%s\nself_tag=%s\nself_slug=%s\n' "$BOARD_ACCOUNT" "$BOARD_SELF_TAG" "$BOARD_SELF_SLUG"
}

cmd_arm() {
  fm_board_load_config || die "$BOARD_CONFIG_ERROR"
  [ "$BOARD_CONFIGURED" = 1 ] || die "config/agent-board is absent; create it to opt in to the board watch"
  source_argv
  "$SCRIPT_DIR/fm-procevent.sh" register "$ADAPTER" "$SOURCE_ID" -- "${SOURCE_ARGV[@]}" >/dev/null || exit 1
  if [ "$BOARD_MODE" = single ]; then
    printf 'armed: %s board=%s#%s interval=%s\n' "$SOURCE_ID" "$BOARD_REPO" "$BOARD_ISSUE" "$BOARD_INTERVAL"
  else
    printf 'armed: %s board=%s mode=%s index=#%s interval=%s\n' \
      "$SOURCE_ID" "$BOARD_REPO" "$BOARD_MODE" "$BOARD_ISSUE" "$BOARD_INTERVAL"
  fi
}

cmd_ensure() {
  fm_board_load_config || die "$BOARD_CONFIG_ERROR"
  [ "$BOARD_CONFIGURED" = 1 ] || return 0
  source_argv
  fm_procevent_registration_matches_locked "$STATE" "$ADAPTER" "$SOURCE_ID" "${SOURCE_ARGV[@]}" && return 0
  cmd_arm
}

cmd_retire() {
  "$SCRIPT_DIR/fm-procevent.sh" retire "$SOURCE_ID"
}

case "${1-}" in
  arm)        shift; [ "$#" -eq 0 ] || usage; cmd_arm ;;
  ensure)     shift; [ "$#" -eq 0 ] || usage; cmd_ensure ;;
  retire)     shift; [ "$#" -eq 0 ] || usage; cmd_retire ;;
  classify)   shift; [ "$#" -eq 1 ] || usage; cmd_classify "$1" ;;
  config)     shift; [ "$#" -eq 0 ] || usage; cmd_config ;;
  source-id)  shift; [ "$#" -eq 0 ] || usage; printf '%s\n' "$SOURCE_ID" ;;
  source)     shift; [ "$#" -eq 0 ] || usage; cmd_source ;;
  autohandle) shift; [ "$#" -eq 3 ] || usage; cmd_autohandle "$@" ;;
  terminal)   shift; [ "$#" -eq 1 ] || usage; exit 1 ;;
  ''|-h|--help|help) usage ;;
  *) die "unknown command: $1" ;;
esac
