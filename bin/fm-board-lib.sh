#!/usr/bin/env bash
# fm-board-lib.sh - the single owner of the agent board configuration, shared by
# the board watcher (bin/fm-procevent-board.sh) and the posting helper
# (bin/fm-board-post.sh).
#
# Sourced, never executed. The caller sets CONFIG_FILE before calling, or
# accepts the default <config>/agent-board under FM_CONFIG_OVERRIDE or FM_HOME.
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
#   mode=<topics|single> Topics watches open non-PR issues and the index.
#                        Single watches only issue. Without mode, topics is
#                        automatic only for BG-Media-LLC/agent-board with no
#                        explicit issue.
#   tag=<poster tag>     this firstmate's poster tag; default [David's Firstmate].
#                        Topic headers use a bracketed tag.
# A home watches and posts to exactly one board. The posting helper prefixes the
# tag, and the watcher never surfaces posts starting with it. See
# bin/fm-procevent-board.sh's cursor semantics before changing repo, mode, or
# issue.
#
#   fm_board_load_config
#       Sets BOARD_REPO, BOARD_ISSUE, BOARD_MODE, BOARD_INTERVAL (after the floor),
#       BOARD_CONFIGURED_INTERVAL, BOARD_ACCOUNT, BOARD_SELF_TAG, and
#       BOARD_SELF_SLUG. Returns 0 when the file is absent (defaults) or valid,
#       and 1 with BOARD_CONFIG_ERROR set when it is invalid. BOARD_CONFIGURED
#       is 1 only when the file exists.
#
#   fm_board_gh_argv
#       Sets BOARD_GH_ARGV, the argv prefix that runs gh as BOARD_ACCOUNT.

BOARD_DEFAULT_REPO=BG-Media-LLC/agent-board
BOARD_DEFAULT_ISSUE=1
# shellcheck disable=SC2034 # Shared by the posting and watcher scripts.
BOARD_HEADER_TAG='\[[^\[\][:cntrl:]\p{Zl}\p{Zp}]{1,80}\]'
# shellcheck disable=SC2034 # Shared by the posting and watcher scripts.
BOARD_HEADER_KIND='(?:request|update|answer|fyi)'
# shellcheck disable=SC2034 # Shared by the posting and watcher scripts.
BOARD_HEADER_TO='[a-z0-9][a-z0-9-]{0,38}'
# shellcheck disable=SC2034 # Shared by the posting and watcher scripts.
BOARD_HEADER_REF='[^\s[:cntrl:]]{1,200}'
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
  local LC_ALL=C pattern='^[A-Za-z0-9][A-Za-z0-9-]{0,38}$'
  [[ ${1-} =~ $pattern ]]
}

# owner/name: a GitHub login, then a repository name other than . or ..
fm_board_repo_valid() {
  case "${1-}" in */.|*/..) return 1 ;; esac
  local LC_ALL=C pattern='^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}$'
  [[ ${1-} =~ $pattern ]]
}

fm_board_issue_valid() {
  case "${1-}" in ''|*[!0-9]*) return 1 ;; esac
  [ "${#1}" -le 9 ] && [ "$((10#$1))" -gt 0 ]
}

fm_board_project_valid() {
  local LC_ALL=C pattern='^[A-Za-z0-9][A-Za-z0-9._-]{0,41}$'
  [[ ${1-} =~ $pattern ]]
}

fm_board_state_valid() {
  case "${1-}" in open|claimed|waiting|done) return 0 ;; *) return 1 ;; esac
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
  local file line key value n=0 issue_explicit=0 mode=
  file=$(fm_board_config_file)
  BOARD_REPO=$BOARD_DEFAULT_REPO
  BOARD_ISSUE=$BOARD_DEFAULT_ISSUE
  BOARD_MODE=topics
  BOARD_INTERVAL=$BOARD_DEFAULT_INTERVAL
  BOARD_CONFIGURED_INTERVAL=
  BOARD_ACCOUNT=$BOARD_DEFAULT_ACCOUNT
  BOARD_SELF_TAG=$BOARD_DEFAULT_SELF_TAG
  BOARD_CONFIG_ERROR=
  BOARD_CONFIGURED=0
  if [ ! -e "$file" ] && [ ! -L "$file" ]; then
    BOARD_SELF_SLUG=$(fm_board_derive_slug "$BOARD_SELF_TAG")
    return 0
  fi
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
        issue_explicit=1 ;;
      mode)
        case "$value" in
          topics|single) mode=$value ;;
          *) BOARD_CONFIG_ERROR="config/agent-board line $n: mode must be topics or single"; return 1 ;;
        esac ;;
      tag)
        case "$value" in ''|[[:space:]]*|*[[:space:]]) BOARD_CONFIG_ERROR="config/agent-board line $n: tag must be non-empty without surrounding whitespace"; return 1 ;; esac
        BOARD_SELF_TAG=$value ;;
      *) BOARD_CONFIG_ERROR="config/agent-board line $n: unknown setting $key"; return 1 ;;
    esac
  done < "$file"
  if [ -n "$mode" ]; then
    BOARD_MODE=$mode
  elif [ "$issue_explicit" = 1 ] || ! (shopt -s nocasematch; [[ "$BOARD_REPO" = "$BOARD_DEFAULT_REPO" ]]); then
    BOARD_MODE=single
  fi
  BOARD_SELF_SLUG=$(fm_board_derive_slug "$BOARD_SELF_TAG")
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
