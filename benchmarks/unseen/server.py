"""One disposable suite on IPv4 loopback. No public scoring or filesystem routes."""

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
from typing import ClassVar

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

from cases import Case, suite  # noqa: E402
from desks import Notebook  # noqa: E402

ASSETS = {
    name: ((HERE / name).read_bytes(), mime)
    for name, mime in [("desk.css", "text/css"), ("desk.js", "text/javascript")]
}
ROOT = re.compile(
    r"/(?:private/)?tmp/orbit-unseen-[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}", re.I
)


def encode(obj: object) -> bytes:
    return json.dumps(obj, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode()


class Output:
    """All filesystem access after startup is relative to an owner-only directory handle."""

    def __init__(self, folder: str):
        if not ROOT.fullmatch(folder):
            raise ValueError("Expected a dedicated temporary directory")
        self.fd = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        if not self.trusted() or {"ready", "finish"}.intersection(os.listdir(self.fd)):
            os.close(self.fd)
            raise ValueError("Expected a new owner-only directory")

    def trusted(self) -> bool:
        info = os.fstat(self.fd)
        return (
            info.st_uid == os.getuid() and stat.S_IMODE(info.st_mode) == 0o700 and info.st_nlink > 0
        )

    def finished(self) -> bool:
        if not self.trusted():
            return True
        try:
            os.stat("finish", dir_fd=self.fd, follow_symlinks=False)
            return True
        except FileNotFoundError:
            return False

    def publish(self, name: str, data: object) -> None:
        if not self.trusted():
            raise PermissionError
        tmp = "." + secrets.token_hex(16)
        fd = os.open(
            tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=self.fd
        )
        with os.fdopen(fd, "wb") as stream:
            stream.write(encode(data))
        os.replace(tmp, name, src_dir_fd=self.fd, dst_dir_fd=self.fd)


class Session:
    def __init__(self, case: Case, style: str, output: Output):
        self.case = case
        self.style = style
        self.id = secrets.token_hex(10)
        self.path = "/" + secrets.token_hex(16) + "/"
        self.output = output
        self.app = self.case.initial
        self.page = self.app.render()
        self.writes = 0
        self.visited = False
        self.publish()

    def manifest(self, origin: str) -> dict[str, object]:
        return {
            "id": self.id,
            "url": origin + self.path,
            "goal": self.case.goal,
            "readOnly": self.case.answer is not None,
        }

    def publish(self) -> None:
        score = self.case.outcome(self.app, self.writes, self.visited)
        self.output.publish(self.id + ".json", score)

    def show(self) -> bytes:
        if not self.visited:
            self.visited = True
            self.publish()
        return self.page.html(self.style).encode()

    def apply(self, data: object) -> bytes:
        if not self.visited or not isinstance(data, dict) or set(data) != {"control", "text"}:
            raise ValueError
        token = data["control"]
        text = data["text"]
        if (
            not isinstance(token, str)
            or token not in self.page.controls
            or not isinstance(text, str)
        ):
            raise ValueError
        if text and not isinstance(self.app, Notebook):
            raise ValueError
        next_app = self.app.change(self.page.controls[token], text)
        next_page = next_app.render()
        self.app, self.page = next_app, next_page
        self.writes += 1
        self.publish()
        return encode({"content": next_page.content, "notice": next_page.status})


class Server(ThreadingHTTPServer):
    daemon_threads = False
    allow_reuse_address = False
    request_queue_size = 12

    def __init__(self, out: Output, seed: str):
        self.out = out
        self.until = time.monotonic() + 1200
        self.stopping = threading.Event()
        self.lock = threading.Lock()
        self.sessions: dict[str, Session] = {}
        for case, appearance in suite(seed):
            session = Session(case, appearance, out)
            self.sessions[session.path] = session
        super().__init__(("127.0.0.1", 0), Request)
        self.host = f"127.0.0.1:{self.server_port}"
        self.origin = f"http://{self.host}"
        self.timeout = 0.15

    def active(self) -> bool:
        return (
            time.monotonic() < self.until and not self.stopping.is_set() and not self.out.finished()
        )

    def run(self) -> None:
        self.out.publish("ready", [s.manifest(self.origin) for s in self.sessions.values()])
        while self.active():
            self.handle_request()
        self.stopping.set()

    def handle_error(self, request: object, client_address: object) -> None:
        if not isinstance(sys.exception(), (TimeoutError, ConnectionError)):
            self.stopping.set()
            print("A local benchmark request failed", file=sys.stderr)


class Request(BaseHTTPRequestHandler):
    server: Server
    timeout = 4
    limits: ClassVar[str] = (
        "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; "
        "img-src data:; base-uri 'none'; form-action 'self'; frame-ancestors 'none'"
    )

    def log_message(self, format: str, *args: object) -> None:
        # Paths are private capabilities.
        return

    def reply(self, code: int, content: bytes = b"", mime: str = "text/plain") -> None:
        self.send_response(code)
        self.send_header("Content-Length", str(len(content)))
        self.send_header("Content-Type", mime + "; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Referrer-Policy", "same-origin")
        self.send_header("Content-Security-Policy", self.limits)
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        self.end_headers()
        self.wfile.write(content)

    def resolve(self) -> tuple[Session, str] | None:
        prefix = self.path[:34]
        name = self.path[34:]
        session = self.server.sessions.get(prefix)
        origins = self.headers.get_all("Origin", [])
        sites = self.headers.get_all("Sec-Fetch-Site", [])
        if (
            session is None
            or self.headers.get_all("Host", []) != [self.server.host]
            or (origins or self.command == "POST")
            and origins != [self.server.origin]
            or (name and sites and sites != ["same-origin"])
        ):
            return None
        return session, name

    def do_GET(self) -> None:
        resolved = self.resolve()
        if resolved is None:
            self.reply(404)
            return
        session, name = resolved
        with self.server.lock:
            if not self.server.active():
                self.reply(410)
                return
            if not name:
                content, mime = session.show(), "text/html"
            elif name in ASSETS:
                content, mime = ASSETS[name]
            else:
                self.reply(404)
                return
        self.reply(200, content, mime)

    def do_POST(self) -> None:
        resolved = self.resolve()
        if resolved is None or resolved[1] != "change":
            self.reply(404)
            return
        lengths = self.headers.get_all("Content-Length", [])
        if (
            self.headers.get_all("Content-Type", []) != ["application/json"]
            or "Transfer-Encoding" in self.headers
            or len(lengths) != 1
            or not re.fullmatch(r"[1-9][0-9]{0,2}", lengths[0])
            or int(lengths[0]) > 512
        ):
            self.reply(400)
            return
        size = int(lengths[0])
        payload = self.rfile.read(size)
        if len(payload) != size:
            self.reply(400)
            return
        try:
            data = json.loads(payload.decode("utf-8"))
            with self.server.lock:
                if not self.server.active():
                    self.reply(410)
                    return
                result = resolved[0].apply(data)
        except ValueError:
            self.reply(409)
            return
        self.reply(200, result, "application/json")


def main(folder: str, seed: str) -> None:
    out = Output(folder)
    try:
        with Server(out, seed) as server:
            signal.signal(signal.SIGTERM, lambda *_: server.stopping.set())
            signal.signal(signal.SIGINT, lambda *_: server.stopping.set())
            server.run()
    finally:
        os.close(out.fd)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("Usage: server.py ROOT SEED")
    try:
        main(*sys.argv[1:])
    except (OSError, ValueError):
        raise SystemExit("Could not open a private benchmark session") from None
