import asyncio

import pytest
from pydantic import ValidationError
from test_loop import until

from orbit.agent.service import Service
from orbit.agent.state import State
from orbit.ipc.control import Fault
from orbit.providers import MockProvider
from orbit.storage.db import Store
from orbit.workflows.recipe import Recipe


class NoInference(MockProvider):
    async def plan(self, *args):
        pytest.fail("Successful replay must not call a model.")


@pytest.fixture
async def library(tmp_path):
    app = Service(tmp_path / "control", "", Store(tmp_path / "db"))
    await app.db.open()
    try:
        yield app
    finally:
        await app.close()


@pytest.mark.integration
async def test_checked_replay_versioning_and_stale_layout(library):
    s = library
    result = await s.dispatch("start", {"mode": "autonomous", "goal": "Search for Alder"})
    task = s.pool.get(result["id"])
    await until(task, State.COMPLETED)
    payload = {"task_id": task.id, "name": "Look up a tree"}
    rev1 = await s.dispatch("save_workflow", payload)
    rev2 = await s.dispatch("save_workflow", payload)
    assert rev1["revision"] == 1 and rev2["revision"] == 2
    listing = (await s.dispatch("workflows", {}))["workflows"]
    assert listing[0]["steps"] == ["type", "click", "read"]
    assert listing[0]["parameters"] == ["input_1"]
    assert "Alder" not in str(await s.db.rows("SELECT * FROM workflows"))
    replay = {
        "workflow_id": rev1["id"],
        "arguments": {"input_1": "Redwood"},
        "request": {"mode": "autonomous", "goal": "Repeat my search"},
    }
    playback = s.pool.get((await s.dispatch("play_workflow", replay))["id"])
    playback.planner = NoInference()
    await until(playback, State.COMPLETED)
    assert playback.summary == "Results for Redwood"
    assert playback.stats["cache_hits"] == 3
    for run, source in [(task, "mock"), (playback, "workflow")]:
        decisions = run.snapshot()["decisions"]
        assert [item["verb"] for item in decisions] == ["type", "click", "read"]
        assert {item["proposed_by"] for item in decisions} == {source}
        assert "Redwood" not in str(decisions) and "Alder" not in str(decisions)
    # Change the local fixture layout after the browser opens.
    moved = s.pool.get((await s.dispatch("play_workflow", replay))["id"])
    backend = moved.backend
    observe = backend.observe
    shifted = False

    async def move_field():
        nonlocal shifted
        if not shifted:
            await observe()
            await backend._page.locator("#search").evaluate("(e)=>e.style.marginLeft='120px'")
            shifted = True
        return await observe()

    backend.observe = move_field
    await until(moved, State.PAUSED)
    assert moved.stats["invalidations"] == 1
    assert not moved.history and "changed" in moved.summary
    assert moved.snapshot()["needs_instruction"]
    with pytest.raises(Fault, match="instruction"):
        await s.dispatch("resume", {"id": moved.id})
    await s.dispatch("followup", {"id": moved.id, "goal": "Read the page"})
    await until(moved, State.COMPLETED)
    assert all(line.startswith("read") for line in moved.history)
    await s.dispatch("clear_workflows", {})
    assert (await s.dispatch("workflows", {})) == {"workflows": []}
    with pytest.raises(Fault):
        await s.dispatch("play_workflow", replay)


