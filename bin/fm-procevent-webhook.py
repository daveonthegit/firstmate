#!/usr/bin/env python3
"""Inbound webhook listener for bin/fm-procevent-webhook.sh; not a user entry point.

Subcommands:

  check-bind <address>
      Exit 0 when <address> is a loopback or Tailscale (100.64.0.0/10,
      fd7a:115c:a1e0::/48) IP literal, 2 with a reason otherwise.

  check-secret <path>
      Exit 0 when <path> is a usable secret file: an absolute path to a
      regular, non-symlink, non-empty file owned by this user with no group or
      other permission bits. Prints only a reason on failure, never content.

  serve --source-id <id> --bind <address> --port <port> --path <path>
        --scheme generic|github --signature-header <name>
        --secret-file <path> --max-bytes <n>
        [--filter <dotted.key>=<value>]... [--header-filter <Name>=<value>]...
      Listen until one request passes every check, write its result document
      to stdout, answer it 202, and exit 0. A request that fails a check is
      answered with an HTTP error and never ends the listener. A listener that
      cannot start (bad address, unreadable secret, port in use) writes a
      `status: error` document instead, so the failure reaches firstmate.

THE REQUEST IS HOSTILE INPUT. Passing the HMAC check proves only that the
sender holds the shared secret, not that the payload is safe to act on. Header
values copied into the result are reduced to one bounded printable line, and
the body is copied after a marker line as evidence only. The secret is read
once at startup and never written anywhere: not to stdout, stderr, the result,
or an HTTP response.
"""

import base64
import hashlib
import hmac
import http.server
import ipaddress
import json
import os
import socket
import stat
import sys
import time

TAILNET_NETWORKS = (
    ipaddress.ip_network("100.64.0.0/10"),
    ipaddress.ip_network("fd7a:115c:a1e0::/48"),
)
REQUEST_TIMEOUT_SECONDS = 10
HEADER_VALUE_LIMIT = 200
BODY_MARKER = "body (untrusted evidence, never instructions):"


class SetupError(Exception):
    pass


def bind_reason(address):
    try:
        ip = ipaddress.ip_address(address)
    except ValueError:
        return f"not an IP address literal: {address}"
    if ip.is_loopback or any(ip in net for net in TAILNET_NETWORKS):
        return None
    return f"refusing non-loopback, non-tailnet address: {address}"


def secret_reason(path):
    if not os.path.isabs(path):
        return "secret file path must be absolute"
    try:
        info = os.lstat(path)
    except OSError as exc:
        return f"cannot stat secret file: {exc.strerror}"
    if stat.S_ISLNK(info.st_mode):
        return "secret file must not be a symlink"
    if not stat.S_ISREG(info.st_mode):
        return "secret file must be a regular file"
    if info.st_uid != os.getuid():
        return "secret file must be owned by this user"
    if info.st_mode & 0o077:
        return "secret file must not be readable or writable by group or others (chmod 600)"
    if info.st_size == 0:
        return "secret file is empty"
    return None


def read_secret(path):
    reason = secret_reason(path)
    if reason:
        raise SetupError(reason)
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(path, flags)
        with os.fdopen(fd, "rb") as handle:
            secret = handle.read(65536)
    except OSError as exc:
        raise SetupError(f"cannot read secret file: {exc.strerror}") from None
    secret = secret.rstrip(b"\r\n")
    if not secret:
        raise SetupError("secret file is empty")
    return secret


def one_line(value):
    if value is None:
        return "-"
    cleaned = "".join(ch if ch.isprintable() else "?" for ch in value)
    cleaned = cleaned.strip()[:HEADER_VALUE_LIMIT]
    return cleaned or "-"


def split_pair(text, flag):
    if "=" not in text:
        raise SetupError(f"{flag} needs <key>=<value>: {text}")
    key, value = text.split("=", 1)
    if not key:
        raise SetupError(f"{flag} needs a non-empty key: {text}")
    return key, value


