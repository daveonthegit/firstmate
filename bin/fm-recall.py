#!/usr/bin/env python3
"""SQLite FTS5 index engine for fm-recall.sh."""

from __future__ import annotations

import argparse
from contextlib import closing
from dataclasses import dataclass
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import sqlite3
import stat
import subprocess
import sys
from typing import Iterator
from uuid import uuid4

SCHEMA_VERSION = 5
WINDOW_LINES = 60
HEADING = re.compile(r"^#{1,6}\s+(.*\S)\s*$")
FENCE = re.compile(r"^\s*(```|~~~)")
TASK_ROW = re.compile(r"^- \[[ xX]\] ")
RESOLUTION_LEADERS = tuple(f"Resolution recorded by fm-{role}-hold." for role in ("captain", "decision"))
DECISION_LABEL = re.compile(r"(?:Captain decision|Reconciliation evidence):[ \t]*(.*)")
HOLD_STAMP = re.compile(r"Captain hold set: \d{4}-\d{2}-\d{2}(?:T\d{2}:\d{2}:\d{2}Z)?")
TASK_TAG = re.compile(
    r" \((?:(?:repo|kind|hold|hold-kind|hold-until|blocked-by|deps|priority): [^()]*"
    r"|(?:since|merged|done|closed) \d{4}-\d{2}-\d{2})\)"
)
SCRIPT_DIR = Path(__file__).parent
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
    kind: str
    signature: str
    decision: tuple[str, str, bool, bool] | None = None


@dataclass
class Chunk:
    line: int
    title_line: int
    title: str
    body: str


def fingerprint(st: os.stat_result) -> str:
    return f"{st.st_dev}:{st.st_ino}:{st.st_ctime_ns}:{st.st_mtime_ns}:{st.st_size}"


def add_source(found: dict[str, Source], path: Path, kind: str) -> None:
    try:
        st = path.lstat()
    except FileNotFoundError:
        return
    if stat.S_ISREG(st.st_mode):
        found[str(path)] = Source(kind, fingerprint(st))


def entries(parent: Path) -> Iterator[os.DirEntry]:
    with os.scandir(parent) as children:
        yield from (entry for entry in children if not entry.name.startswith("."))


def toon_row(line: str) -> list[str]:
    fields = []
    decoder = json.JSONDecoder()
    while True:
        if line.startswith('"'):
            field, end = decoder.raw_decode(line)
            fields.append(field)
            line = line[end:]
            if not line:
                return fields
            if not line.startswith(","):
                raise RecallError("invalid tasks-axi row")
            line = line[1:]
        else:
            field, separator, line = line.partition(",")
            fields.append(field)
            if not separator:
                return fields


def run_backlog_command(args: list[str], home: Path) -> str:
    result = subprocess.run(
        args,
        cwd=home, capture_output=True, text=True, timeout=20,
    )
    if result.returncode:
        reason = (result.stderr or result.stdout).strip().partition("\n")[0]
        raise RecallError(reason or f"backlog read failed: {args[0]} (exit {result.returncode})")
    return result.stdout


def backlog_settings(home: Path, root: Path) -> tuple[str, str]:
    backend, archive = run_backlog_command([
        "bash", "-c",
        '. "$1/fm-tasks-axi-lib.sh" && . "$1/fm-backlog-transition-lib.sh" && '
        '{ fm_backlog_config_present "$2" "$2" || { printf "%s\\n" "$FM_BACKLOG_TRANSITION_ERROR" >&2; exit 2; }; } && '
        'fm_tasks_axi_backend "$2" && fm_tasks_axi_markdown_archive_setting "$2"',
        "fm-recall", str(SCRIPT_DIR), str(root),
    ], home).split("\n", 1)
    if backend not in ("markdown", "beads"):
        raise RecallError(f"unsupported tasks-axi backend: {backend}")
    return backend, archive.removesuffix("\n")


def archive_source(home: Path, data: Path, archive: str, found: dict[str, Source]) -> None:
    root = data.parent
    path = Path(os.path.abspath(root / archive)) if archive else data / "done-archive.md"
    if home not in path.parents and root not in path.parents:
        return
    try:
        parent = path.parent.resolve(strict=True)
    except FileNotFoundError:
        return
    if parent.is_relative_to(home) or parent.is_relative_to(root):
        add_source(found, parent / path.name, "backlog-done")


def show_beads_task(home: Path, key: str) -> tuple[str, str, bool, bool]:
    output = run_backlog_command([str(SCRIPT_DIR / "fm-tasks-axi.sh"), "show", key, "--full"], home)
    fields = dict(re.findall(r"(?m)^  (id|title|state|hold_kind|body): (.*)$", output))
    for name, value in fields.items():
        fields[name] = json.loads(value) if value.startswith('"') else value
    if fields.get("id") != key or not {"title", "state", "hold_kind", "body"} <= fields.keys():
        raise RecallError(f"incomplete tasks-axi detail for {key}")
    return fields["title"], fields["body"], fields["state"] == "done", fields["hold_kind"] == "captain"


