"""Single-use synthetic compatible endpoint for SuggestionEngineTests. No account or model."""

from __future__ import annotations

import hashlib
import json
import os
import secrets
import select
import socket
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from time import monotonic
from typing import Any


def serve(folder: Path) -> None:
    if (
        folder.parent != Path("/private/tmp")
        or not folder.name.startswith("orbit-suggestions-")
        or folder.stat().st_uid != os.getuid()
        or folder.stat().st_mode & 0o077
    ):
        raise ValueError("Use an isolated, private fixture directory")
    route = f"/{secrets.token_hex(16)}/v1"
    contacts = folder / "contacts"
    contacts.touch(exist_ok=False)

    def signal(name: str, value: str = "") -> None:
        staging = folder / (name + ".tmp")
        with staging.open("x", encoding="ascii") as file:
            file.write(value)
        staging.rename(folder / name)

    class Server(HTTPServer):
        # Count accepted connections, including attempted probes before approval.
        def get_request(self) -> tuple[socket.socket, Any]:
            peer, remote = super().get_request()
            with contacts.open("ab") as witness:
                witness.write(b"+")
            return peer, remote

    class Handler(BaseHTTPRequestHandler):
        timeout = 3

        def log_message(self, format: str, *args: object) -> None:
            pass

        def do_POST(self) -> None:
            try:
                if (
                    self.path != route + "/chat/completions"
                    or self.headers.get("Host") != address
                    or self.headers.get("Authorization") != "Bearer synthetic-loopback-key"
                    or self.headers.get("Transfer-Encoding")
                ):
                    raise ValueError
                size = int(self.headers["Content-Length"])
                if not 1 <= size <= 65536:
                    raise ValueError
                data = self.rfile.read(size)
                packet = json.loads(data)
                model = packet["model"]
                if (
                    model
                    not in {"outline", "invalid", "draft", "answer", "hold-outline", "hold-draft"}
                    or packet["stream"] is not False
                    or "tools" in packet
                    or any(
                        forbidden in data
                        for forbidden in (
                            b"/private/tmp/",
                            folder.name.encode(),
                            b"museum.example.org",
                            b"Rehearsal-hidden-name",
                            b"forest@example.invalid",
                            b"violet-739",
                            b"synthetic-loopback-key",
                        )
                    )
                ):
                    raise ValueError
                system, user = packet["messages"]
                if user["role"] != "user" or system["role"] != "system":
                    raise ValueError
                fields = json.loads(user["content"])
                draft = model.endswith("draft")
                operation = "answer" if model == "answer" else "draft" if draft else "outline"
                expected = (
                    {"instruction", "untrusted_evidence"}
                    if draft or model == "answer"
                    else {"instruction"}
                )
                if (
                    set(fields) != expected
                    or packet["response_format"]["json_schema"]["name"] != operation
                ):
                    raise ValueError
                plain = fields["instruction"] + "\0" + fields.get("untrusted_evidence", "")
                # Record the digest only. XCTest computes the other side from
                # the exact text visible before the single approval.
                signal("receipt", hashlib.sha256(plain.encode()).hexdigest())
                if model.startswith("hold-"):
                    deadline = monotonic() + 8
                    while not (folder / "release").exists():
                        if monotonic() > deadline:
                            raise ValueError
                        if select.select([self.connection], [], [], 0.025)[0]:
                            if self.connection.recv(1, socket.MSG_PEEK):
                                raise ValueError
                            signal("cancelled")
                            return
                result: dict[str, Any]
                if model == "answer":
                    if "Tuesday" not in fields["untrusted_evidence"]:
                        raise ValueError
                    result = {"body": "The event is on Tuesday."}
                elif draft:
                    result = {"body": "The rehearsal is on Tuesday in the West Hall."}
                else:
                    target = "unapproved.invalid" if model == "invalid" else "destination-1.invalid"
                    result = {
                        "steps": [
                            {
                                "tool": "application",
                                "target": "Mail",
                                "instruction": "Check my inbox",
                            },
                            {
                                "tool": "website",
                                "target": target,
                                "instruction": "Read opening hours",
                            },
                        ]
                    }
                content = {"role": "assistant", "content": json.dumps(result)}
                body = json.dumps(
                    {
                        "choices": [{"message": content, "finish_reason": "stop"}],
                        "usage": {"prompt_tokens": 12, "completion_tokens": 8},
                    }
                ).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except (ValueError, TypeError, KeyError, OSError):
                (folder / "failed").touch()
                self.close_connection = True

    with Server(("127.0.0.1", 0), Handler) as server:
        address = f"127.0.0.1:{server.server_port}"
        signal("ready", f"http://{address}{route}")
        deadline = monotonic() + 90
        server.timeout = 1
        while monotonic() < deadline:
            server.handle_request()


if __name__ == "__main__":
    serve(Path(sys.argv[1]).resolve(strict=True))
