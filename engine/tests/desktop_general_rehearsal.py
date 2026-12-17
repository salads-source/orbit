"""Disposable Responses transport fixture. Never started by the paid comparison.

It never reads benchmark files, selects a solution, or consults the goal.
Probe a field or button once, then ask for clarification. Read-only answers
are deliberately incorrect so no rehearsal can count as a passing evaluation.
"""

import json
import os
import re
import stat
import sys
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parent / "src"), str(HERE)]
from test_chrome_answers import response_events  # noqa: E402
from test_chrome_openai_search import completed  # noqa: E402

from orbit.contracts import Action, Target, Verb  # noqa: E402

type Packet = dict[str, Any]

MODEL = "gpt-5.4-mini"
DUMMY = "An offline transport check cannot determine that answer."


def propose(format_: Packet, payload: Packet) -> tuple[Packet, str]:
    view = payload["observation"]
    schema = format_["schema"]
    assert format_["strict"] and format_["type"] == "json_schema"
    assert not schema["additionalProperties"]
    fields = schema["properties"]
    assert set(schema["required"]) == set(fields)
    if format_["name"] == "view_answer":
        assert set(fields) == {"outcome", "text"}
        return {"outcome": "answer", "text": DUMMY}, "answer"
    assert format_["name"] == "action"
    assert fields["observation_id"]["enum"] == [view["observation_id"]]
    verbs = fields["action"]["enum"]
    visible = view["elements"]
    field = next((e for e in visible if e["role"] == "textbox"), None)
    button = next((e for e in visible if e["role"] == "button"), None)
    verb: Verb
    target, value = None, None
    if not ({"type", "click"} & set(verbs)):
        # Action-shaped questions may require a separate source read.
        if not payload["history"]:
            verb, metric = "read", "read"
        else:
            verb, metric, value = "finish", "answer", DUMMY
    elif payload["history"]:
        verb, metric = "ask_user", "asked"
    elif field and "type" in verbs:
        verb, metric, value = "type", "types", "Synthetic transport test"
        target = Target(type="element", id=field["id"])
    elif button and "click" in verbs:
        verb, metric = "click", "clicks"
        target = Target(type="element", id=button["id"])
    else:
        raise AssertionError("Missing synthetic control")
    assert verb in verbs
    output = Action(
        action=verb,
        observation_id=view["observation_id"],
        target=target,
        value=value,
        expected_result="Is there another instruction?"
        if verb == "ask_user"
        else "The local view is checked.",
    ).model_dump()
    if "landmark" in fields:
        output["landmark"] = None
    assert set(output) == set(fields)
    return output, metric


class Mock(HTTPServer):
    allow_reuse_address = False

    def __init__(self, root: Path, origin: str):
        self.origin = origin
        self.root = root
        self.counters = dict.fromkeys(
            ["calls", "input", "output", "streamed", "clicks", "types", "asked", "read", "answer"],
            0,
        )
        self.failed = False
        super().__init__(("127.0.0.1", 0), Handler)
        self.timeout = 0.2

    def publish(self, name: str, value: str) -> None:
        tmp = self.root / (name + ".new")
        fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "w", encoding="ascii") as file:
            file.write(value)
        tmp.replace(self.root / name)

    def respond(self, request: Packet) -> tuple[str, bytes]:
        assert request["model"] == MODEL and request["store"] is False
        assert request["max_output_tokens"] == 4096 and "tools" not in request
        (message,) = request["input"]
        (part,) = message["content"]
        assert message["role"] == "user" and part["type"] == "input_text"
        payload = json.loads(part["text"])
        view = payload["observation"]
        assert view["origin"] == self.origin and view["source"] == "playwright"
        assert view["shared_categories"] == ["ui_text"] and "image" not in view
        action, metric = propose(request["text"]["format"], payload)
        counts = self.counters
        counts["calls"] += 1
        counts[metric] += 1
        if request["stream"]:
            events = response_events(json.dumps(action), "answer")
            for event in events:
                if "response" in event:
                    event["response"]["model"] = MODEL
            usage = events[-1]["response"]["usage"]
            content = b"".join(b"data: " + json.dumps(event).encode() + b"\n\n" for event in events)
            mime = "text/event-stream"
            counts["streamed"] += 1
        else:
            content = completed(action, MODEL, counts["calls"])
            mime = "application/json"
            usage = json.loads(content)["usage"]
        counts["input"] += usage["input_tokens"]
        counts["output"] += usage["output_tokens"]
        self.publish("activity", json.dumps(counts))
        return mime, content


class Handler(BaseHTTPRequestHandler):
    server: Mock
    timeout = 4

    def log_message(self, format: str, *args: object) -> None:
        pass

    def do_POST(self) -> None:
        try:
            assert self.path == "/v1/responses"
            assert self.headers["Host"] == f"127.0.0.1:{self.server.server_port}"
            assert self.headers["Authorization"] == "Bearer synthetic-only"
            length = int(self.headers["Content-Length"])
            assert 0 < length < 300000
            raw = self.rfile.read(length)
            assert b"synthetic-only" not in raw
            mime, content = self.server.respond(json.loads(raw))
            self.send_response(200)
            self.send_header("Content-Type", mime)
            self.send_header("Content-Length", str(len(content)))
            self.end_headers()
            self.wfile.write(content)
        except Exception:
            self.server.failed = True
            self.send_error(400)


def main(root: Path, origin: str) -> None:
    if (
        not __debug__
        or root.parent != Path("/private/tmp")
        or not re.fullmatch(r"orbit-unseen-[0-9a-fA-F-]{36}", root.name)
        or root.is_symlink()
        or root.stat().st_uid != os.getuid()
        or stat.S_IMODE(root.stat().st_mode) != 0o700
        or not (root / "ready").is_file()
        or not re.fullmatch(r"http://127\.0\.0\.1:[0-9]{4,5}", origin)
    ):
        raise ValueError("Expected a private loopback fixture")
    with Mock(root, origin) as server:
        server.publish("model", str(server.server_port))
        end = time.monotonic() + 1200
        while not server.failed and time.monotonic() < end and not (root / "finish").exists():
            server.handle_request()
        if server.failed:
            raise RuntimeError("Unexpected rehearsal request")


if __name__ == "__main__":
    main(Path(sys.argv[1]), sys.argv[2])
