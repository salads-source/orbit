"""Authorized waits use filtered observations in the original workspace only."""

import asyncio
import base64
import io
from typing import Any

import pytest
import test_automatic_start
import test_browser_extension
from PIL import Image, ImageDraw
from test_browser_extension import SITE, Chrome
from test_loop import submit, until

from orbit.agent.service import Service
from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.configuration.run import Run
from orbit.contracts import Action, Element, RawView, Receipt, Rect
from orbit.ipc.control import Fault
from orbit.observation import visual_wait
from orbit.privacy import Policy, SanitizedObservation
from orbit.providers import MockProvider
from orbit.scheduler.pool import Pool

service = test_automatic_start.service
installed = test_browser_extension.installed


def picture(*, x: int = 55, hidden: bool = False, speck: bool = False) -> str:
    image = Image.new("RGB", (320, 200), "white")
    draw = ImageDraw.Draw(image)
    draw.rectangle((x, 90, x + 30, 120), fill="navy")
    if hidden:
        draw.rectangle((1, 1, 38, 38), fill="red")
    if speck:
        draw.point((122, 112), fill="black")
    encoded = io.BytesIO()
    image.save(encoded, format="PNG")
    return base64.b64encode(encoded.getvalue()).decode()


class Canvas:
    capabilities = frozenset({"read", "wait"})
    target = "native:fixture"
    generation = 1
    fingerprint = "same"
    caption = "Pending"
    complete = True
    samples = 0
    closed = False
    hidden = "SYNTHETIC-CANARY"

    def __init__(self) -> None:
        self.image = picture()
        self.capture_started = asyncio.Event()
        self.release = asyncio.Event()
        self.release.set()

    async def observe(self) -> RawView:
        self.samples += 1
        self.capture_started.set()
        await self.release.wait()
        return RawView(
            source="native",
            target=self.target,
            generation=self.generation,
            fingerprint=self.fingerprint,
            width=320,
            height=200,
            image=self.image,
            ocr_complete=self.complete,
            elements=[
                Element(
                    id="heading",
                    role="heading",
                    text=self.caption,
                    bounds=Rect(x=50, y=10, width=150, height=16),
                ),
                Element(
                    id="private",
                    role="text",
                    text=self.hidden,
                    bounds=Rect(x=0, y=0, width=40, height=40),
                ),
            ],
        )

    async def execute(self, action: Action, generation: int, fingerprint: str) -> Receipt:
        raise AssertionError("Waiting must never dispatch input")

    async def close(self) -> None:
        self.closed = True


class Watch(MockProvider):
    """Capture exactly the filtered model payload. No transport or provider account."""

    def __init__(self) -> None:
        super().__init__()
        self.requests: list[dict[str, Any]] = []

    async def plan(self, goal: str, observation: dict[str, Any], history: list[str]) -> Action:
        assert isinstance(observation, SanitizedObservation)
        self.requests.append(observation.outbound(goal, history)[1])
        return Action(
            action="wait" if len(self.requests) == 1 else "ask_user",
            observation_id=observation["observation_id"],
            expected_result="Inspect the visible result.",
        )


async def sleeping(task: Task, *, samples: int = 0) -> asyncio.TimerHandle:
    async with asyncio.timeout(5):
        while True:
            assert task.state not in {State.PAUSED, State.CANCELLED, State.FAILED}
            if task.event_timer and task.visual_wait and task.visual_wait.samples >= samples:
                return task.event_timer
            await asyncio.sleep(0.005)


def begin(pool: Pool, *, images: bool = True) -> tuple[Task, Canvas, Watch]:
    policy = Policy(share_image=images, hidden_ids=["private"])
    planner = Watch()
    task = Task(
        Run(
            goal="Inspect the transit board", target=Canvas.target, mode="background", policy=policy
        ),
        pool.changed,
        planner,
    )
    canvas = Canvas()
    task.backend = canvas
    pool.submit(task)
    return task, canvas, planner


