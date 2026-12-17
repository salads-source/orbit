"""Two isolated loopback seats and a shared monotonic referee. No remote services."""

from __future__ import annotations

import json
import secrets
import threading
import time
from collections.abc import Callable, Iterator
from contextlib import ExitStack, contextmanager, suppress
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

COUNTDOWN_MS = 3_000
ROUND_MS = 1_600
ROUNDS = 10
PLAYERS = ("A", "B")
KEYS = ("ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight")
HERE = Path(__file__).resolve().parent
_MS = 1_000_000
type Packet = dict[str, Any]


@dataclass(frozen=True, slots=True)
class _Attempt:
    key: str | None = None
    ms: int | None = None
    result: str = "miss"

    def record(self) -> Packet:
        return {"key": self.key, "ms": self.ms, "result": self.result}


@dataclass(slots=True)
class _Round:
    direction: str
    attempts: dict[str, _Attempt] = field(default_factory=dict)
    winner: str | None = None

    @property
    def cue(self) -> str:
        return "Move " + self.direction.removeprefix("Arrow").lower()

    def attempt(self, seat: str, key: str, ms: int) -> _Attempt | None:
        if seat in self.attempts:
            return None
        if key != self.direction:
            result = "wrong"
        elif self.winner is not None:
            result = "late"
        else:
            self.winner, result = seat, "hit"
        self.attempts[seat] = _Attempt(key, ms, result)
        return self.attempts[seat]


class _Game:
    """Each cue is drawn only when its round opens. The server owns all timing."""

    def __init__(self, clock: Callable[[], int] = time.monotonic_ns) -> None:
        self.clock = clock
        self.ready: set[str] = set()
        self.start: int | None = None
        self.rounds: list[_Round] = []
        self.changed = threading.Condition()
        self.closed = False

    def join(self, seat: str) -> None:
        with self.changed:
            self.ready.add(seat)
            if self.start is None and len(self.ready) == len(PLAYERS):
                self.start = self.clock() + COUNTDOWN_MS * _MS
                self.changed.notify_all()

    def _position(self) -> tuple[str, int, int]:
        """Under the condition lock, return phase, concluded rounds and remaining ms."""
        if self.start is None:
            return "waiting", 0, 0
        elapsed = (self.clock() - self.start) // _MS
        if elapsed < 0:
            return "countdown", 0, -elapsed
        done, within = divmod(elapsed, ROUND_MS)
        while len(self.rounds) < min(done + 1, ROUNDS):
            self.rounds.append(_Round(secrets.choice(KEYS)))
        if done >= ROUNDS:
            return "finished", ROUNDS, 0
        return "live", done, ROUND_MS - within

    def submit(self, seat: str, number: int, key: str) -> _Attempt | None:
        with self.changed:
            phase, done, left = self._position()
            if self.closed or phase != "live" or number != done + 1 or key not in KEYS:
                return None
            return self.rounds[done].attempt(seat, key, ROUND_MS - left)

    def _scores(self, done: int) -> dict[str, int]:
        return {p: sum(r.winner == p for r in self.rounds[:done]) for p in PLAYERS}

    def report(self) -> Packet:
        with self.changed:
            phase, done, _ = self._position()
            return {
                "phase": phase,
                "scores": self._scores(done),
                "rounds": [
                    {
                        "round": i,
                        "cue": r.cue,
                        "winner": r.winner,
                        **{p: r.attempts.get(p, _Attempt()).record() for p in PLAYERS},
                    }
                    for i, r in enumerate(self.rounds[:done], 1)
                ],
            }

    def events(self, seat: str) -> Iterator[Packet]:
        self.join(seat)
        previous = None
        while True:
            with self.changed:
                if self.closed:
                    return
                phase, done, remaining = self._position()
                count = (remaining + 999) // 1000 if phase == "countdown" else 0
                marker = (phase, done, count)
                if marker == previous:
                    wait_ms = remaining - max(0, count - 1) * 1000
                    self.changed.wait(wait_ms / 1000 if wait_ms else None)
                    continue
                previous = marker
                # The browser receives only its visible cue, score and history.
                # A rival move cannot change the current frame under the player.
                packet: Packet = {
                    "phase": phase,
                    "scores": self._scores(done),
                    "history": [
                        r.attempts.get(seat, _Attempt()).result for r in self.rounds[:done]
                    ],
                }
                if count:
                    packet["count"] = count
                if phase == "live":
                    packet.update(round=done + 1, cue=self.rounds[done].cue, remaining=remaining)
                    attempt = self.rounds[done].attempts.get(seat)
                    if attempt:
                        packet["receipt"] = {"result": attempt.result, "ms": attempt.ms}
            yield packet
            if phase == "finished":
                return

    def close(self) -> None:
        with self.changed:
            self.closed = True
            self.changed.notify_all()


