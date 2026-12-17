"""A valid action receipt is not necessarily evidence for the requested outcome."""

import asyncio
from typing import Any

import pytest
from test_loop import Fixture
from test_progress import click, snapshot
from test_scroll_permissions import UntrustedPlanner, Viewport, web

from orbit.agent.state import TERMINAL, State
from orbit.agent.task import Task
from orbit.configuration.run import Run
from orbit.contracts import Action, Element, RawView, Rect, Target, Verb
from orbit.execution.permission import Denied, PermissionEvaluator
from orbit.execution.requirements import RequiredEffects
from orbit.execution.verification import ActionVerifier, includes_text
from orbit.planner.local import ViewIntent, view_intent
from orbit.planner.progress import Progress
from orbit.privacy import Policy, PrivacyFilter
from orbit.providers import MockProvider
from orbit.scheduler.pool import Pool


async def stopped(task: Task) -> None:
    changed, original = asyncio.Event(), task.changed

    def notify() -> None:
        changed.set()
        original()

    task.changed = notify
    try:
        async with asyncio.timeout(3):
            while task.state not in TERMINAL | {State.PAUSED, State.WAITING_FOR_USER}:
                changed.clear()
                await changed.wait()
    finally:
        task.changed = original


class PrematureFinish(MockProvider):
    """A well-formed, overconfident planner. The runner must check its work."""

    def __init__(self, first: Verb) -> None:
        super().__init__()
        self.first = first

    async def plan(self, goal: str, observation: dict[str, Any], history: list[str]) -> Action:
        verb: Verb = "finish" if history else self.first
        return Action(
            action=verb,
            observation_id=observation["observation_id"],
            target=Target(type="element", id="field") if verb == "type" else None,
            value={"type": "Blue", "finish": "Saved successfully"}.get(verb),
            expected_result="Check the current state.",
        )


@pytest.mark.parametrize(
    "goal",
    [
        "Save the document.",
        "Select the Blue row.",
        "Could you please set the title to Spruce?",
        'Type "Spruce" into Title, then click Save.',
        "Please toggle the first switch.",
        "Rename the folder to ‘This or That’.",
        "Publish the new schedule.",
        "Read the panel, then save the document.",
        "Check the form and click Save.",
        "Read the first message and archive it.",
        "Read the title. Then toggle the switch.",
    ],
)
async def test_verified_read_is_not_evidence_of_a_requested_change(pool: Pool, goal: str) -> None:
    class NativePanel(Fixture):
        async def observe(self) -> RawView:
            view = await super().observe()
            return view.model_copy(
                update={
                    "source": "accessibility",
                    "elements": [
                        Element(id="row", role="AXRow", text="Blue"),
                        Element(id="title", role="AXTextField", text="Title: Old"),
                        Element(id="save", role="AXButton", text="Save"),
                    ],
                }
            )

    task = Task(
        Run(goal=goal, mode="background", target="native:fixture"),
        pool.changed,
        PrematureFinish("read"),
    )
    backend = NativePanel()
    task.backend = backend
    pool.submit(task)
    await stopped(task)
    assert task.state == State.WAITING_FOR_USER
    assert task.needs_instruction and not task.awaiting_instruction and not task.rechecking
    assert list(task.history)[0].startswith("read · VERIFIED") and not backend.writes
    assert "No verified" in task.summary and "Saved successfully" not in task.summary


@pytest.mark.parametrize("verb", ["read", "extract", "scroll", "focus_window", "navigate"])
def test_observation_and_navigation_do_not_satisfy_an_edit(verb: Verb) -> None:
    effects = RequiredEffects()
    goal = "Save the changes."
    action = Action(
        action=verb,
        observation_id="sample",
        expected_result="A new view",
        value={"scroll": "up", "navigate": "https://example.invalid/"}.get(verb),
    )
    effects.verified(goal, action, snapshot("Save"))
    assert effects.missing(goal) == "change"
    effects.verified(goal, click(0), snapshot("Save"))
    assert effects.missing(goal) is None
    assert effects.missing("Save another copy") == "change"
    effects.clear()
    assert effects.missing(goal) == "change"


@pytest.mark.parametrize(
    "goal",
    [
        "Which row should I select?",
        "How do I save the document?",
        "Explain how to enable the sidebar.",
        "Save the page only if the title has changed.",
        "Select the first or second choice.",
        "Read the title without changing anything.",
        "Tell me what ‘Submit the form’ means.",
    ],
)
def test_questions_and_conditional_instructions_do_not_imply_a_change(goal: str) -> None:
    assert RequiredEffects().missing(goal) is None