@pytest.mark.parametrize("appearance", ["motion", "text"])
async def test_a_change_wakes_only_the_waiting_task(pool: Pool, appearance: str) -> None:
    pool.limit = 1
    task, canvas, planner = begin(pool)
    await sleeping(task)
    assert not pool.active
    # The ordinary read reservation is released, even for this same resource.
    async with pool.runner.resources.reserve([task.resource], write=True, wait_seconds=0.1):
        pass
    other = submit(pool, mode="dry_run")
    await until(other, State.COMPLETED)
    assert task.visual_wait and other.steps == 1 and task.steps == 1
    canvas.image = picture(hidden=True, speck=True)
    canvas.hidden = "OTHER-PRIVATE-CANARY"
    canvas.fingerprint = "private_update"
    await sleeping(task, samples=1)
    assert task.visual_wait and len(planner.requests) == 1
    if appearance == "motion":
        canvas.image = picture(x=155, hidden=True)
    else:
        canvas.caption = "Arrived"
    await until(task, State.WAITING_FOR_USER)
    assert not task.event_timer and not task.visual_wait and not pool._watching
    assert len(planner.requests) == task.steps == 2
    assert "CANARY" not in str(planner.requests)
    for request in planner.requests:
        with Image.open(io.BytesIO(base64.b64decode(request["image"]))) as filtered:
            assert filtered.getpixel((20, 20)) == (0, 0, 0)
    assert task.history[-1] == "wait · VERIFIED" and not task.last_verified
    assert task.stats["visual_waits"] == task.stats["visual_wait_changes"] == 1
    assert 2 <= task.stats["visual_wait_samples"] <= 9
    journal = await pool.runner.db.rows("SELECT * FROM journal WHERE task_id=?", task.id)
    assert [entry["recovery"] for entry in journal] == ["DISPATCH", "RESULT"]
    assert "CANARY" not in str(journal) and canvas.image not in str(journal)


async def test_timeout_pauses_without_more_inference_and_can_resume(
    pool: Pool, monkeypatch: pytest.MonkeyPatch
) -> None:
    assert len(visual_wait.DELAYS) == 9 and sum(visual_wait.DELAYS) < visual_wait.WINDOW <= 10
    monkeypatch.setattr(visual_wait, "DELAYS", (0.02, 0.03, 0.04))
    task, canvas, planner = begin(pool)
    await until(task, State.PAUSED)
    assert not task.requires_restart and not task.needs_instruction
    assert task.history[-1] == "wait · INCONCLUSIVE"
    assert len(planner.requests) == 1 and canvas.samples == 5
    assert task.stats["visual_wait_samples"] == 3 and task.stats["visual_wait_timeouts"] == 1
    assert not task.event_timer and not task.visual_wait
    pool.resume(task)
    await until(task, State.WAITING_FOR_USER)
    assert len(planner.requests) == 2


