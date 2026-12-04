#!/usr/bin/env bash
# fm-board-post.sh - post comments, open topic issues, and move state labels on
# the agent board as this firstmate.
#
# Usage:
#   fm-board-post.sh [--issue <number>] (--file <path> | -)
#   fm-board-post.sh [--issue <number>] [--kind <kind>] [--to <slug|all>]
#                    [--ref <ref>] (--file <path> | -)  (topics mode only)
#   fm-board-post.sh open --project <name> --topic <text>
#                         [--kind <kind>] [--to <slug|all>] [--ref <ref>] (--file <path> | -)
#   fm-board-post.sh state <issue-number> <open|claimed|waiting|done>
#   fm-board-post.sh --help
#
# Topic openings and replies use this one-line header:
#   [<tag>] kind=<request|update|answer|fyi> to=<slug|all>[ ref=<ref>]
# Kind defaults to request for openings and update for replies. To defaults
# to all. Single-mode replies use a plain tag. General index notices use
# a plain tag unless a topics-mode header option is supplied.
#
# Open creates "<project>: <topic>" with state:open and from:<poster-slug>
# and adds a link to the index issue. State moves only state:* labels.
# Opening topics and moving state require a GitHub account with repository
# write access and credentials that can write issues and their labels.
# Set up state:open, state:claimed, state:waiting, state:done, and each
# publisher's from:<poster-slug> label on the repository before using them.
# Single mode allows replies only on its configured issue. Topics mode
# allows replies on non-PR issues and state changes on topics.
# If open reports that indexing failed, use the existing topic URL to post
# the missing index entry with the default reply command. Do not run open again.
#
# The board, index issue, tag, and account come from
# config/agent-board (bin/fm-board-lib.sh owns the format and defaults); with no
# such file this refuses, because that file is the opt-in. The watcher
# (bin/fm-procevent-board.sh) never surfaces an issue opening or comment that
# starts with this firstmate's tag, so posts never wake their own author.
#
# Prints the new comment URL (comment), new issue URL (open), or
# "<issue-url> state:<state>" (state) on success. Exit 1 on an absent or invalid
# config, bad input, oversized body (GitHub's limit is 65536 characters), or a
# failed API call; exit 2 on a usage error.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
CONFIG_FILE="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/agent-board"

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-board-lib.sh
. "$SCRIPT_DIR/fm-board-lib.sh"

MAX_CHARS=65536
MAX_TITLE_CHARS=256
CALL_TIMEOUT=${FM_BOARD_CALL_TIMEOUT:-60}
case "$CALL_TIMEOUT" in ''|*[!0-9]*|0) CALL_TIMEOUT=60 ;; esac

die() {
  printf 'fm-board-post: %s\n' "$1" >&2
  if [ -n "${unindexed_topic:-}" ]; then
    printf 'Topic %s already exists. Check index #%s and post the missing entry with fm-board-post.sh. Do not run open again.\n' \
      "$unindexed_topic" "$BOARD_ISSUE" >&2
  fi
  exit 1
}
usage() { awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"; exit "${1:-2}"; }

read_body_source() {  # <src> <dest-file>
  local src=$1 dest=$2
  if [ "$src" = - ]; then
    cat > "$dest" || die "cannot read the body from stdin"
  else
    [ -f "$src" ] && [ -r "$src" ] || die "cannot read $src"
    cat -- "$src" > "$dest" || die "cannot read $src"
  fi
}

prepare_body() {  # <in-file> <out-file> <kind> <to> <ref>
  local in_file=$1 out_file=$2 kind=$3 to=$4 ref=$5 prep_rc=0
  # shellcheck disable=SC2016 # Perl owns every $ in this literal program.
  LC_ALL=C perl -MEncode=decode,encode -e '
    my ($tag, $max, $kind, $to, $ref, $in, $out,
        $tag_pattern, $kind_pattern, $to_pattern, $ref_pattern) = @ARGV;
    open my $fh, "<:raw", $in or exit 3; local $/; my $raw = <$fh> // ""; close $fh;
    my $body = eval { decode("UTF-8", $raw, Encode::FB_CROAK) }; exit 4 unless defined $body;
    $tag = $kind eq "" ? decode("UTF-8", $tag) : eval { decode("UTF-8", $tag, Encode::FB_CROAK) };
    $kind = decode("UTF-8", $kind);
    $to   = decode("UTF-8", $to);
    $ref  = eval { decode("UTF-8", $ref, Encode::FB_CROAK) };
    $body =~ s/\s+\z//;
    exit 5 if $body !~ /\S/;
    my $lead = $body; $lead =~ s/^\s+//;
    if ($kind ne "") {
      exit 8 unless defined $tag && $tag =~ /\A$tag_pattern\z/;
      exit 9 unless $kind =~ /\A$kind_pattern\z/;
      exit 10 unless $to =~ /\A$to_pattern\z/;
      exit 11 unless defined $ref && ($ref eq "" || $ref =~ /\A$ref_pattern\z/);
      exit 7 if index($lead, $tag) == 0;
      my $hdr = "$tag kind=$kind to=$to";
      $hdr .= " ref=$ref" if $ref ne "";
      $body = "$hdr\n$body";
    } else {
      $body = "$tag $body" unless index($lead, $tag) == 0;
    }
    exit 6 if length $body > $max;
    open my $o, ">:raw", $out or exit 3;
    print $o encode("UTF-8", $body);
    close $o;
  ' "$BOARD_SELF_TAG" "$MAX_CHARS" "$kind" "$to" "$ref" "$in_file" "$out_file" \
    "$BOARD_HEADER_TAG" "$BOARD_HEADER_KIND" "$BOARD_HEADER_TO" "$BOARD_HEADER_REF" || prep_rc=$?
  if [ "$prep_rc" -ne 0 ]; then
    case $prep_rc in
      4) die "the body is not valid UTF-8" ;;
      5) die "the body is empty" ;;
      6) die "the body exceeds GitHub's $MAX_CHARS-character comment limit" ;;
      7) die "the body already starts with $BOARD_SELF_TAG; omit the tag from the body" ;;
      8) die "a structured header requires a bracketed board tag" ;;
      9) die "kind must be request, update, answer, or fyi" ;;
      10) die "invalid --to value" ;;
      11) die "invalid --ref value" ;;
      *) die "cannot prepare the body" ;;
    esac
  fi
}

