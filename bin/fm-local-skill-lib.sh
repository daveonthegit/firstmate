#!/usr/bin/env bash
# fm-local-skill-lib.sh - shared helpers for user-owned local skills.
#
# Sourced by bin/fm-skill-distill.sh and bin/fm-skill-curator.sh; not run
# directly. A local skill is a directory under <home_root>/.agents/skills/
# that holds a SKILL.md, has nothing in the home clone's git index, and is
# ignored through that clone's repository-local exclude file (the destination
# the stow skill's offload flow defines). home_root is $FM_HOME when set and
# otherwise the Firstmate code root.
#
# Records (all under this home's data/, gitignored):
#   data/skill-drafts/<name>/        staged draft awaiting captain approval
#   data/skill-drafts/<name>.source  draft provenance (task id, sources, time)
#   data/skill-drafts/.rejected/     rejected drafts, never deleted
#   data/local-skills/usage.tsv      append-only ledger:
#                                    <epoch>\t<event>\t<name>[\t<detail>]
#                                    events: installed used archived restored
#   data/local-skills/pinned         one pinned skill name per line
#   data/local-skills/archive/       archived skills, <name>-<UTCstamp>/
#
# Every mutation is a copy-then-rename or an append; nothing here deletes a
# skill or a draft.

fm_local_skill_err() {
  printf '%s: %s\n' "${FM_LOCAL_SKILL_PROG:-local-skill}" "$1" >&2
}

# Name rules follow the agentskills.io specification: 1-64 characters of
# lowercase letters, digits, and hyphens, no leading, trailing, or doubled
# hyphen.
fm_local_skill_valid_name() {
  local name=$1
  [ "${#name}" -ge 1 ] && [ "${#name}" -le 64 ] || return 1
  case "$name" in
    -*|*-|*--*) return 1 ;;
    *[!a-z0-9-]*) return 1 ;;
  esac
  return 0
}

fm_local_skill_home_root() {
  printf '%s\n' "${FM_HOME:-$FM_ROOT}"
}

# fm_local_skill_require_git <home_root>: the home must be a git work tree so
# the index and exclude checks have something to answer against.
fm_local_skill_require_git() {
  if ! git -C "$1" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    fm_local_skill_err "home root $1 is not a git work tree; local skills need its repository-local exclude file"
    return 1
  fi
}

fm_local_skill_exclude_file() {
  local root=$1 path
  path=$(git -C "$root" rev-parse --git-path info/exclude) || return 1
  case "$path" in
    /*) printf '%s\n' "$path" ;;
    *) printf '%s/%s\n' "$root" "$path" ;;
  esac
}

fm_local_skill_exclude_line() {
  printf '/.agents/skills/%s/\n' "$1"
}

# fm_local_skill_tracked <home_root> <name>: true when anything under the
# skill path is in the index.
fm_local_skill_tracked() {
  [ -n "$(git -C "$1" ls-files -- ".agents/skills/$2" 2>/dev/null)" ]
}

# fm_local_skill_is_local <home_root> <name>: an installed, untracked, ignored
# skill directory.
fm_local_skill_is_local() {
  local root=$1 name=$2
  [ -f "$root/.agents/skills/$name/SKILL.md" ] && [ ! -L "$root/.agents/skills/$name" ] || return 1
  ! fm_local_skill_tracked "$root" "$name" || return 1
  git -C "$root" check-ignore -q -- ".agents/skills/$name/SKILL.md"
}

# fm_local_skill_list <home_root>: print each local skill name, sorted.
fm_local_skill_list() {
  local root=$1 dir name
  [ -d "$root/.agents/skills" ] || return 0
  for dir in "$root"/.agents/skills/*/; do
    [ -d "$dir" ] || continue
    name=$(basename "$dir")
    fm_local_skill_valid_name "$name" || continue
    fm_local_skill_is_local "$root" "$name" && printf '%s\n' "$name"
  done
  return 0
}

# fm_local_skill_frontmatter <file>: print the YAML frontmatter body (between
# the leading --- and the next ---); nonzero when there is none.
fm_local_skill_frontmatter() {
  awk 'NR==1 { if ($0 != "---") exit 2; next }
       $0 == "---" { found=1; exit 0 }
       { print }
       END { if (!found) exit 2 }' "$1"
}

# fm_local_skill_field <frontmatter-text> <key>: print a top-level scalar,
# joining a folded or literal block's indented continuation lines with spaces.
fm_local_skill_field() {
  printf '%s\n' "$1" | awk -v key="$2" '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    capturing {
      if ($0 ~ /^[ \t]+/ ) { v = trim($0); if (v != "") out = (out == "" ? v : out " " v); next }
      exit
    }
    index($0, key ":") == 1 {
      v = trim(substr($0, length(key) + 2))
      if (v ~ /^[>|][-+]?$/) { capturing = 1; next }
      if (v ~ /^".*"$/ || v ~ /^\x27.*\x27$/) v = substr(v, 2, length(v) - 2)
      out = v
      exit
    }
    END { print out }'
}

