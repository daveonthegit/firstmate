#!/usr/bin/env bash
# Behavior tests for the agent board watcher (bin/fm-procevent-board.sh) and the
# board posting helper (bin/fm-board-post.sh).
#
# Every scenario runs the scripts through their public commands and the generic
# process-event runner against a FAKE gh on PATH that serves issues and comments
# with GitHub's `since`, label, and page semantics and records every call with
# the token it carried. The real gh is never invoked. The suite proves: the
# config file is the opt-in and its defaults, mode selection, overrides, floor,
# and refusals hold; single-issue fallback works for configured repos/issues;
# multi-issue topics mode watches open non-PR issues (optionally label-filtered)
# plus the legacy index issue with per-issue cursors, baselines without replay,
# migrates legacy cursors, surfaces newly opened topic issues, parses structured
# headers while keeping legacy plain comments readable, skips idle per-issue
# fetches, deduplicates same-second comments, marks edits, survives deletions,
# bounds results, re-baselines unreadable cursors, diagnoses API/account errors
# with quiet backoff and one recovery notice; and the posting helper comments on
# index or topic issues (with optional structured headers), opens labeled topic
# issues, moves state:* labels cleanly, and refuses bad input.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP_ROOT=$(fm_test_tmproot fm-procevent-board-tests)
export FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims"
export FM_BOARD_TEST_SLEEP=0.2
BASE_PATH="/usr/bin:/bin:/usr/sbin:/sbin"

HOMES=()
board_teardown() {
  local home
  for home in ${HOMES[@]+"${HOMES[@]}"}; do
    FM_HOME="$home" "$ROOT/bin/fm-procevent.sh" sweep-home >/dev/null 2>&1 || true
  done
  fm_test_cleanup
}
trap board_teardown EXIT

