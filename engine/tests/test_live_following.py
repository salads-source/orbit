"""Exercise the real scheduling and input boundary against a disposable loopback page."""

import asyncio
import json
from collections.abc import AsyncIterator, Callable, Iterator
from contextlib import suppress
from dataclasses import dataclass, field
from typing import Any
from unittest.mock import patch

import httpx
import pytest
import test_automatic_start
from playwright.async_api import Page
from pydantic import ValidationError

from orbit.agent.service import Service
from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.browser import PlaywrightBackend
from orbit.browser.cues import CueTracker
from orbit.configuration.run import Run
from orbit.contracts import TargetLost
from orbit.ipc.control import Fault
from orbit.planner.arrows import ArrowTurn
from orbit.planner.cues import CueSession
from orbit.providers import MockProvider, Provider
from orbit.providers.gateway import Gateway

service = test_automatic_start.service

_PAGE = b"""<!doctype html><meta charset="utf-8"><link rel="icon" href="data:,">
<link rel="stylesheet" href="/theme.css">
<h1>Beacon practice</h1>
<p id="prompt">Press any arrow key to start.</p>
<div id="field"></div>
<script>
const mode = location.pathname.slice(1);
const promptLine = document.getElementById("prompt");
const field = document.getElementById("field");
window.events = [];
window.blocked = [];
function probe(name) {
  fetch("/" + name, {method: "POST", body: "synthetic"}).catch(() => blocked.push(name));
}
if (mode === "network") probe("before");
if (mode === "plain") promptLine.textContent = "Choose a direction when ready.";
if (mode === "specific") promptLine.textContent = "Press the up arrow to start.";
if (mode === "invisible") promptLine.style.opacity = "0";
if (mode === "absent") promptLine.hidden = true;
if (mode === "offscreen") promptLine.style = "position:fixed;top:10000px";
if (mode === "transparent") promptLine.style.color = "transparent";
if (mode === "covered") field.style = "position:fixed;inset:0;background:white";
if (mode === "passive") field.style = "pointer-events:none;position:fixed;inset:0;background:red";
if (mode === "split") promptLine.innerHTML = "<span>Press any</span> arrow <b>key</b> to start.";
if (mode === "nested") promptLine.innerHTML = "<span style='color:transparent'>Press any arrow key to start.</span>";
if (mode === "svg" || mode === "faded") {
  promptLine.innerHTML = '<svg width="240" height="80">' +
    '<text x="8" y="25">Press any arrow</text><text x="8" y="46">key to start.</text></svg>';
  if (mode === "faded") promptLine.querySelector("svg").style.fillOpacity = "0";
}
if (mode === "masked") field.textContent = "visitor@fixture.invalid";
if (mode === "ended") field.innerHTML = "<p>Game over</p>";
if (mode === "editing") document.body.appendChild(document.createElement("input")).focus();
if (mode === "modal") document.body.appendChild(document.createElement("dialog")).showModal();
function shape(turn) {
  return '<svg width="64" height="64" viewBox="0 0 32 32"><g transform="rotate(' +
    turn + ' 16 16)" stroke="#07367b" stroke-width="4" fill="none">' +
    '<polyline points="8,4 23,16 8,28"/></g></svg>';
}
for (const kind of ["keydown", "keyup"]) document.addEventListener(kind, e => {
  window.events.push([e.type, e.key, e.target === document, navigator.onLine,
                      e.ctrlKey || e.metaKey || e.altKey || e.shiftKey || e.repeat]);
  if (kind !== "keydown") return;
  if (mode !== "unhandled") e.preventDefault();
  if (mode === "network") {
    probe("after");
    fetch("/result").catch(() => blocked.push("result"));
    const image = new Image();
    image.onerror = () => blocked.push("late");
    image.src = "/late.png";
  }
  if (mode !== "unchanged") promptLine.textContent = "Round " + events.length;
  if (mode === "moving" && events.length === 1) {
    field.innerHTML = shape(0) + shape(270);
  } else if (mode === "moving" || mode === "network") {
    if (mode === "moving") {
      probe("after-motion");
      fetch("/motion-result").catch(() => blocked.push("motion-result"));
      const image = new Image();
      image.onerror = () => blocked.push("late-motion");
      image.src = "/after-motion.png";
    }
    field.replaceChildren();
    promptLine.textContent = "Game over";
  }
});
</script>"""
_STYLE = b"""body { margin:0; background:#eee }
svg { position:absolute; left:390px; top:330px }
svg + svg { animation: approach 1.3s linear infinite }
@keyframes approach { from { transform:translateX(396px) } to { transform:translateX(58px) } }
"""