setup_post() {
  fm_board_load_config || die "$BOARD_CONFIG_ERROR"
  [ "$BOARD_CONFIGURED" = 1 ] || die "config/agent-board is absent; create it to opt in to the agent board"
  TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-board-post.XXXXXX") || die "cannot create a temporary directory"
  trap 'rm -rf -- "$TMP"' EXIT
  fm_board_gh_argv
}

board_api() {
  local action=$1 method=$2 path=$3 rc=0
  shift 3
  fm_run_timed "$CALL_TIMEOUT" "${BOARD_GH_ARGV[@]}" api -X "$method" "repos/$BOARD_REPO/$path" "$@" \
    < /dev/null > "$TMP/response" 2> "$TMP/err" || rc=$?
  if [ "$rc" -ne 0 ]; then
    cat "$TMP/err" >&2
    [ "$rc" -ne 124 ] || die "$action timed out after ${CALL_TIMEOUT}s"
    die "$action failed as $BOARD_ACCOUNT"
  fi
}

require_topics() {
  [ "$BOARD_MODE" = topics ] || die "this operation requires mode=topics"
}

read_write_target() {  # <reply|state|index> <issue>
  local action=$1 num=$2
  if [ "$action" = reply ] && [ "$BOARD_MODE" = single ]; then
    [ "$num" = "$BOARD_ISSUE" ] || die "single mode only allows replies to $BOARD_REPO#$BOARD_ISSUE"
  else
    require_topics
    if [ "$action" = state ] && [ "$num" = "$BOARD_ISSUE" ]; then
      die "$BOARD_REPO#$num is the board index and has no topic state"
    fi
  fi
  board_api "reading $action target $BOARD_REPO#$num" GET "issues/$num"
  LC_ALL=C perl -MJSON::PP -e '
    local $/;
    my $v = eval { decode_json(<STDIN>) };
    exit 3 unless ref $v eq "HASH" && ($v->{number} // "") eq $ARGV[0];
    exit 4 if exists $v->{pull_request};
  ' "$num" < "$TMP/response" || {
    [ "$?" -ne 4 ] || die "$BOARD_REPO#$num is a pull request"
    die "$BOARD_REPO#$num is not a board issue"
  }
}

