#!/usr/bin/env bash
# fm-board-lib.sh - the single owner of the agent board configuration, shared by
# the board watcher (bin/fm-procevent-board.sh) and the posting helper
# (bin/fm-board-post.sh).
#
# Sourced, never executed. The caller sets CONFIG_FILE before calling, or
# accepts the default <config>/agent-board under FM_CONFIG_OVERRIDE or FM_HOME.
#
# The agent board is a GitHub repository using one issue per topic/request, with
# labels as a state machine (state:open|claimed|waiting|done, from:<poster-slug>,
# project:<name>) and a legacy index issue (default #1). Every comment starts
# with a poster tag, optionally followed by a structured one-line header:
#   [<tag>] kind=<request|update|answer|fyi> to=<poster-slug|all> ref=<issue#|PR url>
# Plain comments without a structured header remain supported for backward
# compatibility, and single-issue watching remains available as a fallback.
#
# Configuration - optional private config/agent-board, one setting per line,
# `#` comments allowed. An empty file accepts defaults. Its presence is the
# opt-in: with no file no new watch registration is made and posting refuses.
# bin/fm-procevent-board.sh's header owns retirement of an existing source.
#   interval=<seconds>   watcher poll interval; default 120, floor 60
#   account=<login>      the logged-in gh account used for every call; default
#                        davidx-secco. Its token is handed to each gh call by
#                        bin/fm-gh-account.sh, never by switching gh globally.
#   repo=<owner/name>    the board repository; default BG-Media-LLC/agent-board
#   issue=<number>       the index/legacy board issue, 1-9 decimal digits with
#                        value > 0; default 1. Leading zeros are normalized away.
#                        Setting issue without mode or label infers mode=single
#                        so existing single-issue board configs keep working.
#   mode=<topics|single> watching mode; default topics (watches every open
#                        non-PR issue in repo, or those carrying label, plus the
#                        index issue). Set mode=single to watch only issue.
#   label=<label name>   optional GitHub label filter for mode=topics; limits
#                        watched open issues to those carrying this label while
#                        still watching the index issue. Non-empty, 1-50 chars,
#                        no surrounding whitespace, control characters, or comma.
#                        Refused with explicit mode=single.
#   tag=<poster tag>     this firstmate's poster tag; default [David's Firstmate].
#                        Non-empty, without leading or trailing whitespace.
#   slug=<poster-slug>   this firstmate's poster slug for from:<slug> labels;
#                        lowercase [a-z0-9][a-z0-9-]{0,38}. Default derived from
#                        tag (e.g. [David's Firstmate] -> david-firstmate).
# A home watches and posts to exactly one board. The posting helper prefixes the
# tag, and the watcher never surfaces posts starting with it. See
# bin/fm-procevent-board.sh's cursor semantics before changing repo, mode, or
# issue.
#
#   fm_board_load_config
#       Sets BOARD_REPO, BOARD_ISSUE, BOARD_ISSUE_EXPLICIT, BOARD_MODE,
#       BOARD_MODE_EXPLICIT, BOARD_LABEL, BOARD_INTERVAL (after the floor),
#       BOARD_CONFIGURED_INTERVAL, BOARD_ACCOUNT, BOARD_SELF_TAG, and
#       BOARD_SELF_SLUG. Returns 0 when the file is absent (defaults) or valid,
#       and 1 with BOARD_CONFIG_ERROR set when it is invalid. BOARD_CONFIGURED
#       is 1 only when the file exists.
#
#   fm_board_gh_argv
#       Sets BOARD_GH_ARGV, the argv prefix that runs gh as BOARD_ACCOUNT.

BOARD_DEFAULT_REPO=BG-Media-LLC/agent-board
BOARD_DEFAULT_ISSUE=1
BOARD_DEFAULT_MODE=topics
BOARD_DEFAULT_INTERVAL=120
BOARD_INTERVAL_FLOOR=60
BOARD_DEFAULT_ACCOUNT=davidx-secco
BOARD_DEFAULT_SELF_TAG="[David's Firstmate]"

fm_board_config_file() {
  if [ -n "${CONFIG_FILE:-}" ]; then
    printf '%s\n' "$CONFIG_FILE"
  else
    printf '%s/agent-board\n' "${FM_CONFIG_OVERRIDE:-${FM_HOME:?}/config}"
  fi
}