async def test_capture_deadline_bounds_a_stalled_backend(
    pool: Pool, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(visual_wait, "WINDOW", 0.45)
    task, canvas, planner = begin(pool)
    await sleeping(task)
    canvas.release.clear()
    # State changes inside the worker. Pool._done releases the slot on the
    # next loop turn. Both must happen within the same deadline.
    async with asyncio.timeout(2):
        await until(task, State.PAUSED)
        await pool.drain()
    assert canvas.samples == 3 and len(planner.requests) == 1
    assert not task.event_timer and not task.visual_wait and not pool.active
    assert not pool.runner.resources._readers[task.resource]


@pytest.mark.parametrize("operation", ["cancel", "revoke", "stop", "pause", "intervene"])
async def test_interrupt_cancels_the_next_sample(service: Service, operation: str) -> None:
    task, canvas, planner = begin(service.pool)
    timer = await sleeping(task)
    at_stop = canvas.samples
    await service.dispatch(operation, {} if operation == "stop" else {"id": task.id})
    assert timer.cancelled() and not task.event_timer and not task.visual_wait
    await service.pool.drain()
    assert task.state in {State.CANCELLED, State.PAUSED}
    assert not task.buffer.recent and len(planner.requests) == 1
    assert canvas.samples == at_stop


@pytest.mark.parametrize("cause", ["generation", "assignment", "version", "ocr", "planner"])
async def test_no_automatic_replan_on_loss_of_binding(pool: Pool, cause: str) -> None:
    task, canvas, planner = begin(pool)
    await sleeping(task)
    replacement = Watch()
    match cause:
        case "generation":
            canvas.generation += 1
        case "assignment":
            canvas.target = "native:other"
        case "version":
            pool.runner.resources.bump(task.resource)
        case "ocr":
            canvas.complete = False
        case "planner":
            task.planner = replacement
    await until(task, State.PAUSED)
    assert not task.event_timer and not task.visual_wait and not task.buffer.recent
    assert not replacement.requests and len(planner.requests) == 1
    assert task.stats.get("retries") == 0


async def test_policy_change_during_capture_cannot_publish_a_late_view(service: Service) -> None:
    task, canvas, planner = begin(service.pool)
    await sleeping(task)
    canvas.capture_started.clear()
    canvas.release.clear()
    await asyncio.wait_for(canvas.capture_started.wait(), 2)
    await service.dispatch("update_policy", {"id": task.id, "policy": {"share_image": False}})
    canvas.release.set()
    await service.pool.drain()
    assert not task.event_timer and not task.visual_wait and not task.buffer.recent
    assert task.state == State.PAUSED and len(planner.requests) == 1


async def test_followup_retires_the_old_wait(service: Service) -> None:
    task, canvas, planner = begin(service.pool)
    timer = await sleeping(task)
    await service.dispatch("followup", {"id": task.id, "goal": "Inspect the next platform"})
    await until(task, State.WAITING_FOR_USER)
    assert not task.visual_wait and not task.event_timer and timer.cancelled()
    assert len(planner.requests) == 2 and not task.history
    assert canvas.samples == 3


async def test_uncertain_write_cannot_resume_into_local_capture(service: Service) -> None:
    task, _, planner = begin(service.pool)
    await sleeping(task)
    task.uncertain = True
    await until(task, State.PAUSED)
    with pytest.raises(Fault, match="last action"):
        await service.dispatch("resume", {"id": task.id})
    assert not task.event_timer and not task.visual_wait and len(planner.requests) == 1


async def test_text_only_wait_keeps_ordinary_behavior(pool: Pool) -> None:
    task, _, planner = begin(pool, images=False)
    await until(task, State.WAITING_FOR_USER)
    assert len(planner.requests) == 2 and all("image" not in req for req in planner.requests)
    assert "visual_waits" not in task.stats and not task.visual_wait


@pytest.mark.integration
async def test_inactive_tab_motion_wakes_only_the_assigned_session(
    pool: Pool, installed: Chrome
) -> None:
    # The synthetic canvas contains only flat colors. This test substitutes
    # the local OCR completion report, not Chrome's real pixels or binding.
    await installed.page.set_content(
        '<!doctype html><canvas width="350" height="250" style="background:navy"></canvas>'
    )
    binding = await installed.assign()
    other = await installed.window()
    await other.bring_to_front()
    await other.locator("#search").fill("Unrelated")
    target = "chrome:" + binding
    planner = Watch()
    task = Task(
        Run(
            goal="Inspect the diagram",
            target=target,
            mode="background",
            policy=Policy(share_image=True, allowed_origins=[SITE], allowed_targets=[target]),
        ),
        pool.changed,
        planner,
    )
    task.backend = installed.hub.bind(target, task.id, capture_image=True)

    async def no_letters(tid: str, raw: RawView) -> RawView:
        assert tid == task.id and raw.target == target and raw.image
        return raw.model_copy(update={"ocr_complete": True})

    pool.runner.ocr = no_letters
    pool.submit(task)
    try:
        await sleeping(task)
        await other.locator("#search").fill("Other window")
        await sleeping(task, samples=1)
        assert len(planner.requests) == 1
        await installed.page.evaluate("""() => {
            const brush = document.querySelector('canvas').getContext('2d');
            brush.fillStyle = 'orange';
            brush.fillRect(50, 70, 120, 100);
        }""")
        await until(task, State.WAITING_FOR_USER)
        before, after = planner.requests
        assert before["elements"] == after["elements"] and before["image"] != after["image"]
        assert before["generation"] == after["generation"]
        assert await other.locator("#search").input_value() == "Other window"
        assert await other.evaluate("document.visibilityState") == "visible"
        assert not task.event_timer and task.stats["visual_wait_changes"] == 1
    finally:
        pool.halt(task, cancel=True)
        await pool.drain()