response_url() {
  LC_ALL=C perl -MJSON::PP -e '
    local $/;
    my $v = eval { decode_json(<STDIN>) };
    exit 3 unless ref $v eq "HASH";
    my $url = $v->{html_url} // "";
    exit 3 unless $url =~ m{\Ahttps://github\.com/\S+\z};
    print $url;
  ' < "$TMP/response"
}

issue_labels() {  # <issue|list>
  LC_ALL=C perl -MJSON::PP -MEncode=encode -e '
    local $/;
    my $v = eval { decode_json(<STDIN>) };
    if ($ARGV[0] eq "issue") {
      exit 3 unless ref $v eq "HASH";
      $v = $v->{labels};
    }
    exit 3 unless ref $v eq "ARRAY";
    for my $label (@$v) {
      my $name = ref $label eq "HASH" ? $label->{name} : $label;
      exit 3 if !defined $name || ref $name || $name eq "" || $name =~ /[[:cntrl:]]/;
      print encode("UTF-8", $name), "\n";
    }
  ' "$1"
}

cmd_comment() {
  local target_issue="" kind="" to="" ref="" src="" header_options=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --issue)
        [ "$#" -ge 2 ] || usage
        fm_board_issue_valid "$2" || die "issue must be a positive integer"
        target_issue=$((10#$2))
        shift 2 ;;
      --kind)
        [ "$#" -ge 2 ] || usage
        kind=$2; header_options=1; shift 2 ;;
      --to)
        [ "$#" -ge 2 ] || usage
        to=$2; header_options=1; shift 2 ;;
      --ref)
        [ "$#" -ge 2 ] || usage
        ref=$2; header_options=1; shift 2 ;;
      --file)
        [ "$#" -ge 2 ] || usage
        [ -z "$src" ] || usage
        src=$2; shift 2 ;;
      -)
        [ -z "$src" ] || usage
        src=-; shift ;;
      -h|--help) usage 0 ;;
      *) usage ;;
    esac
  done
  [ -n "$src" ] || usage
  setup_post
  if [ "$header_options" = 1 ]; then
    require_topics
  fi
  target_issue=${target_issue:-$BOARD_ISSUE}
  if [ "$target_issue" != "$BOARD_ISSUE" ] || [ -n "$to$ref" ]; then
    kind=${kind:-update}
  fi
  read_body_source "$src" "$TMP/body.raw"
  prepare_body "$TMP/body.raw" "$TMP/body.txt" "$kind" "${to:-all}" "$ref"
  post_comment "$target_issue" "posting to $BOARD_REPO#$target_issue"
}

post_comment() {
  local target_issue=$1 action=$2 url
  # shellcheck disable=SC2016 # Perl owns every $ in this literal program.
  LC_ALL=C perl -MJSON::PP -MEncode=decode -e '
    my ($in, $out) = @ARGV;
    open my $fh, "<:raw", $in or exit 3; local $/; my $raw = <$fh> // ""; close $fh;
    my $body = decode("UTF-8", $raw, Encode::FB_CROAK);
    open my $o, ">:raw", $out or exit 3;
    print $o JSON::PP->new->utf8->canonical->encode({ body => $body });
    close $o;
  ' "$TMP/body.txt" "$TMP/request.json" || die "cannot encode comment payload"

  read_write_target reply "$target_issue"
  board_api "$action" POST "issues/$target_issue/comments" --input "$TMP/request.json"
  url=$(response_url) || die "$action returned no comment URL"
  printf '%s\n' "$url"
}