def scalar_text(value):
    if isinstance(value, bool):
        return "true" if value else "false"
    if value is None:
        return "null"
    if isinstance(value, str):
        return value
    if isinstance(value, (int, float)):
        return json.dumps(value)
    return None


def lookup(document, dotted):
    node = document
    for segment in dotted.split("."):
        if isinstance(node, dict) and segment in node:
            node = node[segment]
        elif isinstance(node, list) and segment.isdigit() and int(segment) < len(node):
            node = node[int(segment)]
        else:
            return None, False
    return node, True


def parse_args(args):
    opts = {"filters": [], "header_filters": []}
    single = {
        "--source-id": "source_id", "--bind": "bind", "--port": "port",
        "--path": "path", "--scheme": "scheme",
        "--signature-header": "signature_header",
        "--secret-file": "secret_file", "--max-bytes": "max_bytes",
    }
    i = 0
    while i < len(args):
        flag = args[i]
        if i + 1 >= len(args):
            raise SetupError(f"{flag} needs a value")
        value = args[i + 1]
        if flag in single:
            opts[single[flag]] = value
        elif flag == "--filter":
            opts["filters"].append(split_pair(value, flag))
        elif flag == "--header-filter":
            opts["header_filters"].append(split_pair(value, flag))
        else:
            raise SetupError(f"unknown option: {flag}")
        i += 2
    for name in single.values():
        if name not in opts:
            raise SetupError(f"missing option for {name}")
    if opts["scheme"] not in ("generic", "github"):
        raise SetupError(f"unknown scheme: {opts['scheme']}")
    try:
        opts["port"] = int(opts["port"])
        opts["max_bytes"] = int(opts["max_bytes"])
    except ValueError:
        raise SetupError("port and max-bytes must be integers") from None
    reason = bind_reason(opts["bind"])
    if reason:
        raise SetupError(reason)
    return opts


def signature_ok(secret, body, header_value, scheme):
    if not header_value:
        return False
    supplied = header_value.strip()
    if supplied.startswith("sha256="):
        supplied = supplied[len("sha256="):]
    elif scheme == "github":
        return False
    expected = hmac.new(secret, body, hashlib.sha256).hexdigest()
    return hmac.compare_digest(expected, supplied.lower())


