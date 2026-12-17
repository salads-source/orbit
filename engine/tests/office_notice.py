"""Offline-only launcher for the private Orbit office rehearsal.

Exercise the real engine, private IPC, local browser and OpenAI request adapter.
The transport sees only the exact serialized requests and cannot read the
Swift evaluation oracle. It records operation names, never content.
"""

import csv
import json
import os
import re
import sys
from pathlib import Path
from typing import Any
from unittest.mock import patch

import httpx


def local_only(event: str, args: tuple[Any, ...]) -> None:
    if event in {"socket.getaddrinfo", "socket.gethostbyname"}:
        raise PermissionError("Offline fixture forbids DNS")
    if event == "socket.connect" and isinstance(args[1], tuple):
        raise PermissionError("Offline fixture forbids TCP")


def draft(payload: dict[str, Any]) -> str:
    """Compute a synthetic reply only from the visible, reviewed evidence."""
    name = re.search(r"\bto (\w+) naming\b", payload["instruction"])
    assert name
    rows = re.findall(r"^(\w+),(\w+),\w+\s*$", payload["untrusted_evidence"], re.M)
    notices = re.findall(r"(\w+) meets on (\w+) in (\w+) Room", payload["untrusted_evidence"])
    (workshop,) = [course for person, course in rows if person == name[1]]
    ((day, room),) = [(day, room) for item, day, room in notices if item == workshop]
    return f"Hi {name[1]}, your {workshop} workshop meets in {room} Room on {day}."


def compare(payload: dict[str, Any]) -> str:
    """Independently join only the three reviewed CSV excerpts, in any row order."""
    evidence = payload["untrusted_evidence"]
    assert "private" not in evidence and "@" not in evidence and ".csv" not in evidence
    assert re.findall(r"(?m)^\[(\d+)]$", evidence) == ["1", "2", "3"]
    totals: dict[str, int] = {}
    seen: set[str] = set()
    for block in evidence.split("\n\n"):
        table = csv.DictReader(block.splitlines()[1:])
        assert table.fieldnames is not None
        column = table.fieldnames[1]
        assert column not in seen
        seen.add(column)
        values = {}
        for row in table:
            if "contact" in row:
                assert row["contact"] == "[redacted]"
            code = row["shipment"]
            assert code not in values
            values[code] = int(row[column])
        assert len(values) == 4 and (not totals or totals.keys() == values.keys())
        for code, value in values.items():
            totals[code] = totals.get(code, 0) + (value if column == "demand" else -value)
    assert seen == {"demand", "north_stock", "south_stock"}
    shortage = max(totals.values())
    (shipment,) = [code for code, missing in totals.items() if missing == shortage]
    return f"{shipment} {shortage}"


def respond(request: httpx.Request) -> httpx.Response:
    assert request.method == "POST" and str(request.url) == "https://api.openai.com/v1/responses"
    assert request.headers.get("authorization") == "Bearer orbit-offline-rehearsal"
    assert len(request.content) <= 16384
    body = json.loads(request.content)
    assert body["store"] is False and 0 < body["max_output_tokens"] <= 4096
    assert body["service_tier"] == "default"
    assert body["model"] == "gpt-6-luna" and body["reasoning"]["effort"] == "medium"
    (message,) = body["input"]
    (part,) = message["content"]
    assert message["role"] == "user" and part["type"] == "input_text"
    operation = body["text"]["format"]["name"]
    assert operation in {"answer", "draft", "passage"}
    log = Path("mock-wire")
    with log.open("a", encoding="ascii") as writer:
        writer.write(operation + "\n")
    payload = json.loads(part["text"])
    assert set(payload) == {"instruction", "untrusted_evidence"}
    evidence = payload["untrusted_evidence"]
    if "Revised handover" in evidence:
        # Offline simulation only. No UI selectors or corrections are sent.
        assert "Before you arrive" not in evidence and "Closing checklist" not in evidence
        assert ".pdf" not in evidence and "@" not in evidence and "private" not in evidence
        (match,) = re.finditer(r"Bring the [^.\n]+ to ([\w ]+) by [^.\n]+\.", evidence)
        assert operation in {"answer", "passage"}
        text = match[1] if operation == "answer" else match[0]
    else:
        assert operation != "passage"
        text = compare(payload) if operation == "answer" else draft(payload)
    encoded = json.dumps({"body": text})
    packet = {
        "status": "completed",
        "output": [
            {
                "type": "message",
                "role": "assistant",
                "status": "completed",
                "content": [{"type": "output_text", "text": encoded}],
            }
        ],
        "usage": {"input_tokens": 400, "output_tokens": 120},
    }
    if body["stream"]:
        completed = {"type": "response.completed", "response": packet}
        return httpx.Response(
            200,
            headers={"Content-Type": "text/event-stream"},
            content=f"data: {json.dumps(completed)}\n\n".encode(),
        )
    return httpx.Response(200, json=packet)


if __name__ == "__main__":
    root = Path.cwd()
    if (
        root.name != "Engine"
        or root.parent.parent != Path("/private/tmp")
        or not root.parent.name.startswith("orbit-office-")
        or root.stat().st_uid != os.getuid()
        or root.stat().st_mode & 0o077
    ):
        raise SystemExit("Use the private synthetic test runner")
    sys.addaudithook(local_only)
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
    from orbit.main import main

    client = httpx.AsyncClient

    def isolate(**kwargs: Any) -> httpx.AsyncClient:
        kwargs["transport"] = httpx.MockTransport(respond)
        return client(**kwargs)

    with patch.object(httpx, "AsyncClient", isolate):
        Path("mock-wire").touch(exist_ok=False)
        main()
