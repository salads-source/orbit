"""Actual isolated Chromium, synthetic local site, deterministic model and ordinary control RPC."""

import asyncio
import tempfile
from collections.abc import AsyncIterator
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import pytest
import test_automatic_start
from playwright.async_api import Page
from test_apple_model import planned
from test_automatic_start import settled
from test_browser_extension import chrome

from orbit.agent.service import Service
from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.browser import PlaywrightBackend
from orbit.browser.fixture import site
from orbit.browser.wire import web_origin
from orbit.contracts import Action, Target
from orbit.ipc.control import Fault
from orbit.providers import MockProvider
from orbit.providers.apple import AppleProvider, LocalInput

pytestmark = pytest.mark.integration
service = test_automatic_start.service

PAGE = """() => {
  document.querySelectorAll("style").forEach(node => node.remove());
  document.body.innerHTML =
    '<section role="region" id="atlas"><h2 id="result">Atlas 1</h2></section>' +
    '<button type="button" id="forward" aria-controls="atlas">Next page</button>' +
    '<button type="button" id="other">Check</button><p id="unrelated">Status</p>';
  window.actions = [];
  window.response = "advance";
  const result = document.getElementById("result");
  const button = document.getElementById("forward");
  document.getElementById("other").addEventListener("click", () => actions.push("other"));
  button.addEventListener("click", () => {
    actions.push("forward");
    const next = actions.length + 1;
    if (response === "cycle" && next === 3) result.textContent = "Atlas 1";
    else if (response === "loading") result.textContent = "Loading…";
    else if (response === "layout") {
      result.style.marginLeft = "7px";
      document.getElementById("unrelated").textContent = "Updated";
    } else result.textContent = "Atlas " + next;
    if (response === "replace") button.replaceWith(button.cloneNode(true));
    if (response === "rename") button.textContent = "Next slide";
    if (response === "change-url") history.pushState({}, "", "#elsewhere");
  });
}"""


class Pager(MockProvider):
    """Choose just one currently visible control on every planning turn."""

    def __init__(self) -> None:
        super().__init__()
        self.until = 4
        self.other = False
        self.hold = asyncio.Event()
        self.hold.set()
        self.again = asyncio.Event()
        self.seen: list[dict[str, Any]] = []

    async def plan(self, goal: str, observation: dict[str, Any], history: list[str]) -> Action:
        self.seen.append(observation)
        rows = {item["text"]: item["id"] for item in observation["elements"]}
        params = dict(observation_id=observation["observation_id"], expected_result="Atlas details")
        if f"Atlas {self.until}" in rows:
            return Action(action="finish", **params)
        if len(self.seen) > 1:
            self.again.set()
            await self.hold.wait()
        name = "Check" if self.other and len(self.seen) > 1 else "Next page"
        return Action(action="click", target=Target(type="element", id=rows[name]), **params)


@dataclass
class Workspace:
    service: Service
    task: Task
    page: Page
    planner: Pager

    async def start(self, goal: str = "Browse atlas pages") -> dict[str, Any]:
        await self.service.dispatch("followup", {"id": self.task.id, "goal": goal})
        await settled(self.task)
        proposal = self.task.snapshot()["confirmation"]
        assert proposal and await self.page.evaluate("actions") == []
        return proposal

    async def approve(self, nonce: str, repeat: bool = True) -> None:
        grant = {"routine_navigation": True} if repeat else {}
        await self.service.dispatch(
            "approve", {"id": self.task.id, "nonce": nonce, "allow": True, **grant}
        )


@pytest.fixture
async def workspace(service: Service) -> AsyncIterator[Workspace]:
    async with site() as url:
        result = await service.dispatch(
            "start",
            {
                "goal": "Open website",
                "open_only": True,
                "mode": "autonomous",
                "target": "web",
                "url": url,
                "keep_ready": True,
                "max_retries": 0,
                "policy": {"allowed_origins": [web_origin(url)]},
            },
        )
        task = service.pool.get(result["id"])
        await settled(task)
        assert task.awaiting_instruction
        assert isinstance(task.backend, PlaywrightBackend) and task.backend._page
        page = task.backend._page
        await page.evaluate(PAGE)
        await task.planner.close()
        planner = Pager()
        task.planner = planner
        yield Workspace(service, task, page, planner)


