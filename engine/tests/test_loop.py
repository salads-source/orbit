import asyncio

import pytest

from orbit.agent.state import TERMINAL, State
from orbit.agent.task import Task
from orbit.browser import PlaywrightBackend
from orbit.configuration.run import Run
from orbit.contracts import Action, Element, RawView, Receipt
from orbit.ipc.control import Fault
from orbit.privacy import Policy
from orbit.providers import MockProvider


class Fixture:
    capabilities = frozenset({"click", "type", "scroll", "read"})
    generation = 1
    writes = 0
    closed = False

    async def observe(self):
        return RawView(
            target="native:fixture",
            generation=self.generation,
            fingerprint=f"v{self.generation}",
            source="native",
            width=500,
            height=400,
            elements=[
                Element(id="button", role="button", text="Save"),
                Element(id="hidden", role="password", text="CANARY"),
            ],
        )

    async def execute(self, action, generation, fingerprint):
        assert generation == self.generation
        self.writes += 1
        self.generation += 1
        return Receipt(verified="VERIFIED", detail="ok")

    async def close(self):
        self.closed = True


async def until(t: Task, state: State):
    async with asyncio.timeout(20):
        while t.state != state:
            assert t.state not in TERMINAL | {State.PAUSED, State.WAITING_FOR_USER}, (
                t.state,
                t.summary,
                list(t.history),
            )
            await asyncio.sleep(0.01)


def submit(pool, mode="background", planner=None, **kw):
    t = Task(
        Run(goal="Click Save", mode=mode, target="native:fixture", **kw), pool.changed, planner
    )
    t.backend = Fixture()
    pool.submit(t)
    return t


async def test_approval_rechecked_one_shot(pool):
    t = submit(pool)
    await until(t, State.WAITING_FOR_USER)
    nonce = t.proposal.nonce
    assert "Save" in t.proposal.description
    t.backend.generation += 1
    pool.approve(t, nonce, True)
    await until(t, State.WAITING_FOR_USER)
    assert t.proposal.nonce != nonce and t.backend.writes == 0
    with pytest.raises(Fault):
        pool.approve(t, nonce, True)
    pool.approve(t, t.proposal.nonce, True)
    await until(t, State.COMPLETED)
    assert t.backend.writes == 1 and t.stats["conflicts"] == 1


async def test_dry_guide_mask_and_revocation(pool):
    dry, guide, hidden, real = (
        submit(pool, "dry_run"),
        submit(pool, "guide"),
        submit(pool, policy=Policy(hidden_ids=["missing"])),
        submit(pool),
    )
    await until(dry, State.COMPLETED)
    assert "Preview only" in dry.summary
    await until(guide, State.PAUSED)
    await until(hidden, State.PAUSED)
    await until(real, State.WAITING_FOR_USER)
    pool.revoke(real)
    assert not any(t.backend.writes for t in (dry, guide, hidden, real))
    assert not hidden.buffer.recent
    assert real.state == State.CANCELLED


async def test_emergency_stop_stream_and_queue(pool):
    pool.limit = 1
    gate = asyncio.Event()

    class Slow(MockProvider):
        async def plan(self, goal, observation, history):
            assert "CANARY" not in str(observation)
            gate.set()
            await asyncio.Event().wait()
            raise AssertionError

    tasks = [submit(pool, planner=Slow()) for _ in range(4)]
    await asyncio.wait_for(gate.wait(), 2)
    assert len(pool.active) == 1
    pool.stop()
    await pool.drain()
    assert all(
        t.state == State.CANCELLED and t.backend.closed and not t.backend.writes for t in tasks
    )


async def test_model_cannot_declare_victory(pool):
    class Liar(MockProvider):
        async def plan(self, goal, observation, history):
            return Action(
                action="finish",
                observation_id=observation["observation_id"],
                expected_result="I did it",
            )

    t = submit(pool, planner=Liar())
    await until(t, State.WAITING_FOR_USER)
    assert not t.backend.writes and "unverified" in t.summary


@pytest.mark.integration
async def test_three_real_search_agents(pool):
    tasks = []
    for name in ("Maple", "Hazel", "Plum"):
        t = Task(Run(goal=f"Search for {name}", mode="autonomous"), pool.changed)
        t.backend = PlaywrightBackend("demo", "demo", True)
        tasks.append(t)
        pool.submit(t)
    await asyncio.gather(*(until(t, State.COMPLETED) for t in tasks))
    for t in tasks:
        assert list(t.history)[:2] == ["type · VERIFIED", "click · VERIFIED"]
        assert t.history[-1].endswith("Results for " + t.goal.split()[-1])
        assert t.planner.metrics["llm_calls"] == 0


