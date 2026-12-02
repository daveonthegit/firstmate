#!/usr/bin/env python3
"""SQLite FTS5 index engine for fm-recall.sh.

The shell wrapper owns the public command line and home resolution.
This helper owns the source walk, chunking, the incremental mtime refresh,
and ranked queries. It makes no network and no model calls.
"""

from __future__ import annotations

import argparse
import os
import re
import sqlite3
import stat
import sys
from dataclasses import dataclass
from typing import Iterator

SCHEMA_VERSION = 1
MAX_FILE_BYTES = 8 * 1024 * 1024
WINDOW_LINES = 60
HEADING = re.compile(r"^#{1,6}\s+(.*\S)\s*$")
FENCE = re.compile(r"^\s*(```|~~~)")
DONE_ITEM = re.compile(r"^- \[[xX]\] ")
TOP_SECTION = re.compile(r"^## ")
WORD = re.compile(r"\w+", re.UNICODE)
TASK_FILES = (("report.md", "report"), ("brief.md", "brief"), ("journal.md", "journal"))
HOME_FILES = (
    ("learnings.md", "learnings"),
    ("captain.md", "captain"),
    ("captain-shared.md", "captain"),
    ("memory-archive.md", "memory-archive"),
)


class RecallError(RuntimeError):
    pass


@dataclass
class Source:
    path: str
    kind: str
    mtime_ns: int
    size: int


@dataclass
class Chunk:
    line: int
    title: str
    body: str


def regular_file(path: str) -> os.stat_result | None:
    """Stat a regular, non-symlink file within the size cap, else None."""
    try:
        st = os.lstat(path)
    except OSError:
        return None
    if not stat.S_ISREG(st.st_mode) or st.st_size > MAX_FILE_BYTES:
        return None
    return st


def plain_dirs(parent: str) -> Iterator[os.DirEntry]:
    try:
        entries = sorted(os.scandir(parent), key=lambda e: e.name)
    except OSError:
        return
    for entry in entries:
        if entry.is_dir(follow_symlinks=False) and not entry.name.startswith("."):
            yield entry


def add_source(found: dict[str, Source], path: str, kind: str) -> None:
    st = regular_file(path)
    if st is not None:
        found[path] = Source(path, kind, st.st_mtime_ns, st.st_size)


def collect_sources(data: str, journal: str | None) -> dict[str, Source]:
    found: dict[str, Source] = {}
    for name, kind in HOME_FILES:
        add_source(found, os.path.join(data, name), kind)
    add_source(found, os.path.join(data, "backlog.md"), "backlog-done")
    add_source(found, os.path.join(data, "done-archive.md"), "backlog-done")
    for entry in plain_dirs(data):
        for name, kind in TASK_FILES:
            add_source(found, os.path.join(entry.path, name), kind)
    if journal:
        stack = [journal]
        while stack:
            current = stack.pop()
            for entry in plain_dirs(current):
                stack.append(entry.path)
            try:
                names = sorted(os.listdir(current))
            except OSError:
                continue
            for name in names:
                if name.endswith(".md") and not name.startswith("."):
                    add_source(found, os.path.join(current, name), "vault")
    return found


def read_lines(path: str) -> list[str]:
    with open(path, "rb") as handle:
        return handle.read().decode("utf-8", errors="replace").splitlines()


def windowed(start: int, title: str, lines: list[str]) -> Iterator[Chunk]:
    for offset in range(0, len(lines), WINDOW_LINES):
        part = lines[offset:offset + WINDOW_LINES]
        lead = 0
        while lead < len(part) and not part[lead].strip():
            lead += 1
        body = "\n".join(part[lead:]).rstrip()
        if body:
            yield Chunk(start + offset + lead, title, body)


def chunk_markdown(lines: list[str]) -> Iterator[Chunk]:
    """Split at headings outside code fences, then into bounded windows."""
    start, title, current, fenced = 1, "", [], False
    for number, line in enumerate(lines, 1):
        if FENCE.match(line):
            fenced = not fenced
        match = None if fenced else HEADING.match(line)
        if match and current:
            yield from windowed(start, title, current)
            start, current = number, []
        if match:
            title = match.group(1)
        current.append(line)
    yield from windowed(start, title, current)


def chunk_done_items(lines: list[str], whole_file: bool) -> Iterator[Chunk]:
    """One chunk per closed backlog item; backlog.md only inside its Done section."""
    in_done = whole_file
    start, current = 0, []

    def flush() -> Iterator[Chunk]:
        if current:
            title = DONE_ITEM.sub("", current[0])[:120]
            yield from windowed(start, title, current)

    for number, line in enumerate(lines, 1):
        if TOP_SECTION.match(line):
            yield from flush()
            current = []
            if not whole_file:
                in_done = line.strip().lower() == "## done"
            continue
        if not in_done:
            continue
        if DONE_ITEM.match(line):
            yield from flush()
            start, current = number, [line]
        elif current:
            current.append(line)
    yield from flush()


def chunks_for(source: Source) -> Iterator[Chunk]:
    lines = read_lines(source.path)
    if source.kind == "backlog-done":
        whole = os.path.basename(source.path) != "backlog.md"
        return chunk_done_items(lines, whole)
    return chunk_markdown(lines)


