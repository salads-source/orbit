"""A preview is a cancellable local read grant. It has no dispatch or model surface."""

import asyncio

import pytest
from pydantic import ValidationError
from test_loop import Fixture, submit, until

from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.configuration.run import Run
from orbit.contracts import Rect, TargetLost
from orbit.ipc.control import Fault
from orbit.privacy import Policy


def preview(**kwargs) -> Run:
    return Run.model_validate(
        {
            "goal": "Live preview",
            "mode": "guide",
            "target": "native:fixture",
            "read_only": True,
            "live_preview": True,
            **kwargs,
        }
    )


@pytest.mark.parametrize(
    "changes",
    [
        {"read_only": False},
        {"mode": "background"},
        {"verify_text": "expected"},
        {"decision": {"kind": "mock"}},
        {"provider": {"kind": "ollama", "model": "test", "endpoint": "http://localhost:11434"}},
    ],
)
def test_preview_prohibits_execution_or_other_providers(changes):
    with pytest.raises(ValidationError, match="Live preview"):
        preview(**changes)


async def sample(t, count):
    async with asyncio.timeout(4):
        while t.stats.get("preview_samples", 0) < count:
            assert t.state not in {State.PAUSED, State.CANCELLED, State.FAILED}, t.summary
            await asyncio.sleep(0.01)


async def test_adaptive_preview_filters_deduplicates_and_releases_a_worker(pool):
    pool.limit = 1
    t = Task(preview(), pool.changed)
    t.backend = Fixture()
    pool.submit(t)
    await until(t, State.WAITING_FOR_EVENT)
    other = submit(pool, mode="dry_run")
    await until(other, State.COMPLETED)
    await sample(t, 2)
    snapshot = t.snapshot()
    assert snapshot["live_preview"] and snapshot["metrics"]["llm_calls"] == 0
    assert "CANARY" not in str(snapshot)
    assert snapshot["preview"]["available_actions"] == []
    assert t.buffer.duplicates >= 1 and len(t.buffer.recent) == 1
    assert t.buffer.next_delay > 0.25
    t.backend.generation += 1
    await sample(t, t.stats["preview_samples"] + 1)
    assert t.stats["preview_changes"] == 2 and len(t.buffer.recent) == 2
    assert t.buffer.next_delay == 0.25 and t.buffer.recent[-1].changed_regions
    pool.halt(t)
    assert not t.buffer.recent and t.state == State.PAUSED
    pool.resume(t)
    await until(t, State.WAITING_FOR_EVENT)
    assert t.snapshot()["preview"]
    pool.stop()
    await pool.drain()
    assert t.state == State.CANCELLED and not t.buffer.recent
    assert not t.backend.writes and t.backend.closed and not pool._watching
    assert not t.history


class Changing(Fixture):
    missing = False
    detached = False

    async def observe(self):
        if self.detached:
            raise TargetLost()
        raw = await super().observe()
        if self.missing:
            return raw.model_copy(update={"elements": []})
        location = Rect(x=self.generation * 10, y=0, width=8, height=9)
        return raw.model_copy(
            update={"elements": [raw.elements[0].model_copy(update={"bounds": location})]}
        )


@pytest.mark.parametrize("cause", ["missing", "detached"])
async def test_uncertain_element_or_lost_target_clears_live_view(pool, cause):
    t = Task(preview(policy=Policy(hidden_ids=["button"])), pool.changed)
    t.backend = Changing()
    pool.submit(t)
    await until(t, State.WAITING_FOR_EVENT)
    assert "Save" not in str(t.snapshot()["preview"])
    t.backend.generation += 1
    await sample(t, 2)
    assert "Save" not in str(t.snapshot()["preview"])
    setattr(t.backend, cause, True)
    await until(t, State.PAUSED)
    assert not t.buffer.recent and not t.backend.writes and t.id not in pool._watching
    assert t.grant.revoked == (cause == "detached")
    if cause == "detached":
        with pytest.raises(Fault):
            pool.resume(t)
    else:
        assert "Privacy" in t.summary


async def test_preview_grant_expires_while_sampling(pool):
    t = Task(preview(ttl_seconds=1), pool.changed)
    t.backend = Fixture()
    pool.submit(t)
    await until(t, State.WAITING_FOR_EVENT)
    await until(t, State.CANCELLED)
    await pool.drain()
    assert t.grant.revoked and not t.buffer.recent and t.backend.closed
    assert "expired" in t.summary and not pool._watching
