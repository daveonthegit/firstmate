#!/usr/bin/env bash
# fm-board-post.sh - post comments, open topic issues, and move state labels on
# the agent board as this firstmate.
#
# Usage:
#   fm-board-post.sh [--issue <number>] [--kind <kind>] [--to <slug|all>] [--ref <ref>] (--file <path> | -)
#   fm-board-post.sh comment [--issue <number>] [--kind <kind>] [--to <slug|all>] [--ref <ref>] (--file <path> | -)
#   fm-board-post.sh open --project <name> --topic <text> [--state <state>] [--from <slug>]
#                         [--kind <kind>] [--to <slug|all>] [--ref <ref>] [--label <name>]...
#                         (--file <path> | -)
#   fm-board-post.sh state <issue-number> <open|claimed|waiting|done> [--close | --reopen]
#   fm-board-post.sh --help
#
# Modes:
#   comment (default)  Post one new comment on --issue <number>, or on the
#                      configured index issue (default #1) for general notices.
#                      With --kind <request|update|answer|fyi>, prepends the
#                      structured one-line header:
#                        [<tag>] kind=<kind> to=<to>[ ref=<ref>]
#                      (--to defaults to all; --to/--ref require --kind).
#                      Without --kind, prefixes the configured tag and a space
#                      unless the body already starts with that tag.
#   open               Open a new topic issue titled "<project>: <topic>" with
#                      labels state:<state> (default open), from:<slug> (default
#                      the configured/derived slug), project:<project>, any
#                      configured watch label, and any --label extras. Supports
#                      the same body and optional --kind/--to/--ref header.
#   state              Move a topic issue's state:* label to state:<state>,
#                      preserving all non-state labels. Optional --close or
#                      --reopen also updates the GitHub issue state.
#
# The board, index issue, tag, slug, watch label, and account come from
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

die() { printf 'fm-board-post: %s\n' "$1" >&2; exit 1; }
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

# Prepare a formatted body string into <out-file> as raw UTF-8 text.
# Applies either the structured one-line header (when kind is non-empty) or the
# plain tag prefix (without doubling).
prepare_body() {  # <in-file> <out-file> <kind> <to> <ref>
  local in_file=$1 out_file=$2 kind=$3 to=$4 ref=$5 prep_rc=0
  # shellcheck disable=SC2016 # Perl owns every $ in this literal program.
  LC_ALL=C perl -MEncode=decode,encode -e '
    my ($tag, $max, $kind, $to, $ref, $in, $out) = @ARGV;
    open my $fh, "<:raw", $in or exit 3; local $/; my $raw = <$fh> // ""; close $fh;
    my $body = eval { decode("UTF-8", $raw, Encode::FB_CROAK) }; exit 4 unless defined $body;
    $tag  = decode("UTF-8", $tag);
    $kind = decode("UTF-8", $kind);
    $to   = decode("UTF-8", $to);
    $ref  = decode("UTF-8", $ref);
    $body =~ s/\s+\z//;
    exit 5 if $body !~ /\S/;
    my $lead = $body; $lead =~ s/^\s+//;
    if ($kind ne "") {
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
  ' "$BOARD_SELF_TAG" "$MAX_CHARS" "$kind" "$to" "$ref" "$in_file" "$out_file" || prep_rc=$?
  if [ "$prep_rc" -ne 0 ]; then
    case $prep_rc in
      4) die "the body is not valid UTF-8" ;;
      5) die "the body is empty" ;;
      6) die "the body exceeds GitHub's $MAX_CHARS-character comment limit" ;;
      7) die "the body already starts with $BOARD_SELF_TAG; omit --kind or omit the tag from the body" ;;
      *) die "cannot prepare the body" ;;
    esac
  fi
}

validate_header_flags() {  # <kind> <to> <ref>
  local kind=$1 to=$2 ref=$3
  if [ -z "$kind" ]; then
    if [ -n "$to" ] || [ -n "$ref" ]; then
      die "--to and --ref require --kind"
    fi
    return 0
  fi
  fm_board_kind_valid "$kind" || die "kind must be request, update, answer, or fyi"
  [ -z "$to" ] || fm_board_to_valid "$to" || die "invalid --to value: $to"
  [ -z "$ref" ] || fm_board_ref_valid "$ref" || die "invalid --ref value: $ref"
}