@pytest.mark.parametrize("repeat", [False, True])
async def test_page_progress_keeps_this_button_available_to_local_planning(
    workspace: Workspace, repeat: bool
) -> None:
    w = workspace
    queries: list[LocalInput] = []

    async def local(task: str, target: str, query: LocalInput) -> dict[str, Any]:
        queries.append(query)
        button = next(c.number for c in query.controls if c.text == "Next page")
        if any(c.text == "Atlas 3" for c in query.controls):
            return planned(verb="finish", element=0, message="Atlas 3")
        return planned(element=button, message="Another page")

    await w.task.planner.close()
    w.task.planner = AppleProvider(local, w.task.id, w.task.spec.target)
    first = await w.start()
    await w.approve(first["nonce"], repeat)
    await settled(w.task)
    if not repeat:
        assert w.task.proposal and w.task.proposal.nonce != first["nonce"]
        assert await w.page.evaluate("actions") == ["forward"]
        await w.approve(w.task.proposal.nonce, False)
        await settled(w.task)
    assert w.task.awaiting_instruction and len(queries) == 3
    for query in queries[1:]:
        button = next(c.number for c in query.controls if c.text == "Next page")
        assert button not in query.omitted_clicks
        notes = " ".join(query.history)
        assert "click (page advanced)" in notes and "click #" not in notes
        assert "e_" not in notes and "binding" not in notes
    assert await w.page.evaluate("actions") == ["forward"] * 2
    assert w.task.stats.get("routine_clicks", 0) == int(repeat)


@pytest.mark.parametrize("repeat", [False, True])
async def test_only_explicit_nonce_bound_approval_repeats(
    workspace: Workspace, repeat: bool
) -> None:
    w = workspace
    first = await w.start()
    assert first["routine_navigation"] == 12
    await w.approve(first["nonce"], repeat)
    with pytest.raises(Fault, match="no longer valid"):
        await w.approve(first["nonce"])
    await settled(w.task)
    if not repeat:
        used = {first["nonce"]}
        for clicks in (1, 2):
            assert await w.page.evaluate("actions") == ["forward"] * clicks
            assert w.task.proposal and w.task.proposal.nonce not in used
            used.add(w.task.proposal.nonce)
            await w.approve(w.task.proposal.nonce, False)
            await settled(w.task)
    assert w.task.awaiting_instruction and not w.task.proposal
    assert await w.page.evaluate("actions") == ["forward"] * 3
    assert w.task.snapshot()["routine_navigation"] is None
    assert w.task.stats.get("routine_clicks", 0) == (2 if repeat else 0)
    assert len(w.planner.seen) == 4
    assert all(
        "navigation" not in item and "binding" not in item
        for view in w.planner.seen
        for item in view["elements"]
    )
    journal = await w.service.db.rows(
        "SELECT action_id,verification FROM journal WHERE task_id=? AND category='click' "
        "AND recovery='RESULT'",
        w.task.id,
    )
    assert len({row["action_id"] for row in journal}) == len(journal) == 3
    assert all(row["verification"] == "VERIFIED" for row in journal)
    w.planner.until = 7
    await w.service.dispatch("followup", {"id": w.task.id, "goal": "Browse more atlas pages"})
    await settled(w.task)
    assert w.task.proposal and w.task.proposal.nonce != first["nonce"]
    assert await w.page.evaluate("actions") == ["forward"] * 3


