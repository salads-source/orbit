"""Explicit follow-ups have one subject. Every answer still needs a fresh source."""

import json

import httpx
import pytest
from test_loop import until
from test_provider_runtime import synthetic_config
from test_view_question_routing import ORIGIN, PRIVATE, AnswerStream, SyntheticPage

from orbit.agent.service import Service
from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.configuration.run import Run
from orbit.ipc.control import Fault
from orbit.ipc.methods import Followup
from orbit.planner.local import ViewIntent, view_intent
from orbit.privacy import Policy
from orbit.providers import ProviderError, create_provider

FIRST = "Tell me the visiting hours for Monday"
SECOND = "How about Tuesday?"


class Hours(SyntheticPage):
    generation = 1

    async def observe(self):
        raw = await super().observe()
        return raw.model_copy(update={"generation": self.generation})


async def begin(pool, tmp_path, first=FIRST):
    cfg = synthetic_config().model_copy(update={"vision": False, "stream": True})
    spec = Run(
        goal=first,
        target="web",
        mode="autonomous",
        url=ORIGIN + "/hours",
        policy=Policy(allowed_origins=[ORIGIN]),
        keep_ready=True,
        provider=cfg,
    )
    requests = []
    page = Hours("Visiting hours", "Monday 10am. Tuesday 11am. Wednesday 4pm.")
    service = Service(tmp_path / "unused.sock", "", pool.runner.db)
    service.pool = pool

    def respond(req):
        body = json.loads(req.content)
        assert body["text"]["format"]["name"] == "view_answer"
        item = json.loads(body["input"][0]["content"][0]["text"])
        requests.append(item)
        assert PRIVATE not in str(body)
        answer = ["Monday at 10am, model-only marker", "Tuesday at 11am.", "Wednesday at 4pm."][
            len(requests) - 1
        ]
        return httpx.Response(
            200, stream=AnswerStream({"outcome": "answer", "text": answer}, clear=None)
        )

    task = Task(spec, pool.changed, create_provider(cfg, transport=httpx.MockTransport(respond)))
    task.backend = page
    pool.submit(task)
    await until(task, State.WAITING_FOR_USER)
    assert task.awaiting_instruction

    def ask(text, ready_at=None):
        service.task_control("followup", Followup(id=task.id, goal=text, ready_at=ready_at))

    return task, page, requests, ask


async def test_review_cannot_authorize_a_newer_ready_turn(pool, tmp_path):
    t, page, requests, ask = await begin(pool, tmp_path)
    initial = t.updated_at
    ask(SECOND, initial)
    with pytest.raises(Fault, match="workspace changed"):
        ask("Click the first button", initial)
    await until(t, State.WAITING_FOR_USER)
    assert t.awaiting_instruction and t.updated_at != initial
    with pytest.raises(Fault, match="workspace changed"):
        ask("What about Wednesday?", initial)
    assert len(requests) == 2 and t.goal == SECOND and not page.dispatched
    ask("What about Wednesday?", t.updated_at)
    await until(t, State.WAITING_FOR_USER)
    assert t.awaiting_instruction and len(requests) == 3


@pytest.mark.parametrize(
    "question",
    [
        "Who wrote it?",
        "When does their office open?",
        "What is its status?",
        "How about Friday?",
        "Are they closed on Sunday?",
        "What else?",
    ],
)
async def test_subject_survives_a_direct_pronoun_question_only(pool, tmp_path, question):
    t, page, requests, ask = await begin(pool, tmp_path)
    ask(question, t.updated_at)
    await until(t, State.WAITING_FOR_USER)
    assert t.awaiting_instruction and FIRST in requests[-1]["history"][0]
    assert not page.dispatched and t.stats["local_answer_reads"] == 2


