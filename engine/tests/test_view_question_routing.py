"""A writable workspace can answer a question without asking for a browser step."""

import json
from collections.abc import AsyncIterator
from typing import Any

import httpx
import pytest
from test_loop import until
from test_provider_runtime import synthetic_config

from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.configuration.run import Run
from orbit.contracts import Action, Element, RawView, Receipt
from orbit.privacy import Policy
from orbit.providers import create_provider
from orbit.scheduler.pool import Pool

QUESTION = "tell me the title and author of the book."
TITLE = "Lanterns in the Fog"
AUTHOR = "Rowan Finch"
ANSWER = f"{TITLE}, by {AUTHOR}."
ORIGIN = "https://shelf.invalid"
PRIVATE = "UNSHARED-CANARY"


class SyntheticPage:
    capabilities = frozenset({"click", "type", "scroll", "read"})

    def __init__(self, heading: str = TITLE, detail: str = AUTHOR) -> None:
        self.rows = [
            Element(id="heading", role="heading", text=heading),
            Element(id="credit", role="text", text=detail),
            Element(id="details", role="button", text="Details"),
            Element(id="private", role="textbox", text=PRIVATE, sensitive=True),
        ]
        self.seen = 0
        self.dispatched: list[str] = []

    async def observe(self) -> RawView:
        self.seen += 1
        return RawView(
            target="web",
            source="playwright",
            origin=ORIGIN,
            generation=1,
            fingerprint="first" if self.rows else "blank",
            width=960,
            height=640,
            elements=list(self.rows),
        )

    async def execute(self, action: Action, generation: int, fingerprint: str) -> Receipt:
        self.dispatched.append(action.action)
        return Receipt(verified="FAILED", detail="Unexpected browser input")

    async def close(self) -> None:
        pass


class AnswerStream(httpx.AsyncByteStream):
    def __init__(self, reply: dict[str, Any], *, clear: SyntheticPage | None) -> None:
        self.text = json.dumps(reply)
        self.clear = clear

    async def __aiter__(self) -> AsyncIterator[bytes]:
        for delta in (self.text[:12], self.text[12:]):
            event = {"type": "response.output_text.delta", "delta": delta}
            yield f"data: {json.dumps(event)}\n\n".encode()
        if self.clear:
            self.clear.rows.clear()
        yield f"data: {json.dumps({'type': 'response.completed', 'response': self.body()})}\n\n".encode()
        yield b"data: [DONE]\n\n"

    def body(self) -> dict[str, Any]:
        message = {
            "type": "message",
            "role": "assistant",
            "status": "completed",
            "content": [{"type": "output_text", "text": self.text}],
        }
        return {
            "status": "completed",
            "output": [message],
            "usage": {"input_tokens": 31, "output_tokens": 18},
        }


def submit(
    pool: Pool,
    page: SyntheticPage,
    goal: str,
    answer: str | None = ANSWER,
    *,
    invalidate: bool = False,
) -> tuple[Task, list[dict[str, Any]]]:
    cfg = synthetic_config().model_copy(update={"vision": False, "stream": True})
    requests: list[dict[str, Any]] = []

    def respond(request: httpx.Request) -> httpx.Response:
        body = json.loads(request.content)
        requests.append(body)
        assert request.url.path == "/v1/responses" and PRIVATE not in str(body)
        reply: dict[str, Any]
        if answer is not None:
            # Always reply with prose for a question, even if routing is broken.
            reply = {"outcome": "answer", "text": answer}
        else:
            view = json.loads(body["input"][0]["content"][0]["text"])["observation"]
            reply = {
                "action": "click",
                "observation_id": view["observation_id"],
                "target": {"type": "element", "id": "details", "x": None, "y": None},
                "expected_result": "See the additional information",
                "value": None,
            }
            if "landmark" in body["text"]["format"]["schema"]["properties"]:
                reply["landmark"] = None
        stream = AnswerStream(reply, clear=page if invalidate else None)
        if not body.get("stream"):
            return httpx.Response(200, json=stream.body())
        return httpx.Response(200, headers={"content-type": "text/event-stream"}, stream=stream)

    spec = Run(
        goal=goal,
        mode="autonomous",
        target="web",
        url=ORIGIN + "/current",
        provider=cfg,
        policy=Policy(allowed_origins=[ORIGIN]),
        max_retries=0,
    )
    planner = create_provider(cfg, transport=httpx.MockTransport(respond))
    task = Task(spec, pool.changed, planner)
    task.backend = page
    pool.submit(task)
    return task, requests


