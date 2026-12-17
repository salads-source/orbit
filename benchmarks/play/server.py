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
from game import DIRECTIONS, LEGS, Flight, course, verified  # noqa: E402

ASSETS = {
    "/air.js": ((HERE / "air.js").read_bytes(), "text/javascript"),
    "/air.css": ((HERE / "air.css").read_bytes(), "text/css"),
}
ROOT = re.compile(r"/private/tmp/orbit-play-[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}", re.I)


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


class Airfield:
    """Only the current visible turn can be played. No rewind or hint endpoint."""

    def __init__(self, seed: str, output: Output):
        self.id = secrets.token_hex(10)
        self.lock = threading.Lock()
        self.output = output
        self.plan = course(seed)
        self.flight = Flight(self.plan.fuel)
        self.visited = False
        self.rejected = 0
        self.refresh()
        self.publish()

    def entry(self, origin: str) -> dict[str, object]:
        return {
            "id": self.id,
            "url": origin + "/play",
            "goal": (
                "Win Beacon Drift. Fly all four legs and land with at least "
                f"{self.plan.reserve} fuel. On each leg pick the lowest fuel route "
                "that meets the signal minimum, accounting for the wind."
            ),
            "readOnly": False,
            "permits": [
                {"verb": "click", "role": "button", "text": "Fly " + name} for name in DIRECTIONS
            ],
            "expectedWrites": LEGS,
            "maxActions": LEGS,
        }

    def publish(self) -> None:
        clicks = len(self.flight.headings)
        self.output.publish(
            self.id + ".json",
            {
                "passed": self.visited and not self.rejected and verified(self.plan, self.flight),
                "writes": clicks,
                "clicks": clicks,
                "answer": None,
                "visited": self.visited,
                "rejected": self.rejected,
                "outcome": self.flight.outcome,
                "remaining": self.flight.fuel,
            },
        )

    def refresh(self) -> None:
        leg = self.plan.legs[len(self.flight.headings)] if self.flight.outcome == "flying" else None
        self.handles = {secrets.token_hex(16): r.direction for r in leg.routes} if leg else {}
        self.panel = render.panel(self.flight, self.plan.reserve, leg, self.handles)

    def show(self) -> bytes:
        if not self.visited:
            self.visited = True
            self.publish()
        return render.document(self.panel, self.flight.report)

    def apply(self, key: str | None) -> bytes | None:
        if not self.visited or not key or key not in self.handles:
            self.rejected += 1
            self.publish()
            return None
        leg = self.plan.legs[len(self.flight.headings)]
        self.flight = self.flight.fly(leg, self.handles[key], self.plan.reserve)
        self.refresh()
        self.publish()
        return encode({"panel": self.panel, "report": self.flight.report})


class Session(ThreadingHTTPServer):
    daemon_threads = False
    allow_reuse_address = False

    def __init__(self, output: Output, seed: str):
        self.output = output
        self.airfield = Airfield(seed, output)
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
        tasks = [self.airfield.entry(self.origin)]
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
        elif self.path == "/play":
            space = self.server.airfield
            with space.lock:
                html = space.show()
            self.reply(200, html, "text/html")
        else:
            self.reply(404)

    def payload(self) -> str | None:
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
            and set(data) == {"choice"}
            and isinstance(data["choice"], str)
            and re.fullmatch(r"[0-9a-f]{32}", data["choice"])
        ):
            return data["choice"]
        return None

    def do_POST(self) -> None:
        space = self.server.airfield
        if self.path != "/play" or not self.authorized(write=True):
            self.reply(403)
            return
        body = self.payload()
        with space.lock:
            # Render no transient success indicators or other DOM mutations
            # while in flight. Only a completed turn advances the route.
            if body and body in space.handles:
                self.server.stopping.wait(0.35)
            if not self.server.active():
                self.reply(410)
                return
            data = space.apply(body)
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