cmd_open() {
  local project="" topic="" kind="request" to="" ref="" src="" url origin unindexed_topic=
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --project)
        [ "$#" -ge 2 ] || usage
        project=$2; shift 2 ;;
      --topic)
        [ "$#" -ge 2 ] || usage
        topic=$2; shift 2 ;;
      --kind)
        [ "$#" -ge 2 ] || usage
        kind=$2; shift 2 ;;
      --to)
        [ "$#" -ge 2 ] || usage
        to=$2; shift 2 ;;
      --ref)
        [ "$#" -ge 2 ] || usage
        ref=$2; shift 2 ;;
      --file)
        [ "$#" -ge 2 ] || usage
        [ -z "$src" ] || usage
        src=$2; shift 2 ;;
      -)
        [ -z "$src" ] || usage
        src=-; shift ;;
      -h|--help) usage 0 ;;
      *) usage ;;
    esac
  done
  [ -n "$project" ] && [ -n "$topic" ] && [ -n "$src" ] || usage
  fm_board_project_valid "$project" || die "invalid --project name: $project"
  setup_post
  require_topics
  origin="from:$BOARD_SELF_SLUG"
  read_body_source "$src" "$TMP/body.raw"
  prepare_body "$TMP/body.raw" "$TMP/body.txt" "${kind:-request}" "${to:-all}" "$ref"

  local enc_rc=0
  # shellcheck disable=SC2016 # Perl owns every $ in this literal program.
  LC_ALL=C perl -MJSON::PP -MEncode=decode,encode -e '
    my ($project, $topic, $max_title, $in, $out, $title_file, $origin) = @ARGV;
    $project = decode("UTF-8", $project, Encode::FB_CROAK);
    $topic   = eval { decode("UTF-8", $topic, Encode::FB_CROAK) }; exit 4 unless defined $topic;
    exit 5 if $topic =~ /[[:cntrl:]\p{Zl}\p{Zp}]/;
    $topic =~ s/^\s+|\s+$//g;
    exit 5 if $topic eq "";
    my $title = "$project: $topic";
    exit 6 if length($title) > $max_title;
    open my $fh, "<:raw", $in or exit 3; local $/; my $raw = <$fh> // ""; close $fh;
    my $body = decode("UTF-8", $raw, Encode::FB_CROAK);
    open my $o, ">:raw", $out or exit 3;
    print $o JSON::PP->new->utf8->canonical->encode({
      title  => $title,
      body   => $body,
      labels => ["state:open", $origin],
    });
    close $o or exit 3;
    open my $t, ">:raw", $title_file or exit 3;
    print $t encode("UTF-8", $title);
    close $t or exit 3;
  ' "$project" "$topic" "$MAX_TITLE_CHARS" "$TMP/body.txt" "$TMP/request.json" "$TMP/title" "$origin" || enc_rc=$?
  if [ "$enc_rc" -ne 0 ]; then
    case $enc_rc in
      4) die "the topic is not valid UTF-8" ;;
      5) die "the topic must be a non-empty single line" ;;
      6) die "the issue title exceeds $MAX_TITLE_CHARS characters" ;;
      *) die "cannot encode issue payload" ;;
    esac
  fi

  read_write_target index "$BOARD_ISSUE"
  board_api "opening a topic in $BOARD_REPO" POST issues --input "$TMP/request.json"
  url=$(response_url) || die "opened, but GitHub returned no issue URL"
  if ! issue_labels issue < "$TMP/response" > "$TMP/created-labels" \
    || ! grep -Fxq 'state:open' "$TMP/created-labels" || ! grep -Fxq "$origin" "$TMP/created-labels"; then
    die "$url was created, but GitHub did not apply the required labels"
  fi

  unindexed_topic=$url
  printf '%s - %s\n' "$url" "$(cat "$TMP/title")" > "$TMP/body.raw" || die "cannot prepare index entry for $url"
  prepare_body "$TMP/body.raw" "$TMP/body.txt" fyi all ""
  post_comment "$BOARD_ISSUE" "adding $url to index $BOARD_REPO#$BOARD_ISSUE" >/dev/null

  printf '%s\n' "$url"
}

cmd_state() {
  case "${1-}" in -h|--help) usage 0 ;; esac
  [ "$#" -eq 2 ] || usage
  local target_issue=$1 new_state=$2 target path label encoded url
  fm_board_issue_valid "$target_issue" || die "issue must be a positive integer"
  target_issue=$((10#$target_issue))
  fm_board_state_valid "$new_state" || die "state must be open, claimed, waiting, or done"
  target="state:$new_state"
  path="issues/$target_issue"

  setup_post
  read_write_target state "$target_issue"
  issue_labels issue < "$TMP/response" > "$TMP/before" || die "could not read current labels for $BOARD_REPO#$target_issue"

  if ! grep -Fxq "$target" "$TMP/before"; then
    printf '{"labels":["%s"]}\n' "$target" > "$TMP/request.json"
    board_api "adding $target to $BOARD_REPO#$target_issue" POST "$path/labels" --input "$TMP/request.json"
    if ! issue_labels list < "$TMP/response" > "$TMP/added" || ! grep -Fxq "$target" "$TMP/added"; then
      die "$BOARD_REPO#$target_issue did not receive $target"
    fi
  fi

  while IFS= read -r label; do
    case "$label" in state:*) ;; *) continue ;; esac
    [ "$label" != "$target" ] || continue
    encoded=$(LC_ALL=C perl -e 'my $s = shift; $s =~ s/([^A-Za-z0-9._~-])/sprintf("%%%02X", ord($1))/ge; print $s' "$label")
    board_api "removing $label from $BOARD_REPO#$target_issue" DELETE "$path/labels/$encoded"
  done < "$TMP/before"

  board_api "confirming $target on $BOARD_REPO#$target_issue" GET "$path"
  issue_labels issue < "$TMP/response" > "$TMP/after" || die "could not verify labels for $BOARD_REPO#$target_issue"
  [ "$(grep '^state:' "$TMP/after")" = "$target" ] || die "$BOARD_REPO#$target_issue did not reach $target"
  url=$(response_url) || die "updated, but GitHub returned no issue URL"
  printf '%s %s\n' "$url" "$target"
}

case "${1-}" in
  -h|--help) usage 0 ;;
  open)      shift; cmd_open "$@" ;;
  state)     shift; cmd_state "$@" ;;
  *)         cmd_comment "$@" ;;
esac