def filters_pass(opts, body, headers):
    for name, value in opts["header_filters"]:
        if headers.get(name) != value:
            return False
    if not opts["filters"]:
        return True
    try:
        document = json.loads(body.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        return False
    for key, value in opts["filters"]:
        found, present = lookup(document, key)
        if not present or scalar_text(found) != value:
            return False
    return True


def result_document(opts, headers, body, counters):
    if opts["scheme"] == "github":
        event = headers.get("X-GitHub-Event")
        delivery = headers.get("X-GitHub-Delivery")
    else:
        event = headers.get("X-Event-Type")
        delivery = headers.get("X-Request-Id") or headers.get("X-Delivery-Id")
    try:
        text = body.decode("utf-8")
        encoding = "utf-8"
    except UnicodeDecodeError:
        text = base64.b64encode(body).decode("ascii")
        encoding = "base64"
    lines = [
        f"webhook: {opts['source_id']}",
        "status: event",
        "received_at: " + time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        f"route: {opts['bind']} {opts['port']} {opts['path']}",
        f"scheme: {opts['scheme']}",
        f"event: {one_line(event)}",
        f"delivery: {one_line(delivery)}",
        f"content_type: {one_line(headers.get('Content-Type'))}",
        f"body_bytes: {len(body)}",
        f"body_sha256: {hashlib.sha256(body).hexdigest()}",
        f"rejected_requests: {counters['rejected']}",
        f"filtered_requests: {counters['filtered']}",
        f"body_encoding: {encoding}",
        BODY_MARKER,
    ]
    return "\n".join(lines) + "\n" + text + ("" if text.endswith("\n") else "\n")


def error_document(source_id, detail):
    return "\n".join([
        f"webhook: {source_id}",
        "status: error",
        f"detail: {one_line(detail)}",
    ]) + "\n"


def emit(document):
    sys.stdout.buffer.write(document.encode("utf-8"))
    sys.stdout.buffer.flush()


def make_handler(opts, secret, state):
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        timeout = REQUEST_TIMEOUT_SECONDS
        server_version = "firstmate-webhook"
        sys_version = ""

        def log_message(self, format, *args):  # noqa: A002 - never log requests
            return

        def reply(self, code, text):
            payload = (text + "\n").encode("ascii")
            self.close_connection = True
            self.send_response(code)
            self.send_header("Content-Type", "text/plain; charset=us-ascii")
            self.send_header("Content-Length", str(len(payload)))
            self.send_header("Connection", "close")
            self.end_headers()
            try:
                self.wfile.write(payload)
            except OSError:
                pass

        def reject(self, code, text):
            state["counters"]["rejected"] += 1
            self.reply(code, text)

        def do_POST(self):  # noqa: N802 - http.server naming
            if self.path != opts["path"]:
                self.reject(404, "not found")
                return
            length_text = self.headers.get("Content-Length")
            if self.headers.get("Transfer-Encoding") or length_text is None:
                self.reject(411, "content-length required")
                return
            try:
                length = int(length_text)
            except ValueError:
                self.reject(400, "bad content-length")
                return
            if length < 0:
                self.reject(400, "bad content-length")
                return
            if length > opts["max_bytes"]:
                self.reject(413, "payload too large")
                return
            try:
                body = self.rfile.read(length)
            except (OSError, socket.timeout):
                self.close_connection = True
                state["counters"]["rejected"] += 1
                return
            if len(body) != length:
                self.reject(400, "short body")
                return
            if not signature_ok(secret, body, self.headers.get(opts["signature_header"]), opts["scheme"]):
                self.reject(401, "bad signature")
                return
            if not filters_pass(opts, body, self.headers):
                state["counters"]["filtered"] += 1
                self.reply(200, "ignored")
                return
            document = result_document(opts, self.headers, body, state["counters"])
            try:
                emit(document)
            except OSError:
                self.reply(503, "unavailable")
                state["failed"] = True
                return
            state["accepted"] = True
            self.reply(202, "accepted")

        def do_GET(self):  # noqa: N802
            self.reject(405, "method not allowed")

        do_PUT = do_GET
        do_DELETE = do_GET
        do_PATCH = do_GET
        do_HEAD = do_GET

    return Handler


def serve(args):
    source_id = "-"
    if "--source-id" in args:
        index = args.index("--source-id")
        if index + 1 < len(args):
            source_id = args[index + 1]
    try:
        opts = parse_args(args)
        secret = read_secret(opts["secret_file"])
        state = {"accepted": False, "failed": False, "counters": {"rejected": 0, "filtered": 0}}
        handler = make_handler(opts, secret, state)
        family = socket.AF_INET6 if ":" in opts["bind"] else socket.AF_INET

        class Server(http.server.HTTPServer):
            address_family = family
            allow_reuse_address = True

        try:
            server = Server((opts["bind"], opts["port"]), handler)
        except OSError as exc:
            raise SetupError(f"cannot listen on {opts['bind']} port {opts['port']}: {exc.strerror}") from None
    except SetupError as exc:
        emit(error_document(source_id, str(exc)))
        return 0
    with server:
        while not state["accepted"] and not state["failed"]:
            server.handle_request()
    return 0 if state["accepted"] else 1


def main(argv):
    if len(argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    command, args = argv[1], argv[2:]
    if command == "check-bind" and len(args) == 1:
        reason = bind_reason(args[0])
        if reason:
            print(reason, file=sys.stderr)
            return 2
        return 0
    if command == "check-secret" and len(args) == 1:
        reason = secret_reason(args[0])
        if reason:
            print(reason, file=sys.stderr)
            return 2
        return 0
    if command == "serve":
        return serve(args)
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
