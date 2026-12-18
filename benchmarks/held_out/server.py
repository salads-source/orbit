"""Ephemeral, single-visit assignments. Never serves private score files."""

from __future__ import annotations

import json
import os
import re
import secrets
import signal
import stat
import sys
import threading
import time
from html import escape
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from tasks import CAP, Exercise, State, suite  # noqa: E402

ROOT = re.compile(r"/private/tmp/orbit-held-[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}", re.I)
ASSETS = {
    "/desk.css": ((HERE / "desk.css").read_bytes(), "text/css"),
    "/desk.js": ((HERE / "desk.js").read_bytes(), "text/javascript"),
}


def encode(value: object) -> bytes:
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False, allow_nan=False).encode()


class Output:
    """Use a private, descriptor-pinned directory owned by the test process."""

    def __init__(self, path: str):
        if not ROOT.fullmatch(path):
            raise ValueError("Unexpected trial directory")
        self.fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        if not self.private() or os.listdir(self.fd):
            os.close(self.fd)
            raise ValueError("Expected an empty private directory")

    def private(self) -> bool:
        info = os.fstat(self.fd)
        return (
            info.st_uid == os.getuid() and info.st_nlink > 0 and stat.S_IMODE(info.st_mode) == 0o700
        )

    def finished(self) -> bool:
        if not self.private():
            return True
        try:
            os.stat("finish", dir_fd=self.fd, follow_symlinks=False)
        except FileNotFoundError:
            return False
        return True

    def write(self, name: str, payload: object) -> None:
        if not self.private():
            raise PermissionError
        temporary = "." + secrets.token_hex(16)
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
        fd = os.open(temporary, flags, 0o600, dir_fd=self.fd)
        with os.fdopen(fd, "wb") as stream:
            stream.write(encode(payload))
        os.replace(temporary, name, src_dir_fd=self.fd, dst_dir_fd=self.fd)


class Workspace:
    def __init__(self, exercise: Exercise, output: Output):
        self.exercise = exercise
        self.output = output
        self.key = secrets.token_hex(10)
        self.lock = threading.Lock()
        self.state = State()
        self.visits = self.clicks = self.rejected = 0
        self.handles: dict[str, str] = {}
        self.publish()

    def publish(self) -> None:
        result = self.exercise.grade(
            self.state, visits=self.visits, clicks=self.clicks, rejected=self.rejected
        )
        self.output.write(self.key + ".json", result)

    def panel(self) -> str:
        panel = self.exercise.desk.panel(self.state)
        self.handles = {secrets.token_hex(16): text for text in panel.controls}
        facts = "".join(f"<p>{escape(line)}</p>" for line in panel.facts)
        buttons = "".join(
            f'<button type="button" value="{token}">{escape(label)}</button>'
            for token, label in self.handles.items()
        )
        return (
            f"<h1>{escape(panel.heading)}</h1><section>{facts}</section>"
            f'<div class="choices">{buttons}</div>'
        )

    def open(self) -> bytes | None:
        self.visits += 1
        self.publish()
        if self.visits != 1:
            return None
        return f"""<!doctype html>
<html lang="en"><head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Studio ledger</title>
<link rel="icon" href="data:,">
<link rel="stylesheet" href="/desk.css">
<script defer src="/desk.js"></script>
</head><body>
<main>
<header>Studio ledger</header>
<article>{self.panel()}</article>
<p role="alert" hidden>Change unavailable. Nothing will be retried.</p>
</main></body></html>""".encode()

    def apply(self, token: str) -> bytes | None:
        label = self.handles.get(token)
        if (
            self.visits != 1
            or self.clicks >= CAP
            or self.rejected
            or label is None
            or label not in self.exercise.desk.actions(self.state)
        ):
            self.rejected += 1
            self.publish()
            return None
        # Only a fresh handle for a currently offered control can change a
        # draft. No endpoint accepts a choice, answer, action index or text.
        self.state = self.exercise.desk.actions(self.state)[label]
        self.clicks += 1
        result = encode({"panel": self.panel()})
        self.publish()
        return result


