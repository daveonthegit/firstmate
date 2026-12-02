#!/usr/bin/env bash
# fm-recall.sh - zero-LLM full-text recall over this home's private records.
#
# Usage:
#   fm-recall.sh refresh
#   fm-recall.sh query [--limit N] [--any] [--no-refresh] <words>...
#   fm-recall.sh --help
#
# refresh brings the home's SQLite FTS5 index at state/recall-index.sqlite3 up
#   to date and prints one summary line. Only files whose mtime or size changed
#   since the last refresh are re-read; files that disappeared are dropped.
# query refreshes first (unless --no-refresh), then prints up to N (default 10)
#   BM25-ranked hits, best first, as two lines each:
#     <absolute-path>:<line>  [<kind>]  <section heading>
#         <snippet with matched terms in [brackets]>
#   Every word must match (porter-stemmed, case-insensitive); --any matches any
#   word. Punctuation is ignored, so FTS5 operators cannot be injected.
#
# Indexed sources, all under this home's data directory unless noted:
#   <id>/report.md, <id>/brief.md, <id>/journal.md      kinds report, brief, journal
#   learnings.md, captain.md, captain-shared.md         kinds learnings, captain
#   memory-archive.md (the stow cold tier)              kind memory-archive
#   backlog.md Done section and done-archive.md, one    kind backlog-done
#     chunk per closed item, so resolved captain holds and their recorded
#     decisions are searchable (markdown backlog backend only)
#   <vault>/Journal/**/*.md when `fm-vault.sh path`     kind vault
#     resolves a configured Obsidian vault
# Files are chunked at Markdown headings and into windows of at most 60 lines.
# Symlinks, dot-directories, and files over 8 MiB are skipped. The index is a
# disposable cache: deleting it only costs one full rebuild on the next call.
#
# Exit codes: 0 success or hits printed, 1 no hits, 2 usage or index error.
# Requires python3 whose sqlite3 module has FTS5. No network, no model calls.
#
# Environment: FM_HOME, FM_DATA_OVERRIDE, FM_STATE_OVERRIDE select the home.
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
FM_ROOT=${FM_ROOT_OVERRIDE:-$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd -P)}
FM_HOME=${FM_HOME:-$FM_ROOT}
DATA=${FM_DATA_OVERRIDE:-$FM_HOME/data}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}

die() { printf 'fm-recall: %s\n' "$1" >&2; exit 2; }

[ "$#" -ge 1 ] || { usage >&2; exit 2; }
case "$1" in
  -h|--help) usage; exit 0 ;;
  refresh) [ "$#" -eq 1 ] || die "refresh takes no arguments" ;;
  query) [ "$#" -ge 2 ] || die "query needs at least one word" ;;
  *) die "unknown command: $1 (see fm-recall.sh --help)" ;;
esac

command -v python3 >/dev/null 2>&1 || die "python3 is required"
[ -d "$DATA" ] || die "no data directory at $DATA"

journal=
if vault=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-vault.sh" path 2>/dev/null) \
  && [ -d "$vault/Journal" ] && [ ! -L "$vault/Journal" ]; then
  journal="$vault/Journal"
fi

exec python3 "$SCRIPT_DIR/fm-recall.py" --db "$STATE/recall-index.sqlite3" \
  --data "$DATA" --journal "$journal" "$@"
