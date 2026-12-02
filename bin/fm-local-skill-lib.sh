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
# Private records (relative to the home, outside synced data/):
#   state/local-skills/drafts/<name>/  SKILL.md and its task provenance (source)
#   state/local-skills/usage.tsv       <epoch>\t<event>\t<name>[\t<detail>]
#                                     events: installed used restored
#   state/local-skills/pinned          one pinned skill name per line
#   state/local-skills/archive/        archived skills, <name>-<UTCstamp>/
#
# These commands use Ruby with its standard Psych library for YAML.

fm_local_skill_err() {
  printf '%s: %s\n' "${FM_LOCAL_SKILL_PROG:-local-skill}" "$1" >&2
}

# Name rules follow the agentskills.io specification: 1-64 characters of
# lowercase letters, digits, and hyphens, no leading, trailing, or doubled
# hyphen.
fm_local_skill_valid_name() {
  local name=$1 LC_ALL=C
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

fm_local_skill_lock() {
  local exclude
  exclude=$(fm_local_skill_exclude_file "$ROOT_DIR") || return 1
  mkdir -p "$(dirname "$exclude")" || return 1
  exec 9>>"$exclude.fm-local-skills.lock" || return 1
  ruby -e 'abort "could not lock local skill mutations" unless File.for_fd(9).flock(File::LOCK_EX)'
}

fm_local_skill_exclude_line() {
  printf '/.agents/skills/%s/\n' "$1"
}

fm_local_skill_private_state() {
  local path
  fm_local_skill_require_git "$ROOT_DIR" || return 1
  for path in "$ROOT_DIR/state" "$SKILL_STATE" "$SKILL_STATE/drafts" "$SKILL_STATE/archive"; do
    if [ -L "$path" ]; then
      fm_local_skill_err "private skill state cannot use symlink $path"
      return 1
    fi
  done
  fm_local_skill_ignored_dir "$ROOT_DIR" state/local-skills
}

fm_local_skill_ignored_dir() {
  local tracked
  tracked=$(git -C "$1" ls-files -- "$2") || return 1
  if [ -n "$tracked" ] || ! git -C "$1" check-ignore -q -- "$2/"; then
    fm_local_skill_err "$2/ is not ignored as an untracked directory"
    return 1
  fi
}

fm_local_skill_has_file() {
  [ -d "$1" ] && [ ! -L "$1" ] && [ -f "$1/SKILL.md" ] && [ ! -L "$1/SKILL.md" ]
}

fm_local_skill_is_local() {
  local root=$1 rel=".agents/skills/$2"
  fm_local_skill_has_file "$root/$rel" && fm_local_skill_ignored_dir "$root" "$rel" 2>/dev/null
}

fm_local_skill_list() {
  local root=$1 dir name LC_ALL=C
  for dir in "$root"/.agents/skills/*; do
    name=${dir##*/}
    fm_local_skill_valid_name "$name" || continue
    fm_local_skill_is_local "$root" "$name" && printf '%s\n' "$name"
  done
  return 0
}

fm_local_skill_review() {
  ruby -rpsych -rdigest - "$@" <<'RUBY'
file, name, approved_digest = ARGV
begin
  bytes = File.binread(file)
  digest = Digest::SHA256.hexdigest(bytes)
  if approved_digest && approved_digest != digest
    abort "draft changed since review, or the approval digest is incorrect"
  end

  opening, frontmatter, body = bytes.force_encoding(Encoding::UTF_8).split(/^---[ \t]*\r?\n/, 3)
  raise ArgumentError, "missing YAML frontmatter" unless opening == "" && body
  raise ArgumentError, "procedure body must contain non-whitespace text" unless body.match?(/[^[:space:]]/)

  document = Psych.parse_stream(frontmatter)
  raise ArgumentError, "expected one YAML document" unless document.children.size == 1
  document.each do |node|
    next unless node.is_a?(Psych::Nodes::Mapping)

    keys = node.children.each_slice(2).map do |key, _|
      raise ArgumentError, "expected scalar YAML keys" unless key.is_a?(Psych::Nodes::Scalar)

      key.value
    end
    raise ArgumentError, "duplicate YAML key" unless keys.uniq == keys
  end

  fields = Psych.safe_load(frontmatter)
  unless fields.is_a?(Hash) && fields.size == 2 && fields.key?("name") && fields.key?("description")
    raise ArgumentError, "draft frontmatter must contain only name and description"
  end
  unless fields["name"] == name
    raise ArgumentError, "frontmatter name must be a string matching the skill name"
  end
  description = fields["description"]
  unless description.is_a?(String) && description.match?(/[^[:space:]]/) &&
         description.length <= 1024 && !description.match?(/[\r\n\u0085\u2028\u2029]/)
    raise ArgumentError, "frontmatter description must be one non-empty line of 1-1024 characters"
  end
  unless approved_digest
    STDOUT.binmode
    STDOUT.write(bytes)
    puts "\napproval_digest=#{digest}"
  end
rescue ArgumentError, Psych::Exception, SystemCallError => error
  abort "#{file}: #{error.message}"
end
RUBY
}