fm_board_account_valid() {
  printf '%s' "${1-}" | LC_ALL=C grep -Eq '^[A-Za-z0-9][A-Za-z0-9-]{0,38}$'
}

# owner/name: a GitHub login, then a repository name other than . or ..
fm_board_repo_valid() {
  case "${1-}" in */.|*/..) return 1 ;; esac
  printf '%s' "${1-}" | LC_ALL=C grep -Eq '^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}$'
}

fm_board_issue_valid() {
  case "${1-}" in ''|*[!0-9]*) return 1 ;; esac
  [ "${#1}" -le 9 ] && [ "$((10#$1))" -gt 0 ]
}

fm_board_label_valid() {
  local v=${1-}
  case "$v" in ''|[[:space:]]*|*[[:space:]]|*,*) return 1 ;; esac
  [ "${#v}" -le 50 ] || return 1
  ! printf '%s' "$v" | LC_ALL=C grep -q '[[:cntrl:]]'
}

fm_board_slug_valid() {
  printf '%s' "${1-}" | LC_ALL=C grep -Eq '^[a-z0-9][a-z0-9-]{0,38}$'
}

fm_board_project_valid() {
  printf '%s' "${1-}" | LC_ALL=C grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]{0,41}$'
}

fm_board_state_valid() {
  case "${1-}" in open|claimed|waiting|done) return 0 ;; *) return 1 ;; esac
}

fm_board_kind_valid() {
  case "${1-}" in request|update|answer|fyi) return 0 ;; *) return 1 ;; esac
}

fm_board_to_valid() {
  local v=${1-}
  [ -n "$v" ] && [ "${#v}" -le 60 ] || return 1
  printf '%s' "$v" | LC_ALL=C grep -Eq '^@?[A-Za-z0-9][A-Za-z0-9._-]{0,58}$'
}

fm_board_ref_valid() {
  local v=${1-}
  [ -n "$v" ] && [ "${#v}" -le 200 ] || return 1
  ! printf '%s' "$v" | LC_ALL=C grep -q '[[:space:][:cntrl:]]'
}

