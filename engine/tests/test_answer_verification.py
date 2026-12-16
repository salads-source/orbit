"""A read receipt proves what was visible, never a write or the accuracy of prose."""

import json

import httpx
import pytest
from test_loop import Fixture, until
from test_provider_runtime import synthetic_config

from orbit.agent.service import Service
from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.configuration.run import Run
from orbit.contracts import Action, Target
from orbit.ipc.methods import Followup
from orbit.planner.local import asks_about_view
from orbit.privacy import Policy
from orbit.providers import MockProvider, create_provider

GOAL = "Read this page and summarise it in one sentence. Do not click anything"
ANSWER = "The visible control is labelled Save."
FORECAST = "This forecast must never appear as an answer."


def finish(view, value):
    return Action(
        action="finish",
        observation_id=view["observation_id"],
        value=value,
        expected_result=FORECAST,
    )


class Answer(MockProvider):
    def __init__(self, *answers):
        super().__init__()
        self.answers = iter(answers)
        self.calls = 0

    async def plan(self, goal, observation, history):
        self.calls += 1
        return finish(observation, next(self.answers))


def start(pool, planner, goal=GOAL, mode="background", **options):
    task = Task(
        Run(goal=goal, mode=mode, target="native:fixture", **options), pool.changed, planner
    )
    task.backend = Fixture()
    pool.submit(task)
    return task


@pytest.mark.parametrize(
    "goal",
    [
        GOAL,
        "Please SUMMARIZE this email without clicking.",
        "What is the status of this order?",
        "Read this message. Don’t click the link.",
        "Could you describe this window?",
    ],
)
def test_questions_about_visible_content(goal):
    assert asks_about_view(goal)


@pytest.mark.parametrize(
    "goal",
    [
        "Click Save",
        "Open Safari",
        "Read the page then click Continue.",
        "Summarize this article and email the result.",
        "Describe this, then submit the form.",
    ],
)
def test_changes_need_their_own_evidence(goal):
    assert not asks_about_view(goal)


