"""Acceptance A through a cooperating AppKit application, independently of live AX."""

from __future__ import annotations

import asyncio
import json
import plistlib
import subprocess
import sys
from collections.abc import Iterator
from pathlib import Path

import pytest
from test_loop import until

from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.configuration.run import Run
from orbit.contracts import Action, Mode, RawView, Receipt, Target, Verb
from orbit.ipc.control import Fault
from orbit.providers import MockProvider
from orbit.scheduler.pool import Pool

pytestmark = pytest.mark.integration
ROOT = Path(__file__).resolve().parents[2]
BUNDLE = "org.orbit.fixture"
TARGET = "native:" + BUNDLE


@pytest.fixture(scope="module")
def fixture_binary() -> Iterator[Path]:
    """Build current source and keep the user's existing test window untouched."""
    if sys.platform != "darwin":
        pytest.skip("AppKit requires macOS")
    with pytest.MonkeyPatch.context() as patch:
        patch.syspath_prepend(ROOT)
        from desktop.scripts.assemble import signed_bundle

    subprocess.run(
        [ROOT / "fixtures/desktop/build.sh", "--compile-only"], cwd=ROOT, check=True, timeout=120
    )
    compiled = ROOT / "desktop/.build/fixture/OrbitFixture"
    with signed_bundle("OrbitFixture", compiled, False) as bundle:
        contents = bundle / "Contents"
        assert (
            plistlib.loads((contents / "Info.plist").read_bytes())["CFBundleIdentifier"] == BUNDLE
        )
        binary = contents / "MacOS/OrbitFixture"
        subprocess.run([binary, "--self-test"], cwd=bundle, check=True, timeout=20)
        yield binary


class AppKitFixture:
    """Only the fixture binary can be launched, with its own narrow private pipe."""

    capabilities = frozenset({"open_application", "type", "click", "read"})

    def __init__(self, binary: Path) -> None:
        self.binary = binary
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
        assert view.image is None
        assert "dummy-fixture-only" not in str(view) and len(view.elements) == 3
        return view

    async def observe(self) -> RawView:
        if self.process:
            return await self.request(operation="observe")
        return RawView(
            target=TARGET,
            generation=0,
            fingerprint="not-running",
            width=1,
            height=1,
            source="application",
            elements=[],
        )

    async def execute(self, action: Action, generation: int, fingerprint: str) -> Receipt:
        assert action.target
        self.actions.append(action.action)
        if action.action == "open_application":
            assert generation == 0 and fingerprint == "not-running" and not self.process
            assert action.target.id == BUNDLE
            self.process = await asyncio.create_subprocess_exec(
                self.binary,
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
        # The real app resolves named launches locally in both modes. The
        # planner must never have to invent or receive a private bundle ID.
        assert controls and "open_application" not in observation["available_actions"]
        if controls["fixture-search"] == "Search":
            assert controls["fixture-result"] == "Ready"
            verb, target, value = "type", Target(type="element", id="fixture-search"), "Nebula"
        elif controls["fixture-result"] == "Ready":
            assert history[-1] == "type · VERIFIED"
            assert controls["fixture-search"] == "Nebula"
            assert controls["fixture-submit"] == "Run search"
            verb, target, value = "click", Target(type="element", id="fixture-submit"), None
        elif history[-1] == "click · VERIFIED":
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


async def pending_button(pool: Pool, mode: Mode, binary: Path) -> tuple[Task, AppKitFixture, str]:
    task = Task(
        Run(
            goal="Open the test app and search for Nebula",
            target=TARGET,
            mode=mode,
            launch_if_needed=True,
            verify_text="Results for Nebula",
            max_retries=0,
        ),
        pool.changed,
        SearchFixture(),
    )
    desk = AppKitFixture(binary)
    task.backend = desk
    pool.submit(task)
    for count, verb in enumerate(("open_application", "type")):
        await until(task, State.WAITING_FOR_USER)
        assert task.proposal and task.proposal.action.action == verb
        if verb == "open_application":
            assert task.proposal.proposed_by == "startup"
            assert task.proposal.action.target == Target(type="application", id=BUNDLE)
        assert TARGET in task.proposal.description
        assert len(desk.actions) == count
        pool.approve(task, task.proposal.nonce, True)
    await until(task, State.WAITING_FOR_USER)
    assert task.proposal and task.proposal.action.action == "click"
    assert TARGET in task.proposal.description
    assert desk.actions == ["open_application", "type"]
    return task, desk, task.proposal.nonce


@pytest.mark.parametrize("mode", ["companion", "background"])
async def test_open_and_operate_real_appkit_fixture(pool, mode, fixture_binary):
    task, desk, nonce = await pending_button(pool, mode, fixture_binary)
    pool.approve(task, nonce, True)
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


async def test_background_button_review_cannot_outlive_an_appkit_edit(pool, fixture_binary):
    task, desk, nonce = await pending_button(pool, "background", fixture_binary)
    # Simulate an out-of-band edit using the fixture's own API. The agent
    # never receives an instruction or permission to submit this new text.
    before = await desk.observe()
    assert any(e.id == "fixture-search" and e.text == "Nebula" for e in before.elements)
    changed = await desk.request(
        operation="type", id="fixture-search", value="Aurora", fingerprint=before.fingerprint
    )
    assert changed.fingerprint != before.fingerprint
    pool.approve(task, nonce, True)
    await until(task, State.PAUSED)
    assert task.stats["conflicts"] == 1
    assert desk.actions == ["open_application", "type"]
    with pytest.raises(Fault):
        pool.approve(task, nonce, True)
    state = {e.id: e.text for e in (await desk.observe()).elements}
    assert state["fixture-search"] == "Aurora"
    assert state["fixture-result"] == "Ready"
    pool.revoke(task)
    await pool.drain()
    assert desk.process is not None and desk.process.returncode == 0
