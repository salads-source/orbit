"""Explicit opt-in test launcher. Only the isolated benchmark page is captured.

Never loaded by launch.py, never packaged, never a provider observation.
The test supervisor constructs a private, per-run directory and exact URL
ticket before each case. No desktop, system audio, user profile or live tab.
"""

from __future__ import annotations

import asyncio
import base64
import json
import os
import re
import sys
from contextlib import suppress
from hashlib import sha256
from pathlib import Path
from time import time
from typing import Any
from urllib.parse import urlsplit

from playwright.async_api import Error

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from orbit.agent import service  # noqa: E402
from orbit.browser import PlaywrightBackend  # noqa: E402
from orbit.contracts import Action, RawView, Receipt, TargetLost  # noqa: E402
from orbit.main import main  # noqa: E402

STATIC = {
    "https://www.2048.org/",
    "https://www.selenium.dev/selenium/web/web-form.html",
    "https://demo.playwright.dev/todomvc/",
    "https://books.toscrape.com/",
    "https://docs.python.org/3/",
    "https://www.gutenberg.org/",
    "https://todomvc.com/examples/react/dist/",
    "https://the-internet.herokuapp.com/dynamic_controls",
    "https://books.toscrape.com/catalogue/category/books/poetry_23/index.html",
}
LOCAL = {"/play", "/shelves", "/proofs", "/workshops", "/rehearsals"}


def allowed(url: str) -> bool:
    if url in STATIC:
        return True
    parts = urlsplit(url)
    return bool(
        re.fullmatch(r"127\.0\.0\.1:[0-9]{1,5}", parts.netloc)
        and parts.scheme == "http"
        and parts.path in LOCAL
        and not parts.query
        and not parts.fragment
    )


def take_directory(folder: Path, url: str) -> tuple[Path, bool] | None:
    if not allowed(url):
        return None
    ticket = json.loads((folder / "current.json").read_bytes())
    if ticket["url"] != url or not re.fullmatch("[a-z0-9-]{1,40}", ticket["name"]):
        raise ValueError("Wrong capture target")
    path = folder / ticket["name"]
    if path.resolve() != path or not path.is_dir():
        raise ValueError("Wrong capture directory")
    scope = ticket.get("scope", "site")
    if scope not in ("site", "document"):
        raise ValueError("Unknown capture scope")
    return path, scope == "document"


def append(path: Path, **entry: object) -> None:
    with path.open("a", encoding="utf-8") as output:
        output.write(json.dumps(entry, ensure_ascii=False) + "\n")


class TrialPage(PlaywrightBackend):
    """A passive observer in a separate developer process with no input channel."""

    take: Path | None = None
    capture_base: Path | None = None
    pinned_document: tuple[str, bytes] | None = None
    started = 0.0
    count = 0
    size = 0
    last_digest: bytes = b""
    sampler: asyncio.Task[None] | None = None
    rectangles: dict[str, dict[str, Any]]

    def _validate_document(self) -> None:
        if self.pinned_document and (
            not self._page or self._page.url != self._url or self._document != self.pinned_document
        ):
            self._invalidate("The recorded exercise changed documents.")
            self._check()

    async def _frame(self) -> str:
        # The backend samples the CDP loader again immediately before input.
        frame = await super()._frame()
        self._validate_document()
        return frame

    async def sample(self) -> None:
        if not self.take or not self._page or not self._cdp:
            return
        url = self._page.url
        if not self._allowed(url) or self._lost or self._closed:
            return
        self._validate_document()
        frame = await self._cdp.send(
            "Page.captureScreenshot",
            {"format": "jpeg", "quality": 92, "captureBeyondViewport": False},
        )
        if not self._page or self._page.url != url or self._lost or self._closed:
            return
        body = base64.b64decode(frame["data"], validate=True)
        digest = sha256(body).digest()
        if digest == self.last_digest or len(body) > 3_000_000:
            return
        self.last_digest = digest
        self.size += len(body)
        self.count += 1
        name = f"{self.count:05}.jpg"
        now = time()
        await asyncio.to_thread((self.take / name).write_bytes, body)
        append(self.take / "frames.jsonl", time=now, file=name)

    async def capture(self) -> None:
        while (
            time() - self.started < 180
            and self.size < 48_000_000
            and not self._closed
            and not self._lost
        ):
            await asyncio.sleep(0.12)
            with suppress(Error, TimeoutError, TargetLost):
                await asyncio.wait_for(self.sample(), 1.5)

    def recording_directory(self) -> Path | None:
        grant = take_directory(self.capture_base or Path.cwd().parent / "film", self._url)
        if not grant:
            return None
        directory, pin = grant
        if pin:
            # Check the first committed URL before releasing even the initial
            # observation to the planner. A same-origin redirect is not enough.
            if not self._document or self._document[1] != sha256(self._url.encode()).digest():
                self._invalidate("The recorded exercise was redirected.")
                self._check()
            self.pinned_document = self._document
            self._validate_document()
        return directory

    async def observe(self) -> RawView:
        raw = await super().observe()
        self.rectangles = {e.id: e.bounds.model_dump() for e in raw.elements if e.bounds}
        if not self.started:
            self.started = time()
            if self.target != "web" or self.capture_image or not self._headless:
                raise ValueError("Recording requires an isolated text-only task")
            self.take = self.recording_directory()
            if self.take:
                await asyncio.wait_for(self.sample(), 3)
                self.sampler = asyncio.create_task(self.capture())
        return raw

    def record_dispatch(self, action: Action) -> None:
        self._validate_document()
        if self.take and action.action in {"click", "press", "type", "select"}:
            candidate = self.take / "permit.json"
            meta = json.loads(candidate.read_bytes())
            candidate.unlink()
            if action.action != meta["verb"] or action.value != meta.get("value"):
                raise ValueError("No matching test approval")
            rect = self.rectangles.get((action.target.id if action.target else None) or "")
            append(
                self.take / "events.jsonl",
                time=time(),
                verb=action.action,
                label=meta["label"],
                source=meta.get("source"),
                value=meta.get("value"),
                **(rect or {"x": 0, "y": 0, "width": 0, "height": 0}),
            )

    async def execute_arrow(
        self, action: Action, generation: int, fingerprint: str, deadline: float
    ) -> Receipt:
        self.record_dispatch(action)
        return await super().execute_arrow(action, generation, fingerprint, deadline)

    async def execute(self, action: Action, generation: int, fingerprint: str) -> Receipt:
        self.record_dispatch(action)
        return await super().execute(action, generation, fingerprint)

    async def close(self) -> None:
        sampler, self.sampler = self.sampler, None
        if sampler:
            sampler.cancel()
            await asyncio.gather(sampler, return_exceptions=True)
            with suppress(Error, TimeoutError, OSError, TargetLost):
                await asyncio.wait_for(self.sample(), 1)
        await super().close()


if __name__ == "__main__":
    parent = Path.cwd().parent
    st = parent.stat()
    if not (
        parent.parent == Path("/private/tmp")
        and parent.name.startswith("orbit-x-")
        and st.st_uid == os.getuid()
        and not st.st_mode & 0o077
        and (parent / "film").is_dir()
    ):
        raise SystemExit(2)
    # Test process only. No flag or recorder imports in the shipping app.
    service.PlaywrightBackend = TrialPage  # type: ignore[misc]
    main()
