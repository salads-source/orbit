"""Instructions may narrow a task even when the selected mode permits writes."""

import pytest
from test_loop import Fixture, until

from orbit.agent.service import Service
from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.configuration.run import Run
from orbit.contracts import Action, Element, Receipt, Target
from orbit.execution.permission import Denied
from orbit.ipc.control import Fault
from orbit.ipc.methods import Followup
from orbit.planner.local import requests_preview
from orbit.privacy import Policy
from orbit.providers import MockProvider

PROPOSAL = "Find the first clickable link on this page and propose clicking it."


class ClickPlanner(MockProvider):
    async def plan(self, goal, observation, history):
        assert "write_restriction" not in str(observation)
        return Action(
            action="click",
            observation_id=observation["observation_id"],
            target=Target(type="element", id="link"),
            expected_result="The page opens",
        )


class LinkTab(Fixture):
    restricted = None

    async def observe(self):
        return (await super().observe()).model_copy(
            update={
                "source": "chrome",
                "target": "chrome:synthetic-tab",
                "origin": "https://desk.invalid",
                "elements": [
                    Element(
                        id="link",
                        role="link",
                        text="Learn more",
                        write_restriction=self.restricted,
                    )
                ],
            }
        )


def start(pool, goal, *, restricted=None, mode="background", policy=None):
    spec = Run(goal=goal, target="chrome:synthetic-tab", mode=mode, policy=policy or Policy())
    t = Task(spec, pool.changed, ClickPlanner())
    t.backend = LinkTab()
    t.backend.restricted = restricted
    pool.submit(t)
    return t


@pytest.mark.parametrize(
    "goal",
    [
        PROPOSAL,
        "Propose a click.",
        "Only preview the next step",
        "Please suggest clicking Learn more",
        "Find a link. Don’t actually click it.",
        "Give me a dry-run",
        "Show the next step without making any changes",
        "pRoPoSe   CLICKING the link",
    ],
)
async def test_proposal_never_becomes_an_approval_or_dispatch(pool, goal):
    t = start(pool, goal)
    await until(t, State.COMPLETED)
    assert t.summary.startswith("Preview only · Click")
    assert "Learn more" in t.summary and "synthetic-tab" not in t.summary
    assert not t.history and not t.proposal and not t.backend.writes
    assert not await pool.runner.db.rows("SELECT * FROM journal")
    frame = t.buffer.recent[-1]
    action = await ClickPlanner().plan("", frame.view, [])
    with pytest.raises(Denied, match="Preview only"):
        await pool.runner.dispatch(t, frame, action, review=None)


@pytest.mark.parametrize("goal", ["Click Learn more", "Click Preview", "Read this proposal"])
def test_normal_requests_keep_existing_review_path(goal):
    assert not requests_preview(goal)


async def test_proposal_restriction_is_applied_before_redacting_the_goal(pool):
    t = start(pool, PROPOSAL, policy=Policy(patterns=["propose"]))
    await until(t, State.COMPLETED)
    assert "propose" not in t.goal and t.preview_only
    assert not t.proposal and not t.backend.writes


@pytest.mark.parametrize(
    ("restriction", "message"),
    [
        ("external_link", "leaves the assigned website"),
        ("new_context", "another tab or window"),
        ("download", "download"),
        ("unsafe_form", "form"),
    ],
)
async def test_scope_refusal_cannot_be_approved_or_resumed(pool, restriction, message):
    t = start(pool, "Click Learn more", restricted=restriction)
    await until(t, State.WAITING_FOR_USER)
    assert message in t.summary
    assert t.needs_instruction and not t.proposal and not t.snapshot()["requires_restart"]
    assert not t.backend.writes and not t.history
    assert not await pool.runner.db.rows("SELECT * FROM journal")
    with pytest.raises(Fault, match="instruction"):
        pool.resume(t)
    with pytest.raises(Fault, match="approval"):
        pool.approve(t, "made-up", True)


@pytest.mark.parametrize("mode", ["dry_run", "background"])
async def test_preview_explains_ineligible_link_without_reporting_a_click(pool, mode):
    t = start(pool, PROPOSAL, mode=mode, restricted="external_link")
    await until(t, State.COMPLETED)
    assert "Preview only" in t.summary and "leaves the assigned website" in t.summary
    assert "The page opens" not in t.summary
    assert not t.history and not t.backend.writes and not t.proposal


async def test_scope_change_after_approval_is_rechecked_even_if_page_fingerprint_reused(pool):
    t = start(pool, "Click Learn more")
    await until(t, State.WAITING_FOR_USER)
    nonce = t.proposal.nonce
    t.backend.restricted = "external_link"
    pool.approve(t, nonce, True)
    await until(t, State.WAITING_FOR_USER)
    assert t.needs_instruction and not t.proposal and not t.backend.writes
    assert t.stats["conflicts"] == 1 and "leaves" in t.summary
    assert not await pool.runner.db.rows("SELECT * FROM journal")


async def test_proposal_followup_discards_prior_confirmation(pool, tmp_path):
    service = Service(tmp_path / "test.sock", "", pool.runner.db)
    service.pool = pool
    t = start(pool, "Click Learn more")
    await until(t, State.WAITING_FOR_USER)
    nonce = t.proposal.nonce
    service.task_control("followup", Followup(id=t.id, goal=PROPOSAL))
    with pytest.raises(Fault, match="approval"):
        pool.approve(t, nonce, True)
    await until(t, State.COMPLETED)
    assert "Preview only" in t.summary and not t.backend.writes


async def test_legacy_tab_denial_cannot_be_resumed_or_replayed(pool):
    t = start(pool, "Click Learn more")

    async def reject(*args):
        return Receipt(verified="FAILED", detail="PRIVATE SITE ERROR")

    t.backend.execute = reject
    await until(t, State.WAITING_FOR_USER)
    assert not t.snapshot()["requires_restart"]
    pool.approve(t, t.proposal.nonce, True)
    await until(t, State.WAITING_FOR_USER)
    assert t.snapshot()["requires_restart"] and not t.proposal
    assert "Chrome rejected" in t.summary and "PRIVATE SITE ERROR" not in str(t.snapshot())
    assert list(t.history) == ["click · FAILED"]
    with pytest.raises(Fault, match="new task"):
        pool.resume(t)
    pool.halt(t, "Assignment ended")
    assert t.snapshot()["requires_restart"]
    pool.revoke(t)
    assert not t.snapshot()["requires_restart"]