def resolution_preview(preview: str) -> bool:
    for line in preview.splitlines():
        line = line.strip()
        if not line or HOLD_STAMP.fullmatch(line) or line.startswith("Captain hold origin: "):
            continue
        prefix = line.removesuffix("…").removesuffix("...").rstrip()
        return (any(prefix.startswith(leader) or leader.startswith(prefix) for leader in RESOLUTION_LEADERS)
                or "Captain hold set: ".startswith(prefix)
                or prefix.startswith("Captain hold set: ")
                or "Captain hold origin: ".startswith(prefix))
    return bool(preview.strip())


def beads_sources(home: Path, found: dict[str, Source]) -> None:
    output = run_backlog_command(
        [str(SCRIPT_DIR / "fm-tasks-axi.sh"), "list", "--fields", "body"], home,
    )
    lines = output.split("\n")
    header = re.fullmatch(r"tasks\[(\d+)\]\{id,state,kind,repo,title,body\}:", lines[1]) if len(lines) > 1 else None
    if lines[:2] == ["count: 0", "tasks: 0 tasks in this backlog"]:
        return
    if header is None:
        raise RecallError("unexpected tasks-axi listing format for Beads decisions")
    count = int(header[1])
    rows = lines[2:2 + count]
    if len(rows) != count or lines[0] != f"count: {count}":
        raise RecallError("incomplete tasks-axi listing for Beads decisions")
    for row in rows:
        if not row.startswith("  "):
            raise RecallError("incomplete tasks-axi row for Beads decisions")
        key, _, _, _, _, preview = toon_row(row[2:])
        if resolution_preview(preview):
            decision = show_beads_task(home, key)
            if resolution_preview(decision[1]):
                signature = sha256(json.dumps(decision).encode()).hexdigest()
                found[f"beads:{key}"] = Source("backlog-done", signature, decision)


def collect_sources(home: Path, data: Path) -> dict[str, Source]:
    found: dict[str, Source] = {}
    for name, kind in HOME_FILES:
        add_source(found, data / name, kind)
    for entry in entries(data):
        if entry.is_dir(follow_symlinks=False):
            for name, kind in TASK_FILES:
                add_source(found, Path(entry.path) / name, kind)
    backend, archive = backlog_settings(home, data.parent)
    if backend == "markdown":
        add_source(found, data / "backlog.md", "backlog-done")
    else:
        beads_sources(home, found)
    archive_source(home, data, archive, found)

    journal = vault_journal(home)
    if journal is not None:
        stack = [journal]
        while stack:
            for entry in entries(stack.pop()):
                if entry.is_dir(follow_symlinks=False):
                    stack.append(Path(entry.path))
                elif entry.name.endswith(".md"):
                    add_source(found, Path(entry.path), "vault")
    return found


def vault_journal(home: Path) -> Path | None:
    config = home / "config" / "obsidian-vault"
    try:
        if not stat.S_ISREG(config.stat().st_mode):
            raise RecallError(f"not a regular vault configuration: {config}")
        config.read_bytes()
    except FileNotFoundError:
        return None
    env = dict(os.environ, FM_HOME=str(home), FM_CONFIG_OVERRIDE=str(home / "config"))
    result = subprocess.run(
        [str(SCRIPT_DIR / "fm-vault.sh"), "path"],
        env=env, capture_output=True, text=True,
    )
    if result.returncode == 1 and not result.stderr:
        return None
    if result.returncode:
        raise RecallError(result.stderr.strip() or "could not resolve the configured vault")
    journal = Path(result.stdout.rstrip("\n")) / "Journal"
    try:
        return journal if stat.S_ISDIR(journal.lstat().st_mode) else None
    except FileNotFoundError:
        return None


def open_source(path: str, source: Source):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    handle = os.fdopen(fd, encoding="utf-8", errors="replace")
    st = os.fstat(handle.fileno())
    if not stat.S_ISREG(st.st_mode) or fingerprint(st) != source.signature:
        handle.close()
        raise RecallError(f"source changed during recall: {path}")
    return handle


def windowed(start: int, title_line: int, title: str, lines: list[str]) -> Iterator[Chunk]:
    for offset in range(0, len(lines), WINDOW_LINES):
        part = lines[offset:offset + WINDOW_LINES]
        lead = 0
        while lead < len(part) and not part[lead].strip():
            lead += 1
        body = "\n".join(part[lead:]).rstrip()
        if body:
            yield Chunk(start + offset + lead, title_line, title, body)