@pytest.mark.parametrize(
    "goal",
    [
        "Read and explain the archive button.",
        "Read the inbox and archive folders.",
        "Read the title. Do not toggle the switch.",
        "Read how to export and archive it.",
        "Read the label “Review and archive it”.",
        "Read the entry and describe whether I should toggle the flag.",
        "Read the message and archive it if helpful.",
        "Read the message or archive it.",
    ],
)
def test_reading_control_names_never_enables_writes(goal: str) -> None:
    assert view_intent(goal) in {ViewIntent.READ, ViewIntent.ANSWER}


@pytest.mark.parametrize(
    "goal",
    [
        "Read the oldest entry and archive it.",
        "Please read both notes, then archive them!",
        "Could you read the selected title and then toggle the lock.",
    ],
)
def test_sequence_requires_planning_but_no_inferred_grant(goal: str) -> None:
    assert view_intent(goal) == ViewIntent.PLAN
    assert view_intent(goal, read_only=True) == ViewIntent.READ
    assert RequiredEffects().missing(goal) == "change"


async def test_read_then_archive_requires_exact_review_and_fresh_input(pool: Pool) -> None:
    class Inbox(Fixture):
        async def observe(self) -> RawView:
            view = await super().observe()
            view.elements[:] = [
                Element(id="subject", role="text", text="Desk update"),
                Element(id="file", role="button", text="Restore" if self.writes else "Archive"),
            ]
            return view

    class Reader(MockProvider):
        async def plan(self, goal: str, observation: dict[str, Any], history: list[str]) -> Action:
            verb: Verb = "read" if not history else "click" if len(history) == 1 else "finish"
            return Action(
                action=verb,
                observation_id=observation["observation_id"],
                target=Target(type="element", id="file") if verb == "click" else None,
                expected_result="Review the state of the message.",
            )

    task = Task(
        Run(
            goal="Read the current message and archive it.",
            mode="background",
            target="native:fixture",
        ),
        pool.changed,
        Reader(),
    )
    backend = Inbox()
    task.backend = backend
    pool.submit(task)
    await stopped(task)
    assert task.proposal and task.proposal.action.target == Target(type="element", id="file")
    assert "Archive" in task.proposal.description and backend.writes == 0
    assert task.history[-1].startswith("read · VERIFIED")
    pool.approve(task, task.proposal.nonce, True)
    await stopped(task)
    assert task.state == State.COMPLETED and backend.writes == 1
    assert task.history[-1] == "click · VERIFIED"


def test_literal_action_words_are_data_and_quoted_steps_remain_ordered() -> None:
    goal = 'Type "Spring, then click Delete" into Title, then click “Save draft”.'
    view = snapshot("Title: Old", "Delete", "Save draft")
    view.view["elements"][0]["role"] = "AXTextField"
    effects = RequiredEffects()
    typed = Action(
        action="type",
        observation_id="sample",
        target=Target(type="element", id="local-0"),
        value="Spring",
        expected_result="A new title",
    )
    effects.verified(goal, click(2), view)
    effects.verified(goal, typed, view)
    assert effects.missing(goal) == "type"
    actual = typed.model_copy(update={"value": "Spring, then click Delete"})
    effects.verified(goal, actual, view, result_appeared=True)
    assert effects.missing(goal) == "click"
    # Completion-only evidence cannot authorize bypassing an earlier stop.
    assert effects.detour(goal, click(2), view)
    effects.verified(goal, click(1), view)
    assert effects.missing(goal) == "click"
    effects.verified(goal, click(2), view)
    assert effects.missing(goal) is None


@pytest.mark.parametrize("first", ["read", "type"])
async def test_finish_cannot_skip_requested_click(pool: Pool, first: Verb) -> None:
    class Editor(Fixture):
        async def observe(self) -> RawView:
            raw = await super().observe()
            raw.elements.append(
                Element(id="field", role="textbox", text="Name: Blue" if self.writes else "Name")
            )
            return raw

    task = Task(
        Run(
            goal="Click Save" if first == "read" else "Type Blue into Name, then click Save.",
            mode="background",
            target="native:fixture",
        ),
        pool.changed,
        PrematureFinish(first),
    )
    backend = Editor()
    task.backend = backend
    pool.submit(task)
    await stopped(task)
    if first == "type":
        assert task.proposal and task.proposal.action.action == "type"
        pool.approve(task, task.proposal.nonce, True)
        await stopped(task)
    assert backend.writes == int(first == "type")
    assert task.state == State.WAITING_FOR_USER, (task.summary, task.history)
    assert task.needs_instruction and not task.proposal
    assert "Saved successfully" not in task.summary