@dataclass
class Activity:
    origin: str = ""
    requests: list[tuple[str, str]] = field(default_factory=list)

    async def serve(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        try:
            async with asyncio.timeout(3):
                header = await reader.readuntil(b"\r\n\r\n")
                method, path, _ = header.split(b"\r\n", 1)[0].decode("ascii").split()
                self.requests.append((method, path))
                content, body = (
                    (b"text/css", _STYLE) if path == "/theme.css" else (b"text/html", _PAGE)
                )
                writer.write(
                    b"HTTP/1.1 200 OK\r\nContent-Type: "
                    + content
                    + b"\r\nConnection: close\r\n\r\n"
                    + body
                )
                await writer.drain()
        except (TimeoutError, OSError, asyncio.IncompleteReadError):
            pass
        finally:
            writer.close()
            with suppress(OSError):
                await writer.wait_closed()


@pytest.fixture
async def site() -> AsyncIterator[Activity]:
    site = Activity()
    async with await asyncio.start_server(site.serve, "127.0.0.1", 0) as server:
        site.origin = f"http://127.0.0.1:{server.sockets[0].getsockname()[1]}"
        yield site


@pytest.fixture(autouse=True)
def no_inference() -> Iterator[None]:
    with (
        patch.object(MockProvider, "plan") as planner,
        patch.object(MockProvider, "decide") as decision,
    ):
        yield
        planner.assert_not_called()
        decision.assert_not_called()


def _grant(origin: str) -> dict[str, Any]:
    return {
        "target": "web",
        "mode": "autonomous",
        "url": origin + "/exercise",
        "goal": "Open website",
        "open_only": True,
        "keep_ready": True,
        "follow_cues": True,
        "policy": {"allowed_targets": ["web"], "allowed_origins": [origin]},
    }


@pytest.mark.parametrize(
    "change",
    [
        {"target": "demo", "url": ""},
        {"goal": "Press any key"},
        {"mode": "guide"},
        {"open_only": False},
        {"keep_ready": False},
        {"read_only": True},
        {"decision": {"kind": "mock"}},
        {"provider": {"kind": "apple"}},
        {"planner_scroll": True},
        {"allow_visual_input": True},
        {"allow_www_redirect": True},
        {"verify_text": "Points"},
        {"policy": {}},
        {"policy": {"allowed_targets": []}},
        {"policy": {"allowed_origins": []}},
        {"policy": {"allowed_targets": ["web", "demo"]}},
        {"policy": {"allowed_origins": ["https://board.invalid", "https://other.invalid"]}},
        {"policy": {"excluded_targets": ["web"]}},
        {"policy": {"share_image": True}},
        {"policy": {"hidden_ids": ["panel"]}},
        {"policy": {"masks": [{"x": 1, "y": 2, "width": 20, "height": 40}]}},
    ],
)
def test_only_explicit_local_unmasked_writable_starts(change: dict[str, Any]) -> None:
    spec = _grant("https://board.invalid")
    assert Run.model_validate(spec).follow_cues
    if change.get("policy"):
        change = {"policy": {**spec["policy"], **change["policy"]}}
    with pytest.raises(ValidationError):
        Run.model_validate({**spec, **change})


async def _start(service: Service, site: Activity, route: str, **changes: Any) -> Task:
    spec = {**_grant(site.origin), "url": f"{site.origin}/{route}", **changes}
    reply = await service.dispatch("start", spec)
    return service.pool.get(reply["id"])


async def _wait(task: Task, condition: Callable[[], bool]) -> None:
    # This task can cross WAITING_FOR_USER before its watcher gets to run.
    # Wait for the exact advertised state and preserve the service callback.
    wake = asyncio.Event()
    prior = task.changed

    def changed() -> None:
        wake.set()
        prior()

    task.changed = changed
    try:
        async with asyncio.timeout(15):
            while not condition():
                await wake.wait()
                wake.clear()
    finally:
        task.changed = prior


async def _finished(task: Task) -> Page:
    await _wait(task, lambda: task.cues is None)
    assert task.state == State.WAITING_FOR_USER, (task.state, task.summary, task.history)
    assert task.grant.arrow is None and not task.proposal
    assert task.snapshot()["metrics"]["combined_model_calls"] == 0
    assert isinstance(task.backend, PlaywrightBackend)
    return task.backend.cue_page()


async def _receipts(service: Service, task: Task) -> list[str]:
    rows = await service.db.rows(
        "SELECT verification FROM journal WHERE task_id=? AND category='press' "
        "AND recovery='RESULT' ORDER BY seq",
        task.id,
    )
    return [row["verification"] for row in rows]


@pytest.mark.integration
@pytest.mark.parametrize(
    "choice",
    ["ArrowLeft", "ArrowUp", "decline", "stale", "Enter", "masked", "stop", "svg", "faded"],
)
async def test_planner_must_choose_a_current_permitted_direction(
    service: Service, site: Activity, choice: str
) -> None:
    # Only the HTTP transport is synthetic. The schema, dispatch, page,
    # before/after state and journal all use the production path.
    requests: list[dict[str, Any]] = []
    waiting = asyncio.Event()

    async def reply(request: httpx.Request) -> httpx.Response:
        raw = json.loads(request.content)
        packet = json.loads(raw["input"][0]["content"][0]["text"])
        requests.append(packet)
        if choice == "stop":
            waiting.set()
            await asyncio.Event().wait()
        assert request.url.host == "api.openai.com"
        assert raw["store"] is False and raw["stream"] is False
        assert raw["max_output_tokens"] <= 1024
        assert "visitor@fixture.invalid" not in str(raw)
        schema = raw["text"]["format"]["schema"]["properties"]
        assert set(schema["action"]["enum"]) == {"press", "ask_user"}
        key = "ArrowDown" if choice == "stale" else "ArrowUp" if choice == "svg" else choice
        action = {
            "action": "ask_user" if choice == "decline" else "press",
            "value": None if choice == "decline" else key,
            "observation_id": "gone"
            if choice == "stale"
            else packet["observation"]["observation_id"],
            "target": None,
            "expected_result": "A visible round starts.",
        }
        return httpx.Response(
            200,
            json={
                "status": "completed",
                "usage": {"input_tokens": 50, "output_tokens": 25},
                "output": [
                    {
                        "type": "message",
                        "content": [{"type": "output_text", "text": json.dumps(action)}],
                    }
                ],
            },
        )

    config = {
        "kind": "openai",
        "model": "fixture-only",
        "api_key": "synthetic",
        "allow_remote": True,
    }
    planner = Gateway(Provider.model_validate(config), httpx.MockTransport(reply))
    with patch("orbit.agent.task.create_provider", return_value=planner):
        task = await _start(
            service,
            site,
            choice if choice in {"masked", "svg", "faded"} else "network",
            max_steps=1,
            goal="Play the visible activity",
            provider=config,
            max_retries=0,
        )
        if choice == "stop":
            await asyncio.wait_for(waiting.wait(), timeout=8)
            await service.dispatch("stop", {})
            await _wait(task, lambda: task.state == State.CANCELLED)
        else:
            await _wait(task, lambda: task.cues is None)
    assert len(requests) == (0 if choice in {"masked", "faded"} else 1), (task.summary, task.state)
    assert task.stats.get("direction_start_detected", 0) == len(requests)
    assert task.stats.get("direction_declined", 0) == int(choice == "decline")
    if requests:
        assert requests[0]["goal"] == "Play the visible activity"
        assert not requests[0]["observation"].get("image")
    valid = choice in {"ArrowLeft", "ArrowUp", "svg"}
    assert await _receipts(service, task) == (["VERIFIED"] if valid else [])
    assert task.stats.get("direction_plans", 0) == int(valid)
    if valid:
        assert isinstance(task.backend, PlaywrightBackend)
        page = task.backend.cue_page()
        expected = "ArrowUp" if choice == "svg" else choice
        assert await page.evaluate("window.events.map(e => e[1])") == [expected, expected]
        assert task.snapshot()["metrics"]["combined_model_calls"] == 1


@pytest.mark.integration
async def test_no_borrowing_cue_authority_from_an_ordinary_page(
    service: Service, site: Activity
) -> None:
    task = await _start(service, site, "ordinary", follow_cues=False)
    await _wait(task, lambda: task.state in {State.WAITING_FOR_USER, State.PAUSED, State.FAILED})
    assert task.awaiting_instruction, (task.state, task.summary, task.history)
    assert task.cues is None and not task.snapshot()["cue_workspace"]
    assert isinstance(task.backend, PlaywrightBackend) and task.backend._page
    with pytest.raises(TargetLost):
        task.backend.cue_page()
    assert await task.backend._page.evaluate("window.events") == []
    assert not await _receipts(service, task)


@pytest.mark.integration
@pytest.mark.parametrize(
    "route",
    [
        "plain",
        "specific",
        "absent",
        "offscreen",
        "invisible",
        "transparent",
        "covered",
        "passive",
        "nested",
        "faded",
        "masked",
        "ended",
    ],
)
async def test_only_visible_unmasked_any_direction_start(
    service: Service, site: Activity, route: str
) -> None:
    task = await _start(service, site, route, max_steps=1)
    page = await _finished(task)
    assert await page.evaluate("window.events") == []
    assert not await _receipts(service, task)
    assert task.awaiting_instruction and not task.snapshot()["following_cues"]
    assert "visitor@fixture.invalid" not in str(task.snapshot())


@pytest.mark.integration
async def test_ready_manual_turn_does_not_restart_automatic_following(
    service: Service, site: Activity
) -> None:
    with patch.object(CueTracker, "suggest", return_value="invalid"):
        task = await _start(service, site, "manual")
        page = await _finished(task)
    assert task.snapshot()["arrow_eligible"] and await page.evaluate("window.events.length") == 2
    turn = {"id": task.id, "goal": "left", "ready_at": task.updated_at, "direct_arrow": True}
    await service.dispatch("followup", turn)
    await _wait(task, lambda: task.state in {State.WAITING_FOR_USER, State.PAUSED, State.FAILED})
    assert task.awaiting_instruction, (task.state, task.summary, task.history)
    assert task.cues is None and task.grant.arrow is None
    assert task.snapshot()["arrow_eligible"] and not task.grant.ended
    assert await _receipts(service, task) == ["VERIFIED", "VERIFIED"]
    with pytest.raises(Fault):
        await service.dispatch("followup", turn)
    assert await page.evaluate("window.events") == [
        ["keydown", "ArrowRight", True, False, False],
        ["keyup", "ArrowRight", True, False, False],
        ["keydown", "ArrowLeft", True, False, False],
        ["keyup", "ArrowLeft", True, False, False],
    ]


@pytest.mark.integration
@pytest.mark.parametrize("route", ["split", "svg"])
async def test_split_visible_keyboard_hint_can_start(
    service: Service, site: Activity, route: str
) -> None:
    task = await _start(service, site, route, max_steps=1)
    page = await _finished(task)
    assert await page.evaluate("window.events.map(e => e[1])") == ["ArrowRight", "ArrowRight"]
    assert await _receipts(service, task) == ["VERIFIED"]


@pytest.mark.integration
async def test_withdrawn_prompt_between_planning_and_dispatch_is_not_a_gesture(
    service: Service, site: Activity, monkeypatch: pytest.MonkeyPatch
) -> None:
    original = CueSession.next
    withdrawn = False

    async def withdraw(session: CueSession, task: Task) -> tuple[str, ArrowTurn] | None:
        nonlocal withdrawn
        turn = await original(session, task)
        if turn and not withdrawn:
            assert isinstance(task.backend, PlaywrightBackend)
            await task.backend.cue_page().evaluate(
                "document.querySelector('#prompt').textContent='Exercise unavailable'"
            )
            withdrawn = True
        return turn

    monkeypatch.setattr(CueSession, "next", withdraw)
    task = await _start(service, site, "withdrawn", max_steps=1)
    await _wait(task, lambda: task.cues is None)
    assert withdrawn and isinstance(task.backend, PlaywrightBackend)
    assert await task.backend.cue_page().evaluate("window.events") == []
    assert not task.stats.get("direct_arrows")


@pytest.mark.integration
async def test_static_assets_load_then_network_is_sealed_before_key(
    service: Service, site: Activity
) -> None:
    task = await _start(service, site, "network")
    page = await _finished(task)
    await page.wait_for_function("blocked.length === 4", timeout=2000)
    assert sorted(await page.evaluate("blocked")) == ["after", "before", "late", "result"]
    assert site.requests == [("GET", "/network"), ("GET", "/theme.css")]
    assert await page.evaluate("window.events") == [
        ["keydown", "ArrowRight", True, False, False],
        ["keyup", "ArrowRight", True, False, False],
    ]
    assert await _receipts(service, task) == ["VERIFIED"]
    assert task.snapshot()["cue_workspace"]
    assert task.snapshot()["preview"]["available_actions"] == ["press"]
    with pytest.raises(Fault):
        await service.dispatch("followup", {"id": task.id, "goal": "Open another page"})


@pytest.mark.integration
async def test_real_motion_selects_one_new_key_then_ends(service: Service, site: Activity) -> None:
    task = await _start(service, site, "moving")
    page = await _finished(task)
    await page.wait_for_function("blocked.length === 3", timeout=2000)
    assert sorted(await page.evaluate("blocked")) == [
        "after-motion",
        "late-motion",
        "motion-result",
    ]
    assert site.requests == [("GET", "/moving"), ("GET", "/theme.css")]
    assert await page.evaluate("window.events") == [
        [event, key, True, False, False]
        for key in ("ArrowRight", "ArrowUp")
        for event in ("keydown", "keyup")
    ]
    assert await _receipts(service, task) == ["VERIFIED", "VERIFIED"]
    assert task.stats["direct_arrows"] == 2 and task.steps == 2
    assert task.snapshot()["awaiting_instruction"] and task.snapshot()["arrow_eligible"]
    assert "2 directions" in task.summary
    await service.dispatch("finish_workspace", {"id": task.id})
    await service.pool.drain()
    assert task.state == State.COMPLETED and page.is_closed()


@pytest.mark.integration
@pytest.mark.parametrize("route", ["editing", "modal", "unhandled", "unchanged"])
async def test_guarded_or_unverified_entry_never_triggers_a_second_press(
    service: Service, site: Activity, route: str
) -> None:
    task = await _start(service, site, route)
    page = await _finished(task)
    keys = await page.evaluate("window.events.map(e => e[1])")
    assert keys == ([] if route in {"editing", "modal"} else ["ArrowRight", "ArrowRight"])
    # A modal can obscure the prompt entirely. With no attempt yet, the
    # workspace may still offer a user gesture. The dispatch gate must also
    # refuse that gesture while the dialog or editable field has focus.
    if not keys and task.snapshot()["arrow_eligible"]:
        await service.dispatch(
            "followup",
            {"id": task.id, "goal": "left", "ready_at": task.updated_at, "direct_arrow": True},
        )
        await _wait(task, lambda: task.state in {State.WAITING_FOR_USER, State.PAUSED})
        assert await page.evaluate("window.events") == []
        assert task.cues is None and task.grant.arrow is None
    assert "VERIFIED" not in await _receipts(service, task)
    assert not task.snapshot()["arrow_eligible"]
    assert not task.stats.get("direct_arrows")


@pytest.mark.integration
@pytest.mark.parametrize("steps,limit", [(1, 1), (100, 24)])
async def test_directions_cannot_exceed_either_input_budget(
    service: Service, site: Activity, steps: int, limit: int
) -> None:
    # A deterministic endless motion source isolates scheduler limits.
    # Every proposed key still goes through real Chromium and verification.
    with patch.object(CueTracker, "suggest", return_value="left") as suggest:
        task = await _start(service, site, "endless", max_steps=steps)
        page = await _finished(task)
    assert suggest.await_count == limit - 1
    assert await page.evaluate("window.events.length") == 2 * limit
    assert task.stats["direct_arrows"] == task.steps == limit
    assert await _receipts(service, task) == ["VERIFIED"] * limit


@dataclass
class Motion:
    """Suspend after the first observed press. Even cancellation races return a pending key."""

    entered: asyncio.Event = field(default_factory=asyncio.Event)
    release: asyncio.Event = field(default_factory=asyncio.Event)
    cancelled: asyncio.Event = field(default_factory=asyncio.Event)
    answer: str = "up"

    async def suggest(self, page: Page) -> str:
        if self.entered.is_set():
            return "invalid"
        self.entered.set()
        try:
            await self.release.wait()
        except asyncio.CancelledError:
            self.cancelled.set()
        return self.answer


@pytest.fixture
def motion(monkeypatch: pytest.MonkeyPatch) -> Motion:
    signal = Motion()
    monkeypatch.setattr(CueTracker, "suggest", signal.suggest)
    return signal


async def _waiting(service: Service, site: Activity, motion: Motion) -> tuple[Task, Page]:
    task = await _start(service, site, "watch")
    await asyncio.wait_for(motion.entered.wait(), timeout=8)
    assert isinstance(task.backend, PlaywrightBackend)
    assert task.id in service.pool._watching and task.id not in service.pool.active
    assert task.state == State.WAITING_FOR_USER
    snap = task.snapshot()
    assert snap["following_cues"] and snap["cue_workspace"]
    assert not snap["arrow_eligible"] and not snap["awaiting_instruction"]
    assert await _receipts(service, task) == ["VERIFIED"]
    return task, task.backend.cue_page()


@pytest.mark.integration
@pytest.mark.parametrize("operation", ["pause", "pause_all", "stop", "revoke", "update_policy"])
async def test_interruption_retires_even_a_late_motion_result(
    service: Service, site: Activity, motion: Motion, operation: str
) -> None:
    task, page = await _waiting(service, site, motion)
    if operation == "update_policy":
        with pytest.raises(Fault):
            await service.dispatch(
                operation,
                {
                    "id": task.id,
                    "policy": {**task.spec.policy.model_dump(), "hidden_ids": ["board"]},
                },
            )
    else:
        await service.dispatch(
            operation, {} if operation in {"pause_all", "stop"} else {"id": task.id}
        )
    await service.pool.drain()
    assert motion.cancelled.is_set()
    assert task.state in {State.PAUSED, State.CANCELLED}
    assert task.cues is None and task.grant.arrow is None and task.id not in service.pool._watching
    assert not task.buffer.recent
    assert await _receipts(service, task) == ["VERIFIED"]
    with pytest.raises(Fault):
        await service.dispatch("resume", {"id": task.id})
    if operation == "stop":
        assert service.pool.stopped
    if task.state == State.CANCELLED:
        assert page.is_closed()
    else:
        assert task.requires_restart
        assert await page.evaluate("window.events.length") == 2


@pytest.mark.integration
async def test_pending_motion_frees_scheduler_and_excludes_competing_instructions(
    service: Service, site: Activity, motion: Motion
) -> None:
    service.pool.limit = 1
    task, page = await _waiting(service, site, motion)
    commands: list[dict[str, Any]] = [
        {"goal": "Read the title"},
        {"goal": "down", "direct_arrow": True, "ready_at": task.updated_at},
    ]
    for command in commands:
        with pytest.raises(Fault):
            await service.dispatch("followup", {"id": task.id, **command})
    other = await _start(service, site, "ordinary", follow_cues=False)
    await _wait(other, lambda: other.awaiting_instruction)
    assert isinstance(other.backend, PlaywrightBackend) and other.backend._page
    assert other.backend._page.context is not page.context
    assert await other.backend._page.evaluate("window.events") == []
    assert task.cues and not motion.cancelled.is_set()
    await service.dispatch("cancel", {"id": task.id})
    await service.pool.drain()
    assert motion.cancelled.is_set() and page.is_closed()
    assert not other.backend._page.is_closed() and other.awaiting_instruction


@pytest.mark.integration
@pytest.mark.parametrize("change", ["expired", "non_direction", "protected", "terminal", "field"])
async def test_recheck_new_evidence_and_expiry_before_another_key(
    service: Service, site: Activity, motion: Motion, change: str
) -> None:
    task, page = await _waiting(service, site, motion)
    assert task.cues
    if change == "expired":
        task.cues.until = 0
    elif change == "non_direction":
        motion.answer = "Enter"
    elif change == "protected":
        await page.evaluate("document.querySelector('#field').textContent='guest@fixture.invalid'")
    elif change == "terminal":
        await page.evaluate("document.querySelector('#prompt').textContent='Game over'")
    else:
        await page.evaluate("document.body.appendChild(document.createElement('input')).focus()")
    motion.release.set()
    await _wait(task, lambda: task.cues is None)
    assert await page.evaluate("window.events.length") == 2
    assert task.stats.get("direct_arrows") == 1
    assert "guest@fixture.invalid" not in str(task.snapshot())
    assert task.grant.arrow is None


@pytest.mark.integration
async def test_same_site_navigation_cannot_leave_the_sealed_document(
    service: Service, site: Activity, motion: Motion
) -> None:
    task, page = await _waiting(service, site, motion)
    await page.evaluate("location.assign('/not-authorized')")
    await _wait(task, lambda: task.grant.revoked)
    await service.pool.drain()
    assert motion.cancelled.is_set() and task.cues is None
    assert site.requests == [("GET", "/watch"), ("GET", "/theme.css")]
    assert await _receipts(service, task) == ["VERIFIED"]