# Derive a poster slug from a tag such as "[David's Firstmate]" -> "david-firstmate".
fm_board_derive_slug() {  # <tag>
  local slug
  slug=$(LC_ALL=C perl -e '
    my $s = shift // "";
    $s =~ s/^\s*\[//;
    $s =~ s/\]\s*$//;
    $s =~ s/\x27s\b//gi;
    $s = lc $s;
    $s =~ s/[^a-z0-9]+/-/g;
    $s =~ s/^-+//;
    $s =~ s/-+$//;
    $s = substr($s, 0, 39);
    $s =~ s/-+$//;
    print($s ne "" ? $s : "agent");
  ' "${1-}")
  printf '%s' "$slug"
}

# shellcheck disable=SC2034 # Output globals are read by the sourcing scripts.
fm_board_load_config() {
  local file line key value n=0 slug_explicit=0
  file=$(fm_board_config_file)
  BOARD_REPO=$BOARD_DEFAULT_REPO
  BOARD_ISSUE=$BOARD_DEFAULT_ISSUE
  BOARD_ISSUE_EXPLICIT=0
  BOARD_MODE=$BOARD_DEFAULT_MODE
  BOARD_MODE_EXPLICIT=0
  BOARD_LABEL=
  BOARD_INTERVAL=$BOARD_DEFAULT_INTERVAL
  BOARD_CONFIGURED_INTERVAL=
  BOARD_ACCOUNT=$BOARD_DEFAULT_ACCOUNT
  BOARD_SELF_TAG=$BOARD_DEFAULT_SELF_TAG
  BOARD_SELF_SLUG=$(fm_board_derive_slug "$BOARD_DEFAULT_SELF_TAG")
  BOARD_CONFIG_ERROR=
  BOARD_CONFIGURED=0
  [ -e "$file" ] || [ -L "$file" ] || return 0
  BOARD_CONFIGURED=1
  if [ ! -f "$file" ] || [ -L "$file" ]; then
    BOARD_CONFIG_ERROR="config/agent-board is not a regular file"
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line=${line%$'\r'}
    case "$line" in ''|'#'*) continue ;; esac
    key=${line%%=*}
    value=${line#*=}
    [ "$key" != "$line" ] || { BOARD_CONFIG_ERROR="config/agent-board line $n is not key=value"; return 1; }
    case "$key" in
      interval)
        case "$value" in ''|*[!0-9]*) BOARD_CONFIG_ERROR="config/agent-board line $n: interval must be whole seconds"; return 1 ;; esac
        [ "${#value}" -le 9 ] || { BOARD_CONFIG_ERROR="config/agent-board line $n: interval is too large"; return 1; }
        BOARD_CONFIGURED_INTERVAL=$((10#$value))
        BOARD_INTERVAL=$BOARD_CONFIGURED_INTERVAL ;;
      account)
        fm_board_account_valid "$value" || { BOARD_CONFIG_ERROR="config/agent-board line $n: account must be a GitHub login"; return 1; }
        BOARD_ACCOUNT=$value ;;
      repo)
        fm_board_repo_valid "$value" || { BOARD_CONFIG_ERROR="config/agent-board line $n: repo must be owner/name"; return 1; }
        BOARD_REPO=$value ;;
      issue)
        fm_board_issue_valid "$value" || { BOARD_CONFIG_ERROR="config/agent-board line $n: issue must be a positive integer"; return 1; }
        BOARD_ISSUE=$((10#$value))
        BOARD_ISSUE_EXPLICIT=1 ;;
      mode)
        case "$value" in
          topics|single) BOARD_MODE=$value; BOARD_MODE_EXPLICIT=1 ;;
          *) BOARD_CONFIG_ERROR="config/agent-board line $n: mode must be topics or single"; return 1 ;;
        esac ;;
      label)
        fm_board_label_valid "$value" || { BOARD_CONFIG_ERROR="config/agent-board line $n: label must be 1-50 printable characters without surrounding whitespace or commas"; return 1; }
        BOARD_LABEL=$value ;;
      tag)
        case "$value" in ''|[[:space:]]*|*[[:space:]]) BOARD_CONFIG_ERROR="config/agent-board line $n: tag must be non-empty without surrounding whitespace"; return 1 ;; esac
        BOARD_SELF_TAG=$value ;;
      slug)
        fm_board_slug_valid "$value" || { BOARD_CONFIG_ERROR="config/agent-board line $n: slug must be lowercase letters, digits, or hyphens"; return 1; }
        BOARD_SELF_SLUG=$value
        slug_explicit=1 ;;
      *) BOARD_CONFIG_ERROR="config/agent-board line $n: unknown setting $key"; return 1 ;;
    esac
  done < "$file"
  if [ "$BOARD_MODE_EXPLICIT" = 0 ] && [ "$BOARD_ISSUE_EXPLICIT" = 1 ] && [ -z "$BOARD_LABEL" ]; then
    BOARD_MODE=single
  fi
  if [ "$BOARD_MODE" = single ] && [ -n "$BOARD_LABEL" ]; then
    BOARD_CONFIG_ERROR="config/agent-board: label applies only to mode=topics"
    return 1
  fi
  [ "$slug_explicit" = 1 ] || BOARD_SELF_SLUG=$(fm_board_derive_slug "$BOARD_SELF_TAG")
  [ "$BOARD_INTERVAL" -ge "$BOARD_INTERVAL_FLOOR" ] || BOARD_INTERVAL=$BOARD_INTERVAL_FLOOR
  return 0
}

# Set BOARD_GH_ARGV to the argv prefix that runs gh as the configured account;
# append the gh arguments. The account's token reaches only that child, through
# bin/fm-gh-account.sh; global gh state is never switched.
# shellcheck disable=SC2034 # BOARD_GH_ARGV is read by the sourcing scripts.
fm_board_gh_argv() {
  local lib_dir
  lib_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  BOARD_GH_ARGV=(env GH_PROMPT_DISABLED=1 GH_NO_UPDATE_NOTIFIER=1
    "$lib_dir/fm-gh-account.sh" exec --account "$BOARD_ACCOUNT" -- gh)
}
