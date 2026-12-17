"""One-turn exceptions for viewport movement. No profile, browser or API key required."""

import pytest
from pydantic import ValidationError
from test_loop import until

from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.configuration.run import Run
from orbit.contracts import Action, Element, RawView, Receipt, Target
from orbit.execution.permission import Denied, PermissionEvaluator
from orbit.ipc.methods import Followup
from orbit.planner.scroll import ScrollTurn
from orbit.providers import MockProvider
from orbit.providers.base import Decision

SITE = "https://reader.invalid"


def web(**changes):
    return Run.model_validate(
        {"goal": "Find a route", "target": "web", "mode": "autonomous", "url": SITE} | changes
    )


@pytest.mark.parametrize(
    "goal",
    [
        "Scroll down 11 times",
        "Scroll up 0 times",
        "Scroll down twice",
        "Scroll down and click",
        "Do not scroll up",
        "Scroll up\nClick",
        "Buy",
        "Scroll sideways",
    ],
)
def test_local_grant_never_accepts_mixed_or_model_instructions(goal):
    with pytest.raises(ValidationError):
        web(goal=goal, direct_scroll="immediate")
    with pytest.raises(ValidationError):
        Followup(id="abcd", goal=goal, direct_scroll="immediate")


@pytest.mark.parametrize(
    "scope",
    [
        {"target": "native:fixture", "url": "", "mode": "background"},
        {"target": "demo", "url": ""},
        {"read_only": True},
        {"mode": "guide"},
    ],
)
def test_only_writable_browsers_can_receive_scroll_authority(scope):
    with pytest.raises(ValidationError):
        web(**scope, goal="Scroll up", direct_scroll="immediate")
    with pytest.raises(ValidationError):
        web(**scope, planner_scroll=True)


def test_grant_cannot_be_supplied_or_widened_by_model():
    direct = ScrollTurn.parse("Scroll down", "immediate")
    scroll = direct.action("visible")
    for field in ("planner_scroll", "direct_scroll"):
        with pytest.raises(ValidationError):
            Action.model_validate(scroll.model_dump() | {field: True})
    with pytest.raises(ValidationError):
        Followup(id="abcd", goal="Scroll up", direct_scroll="review", planner_scroll=True)
    gate = PermissionEvaluator(web())
    assert gate.review(scroll)
    assert not gate.review(scroll, scroll=direct)
    assert gate.review(scroll.model_copy(update={"value": "up"}), scroll=direct)
    direct.completed += 1
    assert gate.review(scroll, scroll=direct)


def test_planner_grant_is_bound_to_one_proposal_and_document():
    action = ScrollTurn.parse("Scroll down", "review").action("a")
    gate = PermissionEvaluator(web(planner_scroll=True))
    gate.consider_scroll(action, low_risk=True)
    assert gate.review(action)
    gate.observe_page(1, SITE)
    gate.consider_scroll(action, low_risk=False)
    assert gate.review(action)
    gate.consider_scroll(action, low_risk=True)
    assert not gate.review(action)
    for changed in (
        {"value": "up"},
        {"observation_id": "b"},
        {"action": "click", "value": None, "target": Target(type="element", id="pay")},
        {"action": "press", "value": "Enter"},
        {"action": "navigate", "value": SITE},
    ):
        assert gate.review(action.model_copy(update=changed))
    gate.consume_planned_scroll(action)
    with pytest.raises(Denied):
        gate.consume_planned_scroll(action)
    gate.consider_scroll(action, low_risk=True)
    gate.observe_page(2, SITE)
    assert not gate.planner_scroll_enabled
    assert gate.review(action)
    gate.observe_page(1, SITE)
    gate.consider_scroll(action, low_risk=True)
    assert gate.review(action)


class Viewport:
    capabilities = frozenset({"scroll", "click"})

    def __init__(self):
        self.position = 0
        self.generation = 1

    async def observe(self):
        return RawView(
            target="web",
            generation=self.generation,
            fingerprint=f"v{self.position}",
            source="playwright",
            origin=SITE,
            width=900,
            height=600,
            elements=[Element(id="buy", role="button", text="Click me now")],
        )

    async def execute(self, action, generation, fingerprint):
        assert generation == self.generation and fingerprint == f"v{self.position}"
        assert action.action == "scroll" and not action.target
        self.position += 1
        return Receipt(verified="VERIFIED", detail="Viewport moved")

    async def close(self):
        pass


class UntrustedPlanner(MockProvider):
    def __init__(self, risk="low"):
        super().__init__()
        self.risk = risk
        self.calls = 0

    async def plan(self, goal, observation, history):
        self.calls += 1
        return Action(
            action="scroll",
            value="down",
            expected_result="More content",
            observation_id=observation["observation_id"],
        )

    async def decide(self, goal, observation, history):
        return Decision(
            intent="interact", likely_complete=False, possibly_stale=False, risk=self.risk
        )


def submit(pool, **options):
    task = Task(web(**options), pool.changed, UntrustedPlanner())
    task.backend = Viewport()
    pool.submit(task)
    return task


@pytest.mark.parametrize("risk", ["review", "unknown"])
async def test_advisory_can_restrict_but_never_create_an_allowance(pool, risk):
    restrictive = submit(pool, planner_scroll=True)
    restrictive.decider = UntrustedPlanner(risk)
    default = submit(pool)
    default.decider = UntrustedPlanner()
    for task in (restrictive, default):
        await until(task, State.WAITING_FOR_USER)
        assert task.proposal and task.backend.position == 0


async def test_eleventh_model_scroll_requires_review(pool):
    task = submit(pool, planner_scroll=True)
    await until(task, State.WAITING_FOR_USER)
    assert task.backend.position == 10
    assert task.proposal and task.proposal.action.action == "scroll"
    assert task.stats["planner_scrolls"] == 10
    assert not task.grant.planner_scroll_enabled


async def test_preview_and_read_only_question_do_not_gain_input(pool):
    dry = submit(pool, mode="dry_run", goal="Scroll down 3 times", direct_scroll="immediate")
    planner = dry.planner
    protected = submit(pool, goal="What is visible here?", planner_scroll=True)
    await until(dry, State.COMPLETED)
    assert dry.backend.position == 0 and planner.calls == 0
    await until(protected, State.PAUSED)
    assert protected.backend.position == 0


async def test_interruption_downgrades_both_permissions_to_review(pool):
    pool.limit = 1
    for options in (
        {"direct_scroll": "immediate", "goal": "Scroll down"},
        {"planner_scroll": True},
    ):
        task = submit(pool, **options)
        pool.halt(task)
        pool.resume(task)
        await until(task, State.WAITING_FOR_USER)
        assert task.proposal and task.backend.position == 0
        pool.revoke(task)


async def test_masked_direct_instruction_never_falls_through_to_provider(pool):
    task = submit(
        pool, goal="Scroll down", direct_scroll="immediate", policy={"patterns": ["down"]}
    )
    await until(task, State.PAUSED)
    assert task.backend.position == 0 and task.planner.calls == 0
