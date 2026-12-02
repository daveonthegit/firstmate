#!/usr/bin/env bash
# fm-recall.sh - zero-LLM full-text recall over this home's private records.
#
# Usage:
#   fm-recall.sh query <words>...
#   fm-recall.sh --help
#
# query incrementally updates the private SQLite FTS5 index at
#   $FM_HOME/state/recall-index.sqlite3, then prints up to 10 BM25-ranked hits:
#     <absolute-path>:<line>  [<kind>]
#         <snippet with matched terms in [brackets]>
#   The locator line ends with the section heading or task title when available.
#   It points to the first body match, or to the heading for a heading-only hit.
#   The ranked snippet can show a different passage in the same chunk.
#   Beads hits use beads:<id>:<line>, counting from line 1 of the decoded
#   body returned by `fm-tasks-axi.sh show <id> --full`.
#   Every word must match in the same indexed chunk (Porter-stemmed, case-insensitive).
#   Punctuation separates words. FTS5 operators are treated as plain text.
#
# Indexed sources under the selected data directory unless noted:
#   <id>/report.md, <id>/brief.md, <id>/journal.md      kinds report, brief, journal
#   learnings.md, captain.md, captain-shared.md         kinds learnings, captain
#   memory-archive.md (the stow cold tier)              kind memory-archive
#   Eligible captain resolutions from the active        kind backlog-done
#     backlog (Markdown or Beads) and the retained Markdown Done archive
#   <vault>/Journal/**/*.md when `fm-vault.sh path`     kind vault
#     resolves a configured Obsidian vault
# Recall reads the configured Markdown Done archive or defaults to
# done-archive.md in the selected data directory, including after a Beads
# migration. Relative archive paths start at the data directory's parent.
# The archive must resolve inside the selected home or that backlog root.
# Recall checks both newer and older recorded resolutions against the task's
# current status. Release and forge-release resolutions require a task with
# no captain hold. Other resolutions require a done task. Decision hits
# display the task title and match only decision text or reconciliation evidence.
# Ordinary Markdown is split at headings. All chunks span at most 60 lines.
# Source records are read-only. Symlinked records and dot-directories are
# skipped. Removing the disposable index triggers a rebuild on the next query.
#
# Exit codes: 0 hits printed or help, 1 no hits, 2 usage or index error.
# Requires Python 3.11+ with SQLite FTS5, plus tasks-axi for a Beads backlog.
# No network or model calls from recall.
#
# Environment: FM_HOME selects the home. Recall uses that home's state/ for
# its index and config/ for its vault setting, regardless of FM_STATE_OVERRIDE
# or FM_CONFIG_OVERRIDE.
# FM_DATA_OVERRIDE can select a relocated data directory, including a directly
# named external directory. Relative overrides start at the caller's working
# directory. An override beneath either spelling of the home (logical or
# resolved) must stay within it after symlink resolution. Unset or rejected
# overrides use FM_HOME/data.
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
FM_ROOT=${FM_ROOT_OVERRIDE:-$SCRIPT_DIR/..}

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}

die() { printf 'fm-recall: %s\n' "$1" >&2; exit 2; }

[ "$#" -ge 1 ] || { usage >&2; exit 2; }
case "$1" in
  --help) usage; exit 0 ;;
  query) [ "$#" -ge 2 ] || die "query needs at least one word" ;;
  *) die "unknown command: $1 (see fm-recall.sh --help)" ;;
esac
shift

PYTHON=
for candidate in python3 python3.14 python3.13 python3.12 python3.11; do
  if command -v "$candidate" >/dev/null 2>&1 &&
    "$candidate" -c 'import sys; sys.exit(sys.version_info < (3, 11))' >/dev/null 2>&1; then
    PYTHON=$candidate
    break
  fi
done
[ -n "$PYTHON" ] || die "Python 3.11+ is required"
HOME_LOGICAL=$(CDPATH='' cd -L -- "${FM_HOME:-$FM_ROOT}" && pwd -L) || die "cannot resolve FM_HOME"
FM_HOME=$(CDPATH='' cd -P -- "$HOME_LOGICAL" && pwd -P) || die "cannot resolve FM_HOME"
# shellcheck source=bin/fm-backlog-transition-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
DATA=
if [ -n "${FM_DATA_OVERRIDE:-}" ] &&
  fm_backlog_directory_present "$FM_DATA_OVERRIDE" "data directory" &&
  override=$(CDPATH='' cd -L -- "$FM_DATA_OVERRIDE" 2>/dev/null && pwd -L); then
  DATA=$(fm_backlog_data_absolute "$FM_DATA_OVERRIDE" 2>/dev/null) || DATA=
  case "$override" in
    "$HOME_LOGICAL"|"${HOME_LOGICAL%/}"/*|"$FM_HOME"|"${FM_HOME%/}"/*)
      case "$DATA" in
        "$FM_HOME"|"${FM_HOME%/}"/*) ;;
        *) DATA= ;;
      esac
      ;;
  esac
fi
if [ -z "$DATA" ]; then
  fm_backlog_directory_present "$FM_HOME/data" "data directory" ||
    die "$FM_BACKLOG_TRANSITION_ERROR"
  DATA=$(fm_backlog_data_absolute "$FM_HOME/data") || die "cannot resolve data directory"
fi
FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" exec "$PYTHON" "$SCRIPT_DIR/fm-recall.py" "$@"