class _Seat(ThreadingHTTPServer):
    daemon_threads = False
    allow_reuse_address = False

    def __init__(self, game: _Game, player: str) -> None:
        self.game = game
        self.player = player
        self.path = "/" + secrets.token_urlsafe(20) + "/"
        self.assets = {
            self.path: (
                "text/html",
                (HERE / "index.html").read_text().replace("@PLAYER@", player).encode(),
            ),
            self.path + "rally.css": ("text/css", (HERE / "rally.css").read_bytes()),
            self.path + "rally.js": ("text/javascript", (HERE / "rally.js").read_bytes()),
        }
        super().__init__(("127.0.0.1", 0), _Request)
        self.host = f"127.0.0.1:{self.server_port}"
        self.origin = "http://" + self.host
        self.url = self.origin + self.path


class _Request(BaseHTTPRequestHandler):
    timeout = 2
    server: _Seat

    def log_message(self, format: str, *args: object) -> None:
        pass  # Do not log seat URLs.

    def _allowed(self, *, write: bool = False) -> bool:
        origins = self.headers.get_all("Origin", [])
        sites = self.headers.get_all("Sec-Fetch-Site", [])
        return (
            self.requestline.split()[1] == self.path
            and self.headers.get_all("Host", []) == [self.server.host]
            and (origins == [self.server.origin] or (not origins and not write))
            and (not sites or sites == ["same-origin"] or (sites == ["none"] and not write))
        )

    def _reply(self, code: int, mime: str = "text/plain", data: bytes | None = b"") -> None:
        self.send_response(code)
        self.send_header("Content-Type", mime + "; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'none'; script-src 'self'; style-src 'self'; img-src data:; "
            "connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
        )
        if data is not None:
            self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if data:
            self.wfile.write(data)

    def do_GET(self) -> None:
        if not self._allowed():
            self._reply(403)
        elif asset := self.server.assets.get(self.path):
            self._reply(200, *asset)
        elif self.path == self.server.path + "events":
            self._reply(200, "text/event-stream", None)
            with suppress(ConnectionError, TimeoutError):
                for packet in self.server.game.events(self.server.player):
                    self.wfile.write(b"data: " + json.dumps(packet).encode() + b"\n\n")
                    self.wfile.flush()
        else:
            self._reply(404)

    def do_POST(self) -> None:
        if not self._allowed(write=True):
            return self._reply(403)
        if self.path != self.server.path + "move":
            return self._reply(404)
        sizes = self.headers.get_all("Content-Length", [])
        if (
            self.headers.get_all("Content-Type", []) != ["application/json"]
            or "Transfer-Encoding" in self.headers
            or len(sizes) != 1
            or not sizes[0].isascii()
            or not sizes[0].isdecimal()
            or len(sizes[0]) > 2
            or not 1 <= int(sizes[0]) <= 80
        ):
            return self._reply(400)
        try:
            payload = json.loads(self.rfile.read(int(sizes[0])))
            if (
                not isinstance(payload, list)
                or len(payload) != 2
                or type(payload[0]) is not int
                or payload[1] not in KEYS
            ):
                raise ValueError
        except ValueError:
            return self._reply(400)
        attempt = self.server.game.submit(self.server.player, *payload)
        if not attempt:
            return self._reply(409)
        self._reply(
            200,
            "application/json",
            json.dumps({"result": attempt.result, "ms": attempt.ms}).encode(),
        )


_sessions: dict[str, _Game] = {}
_lock = threading.Lock()


def report(url: str) -> Packet:
    """Return a detached referee record inside match(), never from a web route."""
    with _lock:
        game = _sessions.get(url)
    if not game:
        raise ValueError("This seat does not belong to a running match.")
    return game.report()


@contextmanager
def match() -> Iterator[tuple[str, str]]:
    """Serve a single disposable match on two independent IPv4 loopback origins."""
    game = _Game()
    with ExitStack() as stack:
        a, b = (stack.enter_context(_Seat(game, player)) for player in PLAYERS)
        for server in (a, b):
            thread = threading.Thread(target=server.serve_forever, args=(0.05,))
            thread.start()
            stack.callback(thread.join)
            stack.callback(server.shutdown)
        with _lock:
            _sessions[a.url] = _sessions[b.url] = game
        try:
            yield a.url, b.url
        finally:
            game.close()
            with _lock:
                _sessions.pop(a.url, None)
                _sessions.pop(b.url, None)