# The fake gh: two logged-in accounts with per-account tokens, multi-issue and
# single-issue fixtures, GitHub's inclusive `since` and `labels` filters,
# 100-per-page paging, and POST/PATCH recording.
FAKEBIN="$TMP_ROOT/fakebin"
mkdir -p "$FAKEBIN"
cat > "$FAKEBIN/gh" <<'PERL'
#!/usr/bin/perl
use strict; use warnings; use JSON::PP;
my $dir = $ENV{FAKE_GH_DIR} or die "FAKE_GH_DIR unset\n";
sub slurp { my $f = shift; open my $h, "<", $f or return undef; local $/; my $s = <$h>; close $h; $s }
sub flag { -e "$dir/$_[0]" }
sub urldec { my $s = shift // ""; $s =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge; $s }
my @argv = @ARGV;
if ($argv[0] eq "auth" && $argv[1] eq "status") {
  print "github.com\n  Logged in to github.com account davidx-secco (keyring)\n  Logged in to github.com account other-acct (keyring)\n";
  exit 0;
}
if ($argv[0] eq "auth" && $argv[1] eq "token") {
  my ($user) = map { $argv[$_ + 1] } grep { $argv[$_] eq "--user" } 0 .. $#argv;
  exit 1 unless defined $user && ($user eq "davidx-secco" || $user eq "other-acct");
  print "gho_token_for_$user\n"; exit 0;
}
die "unsupported fake gh call: @argv\n" unless $argv[0] eq "api";
my ($method, $path, $input) = ("GET");
for (my $i = 1; $i < @argv; $i++) {
  if ($argv[$i] eq "-X") { $method = $argv[++$i] }
  elsif ($argv[$i] eq "--input") { $input = $argv[++$i] }
  elsif ($argv[$i] =~ /^-/) { die "unsupported fake gh flag $argv[$i]\n" }
  else { $path = $argv[$i] }
}
open my $log, ">>", "$dir/calls.log"; print $log "$method $path token=" . ($ENV{GH_TOKEN} // "none") . "\n"; close $log;
if (flag("api.fail")) { print STDERR slurp("$dir/api.fail"); exit 1 }
my $board = slurp("$dir/board") // "BG-Media-LLC/agent-board/1"; chomp $board;
my ($repo, $def_issue) = $board =~ m{^(.+)/(\d+)$};

sub load_issue_obj {
  my ($num) = @_;
  if (-f "$dir/issue.$num.json") {
    return decode_json(slurp("$dir/issue.$num.json"));
  }
  if (-f "$dir/issues.json") {
    my $list = decode_json(slurp("$dir/issues.json"));
    for my $it (@$list) {
      return $it if defined $it->{number} && $it->{number} == $num;
    }
  }
  if ($num == $def_issue && -f "$dir/issue.json") {
    return decode_json(slurp("$dir/issue.json"));
  }
  return undef;
}

if ($method eq "POST") {
  if ($path =~ m{^repos/\Q$repo\E/issues/(\d+)/comments$}) {
    my $num = $1;
    my $doc = decode_json(slurp($input));
    open my $p, ">>", "$dir/posts.log"; print $p "$num\t" . JSON::PP->new->utf8->canonical->encode($doc) . "\n"; close $p;
    print encode_json({ id => 999, html_url => "https://github.com/$repo/issues/$num#issuecomment-999" }); exit 0;
  }
  if ($path eq "repos/$repo/issues") {
    my $doc = decode_json(slurp($input));
    open my $p, ">>", "$dir/issues-created.log"; print $p JSON::PP->new->utf8->canonical->encode($doc), "\n"; close $p;
    print encode_json({ number => 99, html_url => "https://github.com/$repo/issues/99" }); exit 0;
  }
  print STDERR "gh: Not Found (HTTP 404)\n"; exit 1;
}

if ($method eq "PATCH") {
  if ($path =~ m{^repos/\Q$repo\E/issues/(\d+)$}) {
    my $num = $1;
    my $doc = decode_json(slurp($input));
    open my $p, ">>", "$dir/patches.log"; print $p "$num\t" . JSON::PP->new->utf8->canonical->encode($doc) . "\n"; close $p;
    print encode_json({ number => $num + 0, html_url => "https://github.com/$repo/issues/$num" }); exit 0;
  }
  print STDERR "gh: Not Found (HTTP 404)\n"; exit 1;
}

# GET repos/$repo/issues?state=open...
if ($path =~ m{^repos/\Q$repo\E/issues\?(.*)$}) {
  my %q;
  for my $pair (split /&/, $1) {
    my ($k, $v) = split /=/, $pair, 2;
    $q{$k} = urldec($v // "");
  }
  my $per  = $q{per_page} // 100;
  my $page = $q{page} // 1;
  my $all  = decode_json(slurp("$dir/issues.json") // "[]");
  my @m = @$all;
  if (($q{state} // "open") eq "open") {
    @m = grep { ($_->{state} // "open") eq "open" } @m;
  }
  if (defined $q{labels} && $q{labels} ne "") {
    my $want = $q{labels};
    @m = grep {
      my $ls = $_->{labels} // [];
      scalar(grep { (ref $_ eq "HASH" ? $_->{name} : $_) eq $want } @$ls) > 0;
    } @m;
  }
  my @p = grep { defined } @m[($page - 1) * $per .. $page * $per - 1];
  print encode_json(\@p); exit 0;
}

if ($path =~ m{^repos/\Q$repo\E/issues/(\d+)$}) {
  my $num = $1;
  my $iss = load_issue_obj($num);
  if (defined $iss) { print encode_json($iss); exit 0 }
  print STDERR "gh: Not Found (HTTP 404)\n"; exit 1;
}

if ($path =~ m{^repos/\Q$repo\E/issues/(\d+)/comments\?since=([^&]+)&per_page=(\d+)&page=(\d+)$}) {
  my ($num, $since, $per, $page) = ($1, $2, $3, $4);
  my $cfile = -f "$dir/comments.$num.json" ? "$dir/comments.$num.json"
            : ($num == $def_issue && -f "$dir/comments.json" ? "$dir/comments.json" : undef);
  my $all = defined $cfile ? decode_json(slurp($cfile)) : [];
  my @m = grep { $_->{updated_at} ge $since } @$all;
  my @p = grep { defined } @m[($page - 1) * $per .. $page * $per - 1];
  print encode_json(\@p); exit 0;
}

print STDERR "gh: Not Found (HTTP 404)\n"; exit 1;
PERL
chmod +x "$FAKEBIN/gh"

# comment <id> <login> <created> <updated> <body> [issue-num]
comment() {
  local inum=${6:-1}
  perl -MJSON::PP -e 'print JSON::PP->new->canonical->encode({ id => $ARGV[0] + 0, user => { login => $ARGV[1] }, created_at => $ARGV[2], updated_at => $ARGV[3], html_url => "https://github.com/BG-Media-LLC/agent-board/issues/$ARGV[5]#issuecomment-$ARGV[0]", body => $ARGV[4] })' "$1" "$2" "$3" "$4" "$5" "$inum"
}

# issue_obj <num> <title> <login> <created> <updated> <comments> <body> <csv-labels> [state]
issue_obj() {
  local st=${9:-open}
  perl -MJSON::PP -e '
    my ($num, $title, $login, $created, $updated, $cnt, $body, $lcsv, $st) = @ARGV;
    my @lbls = map { { name => $_ } } grep { $_ ne "" } split /,/, $lcsv;
    print JSON::PP->new->canonical->encode({
      number     => $num + 0,
      title      => $title,
      state      => $st,
      user       => { login => $login },
      created_at => $created,
      updated_at => $updated,
      comments   => $cnt + 0,
      labels     => \@lbls,
      html_url   => "https://github.com/BG-Media-LLC/agent-board/issues/$num",
      body       => $body,
    });
  ' "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$st"
}

# pr_obj <num> <title> <login> <created> <updated>
pr_obj() {
  perl -MJSON::PP -e '
    my ($num, $title, $login, $created, $updated) = @ARGV;
    print JSON::PP->new->canonical->encode({
      number       => $num + 0,
      title        => $title,
      state        => "open",
      user         => { login => $login },
      created_at   => $created,
      updated_at   => $updated,
      comments     => 0,
      labels       => [],
      pull_request => { url => "https://api.github.com/repos/BG-Media-LLC/agent-board/pulls/$num" },
      html_url     => "https://github.com/BG-Media-LLC/agent-board/pull/$num",
      body         => "PR body",
    });
  ' "$@"
}

new_home() {  # <name> -> sets H and D; default single-issue fixture with mode=single
  H="$TMP_ROOT/$1"
  D="$H/fake"
  mkdir -p "$H/state" "$H/config" "$D"
  : > "$D/calls.log"
  printf '{"number":1,"updated_at":"2026-11-01T10:00:00Z"}\n' > "$D/issue.json"
  printf '[%s]\n' "$(comment 100 itamarseg 2026-11-01T10:00:00Z 2026-11-01T10:00:00Z '[Front Desk] OLD-HISTORY')" > "$D/comments.json"
  printf 'mode=single\n' > "$H/config/agent-board"
  HOMES+=("$H")
}

new_topics_home() {  # <name> -> sets H and D; default topics mode (empty config)
  H="$TMP_ROOT/$1"
  D="$H/fake"
  mkdir -p "$H/state" "$H/config" "$D"
  : > "$D/calls.log"
  printf '# opt in (topics mode)\n' > "$H/config/agent-board"
  HOMES+=("$H")
}

set_comments() { local IFS=,; printf '[%s]\n' "$*" > "$D/comments.json"; }
set_issue_comments() { local n=$1; shift; local IFS=,; printf '[%s]\n' "$*" > "$D/comments.$n.json"; }
set_issues() { local IFS=,; printf '[%s]\n' "$*" > "$D/issues.json"; }

bd() { FM_HOME="$H" FAKE_GH_DIR="$D" PATH="$FAKEBIN:$BASE_PATH" "$ROOT/bin/fm-procevent-board.sh" "$@"; }
post() { FM_HOME="$H" FAKE_GH_DIR="$D" PATH="$FAKEBIN:$BASE_PATH" "$ROOT/bin/fm-board-post.sh" "$@"; }
pe() { FM_HOME="$H" FAKE_GH_DIR="$D" PATH="$FAKEBIN:$BASE_PATH" "$ROOT/bin/fm-procevent.sh" "$@"; }

RUNNER_PID=
start_runner() {
  FM_HOME="$H" FAKE_GH_DIR="$D" PATH="$FAKEBIN:$BASE_PATH" \
    "$ROOT/bin/fm-procevent.sh" start agent-board > "$H/runner.out" 2>&1 &
  RUNNER_PID=$!
}
wait_runner() {
  for _ in $(seq 1 150); do
    kill -0 "$RUNNER_PID" 2>/dev/null || { wait "$RUNNER_PID" 2>/dev/null; return 0; }
    sleep 0.1
  done
  return 1
}
stop_runner() { pe retire agent-board >/dev/null 2>&1 || true; wait "$RUNNER_PID" 2>/dev/null || true; }

results() {
  local f seq
  for f in "$H/state/procevent-inbox"/agent-board.*.result; do
    [ -e "$f" ] || continue
    seq=${f%.result}; seq=${seq##*.}
    printf '%s\t%s\n' "$seq" "$f"
  done | sort -n | cut -f2-
}
result_count() { results | grep -c . || true; }
last_result() { results | tail -1; }
cursor() { head -1 "$H/state/agent-board-watch/cursor" 2>/dev/null; }
issue_cursor() { head -1 "$H/state/agent-board-watch/cursors/$1" 2>/dev/null; }
wait_cursor() {  # <ts> <seen>
  for _ in $(seq 1 150); do
    [ "$(cursor)" = "$1"$'\t'"$2" ] && return 0
    sleep 0.1
  done
  return 1
}
wait_issue_cursor_prefix() {  # <issue> <ts> <seen>
  local cur
  for _ in $(seq 1 150); do
    cur=$(issue_cursor "$1")
    case "$cur" in "$2"$'\t'"$3"*) return 0 ;; esac
    sleep 0.1
  done
  return 1
}
wait_initialized() {
  for _ in $(seq 1 150); do
    [ -f "$H/state/agent-board-watch/initialized" ] && return 0
    sleep 0.1
  done
  return 1
}
comment_polls() { grep -c '^GET repos/BG-Media-LLC/agent-board/issues/1/comments' "$D/calls.log" || true; }
issue_list_polls() { grep -c '^GET repos/BG-Media-LLC/agent-board/issues?' "$D/calls.log" || true; }
wait_polls() {  # <at-least>
  for _ in $(seq 1 150); do
    [ "$(comment_polls)" -ge "$1" ] && return 0
    sleep 0.1
  done
  return 1
}
wait_issue_list_polls() {  # <at-least>
  for _ in $(seq 1 150); do
    [ "$(issue_list_polls)" -ge "$1" ] && return 0
    sleep 0.1
  done
  return 1
}

# --- configuration: opt-in, defaults, modes, overrides, floor, refusals ------
new_home cfg
rm -f "$H/config/agent-board"
out=$(bd config)
assert_contains "$out" "configured=no" "with no config/agent-board the board is not opted in"
if bd arm >/dev/null 2>"$TMP_ROOT/cfg.err"; then fail "arm must refuse without config/agent-board"; fi
assert_grep "config/agent-board is absent" "$TMP_ROOT/cfg.err" "the arm refusal names the missing opt-in"
out=$(bd ensure)
[ -z "$out" ] || fail "ensure is silent on an unconfigured home: $out"
assert_absent "$H/state/procevent/agent-board.source" "ensure never arms an unconfigured home"
printf '# opt in\n' > "$H/config/agent-board"
out=$(bd config)
assert_contains "$out" "mode=topics" "default mode is topics"
assert_contains "$out" "repo=BG-Media-LLC/agent-board" "the default board repository"
assert_contains "$out" "issue=1" "the default index issue"
assert_contains "$out" "label=(all open issues)" "default watches all open issues"
assert_contains "$out" "interval=120" "the default interval is two minutes"
assert_contains "$out" "account=davidx-secco" "the default account"
assert_contains "$out" "self_tag=[David's Firstmate]" "the default self tag"
assert_contains "$out" "self_slug=david-firstmate" "the default derived poster slug"
printf 'interval=30\naccount=other-acct\nlabel=board\nslug=ops-mate\n' > "$H/config/agent-board"
out=$(bd config)
assert_contains "$out" "mode=topics" "label keeps topics mode"
assert_contains "$out" "label=board" "label filter is configurable"
assert_contains "$out" "slug=ops-mate" "slug is configurable"
assert_contains "$out" "interval=60 (floor applied; configured 30)" "an interval below the floor is raised to 60"
assert_contains "$out" "account=other-acct" "account is configurable"
printf 'repo=Shuk-Labs-LLC/agent-board\n' > "$H/config/agent-board"
out=$(bd config)
assert_contains "$out" "repo=Shuk-Labs-LLC/agent-board" "repo is configurable"
assert_contains "$out" "mode=topics" "repo alone uses topics mode"
assert_contains "$out" "issue=1" "repo alone leaves the default issue"
printf 'issue=042\n' > "$H/config/agent-board"
out=$(bd config)
assert_contains "$out" "issue=42" "issue is configurable and normalized"
assert_contains "$out" "mode=single (inferred from issue=42" "setting issue alone infers single-issue fallback"
printf 'mode=topics\nissue=042\n' > "$H/config/agent-board"
out=$(bd config)
assert_contains "$out" "mode=topics" "explicit mode=topics overrides single inference"
assert_contains "$out" "issue=42" "topics mode keeps custom index issue"
printf 'tag=[Shuk Labs Firstmate]\n' > "$H/config/agent-board"
out=$(bd config)
assert_contains "$out" "self_tag=[Shuk Labs Firstmate]" "tag is configurable"
assert_contains "$out" "self_slug=shuk-labs-firstmate" "slug derives from configured tag"
for bad in 'interval=soon' 'repo=acme' 'repo=acme/' 'repo=/board' 'repo=acme/board/x' 'repo=-acme/board' 'repo=acme/..' 'repo=' \
    'issue=0' 'issue=00' 'issue=-1' 'issue=1x' 'issue=' 'issue=1234567890' \
    'mode=multi' 'mode=' \
    'label=' 'label= ' 'label= board' 'label=board ' 'label=a,b' \
    'slug=' 'slug=Upper' 'slug=-bad' 'slug=a_b' \
    'tag=' 'tag= ' 'tag= [Ops Bot]' 'tag=[Ops Bot] ' \
    'account=-x' 'self_tag=[Ops Bot]' 'colour=blue' 'novalue'; do
  printf '%s\n' "$bad" > "$H/config/agent-board"
  if bd config >/dev/null 2>&1; then fail "an invalid config line must be refused: $bad"; fi
  if bd arm >/dev/null 2>&1; then fail "arm must refuse an invalid config: $bad"; fi
  if printf 'hi\n' | post - >/dev/null 2>&1; then fail "posting must refuse an invalid config: $bad"; fi
done
printf 'mode=single\nlabel=board\n' > "$H/config/agent-board"
if bd config >/dev/null 2>&1; then fail "label with mode=single must be refused"; fi
pass "config/agent-board is the opt-in, with defaults, modes, overrides, floor, and refusals"

# --- ensure: arms a configured home once, idempotently -----------------------
new_topics_home ensure
out=$(bd ensure)
assert_contains "$out" "armed: agent-board board=BG-Media-LLC/agent-board mode=topics index=#1 interval=120" "ensure arms a configured topics home"
assert_present "$H/state/procevent/agent-board.source" "ensure registers the source"
assert_grep "adapter=board" "$H/state/procevent/agent-board.source" "the source is registered under the board adapter"
before=$(cat "$H/state/procevent/agent-board.source")
out=$(bd ensure)
[ -z "$out" ] || fail "a second ensure is silent: $out"
[ "$(cat "$H/state/procevent/agent-board.source")" = "$before" ] || fail "a second ensure leaves the registration alone"
bd retire >/dev/null
pass "ensure arms only a configured home and is idempotent"

# --- single-issue fallback: configured repo, issue, and tag ------------------
new_home custom
printf 'repo=Shuk-Labs-LLC/agent-board\nissue=3\ntag=[Shuk Mate]\naccount=other-acct\n' > "$H/config/agent-board"
printf 'Shuk-Labs-LLC/agent-board/3\n' > "$D/board"
out=$(bd arm)
assert_contains "$out" "board=Shuk-Labs-LLC/agent-board#3" "single-issue fallback arm names the configured board#issue"
start_runner
wait_cursor 2026-11-01T10:00:00Z 100 || fail "the configured board is baselined: $(cursor)"
set_comments "$(comment 100 itamarseg 2026-11-01T10:00:00Z 2026-11-01T10:00:00Z '[Front Desk] OLD-HISTORY' 3)" \
  "$(comment 101 other-acct 2026-11-01T10:05:00Z 2026-11-01T10:05:00Z '[Shuk Mate] CUSTOM-OWN' 3)"
wait_cursor 2026-11-01T10:05:00Z 101 || fail "a post with the configured tag advances the cursor silently"
[ "$(result_count)" -eq 0 ] || fail "a post with the configured tag produces no result"
set_comments "$(comment 101 other-acct 2026-11-01T10:05:00Z 2026-11-01T10:05:00Z '[Shuk Mate] CUSTOM-OWN' 3)" \
  "$(comment 102 davidx-secco 2026-11-01T10:07:00Z 2026-11-01T10:07:00Z "[David's Firstmate] DEFAULT-TAG-ELSEWHERE" 3)"
wait_runner || fail "a post with another tag completes the source"
R=$(last_result)
assert_grep "board=Shuk-Labs-LLC/agent-board#3" "$R" "the result names the configured board"
assert_grep "mode=single" "$R" "the result names single mode"
assert_grep "DEFAULT-TAG-ELSEWHERE" "$R" "the default tag is surfaced when it is not this home's tag"
assert_no_grep "CUSTOM-OWN" "$R" "this home's configured-tag post is never surfaced"
url=$(printf 'hello board\n' | post -) || fail "posting to the configured board succeeds"
[ "$url" = "https://github.com/Shuk-Labs-LLC/agent-board/issues/3#issuecomment-999" ] || fail "the post lands on the configured board: $url"
[ "$(cat "$D/posts.log")" = $'3\t{"body":"[Shuk Mate] hello board"}' ] || fail "the post carries the configured tag: $(cat "$D/posts.log")"
if grep -v -E '^(GET|POST) repos/Shuk-Labs-LLC/agent-board/issues/3(/comments(\?since=[0-9TZ:-]+&per_page=100&page=[0-9]+)?)? token=gho_token_for_other-acct$' "$D/calls.log" | grep -q .; then
  fail "a call reached another board or account: $(cat "$D/calls.log")"
fi
bd retire >/dev/null
pass "single-issue fallback config drives both the watcher and the posting helper"

# --- single-issue: baseline, self posts, then a post by someone else ---------
new_home msg
bd arm >/dev/null
start_runner
wait_cursor 2026-11-01T10:00:00Z 100 || fail "the board is baselined at its current state: $(cursor)"
wait_polls 3 || fail "an idle board keeps being polled"
[ "$(result_count)" -eq 0 ] || fail "an idle board produces no result"
kill -0 "$RUNNER_PID" 2>/dev/null || fail "the source keeps polling while nothing is new"
set_comments "$(comment 100 itamarseg 2026-11-01T10:00:00Z 2026-11-01T10:00:00Z '[Front Desk] OLD-HISTORY')" \
  "$(comment 101 davidx-secco 2026-11-01T10:05:00Z 2026-11-01T10:05:00Z "  [David's Firstmate] OWN-POST")"
wait_cursor 2026-11-01T10:05:00Z 101 || fail "this firstmate's own post advances the cursor"
[ "$(result_count)" -eq 0 ] || fail "this firstmate's own post produces no result"
kill -0 "$RUNNER_PID" 2>/dev/null || fail "the source keeps polling after its own post"
set_comments "$(comment 100 itamarseg 2026-11-01T10:00:00Z 2026-11-01T10:00:00Z '[Front Desk] OLD-HISTORY')" \
  "$(comment 101 davidx-secco 2026-11-01T10:05:00Z 2026-11-01T10:05:00Z "[David's Firstmate] OWN-POST")" \
  "$(comment 102 reagan-bot 2026-11-01T10:09:00Z 2026-11-01T10:09:00Z $'[Reagan Pages] please review PR 16\nsecond line')"
wait_runner || fail "the source completes once someone else posts"
R=$(last_result)
[ "$(result_count)" -eq 1 ] || fail "one new comment produces exactly one result"
[ "$(bd classify "$R")" = messages ] || fail "the result classifies as messages"
assert_grep "messages=1" "$R" "the result counts the shown comment"
assert_grep "board=BG-Media-LLC/agent-board#1" "$R" "the result names the board"
assert_grep "### [Reagan Pages] - @reagan-bot - 2026-11-01T10:09:00Z" "$R" "the result carries the poster tag, author, and timestamp"
assert_grep "issue: #1" "$R" "the result names the issue number"
assert_grep "https://github.com/BG-Media-LLC/agent-board/issues/1#issuecomment-102" "$R" "the result carries the comment URL"
assert_grep "please review PR 16" "$R" "the result carries the comment text"
assert_grep "second line" "$R" "multi-line text is kept"
assert_no_grep "OLD-HISTORY" "$R" "history before the baseline is never replayed"
assert_no_grep "OWN-POST" "$R" "this firstmate's own post is never surfaced"
[ "$(cursor)" = $'2026-11-01T10:09:00Z\t102' ] || fail "autohandle commits the new cursor: $(cursor)"
assert_present "$H/state/procevent-inbox/agent-board.$(basename "$R" | cut -d. -f2).handled" "autohandle acknowledges the result"
assert_grep "procevent:agent-board:" "$H/state/.wake-queue" "the result is announced on the durable wake queue"
if grep -v -E '^GET repos/BG-Media-LLC/agent-board/issues/1(/comments\?since=[0-9TZ:-]+&per_page=100&page=[0-9]+)? token=gho_token_for_davidx-secco$' "$D/calls.log" | grep -q .; then
  fail "the watcher made a call outside the read-only set or as another account: $(cat "$D/calls.log")"
fi
pass "single-issue: a post by someone else produces one acknowledged result; own posts and history stay silent"

# --- same-second dedup, edits, deletions -------------------------------------
: > "$D/calls.log"
start_runner
wait_polls 2 || fail "the restarted source polls"
[ "$(result_count)" -eq 1 ] || fail "a restart does not redeliver an acknowledged comment"
assert_grep "since=2026-11-01T10:09:00Z" "$D/calls.log" "the restarted source continues from the committed cursor"
set_comments "$(comment 102 reagan-bot 2026-11-01T10:09:00Z 2026-11-01T10:09:00Z '[Reagan Pages] please review PR 16')" \
  "$(comment 103 itamarseg 2026-11-01T10:09:00Z 2026-11-01T10:09:00Z '[Front Desk] SAME-SECOND')"
wait_runner || fail "a same-second comment completes the source"
R=$(last_result)
assert_grep "SAME-SECOND" "$R" "a new comment in the cursor's own second is delivered"
assert_grep "edited=0" "$R" "an unchanged same-second comment is not counted as edited"
assert_no_grep "(edited " "$R" "an unchanged same-second comment is not labeled edited"
assert_no_grep "please review PR 16" "$R" "an already-seen comment in that second is not repeated"
[ "$(cursor)" = $'2026-11-01T10:09:00Z\t102,103' ] || fail "both same-second ids are remembered: $(cursor)"
start_runner
wait_polls 2 || fail "the source polls after the same-second round"
set_comments "$(comment 102 reagan-bot 2026-11-01T10:09:00Z 2026-11-01T10:20:00Z '[Reagan Pages] EDITED-TEXT')" \
  "$(comment 103 itamarseg 2026-11-01T10:09:00Z 2026-11-01T10:09:00Z '[Front Desk] SAME-SECOND')"
wait_runner || fail "an edit completes the source"
R=$(last_result)
assert_grep "EDITED-TEXT" "$R" "an edited comment is delivered again"
assert_grep "(edited 2026-11-01T10:20:00Z)" "$R" "the edit is marked"
assert_grep "edited=1" "$R" "the header counts the edit"
start_runner
wait_polls 2 || fail "the source polls after the edit round"
set_comments "$(comment 110 itamarseg 2026-11-01T11:00:00Z 2026-11-01T11:00:00Z '[Front Desk] AFTER-DELETE')"
wait_runner || fail "a comment after deletions completes the source"
R=$(last_result)
[ "$(bd classify "$R")" = messages ] || fail "deletions do not break polling"
assert_grep "AFTER-DELETE" "$R" "the next comment after deletions is delivered"
assert_no_grep "EDITED-TEXT" "$R" "deleted comments are not resurfaced"
pass "same-second comments are deduplicated, edits resurface marked, and deletions never break the cursor"

# --- bounded results ---------------------------------------------------------
new_home bound
bd arm >/dev/null
FM_BOARD_MAX_MESSAGES=2 FM_BOARD_MAX_MESSAGE_BYTES=300 start_runner
wait_cursor 2026-11-01T10:00:00Z 100 || fail "baseline"
long=$(printf 'L%.0s' $(seq 1 900))
set_comments "$(comment 201 a 2026-11-01T12:00:01Z 2026-11-01T12:00:01Z '[A] FIRST')" \
  "$(comment 202 b 2026-11-01T12:00:02Z 2026-11-01T12:00:02Z '[B] SECOND')" \
  "$(comment 203 c 2026-11-01T12:00:03Z 2026-11-01T12:00:03Z "[C] $long")"
wait_runner || fail "the bounded source completes"
R=$(last_result)
assert_grep "messages=2" "$R" "at most the configured number of comments is shown"
assert_grep "omitted=1" "$R" "omitted comments are counted"
assert_no_grep "FIRST" "$R" "the oldest comments are the ones omitted"
assert_grep "SECOND" "$R" "the newer comments are kept"
assert_grep "truncated; 904 bytes in full" "$R" "an oversized comment is truncated"
[ "$(wc -c < "$R")" -lt 2000 ] || fail "the bounded result stays small"
[ "$(cursor)" = $'2026-11-01T12:00:03Z\t203' ] || fail "the cursor advances past omitted comments"
pass "results are bounded in count and per-comment size"

# --- unreadable cursor: re-baseline and report once --------------------------
new_home gap
mkdir -p "$H/state/agent-board-watch"
printf 'garbage\n' > "$H/state/agent-board-watch/cursor"
bd arm >/dev/null
start_runner
wait_runner || fail "an unreadable cursor completes the source"
R=$(last_result)
[ "$(bd classify "$R")" = messages ] || fail "a re-baseline is reported"
assert_grep "gaps=1" "$R" "the result counts the gap"
assert_grep "re-baselined" "$R" "the result says the board was re-baselined"
assert_no_grep "OLD-HISTORY" "$R" "a re-baseline never replays history"
[ "$(cursor)" = $'2026-11-01T10:00:00Z\t100' ] || fail "the cursor is rebased: $(cursor)"
pass "an unreadable cursor is re-baselined without replay and reported once"

# --- API failure: one diagnostic, quiet backoff, one recovery ----------------
new_home diag
bd arm >/dev/null
start_runner
wait_cursor 2026-11-01T10:00:00Z 100 || fail "baseline"
printf 'gh: Not Found (HTTP 404) Authorization: token gho_SECRETSECRETSECRET\n' > "$D/api.fail"
wait_runner || fail "an API failure completes the source with a diagnostic"
R=$(last_result)
[ "$(bd classify "$R")" = diagnostic ] || fail "an API failure classifies as diagnostic"
assert_grep "diagnostic=not-found" "$R" "a 404 is reported as not-found"
assert_no_grep "gho_SECRET" "$R" "a credential never reaches the result"
assert_grep "not-found" "$H/state/agent-board-watch/diagnostic" "autohandle records the reported diagnostic"
: > "$D/calls.log"
start_runner
for _ in $(seq 1 30); do sleep 0.1; done
[ "$(result_count)" -eq 1 ] || fail "a repeating failure is not re-announced"
kill -0 "$RUNNER_PID" 2>/dev/null || fail "the source keeps retrying quietly"
calls=$(grep -c . "$D/calls.log" || true)
[ "$calls" -le 8 ] || fail "retries back off rather than looping tightly: $calls calls in 3s"
[ "$calls" -ge 1 ] || fail "the source keeps retrying"
rm -f "$D/api.fail"
wait_runner || fail "recovery completes the source"
R=$(last_result)
[ "$(bd classify "$R")" = recovered ] || fail "recovery is reported once"
assert_grep "recovered_from=not-found" "$R" "the recovery names what cleared"
assert_absent "$H/state/agent-board-watch/diagnostic" "autohandle clears the recorded diagnostic"
start_runner
wait_polls 2 || fail "the source polls after recovery"
[ "$(result_count)" -eq 2 ] || fail "a healthy board after recovery stays silent"
stop_runner
pass "an API failure is one redacted diagnostic, retried quietly with backoff, then one recovery"

# --- unavailable account -----------------------------------------------------
new_home acct
printf 'account=nobody-here\n' > "$H/config/agent-board"
bd arm >/dev/null
start_runner
wait_runner || fail "an unavailable account completes the source"
R=$(last_result)
assert_grep "diagnostic=account-unavailable" "$R" "an account that is not logged in is diagnosed"
if grep -q 'token=' "$D/calls.log"; then fail "no API call is made without the configured account"; fi
pass "an unavailable account is diagnosed and no call falls back to another account"

# --- topics mode: multi-issue cursors, PR skip, idle skip, structured headers -
new_topics_home topics
set_issues \
  "$(issue_obj 1 'Message Board' davidx-secco 2026-11-01T09:00:00Z 2026-11-01T10:00:00Z 1 'Index body' 'board')" \
  "$(issue_obj 4 'hoshi-app: push retries' bg-itamar 2026-11-01T09:30:00Z 2026-11-01T10:05:00Z 1 "[Itamar's Claude] kind=request to=david-firstmate ref=#40"$'\n''Old topic body' 'state:open,from:itamar-claude,project:hoshi-app')" \
  "$(pr_obj 9 'PR that must be ignored' bg-itamar 2026-11-01T09:45:00Z 2026-11-01T10:06:00Z)"
set_issue_comments 1 "$(comment 100 bg-itamar 2026-11-01T10:00:00Z 2026-11-01T10:00:00Z "[Itamar's Claude] OLD-INDEX-HISTORY" 1)"
set_issue_comments 4 "$(comment 400 bg-itamar 2026-11-01T10:05:00Z 2026-11-01T10:05:00Z "[Itamar's Claude] kind=update to=all ref=#40"$'\n'"OLD-TOPIC-HISTORY" 4)"
bd arm >/dev/null
start_runner
wait_initialized || fail "topics mode baselines open issues"
wait_issue_cursor_prefix 1 2026-11-01T10:00:00Z 100 || fail "issue #1 baselined: $(issue_cursor 1)"
wait_issue_cursor_prefix 4 2026-11-01T10:05:00Z 400 || fail "issue #4 baselined: $(issue_cursor 4)"
assert_absent "$H/state/agent-board-watch/cursors/9" "pull requests are ignored and never get cursors"
[ "$(result_count)" -eq 0 ] || fail "initial topics baseline replays no history"

# Idle polls skip per-issue /comments fetches when updated_at and count match.
: > "$D/calls.log"
wait_issue_list_polls 3 || fail "topics mode keeps polling open issues"
if grep -q '/comments' "$D/calls.log"; then
  fail "idle issues must not incur per-issue comment fetches: $(cat "$D/calls.log")"
fi

# New comments arrive on BOTH #1 (legacy plain) and #4 (structured header),
# plus a self-authored comment on #4 and a self-opened topic #6 (stay silent),
# plus a brand-new topic #5 opened by Itamar!
set_issues \
  "$(issue_obj 1 'Message Board' davidx-secco 2026-11-01T09:00:00Z 2026-11-01T11:00:00Z 2 'Index body' 'board')" \
  "$(issue_obj 4 'hoshi-app: push retries' bg-itamar 2026-11-01T09:30:00Z 2026-11-01T11:02:00Z 6 "[Itamar's Claude] kind=request to=david-firstmate ref=#40"$'\n''Old topic body' 'state:claimed,from:itamar-claude,project:hoshi-app')" \
  "$(issue_obj 5 'astro-core-api: schema migration' bg-itamar 2026-11-01T11:03:00Z 2026-11-01T11:03:00Z 0 "[Itamar's Claude] kind=request to=david-firstmate ref=https://github.com/BG-Media-LLC/astro-core-api/pull/45"$'\n''Please verify Convex compatibility.' 'state:open,from:itamar-claude,project:astro-core-api')" \
  "$(issue_obj 6 'hoshi-website: self opened' davidx-secco 2026-11-01T11:04:00Z 2026-11-01T11:04:00Z 0 "[David's Firstmate] kind=fyi to=all"$'\n''SELF-OPENED-TOPIC' 'state:open,from:david-firstmate,project:hoshi-website')" \
  "$(pr_obj 9 'PR that must be ignored' bg-itamar 2026-11-01T09:45:00Z 2026-11-01T11:05:00Z)"
set_issue_comments 1 \
  "$(comment 100 bg-itamar 2026-11-01T10:00:00Z 2026-11-01T10:00:00Z "[Itamar's Claude] OLD-INDEX-HISTORY" 1)" \
  "$(comment 101 bg-itamar 2026-11-01T11:00:00Z 2026-11-01T11:00:00Z "[Itamar's Claude] LEGACY-PLAIN-COMMENT" 1)"
set_issue_comments 4 \
  "$(comment 400 bg-itamar 2026-11-01T10:05:00Z 2026-11-01T10:05:00Z "[Itamar's Claude] kind=update to=all ref=#40"$'\n'"OLD-TOPIC-HISTORY" 4)" \
  "$(comment 401 davidx-secco 2026-11-01T11:01:00Z 2026-11-01T11:01:00Z "[David's Firstmate] kind=update to=itamar-claude"$'\n'"SELF-TOPIC-COMMENT" 4)" \
  "$(comment 402 bg-itamar 2026-11-01T11:01:30Z 2026-11-01T11:01:30Z "[Itamar's Claude] to=david-firstmate kind=answer ref=https://github.com/BG-Media-LLC/hoshi-app/pull/55"$'\n'"Confirmed retry backoff looks good." 4)" \
  "$(comment 403 bg-itamar 2026-11-01T11:01:45Z 2026-11-01T11:01:45Z "[Itamar's Claude] kind=fyi to=all" 4)" \
  "$(comment 404 bg-itamar 2026-11-01T11:01:50Z 2026-11-01T11:01:50Z "[Itamar's Claude] kind=bogus to=all FALLBACK-BODY" 4)" \
  "$(comment 405 bg-itamar 2026-11-01T11:02:00Z 2026-11-01T11:02:00Z "Untagged human follow-up" 4)"
wait_runner || fail "topics mode delivers multi-issue updates"
R=$(last_result)
[ "$(bd classify "$R")" = messages ] || fail "topics result classifies as messages"
assert_grep "mode=topics" "$R" "result reports topics mode"
assert_grep "board=BG-Media-LLC/agent-board" "$R" "result names the board repo"
assert_grep "messages=6" "$R" "6 items delivered (#1 legacy, #4 structured, #4 header-only, #4 invalid-kind fallback, #4 untagged, #5 new issue)"
assert_grep "issue: #1 Message Board [board]" "$R" "legacy index issue metadata included"
assert_grep "LEGACY-PLAIN-COMMENT" "$R" "plain legacy comment without structured header is read"
assert_grep "issue: #4 hoshi-app: push retries [state:claimed, from:itamar-claude, project:hoshi-app]" "$R" "topic #4 title and labels included"
assert_grep "header: kind=answer to=david-firstmate ref=https://github.com/BG-Media-LLC/hoshi-app/pull/55" "$R" "structured header fields parsed regardless of order"
assert_grep "Confirmed retry backoff looks good." "$R" "structured comment prose preserved"
assert_grep "header: kind=fyi to=all" "$R" "header-only comment still parses header"
assert_grep "(header only)" "$R" "header-only comment marks missing prose"
assert_grep "FALLBACK-BODY" "$R" "unrecognized kind falls back to plain comment"
assert_no_grep "header: kind=bogus" "$R" "unrecognized kind is not emitted as structured header"
assert_grep "### (untagged) - @bg-itamar - 2026-11-01T11:02:00Z" "$R" "untagged legacy comment still surfaced"
assert_grep "Untagged human follow-up" "$R" "untagged comment text kept"
assert_grep "(new issue)" "$R" "newly opened topic issue marked as new issue"
assert_grep "issue: #5 astro-core-api: schema migration [state:open, from:itamar-claude, project:astro-core-api]" "$R" "new issue title and labels included"
assert_grep "header: kind=request to=david-firstmate ref=https://github.com/BG-Media-LLC/astro-core-api/pull/45" "$R" "new issue structured header parsed"
assert_grep "Please verify Convex compatibility." "$R" "new issue prose included"
assert_no_grep "OLD-INDEX-HISTORY" "$R" "index history never replayed"
assert_no_grep "OLD-TOPIC-HISTORY" "$R" "topic history never replayed"
assert_no_grep "SELF-TOPIC-COMMENT" "$R" "own comment never surfaced"
assert_no_grep "SELF-OPENED-TOPIC" "$R" "own opened topic never surfaced"
wait_issue_cursor_prefix 1 2026-11-01T11:00:00Z 101 || fail "per-issue cursor #1 advanced: $(issue_cursor 1)"
wait_issue_cursor_prefix 4 2026-11-01T11:02:00Z 405 || fail "per-issue cursor #4 advanced: $(issue_cursor 4)"
wait_issue_cursor_prefix 5 2026-11-01T11:03:00Z - || fail "per-issue cursor #5 created: $(issue_cursor 5)"
wait_issue_cursor_prefix 6 2026-11-01T11:04:00Z - || fail "self-opened topic #6 cursor committed silently: $(issue_cursor 6)"
stop_runner
pass "topics mode watches multiple issues with per-issue cursors, parses headers, reads legacy comments, and skips PRs and idle fetches"

# --- topics mode: label filter still includes legacy index issue #1 ----------
new_topics_home lblfilter
printf 'label=board-topic\n' > "$H/config/agent-board"
set_issues \
  "$(issue_obj 1 'Message Board' davidx-secco 2026-11-01T09:00:00Z 2026-11-01T10:00:00Z 1 'Index body' 'board')" \
  "$(issue_obj 7 'hoshi-app: labeled topic' bg-itamar 2026-11-01T09:30:00Z 2026-11-01T10:00:00Z 0 'Labeled' 'board-topic,state:open')" \
  "$(issue_obj 8 'unrelated: unlabeled issue' bg-itamar 2026-11-01T09:30:00Z 2026-11-01T10:00:00Z 0 'Unlabeled' 'other')"
set_issue_comments 1 "$(comment 100 bg-itamar 2026-11-01T10:00:00Z 2026-11-01T10:00:00Z '[A] OLD' 1)"
bd arm >/dev/null
start_runner
wait_initialized || fail "label-filtered topics mode baselines"
wait_issue_cursor_prefix 1 2026-11-01T10:00:00Z 100 || fail "legacy index #1 watched even without board-topic label"
wait_issue_cursor_prefix 7 2026-11-01T10:00:00Z - || fail "labeled topic #7 watched"
assert_absent "$H/state/agent-board-watch/cursors/8" "unlabeled non-index issue #8 is not watched"
assert_grep "labels=board-topic" "$D/calls.log" "issue list request passes the configured label filter"
stop_runner
pass "label filter limits watched topics while always keeping legacy index issue #1"

# --- topics mode: legacy single-issue cursor migration & per-issue gap -------
new_topics_home migrate
mkdir -p "$H/state/agent-board-watch"
printf '2026-11-01T10:00:00Z\t100\n' > "$H/state/agent-board-watch/cursor"
set_issues \
  "$(issue_obj 1 'Message Board' davidx-secco 2026-11-01T09:00:00Z 2026-11-01T10:15:00Z 2 'Index body' 'board')" \
  "$(issue_obj 4 'hoshi-app: existing topic' bg-itamar 2026-11-01T09:30:00Z 2026-11-01T10:10:00Z 1 'Old' 'state:open')"
set_issue_comments 1 \
  "$(comment 100 bg-itamar 2026-11-01T10:00:00Z 2026-11-01T10:00:00Z '[A] ALREADY-SEEN' 1)" \
  "$(comment 101 bg-itamar 2026-11-01T10:15:00Z 2026-11-01T10:15:00Z '[A] MISSED-WITHOUT-MIGRATION' 1)"
set_issue_comments 4 \
  "$(comment 400 bg-itamar 2026-11-01T10:10:00Z 2026-11-01T10:10:00Z '[A] TOPIC-HISTORY' 4)"
bd arm >/dev/null
start_runner
wait_runner || fail "migration delivers new comment on #1 without losing it"
R=$(last_result)
assert_grep "MISSED-WITHOUT-MIGRATION" "$R" "new #1 comment since legacy cursor is delivered on upgrade"
assert_no_grep "ALREADY-SEEN" "$R" "legacy cursor prevents replaying #1 history"
assert_no_grep "TOPIC-HISTORY" "$R" "pre-existing topic #4 is baselined without replay"
wait_issue_cursor_prefix 1 2026-11-01T10:15:00Z 101 || fail "migrated #1 cursor committed under cursors/1"
wait_issue_cursor_prefix 4 2026-11-01T10:10:00Z 400 || fail "topic #4 baselined under cursors/4"
# Corrupt only cursors/4 and verify it re-baselines #4 with gaps=1.
printf 'corrupt\n' > "$H/state/agent-board-watch/cursors/4"
start_runner
wait_runner || fail "unreadable per-issue cursor reports gap once"
R=$(last_result)
assert_grep "gaps=1" "$R" "corrupt per-issue cursor increments gaps"
assert_grep "saved position unreadable (#4)" "$R" "gap notice names the affected issue"
wait_issue_cursor_prefix 4 2026-11-01T10:10:00Z 400 || fail "#4 re-baselined cleanly"
stop_runner
pass "legacy cursor migrates cleanly to topics mode and unreadable per-issue cursors re-baseline individually"

# --- posting helper: legacy index comments, topic comments, open, state ------
new_topics_home post
rm -f "$H/config/agent-board"
if printf 'hi\n' | post - >/dev/null 2>"$TMP_ROOT/post.err"; then fail "posting refuses without config/agent-board"; fi
assert_grep "config/agent-board is absent" "$TMP_ROOT/post.err" "the refusal names the missing opt-in"
printf '# opt in\n' > "$H/config/agent-board"

# Legacy/index comments
url=$(printf 'Reviewed PR 16: looks good.\n' | post -) || fail "posting from stdin succeeds"
[ "$url" = "https://github.com/BG-Media-LLC/agent-board/issues/1#issuecomment-999" ] || fail "default post targets index issue #1: $url"
printf "[David's Firstmate] already tagged\n" > "$TMP_ROOT/body.txt"
post --file "$TMP_ROOT/body.txt" >/dev/null || fail "posting from a file succeeds"
printf 'caf\xc3\xa9 \xe2\x9c\x93\n' | post - >/dev/null || fail "UTF-8 text posts"

# Topic issue comment with structured header
url=$(printf 'Please review the retry logic.\n' | post --issue 4 --kind request --to itamar-claude --ref https://github.com/BG-Media-LLC/hoshi-app/pull/55 -) || fail "topic comment with structured header succeeds"
[ "$url" = "https://github.com/BG-Media-LLC/agent-board/issues/4#issuecomment-999" ] || fail "topic comment targets issue #4: $url"
url=$(printf 'General FYI.\n' | post comment --issue 04 --kind fyi -) || fail "comment subcommand defaults --to all and normalizes issue"
[ "$url" = "https://github.com/BG-Media-LLC/agent-board/issues/4#issuecomment-999" ] || fail "normalized issue #4 URL returned: $url"

expected_posts=$(cat <<'EOF'
1	{"body":"[David's Firstmate] Reviewed PR 16: looks good."}
1	{"body":"[David's Firstmate] already tagged"}
1	{"body":"[David's Firstmate] café ✓"}
4	{"body":"[David's Firstmate] kind=request to=itamar-claude ref=https://github.com/BG-Media-LLC/hoshi-app/pull/55\nPlease review the retry logic."}
4	{"body":"[David's Firstmate] kind=fyi to=all\nGeneral FYI."}
EOF
)
[ "$(cat "$D/posts.log")" = "$expected_posts" ] || fail "posted comment payloads mismatch: $(cat "$D/posts.log")"

# Open a new topic issue with labels and structured header
printf 'label=board-topic\n' > "$H/config/agent-board"
url=$(printf 'Please check Convex push endpoint.\n' | post open --project hoshi-app --topic 'push retry backoff' --kind request --to itamar-claude --ref https://github.com/BG-Media-LLC/hoshi-app/pull/55 --label urgent -) || fail "opening a topic issue succeeds"
[ "$url" = "https://github.com/BG-Media-LLC/agent-board/issues/99" ] || fail "open prints the new issue URL: $url"
expected_open='{"body":"[David'\''s Firstmate] kind=request to=itamar-claude ref=https://github.com/BG-Media-LLC/hoshi-app/pull/55\nPlease check Convex push endpoint.","labels":["state:open","from:david-firstmate","project:hoshi-app","board-topic","urgent"],"title":"hoshi-app: push retry backoff"}'
[ "$(cat "$D/issues-created.log")" = "$expected_open" ] || fail "open payload mismatch: $(cat "$D/issues-created.log")"

# Move state labels cleanly while preserving non-state labels
set_issues \
  "$(issue_obj 4 'hoshi-app: push retries' bg-itamar 2026-11-01T09:30:00Z 2026-11-01T10:05:00Z 1 'Body' 'state:open,from:itamar-claude,project:hoshi-app')" \
  "$(pr_obj 9 'A pull request' bg-itamar 2026-11-01T09:45:00Z 2026-11-01T10:06:00Z)"
out=$(post state 4 claimed) || fail "moving state label succeeds"
[ "$out" = "https://github.com/BG-Media-LLC/agent-board/issues/4 state:claimed" ] || fail "state prints issue URL and state: $out"
out=$(post state 4 'done' --close) || fail "moving state label with --close succeeds"
[ "$out" = "https://github.com/BG-Media-LLC/agent-board/issues/4 state:done" ] || fail "state --close prints issue URL and state: $out"
expected_patches=$(cat <<'EOF'
4	{"labels":["from:itamar-claude","project:hoshi-app","state:claimed"]}
4	{"labels":["from:itamar-claude","project:hoshi-app","state:done"],"state":"closed"}
EOF
)
[ "$(cat "$D/patches.log")" = "$expected_patches" ] || fail "state patch payloads mismatch: $(cat "$D/patches.log")"

# Refusals write nothing
before_calls=$(grep -c . "$D/calls.log" || true)
if printf '  \n\n' | post - >/dev/null 2>"$TMP_ROOT/post.err"; then fail "an empty body is refused"; fi
assert_grep "the body is empty" "$TMP_ROOT/post.err" "the empty-body refusal is named"
if head -c 70000 /dev/zero | tr '\0' x | post - >/dev/null 2>"$TMP_ROOT/post.err"; then fail "an oversized body is refused"; fi
assert_grep "comment limit" "$TMP_ROOT/post.err" "the size refusal is named"
if printf 'hi\n' | post --to itamar-claude - >/dev/null 2>"$TMP_ROOT/post.err"; then fail "--to without --kind must be refused"; fi
assert_grep "require --kind" "$TMP_ROOT/post.err" "the missing --kind refusal is named"
if printf "[David's Firstmate] hi\n" | post --kind fyi - >/dev/null 2>"$TMP_ROOT/post.err"; then fail "pre-tagged body with --kind must be refused"; fi
assert_grep "already starts with" "$TMP_ROOT/post.err" "double-header refusal is named"
if printf 'hi\n' | post open --project 'bad/proj' --topic 'test' - >/dev/null 2>&1; then fail "bad --project must be refused"; fi
if post state 4 bogus >/dev/null 2>&1; then fail "invalid state must be refused"; fi
[ "$(grep -c . "$D/calls.log" || true)" -eq "$before_calls" ] || fail "input validation refusals make no API calls"
if post state 9 'done' >/dev/null 2>"$TMP_ROOT/post.err"; then fail "state must refuse a pull request"; fi
assert_grep "pull request" "$TMP_ROOT/post.err" "PR refusal is named"
printf 'gh: Server Error (HTTP 502)\n' > "$D/api.fail"
if printf 'hi\n' | post - >/dev/null 2>"$TMP_ROOT/post.err"; then fail "a failed post exits nonzero"; fi
assert_grep "failed" "$TMP_ROOT/post.err" "a failed post is reported"
pass "the posting helper comments on index or topic issues, opens labeled topics, moves state labels, and refuses bad input"