class Session(ThreadingHTTPServer):
    daemon_threads = False
    allow_reuse_address = False

    def __init__(self, output: Output, seed: str):
        self.output = output
        self.spaces = {case.path: Workspace(case, output) for case in suite(seed)}
        self.stopping = threading.Event()
        self.failed = False
        self.until = time.monotonic() + 3600
        super().__init__(("127.0.0.1", 0), Request)
        self.host = f"127.0.0.1:{self.server_port}"
        self.origin = "http://" + self.host
        self.timeout = 0.12

    def active(self) -> bool:
        return (
            not self.stopping.is_set()
            and time.monotonic() < self.until
            and not self.output.finished()
        )

    def run(self) -> None:
        entries = [case.exercise.entry(self.origin, case.key) for case in self.spaces.values()]
        self.output.write("ready", {"origin": self.origin, "tasks": entries})
        while self.active():
            self.handle_request()
        self.stopping.set()

    def handle_error(self, request: object, client_address: object) -> None:
        if not isinstance(sys.exception(), (ConnectionError, TimeoutError)):
            self.failed = True
            self.stopping.set()


class Request(BaseHTTPRequestHandler):
    server: Session
    timeout = 3

    def log_message(self, format: str, *args: object) -> None:
        pass

    def respond(self, status: int, data: bytes = b"", mime: str = "text/plain") -> None:
        self.send_response(status)
        self.send_header("Content-Type", mime + "; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Referrer-Policy", "same-origin")
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; "
            "img-src data:; form-action 'none'; frame-ancestors 'none'; base-uri 'none'",
        )
        self.end_headers()
        self.wfile.write(data)

    def authorized(self, write: bool) -> bool:
        origin = self.headers.get_all("Origin", [])
        sites = self.headers.get_all("Sec-Fetch-Site", [])
        return (
            self.server.active()
            and self.requestline.split()[1] == self.path
            and self.headers.get_all("Host", []) == [self.server.host]
            and (origin == [self.server.origin] or not write and not origin)
            and (sites == ["same-origin"] or not write and sites in ([], ["none"]))
            and (
                not write or self.headers.get_all("Referer", []) == [self.server.origin + self.path]
            )
        )

    def do_GET(self) -> None:
        if not self.authorized(False):
            self.respond(403)
        elif self.path in ASSETS:
            self.respond(200, *ASSETS[self.path])
        elif workspace := self.server.spaces.get(self.path):
            with workspace.lock:
                page = workspace.open()
            self.respond(200 if page else 409, page or b"", "text/html")
        else:
            self.respond(404)

    def control(self) -> str:
        if (
            self.headers.get_all("Content-Length", []) != ["32"]
            or self.headers.get_all("Content-Type", []) != ["text/plain"]
            or "Transfer-Encoding" in self.headers
        ):
            return ""
        try:
            raw = self.rfile.read(32)
        except (TimeoutError, ConnectionError):
            return ""
        return raw.decode("ascii") if re.fullmatch(rb"[a-f0-9]{32}", raw) else ""

    def do_POST(self) -> None:
        workspace = self.server.spaces.get(self.path)
        if not workspace or not self.authorized(True):
            self.respond(403)
            return
        token = self.control()
        with workspace.lock:
            if not self.server.active():
                self.respond(410)
                return
            result = workspace.apply(token)
        self.respond(200 if result else 409, result or b"", "application/json")


def main() -> int:
    if len(sys.argv) != 3 or not 1 <= len(sys.argv[2]) <= 128:
        return 2
    output = Output(sys.argv[1])
    try:
        with Session(output, sys.argv[2]) as server:
            for signum in (signal.SIGINT, signal.SIGTERM):
                signal.signal(signum, lambda *_: server.stopping.set())
            server.run()
        return int(server.failed or not output.finished())
    finally:
        os.close(output.fd)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError):
        raise SystemExit("The private trial could not start.") from None
