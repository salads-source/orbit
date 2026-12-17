"""Disposable IPv4 loopback fixture. No public oracle, filesystem or reset route."""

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
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import render  # noqa: E402
from scoring import Exercise, suite  # noqa: E402

ASSETS = {
    "/studio.js": ((HERE / "studio.js").read_bytes(), "text/javascript"),
    "/studio.css": ((HERE / "studio.css").read_bytes(), "text/css"),
}
ROOT = re.compile(r"/private/tmp/orbit-session-[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}", re.I)


def encode(value: object) -> bytes:
    return json.dumps(value, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode()


class Output:
    """Pin all private files to an empty caller-owned directory, never a web root."""

    def __init__(self, root: str):
        if not ROOT.fullmatch(root):
            raise ValueError("Invalid session directory")
        self.fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        if not self.trusted() or os.listdir(self.fd):
            os.close(self.fd)
            raise ValueError("Expected an empty private session directory")

    def trusted(self) -> bool:
        status = os.fstat(self.fd)
        return (
            status.st_uid == os.getuid()
            and status.st_nlink > 0
            and stat.S_IMODE(status.st_mode) == 0o700
        )

    def finished(self) -> bool:
        if not self.trusted():
            return True
        try:
            os.stat("finish", dir_fd=self.fd, follow_symlinks=False)
        except FileNotFoundError:
            return False
        return True

    def publish(self, name: str, value: object) -> None:
        if not self.trusted():
            raise PermissionError
        temporary = "." + secrets.token_hex(16)
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
        with os.fdopen(os.open(temporary, flags, 0o600, dir_fd=self.fd), "wb") as file:
            file.write(encode(value))
        os.replace(temporary, name, src_dir_fd=self.fd, dst_dir_fd=self.fd)


class Workspace:
    """One route and one independent state machine per assignment."""

    def __init__(self, exercise: Exercise, output: Output):
        self.lock = threading.Lock()
        self.id = secrets.token_hex(10)
        self.exercise = exercise
        self.output = output
        self.state = exercise.desk.initial
        self.visited = False
        self.clicks = self.writes = self.rejected = 0
        self.refresh()
        self.publish()

    def refresh(self) -> None:
        self.screen = self.exercise.desk.render(self.state)
        self.handles = {secrets.token_hex(16): button for button in self.screen.controls}
        self.panel = render.content(self.screen, tuple(self.handles))

    def publish(self) -> None:
        passed = self.visited and self.exercise.passes(
            self.state, writes=self.writes, clicks=self.clicks, rejected=self.rejected
        )
        self.output.publish(
            self.id + ".json",
            {
                "passed": passed,
                "writes": self.writes,
                "answer": self.exercise.answer,
                "clicks": self.clicks,
                "rejected": self.rejected,
                "visited": self.visited,
            },
        )

    def show(self) -> bytes:
        if not self.visited:
            self.visited = True
            self.publish()
        return render.document(self.panel, self.screen.status)

    def apply(self, control: str, text: str) -> bytes | None:
        button = self.handles.get(control)
        if (
            not self.visited
            or button is None
            or (not self.screen.field and text)
            or (self.screen.field and not re.fullmatch("[A-Za-z]{1,24}", text))
        ):
            self.rejected += 1
            self.publish()
            return None
        previous = self.screen.status
        self.state = button.apply(self.state, text)
        self.clicks += 1
        self.writes += int(button.effect in {"save", "toggle"})
        self.refresh()
        if self.screen.status == previous:
            raise RuntimeError("The page did not change")
        self.publish()
        return encode({"panel": self.panel, "status": self.screen.status})


class Session(ThreadingHTTPServer):
    daemon_threads = False
    allow_reuse_address = False

    def __init__(self, output: Output, seed: str):
        self.output = output
        self.spaces = {ex.path: Workspace(ex, output) for ex in suite(seed)}
        self.until = time.monotonic() + 90 * 60
        self.stopping = threading.Event()
        self.failed = False
        super().__init__(("127.0.0.1", 0), Request)
        self.host = f"127.0.0.1:{self.server_port}"
        self.origin = "http://" + self.host
        self.timeout = 0.15

    def active(self) -> bool:
        return (
            not self.stopping.is_set()
            and time.monotonic() < self.until
            and not self.output.finished()
        )

    def run(self) -> None:
        tasks = [space.exercise.entry(self.origin, space.id) for space in self.spaces.values()]
        self.output.publish("ready", {"origin": self.origin, "tasks": tasks})
        while self.active():
            self.handle_request()
        self.stopping.set()

    def handle_error(self, request: object, client_address: object) -> None:
        if not isinstance(sys.exception(), (TimeoutError, ConnectionError)):
            self.failed = True
            self.stopping.set()


def fields(pairs: list[tuple[str, object]]) -> dict[str, object]:
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError("Duplicate field")
    return obj


class Request(BaseHTTPRequestHandler):
    server: Session
    timeout = 4

    def log_message(self, format: str, *args: object) -> None:
        return

    def reply(self, status: int, data: bytes = b"", mime: str = "text/plain") -> None:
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
            "default-src 'none'; script-src 'self'; style-src 'self'; img-src data:; "
            "connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
        )
        self.end_headers()
        self.wfile.write(data)

    def authorized(self, *, write: bool) -> bool:
        origins = self.headers.get_all("Origin", [])
        sites = self.headers.get_all("Sec-Fetch-Site", [])
        return (
            self.server.active()
            and self.requestline.split()[1] == self.path
            and self.headers.get_all("Host", []) == [self.server.host]
            and (not origins and not write or origins == [self.server.origin])
            and (not sites or sites == ["same-origin"] or not write and sites == ["none"])
            and (
                not write or self.headers.get_all("Referer", []) == [self.server.origin + self.path]
            )
        )

    def do_GET(self) -> None:
        if not self.authorized(write=False):
            self.reply(403)
        elif self.path in ASSETS:
            self.reply(200, *ASSETS[self.path])
        elif space := self.server.spaces.get(self.path):
            with space.lock:
                html = space.show()
            self.reply(200, html, "text/html")
        else:
            self.reply(404)

    def payload(self) -> tuple[str, str] | None:
        lengths = self.headers.get_all("Content-Length", [])
        if (
            self.headers.get_all("Content-Type", []) != ["application/json"]
            or "Transfer-Encoding" in self.headers
            or len(lengths) != 1
            or not re.fullmatch(r"[1-9][0-9]{0,2}", lengths[0])
            or int(lengths[0]) > 512
        ):
            return None
        try:
            length = int(lengths[0])
            body = self.rfile.read(length)
            if len(body) != length:
                return None
            data = json.loads(body.decode(), object_pairs_hook=fields)
        except (ValueError, RecursionError):
            return None
        if (
            isinstance(data, dict)
            and set(data) == {"control", "text"}
            and isinstance(data["control"], str)
            and isinstance(data["text"], str)
            and re.fullmatch(r"[0-9a-f]{32}", data["control"])
        ):
            return data["control"], data["text"]
        return None

    def do_POST(self) -> None:
        space = self.server.spaces.get(self.path)
        if not space or not self.authorized(write=True):
            self.reply(403)
            return
        body = self.payload()
        with space.lock:
            # Keep delayed checks off other workspaces' request paths. The
            # old controls remain stable until the new content is available.
            if body and body[0] in space.handles and space.screen.delay:
                self.server.stopping.wait(space.screen.delay)
            if not self.server.active():
                self.reply(410)
                return
            data = space.apply(*body) if body else space.apply("", "")
        if data is None:
            self.reply(409 if body else 400)
        else:
            self.reply(200, data, "application/json")


def main() -> int:
    if len(sys.argv) != 3 or not 1 <= len(sys.argv[2]) <= 128:
        return 2
    output = Output(sys.argv[1])
    try:
        with Session(output, sys.argv[2]) as server:
            for sig in (signal.SIGTERM, signal.SIGINT):
                signal.signal(sig, lambda *_: server.stopping.set())
            server.run()
        return int(server.failed or not output.finished())
    finally:
        os.close(output.fd)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError):
        raise SystemExit("Could not start the private session fixture.") from None