async def test_two_dependent_questions_preserve_only_the_subject_and_require_new_reads(
    pool, tmp_path
):
    t, page, requests, ask = await begin(pool, tmp_path)
    first_reads = page.seen
    assert requests[0]["history"] == []
    for goal in [SECOND, "And on Wednesday?"]:
        ask(goal)
        await until(t, State.WAITING_FOR_USER)
        assert t.awaiting_instruction
        sent = requests[-1]
        assert sent["goal"] == goal
        assert sent["observation"]["available_actions"] == ["ask_user", "finish", "read"]
        assert len(sent["history"]) == 1 and FIRST in sent["history"][0]
        assert "model-only marker" not in str(sent)
        assert "Tuesday at 11am." not in str(sent["history"])
        assert t.snapshot()["previous_question"] == FIRST
    assert page.seen > first_reads and not page.dispatched
    assert len({r["observation"]["observation_id"] for r in requests}) == 3
    assert t.stats["local_answer_reads"] == 3
    rows = await pool.runner.db.rows("SELECT * FROM journal")
    assert len(rows) == 6 and FIRST not in str(rows)
    assert pool.finish_workspace(t)
    assert not t.prior_question and not t.ready_topic


async def test_foreign_document_clears_subject_before_external_call(pool, tmp_path):
    t, page, requests, ask = await begin(pool, tmp_path)
    page.generation += 1
    ask(SECOND)
    await until(t, State.PAUSED)
    assert not t.ready_topic and not t.prior_question and t.needs_instruction
    assert len(requests) == 1 and not page.dispatched


@pytest.mark.parametrize(
    "first,second",
    [
        (FIRST, "List the rooms in this building."),
        ("Tell me the schedule for staff@example.org.", SECOND),
        ("Tell me about " + "the venue " * 45, SECOND),
    ],
)
async def test_no_carry_for_unrelated_sensitive_or_oversized_questions(
    pool, tmp_path, first, second
):
    t, page, requests, ask = await begin(pool, tmp_path, first)
    ask(second)
    await until(t, State.WAITING_FOR_USER)
    assert len(requests) == 2 and requests[-1]["history"] == []
    assert not t.prior_question and not page.dispatched


async def test_permission_changes_and_stop_clear_context(pool, tmp_path):
    t, page, requests, ask = await begin(pool, tmp_path)
    assert t.ready_topic
    t.filter.protect_value("some new protected text", "VALUE")
    ask(SECOND)
    await until(t, State.PAUSED)
    assert len(requests) == 1
    pool.stop()
    await pool.drain()
    assert t.state == State.CANCELLED and not t.ready_topic and not t.prior_question


@pytest.mark.parametrize(
    "goal",
    [
        "Tell me what the wait time is",
        "Which of the rooms is the quietest?",
        "Please, tell me the organizer and address.",
        "Why is this warning here?",
        "Could you list the relevant entries?",
        "Is there a cheaper option?",
        "Read that and explain it",
        "Identify the last item",
        "And on Tuesday?",
    ],
)
def test_natural_questions_are_text_only(goal):
    assert view_intent(goal) is ViewIntent.ANSWER


@pytest.mark.parametrize(
    "goal",
    [
        "Tell me the total then buy it",
        "Explain this and click confirm",
        "Open Mail",
        "Scroll down then tell me more",
        "Read this, then send a reply",
        "List projects and delete one",
        "Describe the text and paste it into the form",
        "Give me a summary, then submit it",
    ],
)
def test_commands_are_never_satisfied_by_a_reply(goal):
    assert view_intent(goal) is ViewIntent.PLAN


async def test_json_byte_ceiling_stops_request_before_any_provider_traffic():
    from test_openai_answers import provider, view

    from orbit.providers.gateway import Gateway

    sent = []

    def received(req):
        sent.append(req)
        raise AssertionError

    for kind in ("openai", "ollama"):
        cfg = provider(kind, True, max_request_bytes=512)
        client = Gateway(cfg, httpx.MockTransport(received))
        try:
            with pytest.raises(ProviderError, match="size limit"):
                await client.plan("Tell me about " + "漢" * 220, view(), [])
            assert not sent and client.metrics["llm_calls"] == 0
        finally:
            await client.close()