def chunk_markdown(lines: list[str]) -> Iterator[Chunk]:
    """Split at headings outside code fences, then into bounded windows."""
    start, title, current, fenced = 1, "", [], False
    for number, line in enumerate(lines, 1):
        if FENCE.match(line):
            fenced = not fenced
        match = None if fenced else HEADING.match(line)
        if match and current:
            yield from windowed(start, start, title, current)
            start, current = number, []
        if match:
            title = match.group(1)
        current.append(line)
    yield from windowed(start, start, title, current)


def resolution_end(lines: list[str], start: int, digest: str) -> int:
    if digest:
        lf, crlf = sha256(), sha256()
        for end in range(start, len(lines)):
            if end > start:
                lf.update(b"\n")
                crlf.update(b"\r\n")
            encoded = lines[end].encode()
            lf.update(encoded)
            crlf.update(encoded)
            final_cr = crlf.copy()
            final_cr.update(b"\r")
            if digest in (lf.hexdigest(), crlf.hexdigest(), final_cr.hexdigest()):
                return end + 1
        return start
    end = start
    while end < len(lines) and lines[end].strip() and lines[end] not in RESOLUTION_LEADERS:
        end += 1
    return end


def resolution_chunks(
    lines: list[str], first_line: int, title: str, done: bool, captain_held: bool,
) -> Iterator[Chunk]:
    i = 0
    while i < len(lines):
        while i < len(lines) and (not lines[i].strip() or HOLD_STAMP.fullmatch(lines[i])
                                  or lines[i].startswith("Captain hold origin: ")):
            i += 1
        if i == len(lines) or lines[i] not in RESOLUTION_LEADERS:
            return
        i += 1
        digest = mode = ""
        while i < len(lines):
            if lines[i].startswith("Decision digest: "):
                digest = lines[i].removeprefix("Decision digest: ")
            elif lines[i].startswith("Resolution mode: "):
                mode = lines[i].removeprefix("Resolution mode: ")
            elif lines[i].strip() and not lines[i].startswith("Routed identities: "):
                break
            i += 1
        label = DECISION_LABEL.fullmatch(lines[i]) if i < len(lines) else None
        if label is None:
            return
        if label[1]:
            lines[i] = label[1]
        else:
            i += 1
        end = resolution_end(lines, i, digest)
        if end == i:
            return
        settled = not captain_held if mode in ("released", "forge-released") else done
        if settled:
            yield from windowed(first_line + i, 0, title, lines[i:end])
        i = end
        if i < len(lines) and lines[i].startswith("Selected answer: "):
            i += 1
        if i == len(lines) or lines[i].strip():
            return


def chunk_decisions(lines: list[str]) -> Iterator[Chunk]:
    start, current = 0, []

    def flush() -> Iterator[Chunk]:
        if current:
            row = TASK_ROW.sub("", current[0])
            title = TASK_TAG.sub("", row.partition(" - ")[2] or row).strip()
            body = [line[2:] if line.startswith("  ") else line.removeprefix("\t") for line in current[1:]]
            done = current[0][3].lower() == "x"
            yield from resolution_chunks(body, start + 1, title, done, " (hold-kind: captain)" in row)

    for number, line in enumerate(lines, 1):
        if TASK_ROW.match(line):
            yield from flush()
            start, current = number, [line]
        elif current and (not line.strip() or line.startswith(("  ", "\t"))):
            current.append(line)
        else:
            yield from flush()
            current = []
    yield from flush()


def chunks_for(path: str, source: Source) -> Iterator[Chunk]:
    if source.decision is not None:
        title, body, done, held = source.decision
        yield from resolution_chunks(body.replace("\r\n", "\n").removesuffix("\r").split("\n"), 1, title, done, held)
        return
    with open_source(path, source) as handle:
        lines = handle.read().split("\n")
    if source.kind == "backlog-done":
        yield from chunk_decisions(lines)
    else:
        yield from chunk_markdown(lines)


def private_cache(db_path: Path) -> None:
    os.umask(0o077)
    db_path.parent.mkdir(exist_ok=True)
    if not stat.S_ISDIR(db_path.parent.lstat().st_mode):
        raise RecallError(f"not a real state directory: {db_path.parent}")
    for suffix in ("", "-journal", "-wal", "-shm"):
        path = str(db_path) + suffix
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except FileNotFoundError:
            continue
        try:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid() or st.st_nlink != 1:
                raise RecallError(f"not an owner-controlled cache file: {path}")
            if stat.S_IMODE(st.st_mode) != 0o600:
                os.fchmod(fd, 0o600)
        finally:
            os.close(fd)


