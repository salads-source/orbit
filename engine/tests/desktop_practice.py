"""Ephemeral two-button website for AutomaticAppleModelTests. Loopback only."""

import os
import secrets
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from time import monotonic

PAGE = b"""<!doctype html>
<html lang="en">
<meta charset="utf-8">
<title>Practice</title>
<section>
  <h1>Practice round</h1>
  <p id="state">Not started</p>
  <button id="start">Start practice</button>
  <button id="play" hidden>Play round</button>
</section>
<script>
const state = document.getElementById("state");
const start = document.getElementById("start");
const play = document.getElementById("play");
for (const button of [start, play]) {
  button.onclick = async () => {
    const reply = await fetch(button.id, {method: "POST", credentials: "omit"});
    if (!reply.ok) return;
    button.hidden = true;
    if (button === start) {
      state.textContent = "Your turn";
      play.hidden = false;
    } else {
      state.textContent = "Practice round complete";
    }
  };
}
</script>
</html>"""


def run(root: Path) -> None:
    if (
        root.parent != Path("/private/tmp")
        or not root.name.startswith("orbit-practice-")
        or root.stat().st_uid != os.getuid()
        or root.stat().st_mode & 0o077
    ):
        raise ValueError("Use a fresh, private test workspace")
    prefix = f"/{secrets.token_hex(16)}/"
    steps = ["start", "play"]
    witness = root / "events"
    witness.touch(exist_ok=False)

    class Practice(BaseHTTPRequestHandler):
        timeout = 3

        def log_message(self, format: str, *args: object) -> None:
            pass

        def reply(self, status: int, body: bytes = b"") -> None:
            self.send_response(status)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("Referrer-Policy", "no-referrer")
            self.send_header(
                "Content-Security-Policy",
                "default-src 'none'; script-src 'unsafe-inline'; connect-src 'self'; "
                "frame-ancestors 'none'; base-uri 'none'",
            )
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self) -> None:
            if self.headers.get("Host") == address and self.path == prefix:
                self.reply(200, PAGE)
            else:
                self.reply(404)

        def do_POST(self) -> None:
            if (
                self.headers.get("Host") != address
                or self.headers.get("Origin") != origin
                or self.path not in {prefix + "start", prefix + "play"}
            ):
                self.reply(403)
                return
            # The page cannot display success until the server has witnessed
            # exactly the next click. Record duplicates as test failures too.
            action = self.path.removeprefix(prefix)
            with witness.open("a", encoding="ascii") as events:
                events.write(action + "\n")
            if not steps or action != steps[0]:
                self.reply(409)
                return
            steps.pop(0)
            self.reply(204)

    with HTTPServer(("127.0.0.1", 0), Practice) as server:
        address = f"127.0.0.1:{server.server_port}"
        origin = "http://" + address
        (root / "address").write_text(origin + prefix, encoding="ascii")
        (root / "address").rename(root / "ready")
        deadline = monotonic() + 120
        server.timeout = 1
        while monotonic() < deadline:
            server.handle_request()


if __name__ == "__main__":
    run(Path(sys.argv[1]).resolve(strict=True))
