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

# Publish the prepared owner directory directly on Git Bash, where ln -s can
# create a copy instead of the symlink that the ordinary lock verifies.
fm_git_exclude_directory_lock() {
  local lock=$1 seconds=$2 owner deadline
  deadline=$((SECONDS + seconds))
  owner=$(fm_lock_owner_dir "$lock") || return 1
  if fm_lock_prepare_owner "$owner"; then
    while :; do
      mv -T -- "$owner" "$lock" 2>/dev/null && return 0
      [ "$SECONDS" -lt "$deadline" ] || break
      fm_lock_reap_dead_link "$lock" || sleep 0.1
    done
  fi
  fm_lock_discard_owner "$owner"
  return 1
}

fm_git_exclude_lock() {
  local exclude=$1 lock="$1.fm-local-skills.lock.d" parent acquire=fm_lock_acquire_wait_max
  parent=$(dirname "$exclude") || return 1
  mkdir -p "$parent" || return 1
  local STATE=${STATE:-$parent}
  if ! declare -F fm_lock_acquire_wait_max >/dev/null; then
    local FM_STATE_OVERRIDE=$STATE FM_ROOT FM_HOME FM_WAKE_QUEUE FM_WAKE_QUEUE_LOCK
    # shellcheck source=bin/fm-wake-lib.sh
    . "$FM_GIT_EXCLUDE_LIB_DIR/fm-wake-lib.sh" || return 1
  fi
  case "$_FM_UNAME" in
    MINGW*|MSYS*) acquire=fm_git_exclude_directory_lock ;;
  esac
  if ! "$acquire" "$lock" 30; then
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
