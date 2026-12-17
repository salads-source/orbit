"""Offline Responses stand-in. This process is never launched by the paid game."""

import asyncio
import json
import os
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parent / "src"), str(HERE)]

from test_chrome_openai_search import Packet, ResponsesSearch, completed  # noqa: E402

from orbit.contracts import Action, Target  # noqa: E402


class Buttons(ResponsesSearch):
    """Exercise the real transport and a changing set of controls, without strategy."""

    def reply(self, request: Packet) -> bytes:
        assert request["stream"] is False and request["store"] is False
        assert request["model"] == "board-rehearsal"
        (message,) = request["input"]
        (part,) = message["content"]
        assert part["type"] == "input_text"
        view = json.loads(part["text"])["observation"]
        assert view["source"] == "playwright"
        assert view["origin"].startswith("http://127.0.0.1:")
        assert view["shared_categories"] == ["ui_text"] and "image" not in view
        controls = [e for e in view["elements"] if e["role"] == "button"]
        assert controls
        button = controls[0]
        action = Action(
            action="click",
            observation_id=view["observation_id"],
            target=Target(type="element", id=button["id"]),
            expected_result="The status changes.",
        ).model_dump()
        # A fixed viewport drops scroll and its associated landmark field.
        schema = request["text"]["format"]["schema"]
        if "landmark" in schema["properties"]:
            action["landmark"] = None
        assert set(schema["required"]) == set(action)
        return completed(action, request["model"], self.calls)


def check(root: Path) -> None:
    if (
        root.parent != Path("/private/tmp")
        or not root.name.startswith("orbit-chess-")
        or root.stat().st_uid != os.getuid()
        or root.stat().st_mode & 0o077
        or not (root / "run" / "control.sock").is_socket()
        or not __debug__
    ):
        raise ValueError("A private test engine is required.")


def publish(root: Path, port: str) -> None:
    (root / "model.tmp").write_text(port, encoding="ascii")
    (root / "model.tmp").rename(root / "model")
    deadline = time.monotonic() + 650
    while time.monotonic() < deadline and not (root / "finish").exists():
        time.sleep(0.1)


async def serve(root: Path) -> None:
    await asyncio.to_thread(check, root)
    model = Buttons(None)
    model.key = "fixture-only-rehearsal"
    async with model.serve() as options:
        port = options["endpoint"].split(":")[-1].split("/")[0]
        await asyncio.to_thread(publish, root, port)
        if model.failures:
            raise RuntimeError("Offline model refused the request") from model.failures[0]


if __name__ == "__main__":
    asyncio.run(serve(Path(sys.argv[1]).resolve(strict=True)))