async def test_openai_stream_verified_with_one_response_and_no_input(pool):
    cfg = synthetic_config().model_copy(update={"vision": False, "stream": True})
    requests = []

    def respond(request):
        assert request.url.path == "/v1/responses"
        body = json.loads(request.content)
        assert body["stream"] and not body["store"]
        assert "only return text" in body["instructions"]
        spec = body["text"]["format"]
        assert spec["name"] == "view_answer" and spec["strict"]
        assert spec["schema"]["additionalProperties"] is False
        assert set(spec["schema"]["required"]) == {"outcome", "text"}
        assert set(spec["schema"]["properties"]) == {"outcome", "text"}
        assert spec["schema"]["properties"]["outcome"]["enum"] == ["answer", "ask_user"]
        payload = json.loads(body["input"][0]["content"][0]["text"])
        assert payload["goal"] == GOAL and not payload["history"]
        view = payload["observation"]
        assert {"read", "finish"} <= set(view["available_actions"])
        assert not {"click", "scroll", "type"}.intersection(view["available_actions"])
        assert "CANARY" not in str(payload)
        requests.append(view)
        encoded = json.dumps({"outcome": "answer", "text": ANSWER + " test@fixture.invalid"})
        response = {
            "status": "completed",
            "output": [
                {
                    "type": "message",
                    "role": "assistant",
                    "content": [{"type": "output_text", "text": encoded}],
                }
            ],
            "usage": {"input_tokens": 28, "output_tokens": 19},
        }
        events: list[dict[str, object]] = [
            {"type": "response.output_text.delta", "delta": encoded[:11]},
            {"type": "response.output_text.delta", "delta": encoded[11:]},
            {"type": "response.completed", "response": response},
        ]
        return httpx.Response(
            200,
            headers={"Content-Type": "text/event-stream"},
            text="".join(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n" for e in events),
        )

    provider = create_provider(cfg, transport=httpx.MockTransport(respond))
    t = start(pool, provider, provider=cfg, max_steps=1, verify_text="Save")
    await until(t, State.COMPLETED)
    snapshot = t.snapshot()
    assert requests == [snapshot["preview"]]
    assert snapshot["metrics"]["combined_model_calls"] == 1
    assert snapshot["metrics"]["combined_tokens"] == 47
    assert snapshot["metrics"]["local_answer_reads"] == 1
    assert t.summary == f"Model response · {ANSWER} [redacted]"
    assert list(t.history) == ["read · VERIFIED · Save"]
    assert not t.backend.writes
    journal = await pool.runner.db.rows("SELECT * FROM journal")
    assert len(journal) == 2 and all(e["category"] == "read" for e in journal)
    assert ANSWER not in str(journal)
    for marker in ("test@fixture.invalid", "CANARY", FORECAST):
        assert marker not in str((snapshot, journal))


async def test_discard_answer_on_new_generation_even_when_text_unchanged(pool):
    class Changed(Answer):
        async def plan(self, goal, observation, history):
            if not self.calls:
                t.backend.generation += 1
            return await super().plan(goal, observation, history)

    planner = Changed("Old response", ANSWER)
    t = start(pool, planner)
    await until(t, State.COMPLETED)
    assert planner.calls == 2 and t.stats["conflicts"] == 1
    assert ANSWER in t.summary and "Old response" not in str(t.snapshot())
    assert len(t.history) == 1 and not t.backend.writes


async def test_revocation_during_second_observation_prevents_answer(pool):
    class Revoke(Fixture):
        captures = 0

        async def observe(self):
            self.captures += 1
            if self.captures == 2:
                t.grant.revoked = True
            return await super().observe()

    t = start(pool, Answer(ANSWER))
    t.backend = Revoke()
    await until(t, State.PAUSED)
    assert t.backend.captures == 2 and not t.backend.writes
    assert ANSWER not in str(t.snapshot()) and not t.history
    assert not await pool.runner.db.rows("SELECT * FROM journal")


async def test_required_text_still_applies_to_verified_read(pool):
    t = start(pool, Answer(ANSWER), verify_text="Private unsatisfied check")
    await until(t, State.WAITING_FOR_USER)
    assert t.rechecking and "expected text is missing" in t.summary
    assert list(t.history) == ["read · VERIFIED · Save"]
    assert ANSWER not in str(t.snapshot()) and "Private unsatisfied check" not in str(t.snapshot())


async def test_direct_finish_is_only_a_preview_in_dry_run(pool):
    t = start(pool, Answer(ANSWER), mode="dry_run")
    await until(t, State.COMPLETED)
    assert t.summary.startswith("Preview only") and ANSWER not in t.summary
    assert not t.history and not t.backend.writes and not t.last_action
    assert not await pool.runner.db.rows("SELECT * FROM journal")


@pytest.mark.parametrize("planner", [Answer(ANSWER), MockProvider()])
async def test_no_read_receipt_or_answer_for_fully_filtered_view(pool, planner):
    t = start(pool, planner, policy=Policy(patterns=["Save"]))
    await until(t, State.WAITING_FOR_USER)
    assert "No readable text" in t.summary and not t.history
    assert not t.backend.writes and ANSWER not in str(t.snapshot())
    assert t.steps == 0
    assert not await pool.runner.db.rows("SELECT * FROM journal")


@pytest.mark.parametrize("missing", [None, "Done.", "test@fixture.invalid"])
async def test_missing_answer_uses_read_once_and_never_forecast(pool, missing):
    planner = Answer(missing, ANSWER)
    t = start(pool, planner)
    await until(t, State.COMPLETED)
    assert planner.calls == 2 and list(t.history) == ["read · VERIFIED · Save"]
    assert t.summary == f"Model response · {ANSWER}" and FORECAST not in str(t.snapshot())


async def test_two_missing_answers_do_not_pass_off_an_excerpt_as_a_summary(pool):
    planner = Answer(None, None)
    t = start(pool, planner)
    await until(t, State.WAITING_FOR_USER)
    assert planner.calls == 2 and "no answer" in t.summary and len(t.history) == 1
    assert FORECAST not in str(t.snapshot())


async def test_model_cannot_turn_a_question_into_a_write(pool):
    class Click(MockProvider):
        async def plan(self, goal, observation, history):
            return Action(
                action="click",
                observation_id=observation["observation_id"],
                target=Target(type="element", id="button"),
                expected_result="Saved",
            )

    t = start(pool, Click(), goal="Summarise the page")
    await until(t, State.PAUSED)
    assert "cannot change" in t.summary
    assert not t.history and not t.proposal and not t.backend.writes


async def test_only_user_followup_can_turn_unsupported_write_claim_into_read(pool, tmp_path):
    service = Service(tmp_path / "test.sock", "", pool.runner.db)
    service.pool = pool
    t = start(pool, Answer("The form was sent.", ANSWER), goal="Read and submit the form")
    await until(t, State.WAITING_FOR_USER)
    assert "unverified" in t.summary and not t.last_action and not t.history
    service.task_control("followup", Followup(id=t.id, goal=GOAL))
    await until(t, State.COMPLETED)
    assert t.summary == f"Model response · {ANSWER}"
    assert not t.backend.writes and list(t.history) == ["read · VERIFIED · Save"]