async def test_drain_yields_to_callbacks_of_completed_workers(pool):
    # A very fast worker can finish before its callback has removed it.
    done = asyncio.create_task(asyncio.sleep(0))
    await done
    pool._cleanup.add(done)
    done.add_done_callback(pool._cleanup.discard)
    await pool.drain()
    assert not pool._cleanup


async def test_idle_observation_drops_a_pending_approval_without_inference(pool):
    t = submit(pool)
    await until(t, State.WAITING_FOR_USER)
    nonce = t.proposal.nonce
    t.backend.generation += 1
    event = asyncio.Event()
    t.changed = event.set
    async with asyncio.timeout(4):
        while t.state != State.PAUSED:
            event.clear()
            await event.wait()
    assert t.steps == 1 and not t.backend.writes and not t.buffer.recent
    with pytest.raises(Fault):
        pool.approve(t, nonce, True)


@pytest.mark.parametrize(
    "required,success", [("save", True), ("CANARY", False), ("different text", False)]
)
async def test_explicit_completion_checks_only_sanitised_view(pool, required, success):
    t = submit(pool, verify_text=required)
    await until(t, State.WAITING_FOR_USER)
    pool.approve(t, t.proposal.nonce, True)
    await until(t, State.COMPLETED if success else State.WAITING_FOR_USER)
    assert t.backend.writes == 1
    if not success:
        assert "expected text" in t.summary and required not in str(t.snapshot())
        assert t.stats["unverified_completions"] == 1
    assert not t.spec.verify_text
    journal = await pool.runner.db.rows("SELECT * FROM journal")
    assert required not in str(journal)


async def test_resume_on_delayed_condition_only_rechecks_without_second_dispatch(pool):
    class Late(Fixture):
        ready = False

        async def observe(self):
            result = await super().observe()
            if self.ready:
                result.elements.append(Element(id="r", role="text", text="Page two"))
            return result

    t = Task(
        Run(goal="Scroll down", mode="background", target="native:fixture", verify_text="Page two"),
        pool.changed,
    )
    t.backend = Late()
    pool.submit(t)
    await until(t, State.WAITING_FOR_USER)
    assert t.proposal is not None
    pool.approve(t, t.proposal.nonce, True)
    await until(t, State.WAITING_FOR_USER)
    assert t.snapshot()["rechecking"] and t.proposal is None
    pool.halt(t)
    pool.resume(t)
    await until(t, State.WAITING_FOR_USER)
    assert t.proposal is None and t.steps == 1
    assert not t.stats.get("local_completions")
    t.backend.ready = True
    pool.resume(t)
    await until(t, State.COMPLETED)
    assert t.stats["completion_rechecks"] == 2
    assert t.snapshot()["metrics"]["local_completions"] == 1
    assert t.steps == 1 and t.backend.writes == 1 and len(t.history) == 1
    assert not t.snapshot()["rechecking"]


@pytest.mark.integration
async def test_cancel_one_live_browser_agent_others_finish(pool):
    """Synchronise in planning so all three independent Chromium sessions are live."""
    ready = [asyncio.Event() for _ in range(3)]
    proceed = asyncio.Event()

    class Barrier(MockProvider):
        def __init__(self, index):
            super().__init__()
            self.index = index

        async def plan(self, goal, view, history):
            ready[self.index].set()
            await proceed.wait()
            return await super().plan(goal, view, history)

    agents = []
    for idx, name in enumerate(("Cedar", "Willow", "Aspen")):
        t = Task(
            Run(goal=f"Search for {name}", mode="autonomous", verify_text=f"Results for {name}"),
            pool.changed,
            Barrier(idx),
        )
        t.backend = PlaywrightBackend("demo", "demo", True)
        pool.submit(t)
        agents.append(t)
    async with asyncio.timeout(20):
        await asyncio.gather(*(r.wait() for r in ready))
    assert len(pool.active) == 3
    assert len({t.resource for t in agents}) == 3
    pool.halt(agents[1], "Cancelled by user", True)
    proceed.set()
    await asyncio.gather(until(agents[0], State.COMPLETED), until(agents[2], State.COMPLETED))
    await pool.drain()
    assert agents[1].state == State.CANCELLED
    assert agents[0].summary == "Results for Cedar"
    assert agents[2].summary == "Results for Aspen"
    log = await pool.runner.db.rows("SELECT DISTINCT task_id FROM journal")
    assert {r["task_id"] for r in log} == {agents[0].id, agents[2].id}
    assert all(t.closed for t in agents)