async def test_chrome_background_assignment(service: Service, tmp_path: Path) -> None:
    """The real extension, host and debugger use the same evidence with a pinned inactive tab."""
    with tempfile.TemporaryDirectory(dir="/tmp") as temp:
        socket = Path(temp) / "browser.sock"
        await service.hub.start(socket)
        try:
            async with chrome(service.hub, socket, tmp_path / "fresh profile") as desk:
                await desk.page.evaluate(PAGE)
                binding = await desk.assign()
                other = await desk.context.new_page()
                await other.goto(desk.url)
                await other.bring_to_front()
                await other.locator("#search").fill("Other tab only")
                await other.locator("#search").focus()
                await other.evaluate("""() => {
                    window.effects = [];
                    for (const name of ["input","click","blur","scroll","keydown"])
                        document.addEventListener(name, () => effects.push(name), true);
                }""")
                result = await service.dispatch(
                    "start",
                    {
                        "goal": "Open website",
                        "open_only": True,
                        "mode": "background",
                        "target": "chrome:" + binding,
                        "policy": {"allowed_origins": [web_origin(desk.url)]},
                    },
                )
                task = service.pool.get(result["id"])
                await settled(task)
                assert task.awaiting_instruction
                await task.planner.close()
                planner = Pager()
                task.planner = planner
                w = Workspace(service, task, desk.page, planner)
                first = await w.start()
                assert first["routine_navigation"] == 12
                await w.approve(first["nonce"])
                await settled(task, State.COMPLETED)
                assert task.stats["routine_clicks"] == 2
                assert await desk.page.evaluate("actions") == ["forward"] * 3
                assert await other.evaluate(
                    "[document.visibilityState, document.activeElement.id, document.activeElement.value, effects]"
                ) == ["visible", "search", "Other tab only", []]
                assert all("Other tab only" not in str(frame) for frame in planner.seen)
                await service.pool.drain()
        finally:
            await service.hub.close()


async def test_thirteenth_repeat_needs_its_own_approval(workspace: Workspace) -> None:
    w = workspace
    w.planner.until = 15
    first = await w.start()
    await w.approve(first["nonce"])
    await settled(w.task)
    assert w.task.stats["routine_clicks"] == 12
    assert await w.page.evaluate("actions") == ["forward"] * 13
    again = w.task.snapshot()["confirmation"]
    assert again and "routine_navigation" not in again
    with pytest.raises(Fault, match="not offered"):
        await w.approve(again["nonce"])
    await w.approve(again["nonce"], False)
    await settled(w.task)
    assert w.task.awaiting_instruction and await w.page.evaluate("actions") == ["forward"] * 14


async def test_second_control_gets_no_authority(workspace: Workspace) -> None:
    w = workspace
    w.planner.other = True
    first = await w.start()
    await w.approve(first["nonce"])
    await settled(w.task)
    assert await w.page.evaluate("actions") == ["forward"]
    again = w.task.snapshot()["confirmation"]
    assert "Check" in again["description"] and "routine_navigation" not in again
    with pytest.raises(Fault, match="not offered"):
        await w.approve(again["nonce"])
    assert w.task.snapshot()["routine_navigation"] is None


@pytest.mark.parametrize(
    ("response", "clicks"),
    [("cycle", 2), ("rename", 1), ("replace", 1), ("change-url", 1), ("layout", 1), ("loading", 1)],
)
async def test_only_meaningful_same_panel_progress_continues(
    workspace: Workspace, response: str, clicks: int
) -> None:
    w = workspace
    await w.page.evaluate("effect => window.response = effect", response)
    first = await w.start()
    await w.approve(first["nonce"])
    await settled(w.task)
    assert w.task.uncertain and not w.task.proposal
    assert await w.page.evaluate("actions") == ["forward"] * clicks
    assert w.task.history[-1] == "click · INCONCLUSIVE"
    assert w.task.snapshot()["routine_navigation"] is None


@pytest.mark.parametrize(
    "stop", ["pause", "revoke", "intervene", "disconnect", "update_policy", "stale"]
)
async def test_interruption_during_second_inference_ends_authority(
    workspace: Workspace, stop: str
) -> None:
    w = workspace
    w.planner.hold.clear()
    first = await w.start()
    await w.approve(first["nonce"])
    await asyncio.wait_for(w.planner.again.wait(), 5)
    assert w.task.snapshot()["routine_navigation"] == 12
    if stop == "stale":
        await w.page.evaluate('document.getElementById("unrelated").textContent = "Another view"')
    elif stop == "disconnect":
        w.service.disconnected()
    elif stop == "update_policy":
        await w.service.dispatch(stop, {"id": w.task.id, "policy": w.task.spec.policy.model_dump()})
    else:
        await w.service.dispatch(stop, {"id": w.task.id})
    w.planner.hold.set()
    expected = State.CANCELLED if stop in {"disconnect", "revoke"} else State.PAUSED
    await settled(w.task, expected)
    assert w.task.snapshot()["routine_navigation"] is None
    assert await w.page.evaluate("actions") == ["forward"]
    if expected == State.PAUSED:
        with pytest.raises(Fault, match="no longer valid"):
            await w.approve(first["nonce"])