async def test_delayed_text_cannot_replace_a_missing_click_receipt(pool: Pool) -> None:
    class DelayedStatus(Fixture):
        external_update = False

        async def observe(self) -> RawView:
            view = await super().observe()
            if self.external_update:
                view.elements.append(Element(id="status", role="status", text="Done"))
            return view

    task = Task(
        Run(goal="Click Save", verify_text="Done", mode="background", target="native:fixture"),
        pool.changed,
        PrematureFinish("read"),
    )
    backend = DelayedStatus()
    task.backend = backend
    pool.submit(task)
    await stopped(task)
    assert task.state == State.WAITING_FOR_USER and not task.proposal
    # A recheck may establish a delayed result only for a step Orbit took.
    if task.rechecking:
        backend.external_update = True
        pool.resume(task)
        await stopped(task)
    assert not backend.writes and len(task.history) == 1
    assert task.state == State.WAITING_FOR_USER, (task.summary, task.history)


async def test_finish_cannot_answer_from_a_transient_view(pool: Pool) -> None:
    class Status(Fixture):
        captures = 0

        async def observe(self) -> RawView:
            self.captures += 1
            view = await super().observe()
            # A is verified by the first read. B appears during planning.
            # The last check reverts to A, so it cannot corroborate B.
            value = "Closed" if self.captures == 3 else "Open"
            view.elements.append(Element(id="status", role="status", text=value))
            return view

    class Reporter(PrematureFinish):
        async def plan(self, goal: str, observation: dict[str, Any], history: list[str]) -> Action:
            action = await super().plan(goal, observation, history)
            if action.action == "finish":
                value = next(e["text"] for e in observation["elements"] if e["id"] == "status")
                return action.model_copy(update={"value": value})
            return action

    task = Task(
        Run(goal="What is the status?", target="native:fixture", mode="background"),
        pool.changed,
        Reporter("read"),
    )
    backend = Status()
    task.backend = backend
    pool.submit(task)
    await stopped(task)
    assert not backend.writes
    assert task.state == State.COMPLETED and "Open" in task.summary
    assert "Closed" not in task.summary


async def test_planner_cannot_spend_scroll_grant_on_a_known_fixed_view(pool: Pool) -> None:
    class Fixed(Viewport):
        async def observe(self) -> RawView:
            raw = await super().observe()
            return raw.model_copy(update={"scrollable": False})

    task = Task(web(planner_scroll=True, max_steps=1), pool.changed, UntrustedPlanner())
    viewport = Fixed()
    task.backend = viewport
    pool.submit(task)
    await stopped(task)
    assert viewport.position == 0
    assert task.stats.get("planner_scrolls", 0) == 0
    assert not task.proposal and not task.history
    assert not await pool.runner.db.rows("SELECT * FROM journal")


async def test_scroll_approval_expires_when_dynamic_capability_disappears(pool: Pool) -> None:
    class Reflow(Viewport):
        scrollable = True

        async def observe(self) -> RawView:
            raw = await super().observe()
            return raw.model_copy(update={"scrollable": self.scrollable})

    task = Task(web(), pool.changed, UntrustedPlanner())
    viewport = Reflow()
    task.backend = viewport
    pool.submit(task)
    await stopped(task)
    assert task.proposal and task.proposal.action.action == "scroll"
    viewport.scrollable = False
    pool.approve(task, task.proposal.nonce, True)
    await stopped(task)
    assert not task.proposal and not task.history and viewport.position == 0
    assert not await pool.runner.db.rows("SELECT * FROM journal")


async def test_observed_actions_can_only_narrow_the_target_grant() -> None:
    backend = Viewport()
    gate = PermissionEvaluator(web())
    raw = await backend.observe()
    raw.elements[0] = raw.elements[0].model_copy(
        update={"bounds": Rect(x=20, y=20, width=80, height=30)}
    )
    exposed = PrivacyFilter(Policy()).sanitize(raw, "sample")
    proposal = Action(
        action="click",
        target=Target(type="element", id="buy"),
        observation_id="sample",
        expected_result="Check the button.",
    )
    # No dynamic list on this filtered view yet.
    with pytest.raises(Denied):
        gate.validate(proposal, exposed, backend.capabilities)
    for actions in ([], ["read"], None, "click", ["click", "invalid"], ["click", True]):
        exposed["available_actions"] = actions
        with pytest.raises(Denied):
            gate.validate(proposal, exposed, backend.capabilities)
    exposed["available_actions"] = ["click"]
    gate.validate(proposal, exposed, backend.capabilities)
    with pytest.raises(Denied):
        gate.validate(proposal, exposed, frozenset({"read"}))
    with pytest.raises(Denied):
        PermissionEvaluator(web(read_only=True)).validate(proposal, exposed, backend.capabilities)
    hidden = PrivacyFilter(Policy(hidden_ids=["buy"])).sanitize(raw, "sample")
    hidden["available_actions"] = ["click"]
    with pytest.raises(Denied):
        gate.validate(proposal, hidden, backend.capabilities)