@pytest.mark.integration
async def test_repair_relearns_first_changed_step_without_storing_values(library):
    s = library
    request = {
        "mode": "autonomous",
        "goal": "Search for Willow",
        "verify_text": "Results for Willow",
    }
    # A reviewed synthetic recipe with a stale role. Keep the original immutable.
    recording = {
        "version": 1,
        "origin": "https://demo.orbit.invalid",
        "steps": [
            {
                "action": "click",
                "id": "submit",
                "role": "old-role",
                "bounds": {"x": 0.1, "y": 0.1, "width": 0.1, "height": 0.1},
            }
        ],
    }
    stale = await s.dispatch("save_workflow", {"name": "Lookup", "recording": recording})
    play = {"request": request, "repair": True, "workflow_id": stale["id"]}
    task = s.pool.get((await s.dispatch("play_workflow", play))["id"])
    await until(task, State.COMPLETED)
    assert task.stats["invalidations"] == task.stats["replans"] == 1
    assert task.stats["cache_hits"] == 0 and task.draft.recipe()
    assert len([entry for entry in task.history if entry.startswith("click")]) == 1
    repaired = await s.dispatch("save_workflow", {"name": "Lookup", "task_id": task.id})
    assert repaired["revision"] == 2
    assert "Willow" not in str(await s.db.rows("SELECT * FROM workflows"))
    fresh = {
        "workflow_id": repaired["id"],
        "arguments": {"input_1": "Maple"},
        "request": {
            "mode": "autonomous",
            "goal": "Search for Willow",
            "verify_text": "Results for Maple",
        },
        "repair": True,
    }
    cached = s.pool.get((await s.dispatch("play_workflow", fresh))["id"])
    cached.planner = NoInference()
    await until(cached, State.COMPLETED)
    assert cached.stats["cache_hits"] == 3 and "replans" not in cached.stats


@pytest.mark.integration
async def test_partial_workflow_cannot_restart_using_repair_instruction(library):
    s = library
    source = s.pool.get(
        (await s.dispatch("start", {"mode": "autonomous", "goal": "Search for Elm"}))["id"]
    )
    await until(source, State.COMPLETED)
    recipe = source.draft.recipe().model_dump()
    recipe["steps"][1]["role"] = "old-button"
    stale = await s.dispatch("save_workflow", {"name": "Search", "recording": recipe})
    request = {
        "workflow_id": stale["id"],
        "request": {"mode": "autonomous", "goal": "Search for Pine"},
        "arguments": {"input_1": "Cedar"},
        "repair": True,
    }
    task = s.pool.get((await s.dispatch("play_workflow", request))["id"])
    task.planner = NoInference()
    await until(task, State.PAUSED)
    assert list(task.history) == ["type · VERIFIED"]
    assert task.needs_instruction and "replans" not in task.stats
    with pytest.raises(Fault, match="instruction"):
        await s.dispatch("resume", {"id": task.id})


async def test_privacy_change_cannot_turn_a_recipe_title_into_an_instruction(library):
    from time import time

    base = await one_step(library)
    base["request"]["goal"] = "Scroll down"
    with pytest.raises(Fault):
        await library.dispatch(
            "play_workflow", {**base, "request": {"goal": "Preview only"}, "repair": True}
        )
    result = await library.dispatch("play_workflow", {**base, "start_at": time() + 250})
    task = library.pool.get(result["id"])
    await until(task, State.WAITING_FOR_EVENT)
    await library.dispatch("update_policy", {"id": task.id, "policy": {"hidden_ids": ["search"]}})
    assert task.replay is None and task.needs_instruction
    with pytest.raises(Fault, match="instruction"):
        await library.dispatch("resume", {"id": task.id})


async def test_recording_schema_rejects_text_and_non_scoped_targets(library):
    step = {
        "action": "type",
        "id": "e_" + "b" * 32,
        "role": "textbox",
        "parameter": "input_1",
        "bounds": {"x": 0.2, "y": 0.1, "width": 0.25, "height": 0.1},
    }
    recipe = {"origin": "https://example.invalid", "steps": [step], "version": 1}
    invalid_changes: list[dict[str, str | None]] = [
        {"id": "raw-field-name"},
        {"value": "PRIVATE"},
        {"action": "shell"},
        {"parameter": None},
    ]
    for change in invalid_changes:
        with pytest.raises(ValidationError):
            Recipe.model_validate({**recipe, "steps": [{**step, **change}]})
    with pytest.raises(ValidationError):
        Recipe.model_validate({**recipe, "origin": "https://example.invalid/customer"})
    await library.dispatch("save_workflow", {"name": "Enter a value", "recording": recipe})
    assert (await library.dispatch("workflows", {}))["workflows"][0]["parameters"] == ["input_1"]
    await library.dispatch("reset_data", {})
    assert (await library.dispatch("workflows", {}))["workflows"] == []