def ensure_schema(conn: sqlite3.Connection) -> None:
    conn.execute("CREATE VIRTUAL TABLE temp.query_text USING fts5(text, tokenize = 'unicode61')")
    conn.execute("CREATE VIRTUAL TABLE temp.query_terms USING fts5vocab(query_text, 'row')")
    version = conn.execute("PRAGMA user_version").fetchone()[0]
    if version == SCHEMA_VERSION:
        return
    conn.execute("DROP TABLE IF EXISTS files")
    conn.execute("DROP TABLE IF EXISTS chunks")
    conn.execute("CREATE TABLE files (path TEXT PRIMARY KEY, kind TEXT NOT NULL, signature TEXT NOT NULL)")
    conn.execute(
        "CREATE VIRTUAL TABLE chunks USING fts5("
        " path UNINDEXED, kind UNINDEXED, line UNINDEXED, title_line UNINDEXED,"
        " heading UNINDEXED, title, body,"
        " tokenize = 'porter unicode61')"
    )
    conn.execute(f"PRAGMA user_version = {SCHEMA_VERSION}")


def refresh(conn: sqlite3.Connection, home: Path, data: Path) -> None:
    found = collect_sources(home, data)
    known = {path: (kind, signature) for path, kind, signature in
             conn.execute("SELECT path, kind, signature FROM files")}
    changed = {}
    for path, source in found.items():
        if known.get(path) != (source.kind, source.signature):
            changed[path] = source
        elif source.decision is None:
            open_source(path, source).close()
    stale = (known.keys() - found.keys()) | (known.keys() & changed.keys())
    if stale:
        conn.execute("CREATE TEMP TABLE stale (path TEXT PRIMARY KEY)")
        conn.executemany("INSERT INTO stale VALUES (?)", ((path,) for path in stale))
        conn.execute("DELETE FROM chunks WHERE path IN (SELECT path FROM stale)")
        conn.execute("DELETE FROM files WHERE path IN (SELECT path FROM stale)")
    for path, source in sorted(changed.items()):
        conn.executemany(
            "INSERT INTO chunks (path, kind, line, title_line, heading, title, body) VALUES (?, ?, ?, ?, ?, ?, ?)",
            ((path, source.kind, c.line, c.title_line, c.title, c.title if c.title_line else "", c.body) for c in chunks_for(path, source)),
        )
        conn.execute("INSERT INTO files VALUES (?, ?, ?)", (path, source.kind, source.signature))


def query(conn: sqlite3.Connection, words: list[str]) -> list[tuple[str, str]]:
    conn.execute("INSERT INTO query_text VALUES (?)", (" ".join(words),))
    terms = [term for (term,) in conn.execute("SELECT term FROM query_terms")]
    if not terms:
        raise RecallError("query has no searchable words")
    match = " ".join('"' + term.replace('"', '""') + '"' for term in terms)
    marker = uuid4().hex
    rows = conn.execute(
        "SELECT path, kind, line, title_line, heading, highlight(chunks, 6, ?, ''),"
        " snippet(chunks, 6, '[', ']', '...', 24), snippet(chunks, 5, '[', ']', '...', 24)"
        " FROM chunks WHERE chunks MATCH ?"
        " ORDER BY bm25(chunks, 0.0, 0.0, 0.0, 0.0, 0.0, 4.0, 1.0)",
        (marker, match),
    )
    hits = []
    locations = set()
    for path, kind, line, title_line, heading, marked, body_snippet, title_snippet in rows:
        before, found, _ = marked.partition(marker)
        number = int(line) + before.count("\n") if found else title_line
        location = (path, number)
        if location in locations:
            continue
        locations.add(location)
        snippet = body_snippet if found else title_snippet
        display_heading = f"  {heading}" if heading else ""
        hits.append((f"{path}:{number}  [{kind}]{display_heading}", "    " + " ".join(snippet.split())))
        if len(hits) == 10:
            break
    return hits


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="fm-recall.sh query", add_help=False)
    parser.add_argument("words", nargs="+")
    args = parser.parse_args(argv)
    home = Path(os.environ["FM_HOME"])
    data = Path(os.environ["FM_DATA_OVERRIDE"])
    db_path = home / "state" / "recall-index.sqlite3"
    try:
        private_cache(db_path)
        with closing(sqlite3.connect(db_path, timeout=30)) as conn, conn:
            conn.execute("BEGIN IMMEDIATE")
            ensure_schema(conn)
            refresh(conn, home, data)
            hits = query(conn, args.words)
    except (RecallError, sqlite3.Error, OSError, ValueError, subprocess.TimeoutExpired) as exc:
        print(f"fm-recall: {exc}", file=sys.stderr)
        return 2
    for location, snippet in hits:
        print(location)
        print(snippet)
    return 0 if hits else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