def test_named_choice_revealed_after_a_click_is_still_available() -> None:
    goal = "Add River and High Cloud."
    progress = Progress()
    progress.record(goal, snapshot("Add River", "Add Drift"), click(0))
    second = snapshot("Add Drift", "Add High Cloud", seed="new")
    assert progress.other_choices(goal, second) == [1]
    relabelled = snapshot("Add High Cloud", "Add Drift")
    assert progress.other_choices(goal, relabelled) == [2]


def test_revealed_choice_preserves_units_and_number_boundaries() -> None:
    goal = "Delay 8 minutes and then 20 minutes."
    progress = Progress()
    progress.record(goal, snapshot("Delay 8 minutes", "Delay 2 minutes"), click(0))
    changed = snapshot("Delay 2 minutes", "Delay 20 minutes", "Delay 200 minutes")
    assert progress.other_choices(goal, changed) == [1, 3]


def test_new_ambiguous_clause_drops_the_choice_veto() -> None:
    goal = "Add River. Then pick anything except High Cloud."
    progress = Progress()
    progress.record(goal, snapshot("Add River", "Add Drift"), click(0))
    assert not progress.other_choices(goal, snapshot("Add Drift", "Add High Cloud"))


def test_surviving_duplicate_cannot_be_named_as_the_changed_control() -> None:
    before = snapshot("Save", "Save")
    after = snapshot("Save", "Saved")
    # The clicked second button disappeared. Its sibling kept its original ID.
    after.view["elements"][1]["id"] = "status"
    after.view["elements"][1]["role"] = "status"
    evidence = ActionVerifier().evidence(click(1), before, after)
    assert evidence.element == 0
    assert evidence.changed == (2,)


def test_a_recreated_label_must_be_unique_in_both_views() -> None:
    duplicate = snapshot("Save", "Save")
    unique = snapshot("Save", "Exit")
    rebuilt = snapshot("Save", "Saved", seed="new")
    ambiguous = snapshot("Save", "Save", seed="new")
    verifier = ActionVerifier()
    assert verifier.evidence(click(0), duplicate, rebuilt).element == 0
    assert verifier.evidence(click(0), unique, ambiguous).element == 0
    assert verifier.evidence(click(0), unique, rebuilt).element == 1


def test_changed_label_stays_bound_to_the_exact_control_after_reordering() -> None:
    before = snapshot("Save", "Exit")
    after = snapshot("Saved", "Exit")
    after.view["elements"].reverse()
    verifier = ActionVerifier()
    receipt = verifier.evidence(click(0), before, after)
    assert receipt.element == 2 and receipt.changed == (2,)
    # The original target goes away and the remaining control changes its caption.
    after.view["elements"].pop()
    after.view["elements"][0]["text"] = "Save"
    assert verifier.evidence(click(0), before, after).element == 0


@pytest.mark.parametrize(
    ("expected", "observed"),
    [
        ("Order 42", "Order 420"),
        ("Order 42", "Order 42.01"),
        ("Order 42", "Order 42,000"),
        ("42", "Ticket 142"),
        ("42", "Rate 0.42"),
        ("Results for West", "Results for Westwood"),
        ("Done", "Undone"),
        ("Ready", "Ready_to_review"),
        ("A+B", "AAB"),
        ("東京42", "東京420号"),
    ],
)
def test_partial_tokens_are_never_completion_evidence(expected: str, observed: str) -> None:
    before = snapshot("Check", "Pending")
    after = snapshot("Check", observed, seed="after")
    verifier = ActionVerifier(expected)
    assert not verifier.matches(after)
    assert not verifier.evidence(click(0), before, after).requirement_appeared
    assert verifier.completion(after, after.signature, "receipt") == "FAILED"


@pytest.mark.parametrize(
    ("expected", "observed"),
    [
        ("Order 42", "Processed: ORDER    42."),
        ("Order 42", "(Order 42), ready for collection"),
        ("Order 42", "Order 420 unconfirmed. Order 42 ready!"),
        ("Order 42.01", "Order 42.01 — shipped"),
        ("Results for West", "“Results for West”"),
        ("A+B", "Tag: [A+B]"),
        ("已完成", "作业已完成。"),
        ("東京42", "行先東京42号"),
        ("สำเร็จ", "ส่งสำเร็จแล้ว"),
    ],
)
def test_whole_literals_survive_punctuation_and_unspaced_scripts(
    expected: str, observed: str
) -> None:
    before = snapshot("Check", "Pending")
    after = snapshot("Check", observed, seed="after")
    verifier = ActionVerifier(expected)
    assert verifier.matches(after)
    assert verifier.evidence(click(0), before, after).requirement_appeared
    assert verifier.completion(after, after.signature, "receipt") == "VERIFIED"
    verifier.clear()
    assert not verifier.matches(after)


def test_workflow_visibility_trigger_keeps_its_substring_semantics() -> None:
    page = snapshot("Westwood")
    assert includes_text(page, "West")
    assert not ActionVerifier("West").matches(page)