async def one_step(library):
    recording = {
        "version": 1,
        "origin": "https://demo.orbit.invalid",
        "steps": [
            {
                "action": "read",
                "id": "results",
                "role": "status",
                "bounds": {"x": 0.1, "y": 0.15, "width": 0.6, "height": 0.03},
            }
        ],
    }
    recipe = await library.dispatch(
        "save_workflow", {"recording": recording, "name": "Wait and read"}
    )
    return {"workflow_id": recipe["id"], "request": {"mode": "autonomous", "goal": "Read status"}}


async def test_trigger_invalid_time_or_read_only_preview(library):
    from time import time

    base = await one_step(library)
    for invalid in (
        {"start_at": time() - 1},
        {"start_at": time() + 9000},
        {"when_visible": "   "},
        {
            "request": {
                "mode": "autonomous",
                "goal": "Read status",
                "verify_text": "Ready",
                "finish_on_match": True,
            }
        },
        {"request": {"goal": "Preview only"}, "when_visible": "A"},
    ):
        with pytest.raises(Fault):
            await library.dispatch("play_workflow", {**base, **invalid})


async def test_timed_workflow_wait_occupies_no_worker_and_stop_revokes(library):
    from time import time

    s = library
    base = await one_step(s)
    replay = await s.dispatch("play_workflow", {**base, "start_at": time() + 60})
    task = s.pool.get(replay["id"])
    await until(task, State.WAITING_FOR_EVENT)
    await s.pool.drain()
    assert task.id not in s.pool.active and task.event_timer
    assert not task.steps and not task.buffer.recent
    await s.dispatch("pause", {"id": task.id})
    assert task.event_timer is None
    await s.dispatch("resume", {"id": task.id})
    await until(task, State.WAITING_FOR_EVENT)
    await s.dispatch("stop", {})
    await s.pool.drain()
    assert task.closed and task.state == State.CANCELLED and task.event_timer is None
    assert (await s.dispatch("journal", {}))["entries"] == []


@pytest.mark.integration
async def test_trigger_checks_visible_content_without_running_inference(library):
    from time import time

    s = library
    base = await s.dispatch("start", {"goal": "Search for Maple", "mode": "autonomous"})
    await until(s.pool.get(base["id"]), State.COMPLETED)
    recipe = await s.dispatch("save_workflow", {"task_id": base["id"], "name": "Run when ready"})
    request = {
        "workflow_id": recipe["id"],
        "arguments": {"input_1": "Laurel"},
        "request": {"mode": "autonomous", "goal": "Replay", "verify_text": "Results for Laurel"},
        "start_at": time() + 0.12,
        "when_visible": "Green light",
    }
    t = s.pool.get((await s.dispatch("play_workflow", request))["id"])
    t.planner = NoInference()
    await until(t, State.WAITING_FOR_EVENT)
    assert not t.buffer.recent
    event = asyncio.Event()
    t.changed = event.set
    async with asyncio.timeout(8):
        while not t.buffer.recent:
            event.clear()
            await event.wait()
    assert not t.history and not t.steps and t.planner.metrics["llm_calls"] == 0
    await t.backend._page.locator("#message").evaluate("e => e.textContent = 'Green light'")
    await until(t, State.COMPLETED)
    assert t.summary == "Results for Laurel"
    assert t.stats["cache_hits"] == 3 and t.planner.metrics["llm_calls"] == 0
    assert "Green light" not in str((await s.dispatch("workflows", {}))["workflows"])