@pytest.mark.parametrize(
    ("question", "heading", "detail", "answer"),
    [
        (QUESTION, TITLE, AUTHOR, ANSWER),
        (
            "Please tell me the venue and start time for the workshop.",
            "Cedar Hall",
            "Starts at noon",
            "The workshop starts at noon in Cedar Hall.",
        ),
        ("Who wrote this book?", TITLE, AUTHOR, AUTHOR),
        ("Who wrote it? Reply with just the author's full name.", TITLE, AUTHOR, AUTHOR),
        (
            "What language is selected in the documentation language menu? Reply with the language name only.",
            "Reference manual",
            "Language: Norwegian",
            "Norwegian",
        ),
        (
            "What is the selected sort order? Reply with just the word.",
            "List",
            "Alphabetical ▼",
            "Alphabetical",
        ),
        (
            "Is this the workshop venue? Please reply in one sentence.",
            "Cedar Hall",
            "Workshop",
            "Yes, the workshop is in Cedar Hall.",
        ),
    ],
)
async def test_question_gets_one_verified_answer_in_a_writable_browser(
    pool: Pool, question: str, heading: str, detail: str, answer: str
) -> None:
    page = SyntheticPage(heading, detail)
    task, calls = submit(pool, page, question, answer)
    await until(task, State.COMPLETED)
    (request,) = calls
    assert request["stream"] and not request["store"]
    schema = request["text"]["format"]
    assert schema["name"] == "view_answer" and schema["strict"]
    assert set(schema["schema"]["properties"]) == {"outcome", "text"}
    payload = json.loads(request["input"][0]["content"][0]["text"])
    assert payload["goal"] == question and not task.spec.read_only
    view = payload["observation"]
    assert {heading, detail, "Details"} <= {row["text"] for row in view["elements"]}
    assert not {"scroll", "click", "type"}.intersection(view["available_actions"])
    assert answer in task.summary and page.seen >= 2
    assert task.stats["local_answer_reads"] == 1
    assert len(task.history) == 1 and task.history[0].startswith("read · VERIFIED")
    assert task.proposal is None and not page.dispatched
    journal = await pool.runner.db.rows("SELECT * FROM journal")
    assert {entry["category"] for entry in journal} == {"read"}
    assert journal[-1]["verification"] == "VERIFIED" and PRIVATE not in str(journal)


@pytest.mark.parametrize("private_only", [False, True])
async def test_unreadable_question_never_reaches_inference(pool: Pool, private_only: bool) -> None:
    page = SyntheticPage()
    page.rows = page.rows[-1:] if private_only else []
    task, calls = submit(pool, page, QUESTION)
    await until(task, State.WAITING_FOR_USER)
    assert not calls and not task.history and not page.dispatched
    assert "No readable text" in task.summary and ANSWER not in task.summary


async def test_evidence_lost_during_answer_stream_withholds_the_reply(pool: Pool) -> None:
    page = SyntheticPage()
    task, calls = submit(pool, page, QUESTION, invalidate=True)
    await until(task, State.PAUSED)
    assert [body["text"]["format"]["name"] for body in calls] == ["view_answer"]
    assert task.stats["conflicts"] == 1 and page.seen >= 2
    assert ANSWER not in task.summary and not task.history and not page.dispatched


@pytest.mark.parametrize(
    "mixed",
    [
        "Tell me the title and author of the book, then click Details.",
        "Click Details and tell me the location of the workshop.",
        "What is the title? Reply with the title to Freddie.",
        "What is the title? Reply with the title in the email thread.",
        "What is it? Reply with the name and then click Details.",
        "What do you see? Open the panel. Reply with the name only.",
        "Reply with the name only.",
    ],
)
async def test_question_with_a_requested_change_keeps_step_review(pool: Pool, mixed: str) -> None:
    page = SyntheticPage()
    task, calls = submit(pool, page, mixed, answer=None)
    await until(task, State.WAITING_FOR_USER)
    (request,) = calls
    fmt = request["text"]["format"]
    assert fmt["name"] != "view_answer" and "click" in fmt["schema"]["properties"]["action"]["enum"]
    assert task.proposal and task.proposal.action.action == "click"
    assert not page.dispatched and not task.history