async def test_no_reuse_offer_for_ambiguous_or_consequential_controls(workspace: Workspace) -> None:
    w = workspace
    for mutation in [
        "button.removeAttribute('type')",
        "button.type = 'submit'",
        "button.setAttribute('form', 'checkout')",
        "button.setAttribute('formaction', '/other')",
        "button.setAttribute('aria-label', 'Delete')",
        "button.setAttribute('role', 'tab')",
        "button.setAttribute('aria-controls', 'unrelated')",
        "button.setAttribute('data-action', 'delete')",
        "button.setAttribute('onclick', 'void 0')",
        "button.id = ''",
        "button.outerHTML = '<a href=\\\"/\\\" id=forward aria-controls=atlas>Next page</a>'",
        "button.textContent = 'Continue'",
        "button.textContent = 'Next'",
        "button.textContent = 'Send'",
        "button.textContent = 'Next page and pay'",
        "button.after(button.cloneNode(true))",
        "const form = document.createElement('form'); button.after(form); form.append(button)",
        "document.getElementById('atlas').append(document.createElement('input'))",
        "document.getElementById('atlas').append(document.createElement('a'))",
        "document.getElementById('unrelated').textContent = 'Payment details'",
    ]:
        await w.page.evaluate(PAGE)
        await w.page.evaluate(
            "() => {const button=document.getElementById('forward');" + mutation + "}"
        )
        frame = await w.task.backend.observe()
        assert not any(e.navigation for e in frame.elements), mutation
    await w.page.evaluate(PAGE)
    await w.page.evaluate("document.getElementById('forward').removeAttribute('type')")
    first = await w.start()
    assert "routine_navigation" not in first
    with pytest.raises(Fault, match="not offered"):
        await w.approve(first["nonce"])
    await w.approve(first["nonce"], False)
    await settled(w.task)
    assert w.task.stats["duplicates_blocked"] == 1
    assert await w.page.evaluate("actions") == ["forward"]


@pytest.mark.parametrize("blocked", ["goal", "unknown", "mask"])
async def test_sensitive_goal_unclear_decision_or_mask_keeps_review(
    workspace: Workspace, blocked: str
) -> None:
    w = workspace
    if blocked == "unknown":
        # The mock decision adapter returns unknown risk on non-reading instructions.
        w.task.decider = MockProvider()
    if blocked == "mask":
        frame = await w.task.backend.observe()
        item = next(row.id for row in frame.elements if row.text == "Status")
        policy = w.task.spec.policy.model_dump() | {"hidden_ids": [item]}
        await w.service.dispatch("update_policy", {"id": w.task.id, "policy": policy})
    goal = "Confirm a purchase" if blocked == "goal" else "Browse atlas pages"
    first = await w.start(goal)
    assert "routine_navigation" not in first
    with pytest.raises(Fault, match="not offered"):
        await w.approve(first["nonce"])
    assert await w.page.evaluate("actions") == []


async def test_stale_first_approval_cannot_arm_the_next_click(workspace: Workspace) -> None:
    w = workspace
    first = await w.start()
    await w.page.evaluate("""() => {
        const button = document.getElementById("forward");
        button.className = "new-control";
    }""")
    if w.task.proposal:
        await w.approve(first["nonce"])
    await settled(w.task, State.PAUSED)
    assert not w.task.proposal and not w.task.grant.navigation.remaining
    assert await w.page.evaluate("actions") == []
    with pytest.raises(Fault, match="no longer valid"):
        await w.approve(first["nonce"])
