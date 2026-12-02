#!/usr/bin/env bash

fm_git_exclude_file() {
  local root=$1 path
  path=$(git -C "$root" rev-parse --git-path info/exclude) || return 1
  [ -n "$path" ] || return 1
  case "$path" in
    /*) printf '%s\n' "$path" ;;
    *) printf '%s/%s\n' "$root" "$path" ;;
  esac
}

fm_git_exclude_lock() {
  local exclude=$1 lock="$1.fm-local-skills.lock.d" deadline=$((SECONDS + 30))
  mkdir -p "$(dirname "$exclude")" || return 1
  until mkdir "$lock" 2>/dev/null; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      printf 'could not acquire repository exclusion lock %s\n' "$lock" >&2
      return 1
    fi
    sleep 0.1
  done
  FM_GIT_EXCLUDE_LOCK_DIR=$lock
  trap 'rmdir "$FM_GIT_EXCLUDE_LOCK_DIR" || true' EXIT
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