cmd_comment() {
  local target_issue="" kind="" to="" ref="" src="" rc=0 url=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --issue)
        [ "$#" -ge 2 ] || usage
        fm_board_issue_valid "$2" || die "issue must be a positive integer"
        target_issue=$((10#$2))
        shift 2 ;;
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
  [ -n "$src" ] || usage
  validate_header_flags "$kind" "$to" "$ref"
  if [ -n "$kind" ] && [ -z "$to" ]; then to=all; fi

  fm_board_load_config || die "$BOARD_CONFIG_ERROR"
  [ "$BOARD_CONFIGURED" = 1 ] || die "config/agent-board is absent; create it to opt in to the agent board"
  [ -n "$target_issue" ] || target_issue=$BOARD_ISSUE

  TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-board-post.XXXXXX") || die "cannot create a temporary directory"
  trap 'rm -rf -- "$TMP"' EXIT

  read_body_source "$src" "$TMP/body.raw"
  prepare_body "$TMP/body.raw" "$TMP/body.txt" "$kind" "$to" "$ref"

  # shellcheck disable=SC2016 # Perl owns every $ in this literal program.
  LC_ALL=C perl -MJSON::PP -MEncode=decode -e '
    my ($in, $out) = @ARGV;
    open my $fh, "<:raw", $in or exit 3; local $/; my $raw = <$fh> // ""; close $fh;
    my $body = decode("UTF-8", $raw, Encode::FB_CROAK);
    open my $o, ">:raw", $out or exit 3;
    print $o JSON::PP->new->utf8->canonical->encode({ body => $body });
    close $o;
  ' "$TMP/body.txt" "$TMP/request.json" || die "cannot encode comment payload"

  fm_board_gh_argv
  fm_run_timed "$CALL_TIMEOUT" "${BOARD_GH_ARGV[@]}" api -X POST \
    "repos/$BOARD_REPO/issues/$target_issue/comments" --input "$TMP/request.json" \
    < /dev/null > "$TMP/response" 2> "$TMP/err" || rc=$?
  if [ "$rc" -ne 0 ]; then
    cat "$TMP/err" >&2
    [ "$rc" -ne 124 ] || die "posting to $BOARD_REPO#$target_issue timed out after ${CALL_TIMEOUT}s"
    die "posting to $BOARD_REPO#$target_issue as $BOARD_ACCOUNT failed"
  fi
  url=$(LC_ALL=C perl -MJSON::PP -e 'local $/; my $v = eval { decode_json(<STDIN>) }; exit 3 unless ref $v eq "HASH"; my $u = $v->{html_url} // ""; exit 3 unless $u =~ m{^https://github\.com/\S+$}; print $u' < "$TMP/response") \
    || die "posted, but GitHub returned no comment URL"
  printf '%s\n' "$url"
}

cmd_open() {
  local project="" topic="" state="open" from="" kind="" to="" ref="" src="" rc=0 url=""
  local -a extra_labels=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --project)
        [ "$#" -ge 2 ] || usage
        project=$2; shift 2 ;;
      --topic)
        [ "$#" -ge 2 ] || usage
        topic=$2; shift 2 ;;
      --state)
        [ "$#" -ge 2 ] || usage
        state=$2; shift 2 ;;
      --from)
        [ "$#" -ge 2 ] || usage
        from=$2; shift 2 ;;
      --kind)
        [ "$#" -ge 2 ] || usage
        kind=$2; shift 2 ;;
      --to)
        [ "$#" -ge 2 ] || usage
        to=$2; shift 2 ;;
      --ref)
        [ "$#" -ge 2 ] || usage
        ref=$2; shift 2 ;;
      --label)
        [ "$#" -ge 2 ] || usage
        extra_labels+=("$2"); shift 2 ;;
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
  fm_board_state_valid "$state" || die "state must be open, claimed, waiting, or done"
  [ -z "$from" ] || fm_board_slug_valid "$from" || die "invalid --from slug: $from"
  validate_header_flags "$kind" "$to" "$ref"
  if [ -n "$kind" ] && [ -z "$to" ]; then to=all; fi

  local lbl
  for lbl in "${extra_labels[@]+"${extra_labels[@]}"}"; do
    fm_board_label_valid "$lbl" || die "invalid --label value: $lbl"
  done

  fm_board_load_config || die "$BOARD_CONFIG_ERROR"
  [ "$BOARD_CONFIGURED" = 1 ] || die "config/agent-board is absent; create it to opt in to the agent board"
  [ -n "$from" ] || from=$BOARD_SELF_SLUG

  TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-board-post.XXXXXX") || die "cannot create a temporary directory"
  trap 'rm -rf -- "$TMP"' EXIT

  read_body_source "$src" "$TMP/body.raw"
  prepare_body "$TMP/body.raw" "$TMP/body.txt" "$kind" "$to" "$ref"

  local -a labels=("state:$state" "from:$from" "project:$project")
  if [ -n "$BOARD_LABEL" ]; then
    labels+=("$BOARD_LABEL")
  fi
  for lbl in "${extra_labels[@]+"${extra_labels[@]}"}"; do
    labels+=("$lbl")
  done

  local enc_rc=0
  # shellcheck disable=SC2016 # Perl owns every $ in this literal program.
  LC_ALL=C perl -MJSON::PP -MEncode=decode -e '
    my ($project, $topic, $max_title, $in, $out, @raw_labels) = @ARGV;
    $project = decode("UTF-8", $project, Encode::FB_CROAK);
    $topic   = eval { decode("UTF-8", $topic, Encode::FB_CROAK) }; exit 4 unless defined $topic;
    exit 5 if $topic =~ /[\x00-\x1f\x7f]/;
    $topic =~ s/^\s+|\s+$//g;
    exit 5 if $topic eq "";
    my $title = index($topic, "$project: ") == 0 ? $topic : "$project: $topic";
    exit 6 if length($title) > $max_title;
    open my $fh, "<:raw", $in or exit 3; local $/; my $raw = <$fh> // ""; close $fh;
    my $body = decode("UTF-8", $raw, Encode::FB_CROAK);
    my (%seen, @labels);
    for my $l (@raw_labels) {
      my $dl = decode("UTF-8", $l, Encode::FB_CROAK);
      next if $seen{$dl}++;
      push @labels, $dl;
    }
    open my $o, ">:raw", $out or exit 3;
    print $o JSON::PP->new->utf8->canonical->encode({
      title  => $title,
      body   => $body,
      labels => \@labels,
    });
    close $o;
  ' "$project" "$topic" "$MAX_TITLE_CHARS" "$TMP/body.txt" "$TMP/request.json" "${labels[@]}" || enc_rc=$?
  if [ "$enc_rc" -ne 0 ]; then
    case $enc_rc in
      4) die "the topic is not valid UTF-8" ;;
      5) die "the topic must be a non-empty single line" ;;
      6) die "the issue title exceeds $MAX_TITLE_CHARS characters" ;;
      *) die "cannot encode issue payload" ;;
    esac
  fi

  fm_board_gh_argv
  fm_run_timed "$CALL_TIMEOUT" "${BOARD_GH_ARGV[@]}" api -X POST \
    "repos/$BOARD_REPO/issues" --input "$TMP/request.json" \
    < /dev/null > "$TMP/response" 2> "$TMP/err" || rc=$?
  if [ "$rc" -ne 0 ]; then
    cat "$TMP/err" >&2
    [ "$rc" -ne 124 ] || die "opening topic issue in $BOARD_REPO timed out after ${CALL_TIMEOUT}s"
    die "opening topic issue in $BOARD_REPO as $BOARD_ACCOUNT failed"
  fi
  url=$(LC_ALL=C perl -MJSON::PP -e 'local $/; my $v = eval { decode_json(<STDIN>) }; exit 3 unless ref $v eq "HASH"; my $u = $v->{html_url} // ""; exit 3 unless $u =~ m{^https://github\.com/\S+$}; print $u' < "$TMP/response") \
    || die "opened, but GitHub returned no issue URL"
  printf '%s\n' "$url"
}

