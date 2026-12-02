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
  local exclude=$1
  mkdir -p "$(dirname "$exclude")" || return 1
  exec 9<>"$exclude.fm-local-skills.lock" || return 1
  perl -MFcntl=LOCK_EX -e '
    flock(STDIN, LOCK_EX) or die "could not lock repository exclusions: $!\n";
  ' <&9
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