fm_local_skill_rename() {
  ruby -e '
    source, destination = ARGV
    abort "#{destination} already exists" if File.exist?(destination) || File.symlink?(destination)
    File.rename(source, destination)
  ' -- "$1" "$2"
}

# fm_local_skill_exclude_remove <exclude-file> <line>: drop exact matches.
fm_local_skill_exclude_remove() {
  local file=$1 line=$2 tmp
  tmp=$(mktemp "$file.fm-local-skill.XXXXXX") || return 1
  if { grep -vxF -- "$line" "$file" > "$tmp" || [ "$?" -eq 1 ]; } && mv -f "$tmp" "$file"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

fm_local_skill_install() (
  local src=$1 name=$2 event=$3 detail=$4 digest=${5:-}
  local rel=".agents/skills/$2" exclude line added=0 needs_rule=0 tmp='' placement dest
  dest="$ROOT_DIR/$rel"
  if [ -e "$dest" ] || [ -L "$dest" ]; then
    fm_local_skill_err "$rel already exists; pick another name or archive the existing skill first"
    return 1
  fi
  exclude=$(fm_local_skill_exclude_file "$ROOT_DIR") || return 1
  line=$(fm_local_skill_exclude_line "$name")
  mkdir -p "$ROOT_DIR/.agents/skills" || return 1
  trap '
    rc=$?
    if [ -n "$tmp" ]; then rm -rf "$tmp"; fi
    if [ "$rc" -ne 0 ] && [ "$added" -eq 1 ] && [ ! -e "$dest" ] && [ ! -L "$dest" ]; then
      fm_local_skill_exclude_remove "$exclude" "$line" ||
        fm_local_skill_err "could not remove the unused rule for $rel from $exclude"
    fi
  ' EXIT

  fm_local_skill_has_file "$src" || return 1
  placement=$src
  if [ "$event" = installed ]; then
    tmp=$(mktemp -d "$SKILL_STATE/.install.XXXXXX") || return 1
    placement="$tmp/skill"
    mkdir "$placement" && cp "$src/SKILL.md" "$placement/SKILL.md" || return 1
    fm_local_skill_review "$placement/SKILL.md" "$name" "$digest" || return 1
  fi
  if [ -e "$exclude" ]; then
    grep -qxF -- "$line" "$exclude" || {
      [ "$?" -eq 1 ] || return 1
      needs_rule=1
    }
  else
    needs_rule=1
  fi
  if [ "$needs_rule" -eq 1 ]; then
    if [ -s "$exclude" ] && [ -n "$(tail -c 1 "$exclude")" ]; then
      printf '\n' >> "$exclude" || return 1
    fi
    printf '%s\n' "$line" >> "$exclude" || return 1
    added=1
  fi
  fm_local_skill_ignored_dir "$ROOT_DIR" "$rel" || return 1
  fm_local_skill_rename "$placement" "$dest" || return 1
  if ! fm_local_skill_record "$event" "$name" "$detail"; then
    if ! fm_local_skill_rename "$dest" "$placement"; then
      fm_local_skill_err "'$name' remains installed but $event could not be recorded"
      return 1
    fi
    fm_local_skill_err "could not record $event for '$name'; the skill was not installed"
    return 1
  fi
)

fm_local_skill_record() {
  local ledger="$SKILL_STATE/usage.tsv" now
  if [ -L "$ledger" ]; then
    fm_local_skill_err "usage ledger cannot be a symlink"
    return 1
  fi
  mkdir -p "$SKILL_STATE" || return 1
  now=$(date +%s) || return 1
  if [ -n "${3:-}" ]; then
    printf '%s\t%s\t%s\t%s\n' "$now" "$1" "$2" "$3" >> "$ledger"
  else
    printf '%s\t%s\t%s\n' "$now" "$1" "$2" >> "$ledger"
  fi
}

fm_local_skill_mtime() {
  if [ "$(uname)" = Darwin ]; then
    /usr/bin/stat -f %m "$1"
  else
    stat -c %Y "$1"
  fi
}

fm_local_skill_date() {
  if [ "$(uname)" = Darwin ]; then
    date -u -r "$1" +%Y-%m-%d
  else
    date -u -d "@$1" +%Y-%m-%d
  fi
}

fm_local_skill_stamp() {
  date -u +%Y%m%dT%H%M%SZ
}
