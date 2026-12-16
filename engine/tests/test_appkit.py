"""Acceptance A through a cooperating AppKit application, independently of live AX."""

from __future__ import annotations

import asyncio
import json
import plistlib
from pathlib import Path

import pytest
from test_loop import until

from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.configuration.run import Run
from orbit.contracts import Action, RawView, Receipt, Target, Verb
from orbit.providers import MockProvider

pytestmark = pytest.mark.integration
ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "build/OrbitFixture.app/Contents"
BUNDLE = "org.orbit.fixture"
TARGET = "native:" + BUNDLE


class AppKitFixture:
    """Only the fixture binary can be launched, with its own narrow private pipe."""

    capabilities = frozenset({"open_application", "type", "click", "read"})

    def __init__(self) -> None:
        self.process: asyncio.subprocess.Process | None = None
        self.actions: list[Verb] = []

    async def request(self, **request) -> RawView:
        proc = self.process
        assert proc and proc.returncode is None
        assert proc.stdin is not None and proc.stdout is not None
        async with asyncio.timeout(6):
            proc.stdin.write(json.dumps(request).encode() + b"\n")
            await proc.stdin.drain()
            view = RawView.model_validate_json(await proc.stdout.readline())
        assert view.target == TARGET and view.source == "application"
        assert "dummy-fixture-only" not in str(view) and len(view.elements) == 3
        return view

    async def observe(self) -> RawView:
        if self.process:
            return await self.request(operation="observe")
        return RawView(
            target=TARGET,
            generation=0,
            fingerprint="stopped",
            width=1,
            height=1,
            source="application",
            elements=[],
        )

    async def execute(self, action: Action, generation: int, fingerprint: str) -> Receipt:
        assert action.target
        self.actions.append(action.action)
        if action.action == "open_application":
            assert generation == 0 and fingerprint == "stopped" and not self.process
            assert action.target.id == BUNDLE
            self.process = await asyncio.create_subprocess_exec(
                APP / "MacOS/OrbitFixture",
                "--fixture-api",
                stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE,
            )
            view = await self.observe()
            verified = view.generation == 1 and any(e.text == "Ready" for e in view.elements)
        else:
            assert action.action in {"type", "click"} and generation == 1
            view = await self.request(
                operation=action.action,
                id=action.target.id,
                value=action.value,
                fingerprint=fingerprint,
            )
            values = {e.id: e.text for e in view.elements}
            verified = (
                values["fixture-search"] == action.value
                if action.action == "type"
                else values["fixture-result"] == "Results for Nebula"
            )
        return Receipt(verified="VERIFIED" if verified else "FAILED", detail="Fixture API")

    async def close(self) -> None:
        if self.process and self.process.returncode is None:
            assert self.process.stdin is not None
            self.process.stdin.close()
            try:
                await asyncio.wait_for(self.process.wait(), timeout=3)
            except TimeoutError:
                self.process.kill()
                await self.process.wait()


class SearchFixture(MockProvider):
    """Deterministic planner for a synthetic, single-application acceptance test."""

    async def plan(self, goal, observation, history):
        assert goal == "Open the test app and search for Nebula"
        controls = {e["id"]: e["text"] for e in observation["elements"]}
        assert observation["source"] == "application"
        verb: Verb
        if not history:
            assert not controls
            verb, target, value = "open_application", Target(type="application", id=BUNDLE), None
        elif len(history) == 1:
            assert controls["fixture-search"] == "Search"
            verb, target, value = "type", Target(type="element", id="fixture-search"), "Nebula"
        elif len(history) == 2:
            assert controls["fixture-search"] == "Nebula"
            assert controls["fixture-submit"] == "Run search"
            verb, target, value = "click", Target(type="element", id="fixture-submit"), None
        elif len(history) == 3:
            assert controls["fixture-result"] == "Results for Nebula"
            verb, target, value = "read", Target(type="element", id="fixture-result"), None
        else:
            assert history[-1] == "read · VERIFIED"
            verb, target, value = "finish", None, None
        return Action(
            action=verb,
            target=target,
            value=value,
            expected_result="Inspect the test app again",
            observation_id=observation["observation_id"],
        )


async def test_open_and_operate_real_appkit_fixture(pool):
    if not (APP / "MacOS/OrbitFixture").exists():
        build = await asyncio.create_subprocess_exec(ROOT / "fixtures/desktop/build.sh", cwd=ROOT)
        assert await build.wait() == 0
    info = plistlib.loads((APP / "Info.plist").read_bytes())
    assert info["CFBundleIdentifier"] == BUNDLE
    task = Task(
        Run(
            goal="Open the test app and search for Nebula",
            target=TARGET,
            mode="companion",
            verify_text="Results for Nebula",
        ),
        pool.changed,
        SearchFixture(),
    )
    desk = AppKitFixture()
    task.backend = desk
    pool.submit(task)
    for count, verb in enumerate(("open_application", "type", "click")):
        await until(task, State.WAITING_FOR_USER)
        assert task.proposal and task.proposal.action.action == verb
        assert TARGET in task.proposal.description
        assert len(desk.actions) == count
        pool.approve(task, task.proposal.nonce, True)
    await until(task, State.COMPLETED)
    await pool.drain()
    assert task.summary == "Results for Nebula"
    assert desk.actions == ["open_application", "type", "click"]
    assert desk.process is not None and desk.process.returncode == 0
    assert task.final_metrics is not None and task.final_metrics["llm_calls"] == 0
    outcomes = await pool.runner.db.rows(
        "SELECT * FROM journal WHERE recovery='RESULT' ORDER BY seq"
    )
    assert [e["category"] for e in outcomes] == desk.actions + ["read"]
    assert all(e["verification"] == "VERIFIED" for e in outcomes)
    assert len(await pool.runner.db.rows("SELECT * FROM dependencies")) == 3