# fm_local_skill_validate <skill-dir> <expected-name>: agentskills.io
# frontmatter check plus the draft-placeholder gate.
fm_local_skill_validate() {
  local dir=$1 expected=$2 fm name desc
  if [ ! -f "$dir/SKILL.md" ] || [ -L "$dir/SKILL.md" ]; then
    fm_local_skill_err "$dir/SKILL.md is missing or not a regular file"
    return 1
  fi
  if ! fm=$(fm_local_skill_frontmatter "$dir/SKILL.md"); then
    fm_local_skill_err "$dir/SKILL.md has no --- frontmatter block"
    return 1
  fi
  name=$(fm_local_skill_field "$fm" name)
  desc=$(fm_local_skill_field "$fm" description)
  if [ "$name" != "$expected" ]; then
    fm_local_skill_err "frontmatter name '$name' does not match directory name '$expected'"
    return 1
  fi
  if [ -z "$desc" ] || [ "${#desc}" -gt 1024 ]; then
    fm_local_skill_err "frontmatter description must be 1-1024 characters (got ${#desc})"
    return 1
  fi
  if grep -qF 'fm-distill:todo' "$dir/SKILL.md"; then
    fm_local_skill_err "$dir/SKILL.md still holds fm-distill:todo placeholders; write the distilled procedure first"
    return 1
  fi
  return 0
}

# fm_local_skill_exclude_remove <exclude-file> <line>: drop exact matches.
fm_local_skill_exclude_remove() {
  local file=$1 line=$2 tmp
  [ -f "$file" ] || return 0
  grep -qxF -- "$line" "$file" || return 0
  tmp="$file.fm-local-skill.$$"
  grep -vxF -- "$line" "$file" > "$tmp" || true
  mv -f "$tmp" "$file"
}

# fm_local_skill_install <home_root> <src-dir> <name>: copy src-dir into
# .agents/skills/<name>/ as a local skill. Order mirrors the stow offload
# migration: index and collision checks, exclude line, ignore verification,
# then the content. Any failure removes what this call wrote.
fm_local_skill_install() {
  local root=$1 src=$2 name=$3 rel exclude line added=0 tmp dest
  rel=".agents/skills/$name"
  dest="$root/$rel"
  fm_local_skill_require_git "$root" || return 1
  if fm_local_skill_tracked "$root" "$name"; then
    fm_local_skill_err "$rel is tracked in the home clone; a local skill may not shadow tracked material"
    return 1
  fi
  if [ -e "$dest" ] || [ -L "$dest" ]; then
    fm_local_skill_err "$rel already exists; pick another name or archive the existing skill first"
    return 1
  fi
  exclude=$(fm_local_skill_exclude_file "$root") || {
    fm_local_skill_err "could not resolve the repository-local exclude file for $root"
    return 1
  }
  line=$(fm_local_skill_exclude_line "$name")
  mkdir -p "$(dirname "$exclude")" || return 1
  if ! { [ -f "$exclude" ] && grep -qxF -- "$line" "$exclude"; }; then
    if [ -s "$exclude" ] && [ -n "$(tail -c 1 "$exclude")" ]; then
      printf '\n' >> "$exclude" || return 1
    fi
    printf '%s\n' "$line" >> "$exclude" || return 1
    added=1
  fi
  if ! git -C "$root" check-ignore -q -- "$rel/SKILL.md"; then
    [ "$added" -eq 0 ] || fm_local_skill_exclude_remove "$exclude" "$line"
    fm_local_skill_err "$rel/SKILL.md is not ignored after adding '$line' to $exclude; a negation rule may re-include it"
    return 1
  fi
  mkdir -p "$root/.agents/skills" || return 1
  tmp="$root/.agents/skills/.fm-install-$name.$$"
  if ! cp -R "$src" "$tmp" || ! mv "$tmp" "$dest"; then
    rm -rf "$tmp"
    [ "$added" -eq 0 ] || fm_local_skill_exclude_remove "$exclude" "$line"
    fm_local_skill_err "could not place $rel"
    return 1
  fi
  return 0
}

fm_local_skill_ledger() {
  printf '%s/local-skills/usage.tsv\n' "$DATA"
}

# fm_local_skill_record <event> <name> [detail]
fm_local_skill_record() {
  local ledger
  ledger=$(fm_local_skill_ledger)
  mkdir -p "$(dirname "$ledger")" || return 1
  if [ -n "${3:-}" ]; then
    printf '%s\t%s\t%s\t%s\n' "$(date +%s)" "$1" "$2" "$3" >> "$ledger"
  else
    printf '%s\t%s\t%s\n' "$(date +%s)" "$1" "$2" >> "$ledger"
  fi
}

fm_local_skill_mtime() {
  stat -f %m "$1" 2>/dev/null || stat -c %Y "$1" 2>/dev/null
}

fm_local_skill_date() {
  date -u -r "$1" +%Y-%m-%d 2>/dev/null || date -u -d "@$1" +%Y-%m-%d 2>/dev/null
}

fm_local_skill_stamp() {
  date -u +%Y%m%dT%H%M%SZ
}