cmd_state() {
  [ "$#" -ge 2 ] || usage
  local target_issue=$1 new_state=$2 gh_state="" rc=0 url=""
  shift 2
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --close)
        [ -z "$gh_state" ] || usage
        gh_state=closed; shift ;;
      --reopen)
        [ -z "$gh_state" ] || usage
        gh_state=open; shift ;;
      -h|--help) usage 0 ;;
      *) usage ;;
    esac
  done
  fm_board_issue_valid "$target_issue" || die "issue must be a positive integer"
  target_issue=$((10#$target_issue))
  fm_board_state_valid "$new_state" || die "state must be open, claimed, waiting, or done"

  fm_board_load_config || die "$BOARD_CONFIG_ERROR"
  [ "$BOARD_CONFIGURED" = 1 ] || die "config/agent-board is absent; create it to opt in to the agent board"

  TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-board-post.XXXXXX") || die "cannot create a temporary directory"
  trap 'rm -rf -- "$TMP"' EXIT

  fm_board_gh_argv
  fm_run_timed "$CALL_TIMEOUT" "${BOARD_GH_ARGV[@]}" api -X GET \
    "repos/$BOARD_REPO/issues/$target_issue" \
    < /dev/null > "$TMP/issue.json" 2> "$TMP/err" || rc=$?
  if [ "$rc" -ne 0 ]; then
    cat "$TMP/err" >&2
    [ "$rc" -ne 124 ] || die "reading $BOARD_REPO#$target_issue timed out after ${CALL_TIMEOUT}s"
    die "reading $BOARD_REPO#$target_issue as $BOARD_ACCOUNT failed"
  fi

  local patch_rc=0
  # shellcheck disable=SC2016 # Perl owns every $ in this literal program.
  LC_ALL=C perl -MJSON::PP -e '
    my ($in, $out, $new_state, $gh_state) = @ARGV;
    open my $fh, "<:raw", $in or exit 3; local $/; my $raw = <$fh> // ""; close $fh;
    my $iss = eval { JSON::PP->new->utf8->decode($raw) };
    exit 3 unless ref $iss eq "HASH";
    exit 4 if exists $iss->{pull_request} && defined $iss->{pull_request};
    my (%seen, @labels);
    if (ref $iss->{labels} eq "ARRAY") {
      for my $l (@{$iss->{labels}}) {
        my $n = ref $l eq "HASH" ? $l->{name} : (!ref $l ? $l : undef);
        next unless defined $n && $n ne "";
        next if $n =~ /^state:/;
        next if $seen{$n}++;
        push @labels, $n;
      }
    }
    my $target = "state:$new_state";
    push @labels, $target unless $seen{$target}++;
    my $payload = { labels => \@labels };
    $payload->{state} = $gh_state if $gh_state ne "";
    open my $o, ">:raw", $out or exit 3;
    print $o JSON::PP->new->utf8->canonical->encode($payload);
    close $o;
  ' "$TMP/issue.json" "$TMP/request.json" "$new_state" "$gh_state" || patch_rc=$?
  if [ "$patch_rc" -ne 0 ]; then
    [ "$patch_rc" -ne 4 ] || die "$BOARD_REPO#$target_issue is a pull request, not a board topic issue"
    die "could not read current labels for $BOARD_REPO#$target_issue"
  fi

  rc=0
  fm_run_timed "$CALL_TIMEOUT" "${BOARD_GH_ARGV[@]}" api -X PATCH \
    "repos/$BOARD_REPO/issues/$target_issue" --input "$TMP/request.json" \
    < /dev/null > "$TMP/response" 2> "$TMP/err" || rc=$?
  if [ "$rc" -ne 0 ]; then
    cat "$TMP/err" >&2
    [ "$rc" -ne 124 ] || die "updating $BOARD_REPO#$target_issue timed out after ${CALL_TIMEOUT}s"
    die "updating $BOARD_REPO#$target_issue as $BOARD_ACCOUNT failed"
  fi
  url=$(LC_ALL=C perl -MJSON::PP -e 'local $/; my $v = eval { decode_json(<STDIN>) }; exit 3 unless ref $v eq "HASH"; my $u = $v->{html_url} // ""; exit 3 unless $u =~ m{^https://github\.com/\S+$}; print $u' < "$TMP/response") \
    || die "updated, but GitHub returned no issue URL"
  printf '%s state:%s\n' "$url" "$new_state"
}

case "${1-}" in
  -h|--help|help) usage 0 ;;
  comment) shift; cmd_comment "$@" ;;
  open)    shift; cmd_open "$@" ;;
  state)   shift; cmd_state "$@" ;;
  *)       cmd_comment "$@" ;;
esac