def connect(db_path: str) -> sqlite3.Connection:
    os.makedirs(os.path.dirname(db_path), exist_ok=True)
    conn = sqlite3.connect(db_path, timeout=30)
    try:
        conn.execute("CREATE VIRTUAL TABLE temp.fts5_probe USING fts5(x)")
        conn.execute("DROP TABLE temp.fts5_probe")
    except sqlite3.OperationalError as exc:
        raise RecallError(f"this python3 sqlite3 lacks FTS5 support: {exc}") from exc
    version = conn.execute("PRAGMA user_version").fetchone()[0]
    if version != SCHEMA_VERSION:
        conn.executescript(
            "DROP TABLE IF EXISTS files; DROP TABLE IF EXISTS chunks;"
            "CREATE TABLE files (path TEXT PRIMARY KEY, kind TEXT NOT NULL,"
            " mtime_ns INTEGER NOT NULL, size INTEGER NOT NULL);"
            "CREATE VIRTUAL TABLE chunks USING fts5("
            " path UNINDEXED, kind UNINDEXED, line UNINDEXED, title, body,"
            " tokenize = 'porter unicode61');"
            f"PRAGMA user_version = {SCHEMA_VERSION};"
        )
    return conn


def refresh(conn: sqlite3.Connection, data: str, journal: str | None) -> tuple[int, int, int]:
    found = collect_sources(data, journal)
    known = {row[0]: (row[1], row[2], row[3]) for row in
             conn.execute("SELECT path, kind, mtime_ns, size FROM files")}
    updated = removed = 0
    with conn:
        for path in sorted(set(known) - set(found)):
            conn.execute("DELETE FROM chunks WHERE path = ?", (path,))
            conn.execute("DELETE FROM files WHERE path = ?", (path,))
            removed += 1
        for path in sorted(found):
            source = found[path]
            if known.get(path) == (source.kind, source.mtime_ns, source.size):
                continue
            try:
                chunks = list(chunks_for(source))
            except OSError:
                continue
            conn.execute("DELETE FROM chunks WHERE path = ?", (path,))
            conn.executemany(
                "INSERT INTO chunks (path, kind, line, title, body) VALUES (?, ?, ?, ?, ?)",
                [(path, source.kind, c.line, c.title, c.body) for c in chunks],
            )
            conn.execute(
                "INSERT OR REPLACE INTO files (path, kind, mtime_ns, size) VALUES (?, ?, ?, ?)",
                (path, source.kind, source.mtime_ns, source.size),
            )
            updated += 1
    return len(found), updated, removed


def match_query(terms: list[str], any_term: bool) -> str:
    quoted = ['"' + term.replace('"', '""') + '"' for term in terms]
    return (" OR " if any_term else " ").join(quoted)


def hit_line(body: str, start: int, terms: list[str]) -> int:
    """First line of the chunk naming a query term, else the chunk start."""
    lowered = [term.lower() for term in terms]
    stems = [term[:max(3, len(term) - 3)] for term in lowered]
    for needles in (lowered, stems):
        for offset, line in enumerate(body.split("\n")):
            text = line.lower()
            if any(needle in text for needle in needles):
                return start + offset
    return start


def query(conn: sqlite3.Connection, words: list[str], limit: int, any_term: bool) -> int:
    terms = [w for word in words for w in WORD.findall(word)]
    if not terms:
        raise RecallError("query has no searchable words")
    rows = conn.execute(
        "SELECT path, kind, line, title, body,"
        " snippet(chunks, 4, '[', ']', '...', 24)"
        " FROM chunks WHERE chunks MATCH ?"
        " ORDER BY bm25(chunks, 0.0, 0.0, 0.0, 4.0, 1.0) LIMIT ?",
        (match_query(terms, any_term), limit),
    ).fetchall()
    for path, kind, line, title, body, snippet in rows:
        number = hit_line(body, int(line), terms)
        heading = f"  {title}" if title else ""
        print(f"{path}:{number}  [{kind}]{heading}")
        print("    " + " ".join(snippet.split()))
    return 0 if rows else 1


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="fm-recall.py")
    parser.add_argument("--db", required=True)
    parser.add_argument("--data", required=True)
    parser.add_argument("--journal", default="")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("refresh")
    ask = sub.add_parser("query")
    ask.add_argument("--limit", type=int, default=10)
    ask.add_argument("--any", action="store_true")
    ask.add_argument("--no-refresh", action="store_true")
    ask.add_argument("words", nargs="+")
    args = parser.parse_args(argv)
    journal = args.journal or None
    try:
        conn = connect(args.db)
        if args.command == "refresh":
            total, updated, removed = refresh(conn, args.data, journal)
            print(f"fm-recall: {total} files indexed ({updated} refreshed, {removed} removed)")
            return 0
        if args.limit < 1:
            raise RecallError("--limit must be a positive integer")
        if not args.no_refresh:
            refresh(conn, args.data, journal)
        return query(conn, args.words, args.limit, args.any)
    except (RecallError, sqlite3.Error) as exc:
        print(f"fm-recall: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
