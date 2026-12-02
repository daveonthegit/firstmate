#!/usr/bin/env bash

FM_GIT_EXCLUDE_LIB_DIR=${BASH_SOURCE[0]%/*}

fm_git_exclude_file() {
  local root=$1 path
  path=$(git -C "$root" rev-parse --git-path info/exclude) || return 1
  [ -n "$path" ] || return 1
  case "$path" in
    /*|[A-Za-z]:/*) printf '%s\n' "$path" ;;
    *) printf '%s/%s\n' "$root" "$path" ;;
  esac
}

fm_git_exclude_lock() {
  local exclude=$1 lock="$1.fm-local-skills.lock.d" parent
  parent=$(dirname "$exclude") || return 1
  mkdir -p "$parent" || return 1
  local STATE=${STATE:-$parent}
  if ! declare -F fm_lock_acquire_wait_max >/dev/null; then
    local FM_STATE_OVERRIDE=$STATE FM_ROOT FM_HOME FM_WAKE_QUEUE FM_WAKE_QUEUE_LOCK
    # shellcheck source=bin/fm-wake-lib.sh
    . "$FM_GIT_EXCLUDE_LIB_DIR/fm-wake-lib.sh" || return 1
  fi
  if ! fm_lock_acquire_wait_max "$lock" 30; then
    printf 'could not acquire repository exclusion lock %s\n' "$lock" >&2
    return 1
  fi
  FM_GIT_EXCLUDE_LOCK_DIR=$lock
  trap 'fm_lock_release "$FM_GIT_EXCLUDE_LOCK_DIR" || true' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

fm_git_exclude_append() {
  local exclude=$1 line=$2 last
  if [ -e "$exclude" ]; then
    if grep -qxF -- "$line" "$exclude"; then
      return 0
    else
      [ "$?" -eq 1 ] || return 1
    fi
  fi
  if [ -s "$exclude" ]; then
    last=$(tail -c 1 "$exclude") || return 1
    [ -z "$last" ] || printf '\n' >> "$exclude" || return 1
  fi
  printf '%s\n' "$line" >> "$exclude" || return 1
  printf '%s\n' added
}
