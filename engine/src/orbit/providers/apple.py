"""Apple's on-device model lives in the signed Swift peer, never behind an HTTP server."""

from __future__ import annotations

import asyncio
import re
from collections.abc import Awaitable, Callable
from time import monotonic
from typing import Any, Literal

from pydantic import Field, ValidationError

from orbit.contracts import Action, ControlState, Rect, Strict, Target, TargetLost, Verb
from orbit.privacy import PrivacyBlocked, SanitizedObservation

from .base import Capabilities, Decision, ErrorCode, ProviderError, empty_metrics
from .grounding import Grounding, Landmark

Role = Literal["planner", "decision"]

_ENTER = re.compile(r"\b(?:press|hit) (?:the )?(?:enter|return)(?: key)?\b")
_EXCLUDED = re.compile(
    r"\b(?:not|never|without|avoid|don['’]t|unless|twice|again|repeat|instead|except|"
    r"ignore|optionally|or|if|shift|ctrl|control|alt|cmd|command|meta)\b"
)
_TEXT_FIELDS = {"input", "textbox", "searchbox", "textarea"}


def _requested_enter(instruction: str) -> bool:
    """Narrow local choices. This never authorises a key or a form submission."""
    goal = " ".join(instruction.casefold().split())
    goal = re.sub(
        r"""^((?:(?:can|could|would) you )?(?:please )?(?:type|enter) )"""
        r"""(?:"[^"]+"|“[^”]+”|'[^']+')(?= (?:into|in) )""",
        r"\1value",
        goal,
    )
    if _EXCLUDED.search(goal) or re.search(r"[\"“”\x60']", goal):
        return False
    requests = list(_ENTER.finditer(goal))
    if len(requests) != 1:
        return False
    start = goal[: requests[0].start()].rstrip()
    return not start or bool(
        re.search(r"(?:[,;.]|\b(?:then|and|please|can you|could you|would you))$", start)
    )


# Limit the local language model to the forms of interaction it can describe.
SUPPORTED = frozenset(
    {
        "click",
        "type",
        "press",
        "select",
        "scroll",
        "read",
        "extract",
        "highlight",
        "wait",
        "ask_user",
        "finish",
    }
)


class VisibleControl(ControlState):
    number: int = Field(ge=1, le=128)
    role: str = Field(max_length=128)
    text: str = Field(max_length=16384, repr=False)
    bounds: Rect | None = None


class LocalInput(Strict):
    role: Role
    instruction: str = Field(min_length=1, max_length=4096, repr=False)
    controls: list[VisibleControl] = Field(max_length=128, repr=False)
    history: list[str] = Field(max_length=6, repr=False)
    actions: list[Verb] = Field(max_length=16)
    origin: str = Field(max_length=2048, repr=False)
    source: str = Field(max_length=64)
    landmark: str | None = Field(default=None, min_length=2, max_length=120, repr=False)
    omitted_clicks: list[int] = Field(default_factory=list, max_length=128)
    changed_controls: list[int] = Field(default_factory=list, max_length=128)


class LocalStep(Strict):
    verb: Verb
    element: int = Field(ge=0, le=128)
    entry: str = Field(max_length=4096, repr=False)
    message: str = Field(min_length=1, max_length=1024, repr=False)
    landmark: str | None = Field(default=None, max_length=1024, repr=False)


class LocalReply(Strict):
    step: LocalStep | None = None
    decision: Decision | None = None
    input_tokens: int = Field(ge=1, le=1_000_000)
    output_tokens: int = Field(ge=1, le=1_000_000)
    first_token_ms: float = Field(ge=0, le=60_000)


class LocalInferenceFailure(Strict):
    """One category with no native error text, tool call or arbitrary fields."""

    failure: Literal[
        "context",
        "busy",
        "declined",
        "unsupported",
        "language",
        "incomplete",
        "timeout",
        "unavailable",
    ]

    def as_error(self) -> ProviderError:
        reasons: dict[str, tuple[str, ErrorCode]] = {
            "context": (
                "The visible text exceeds the on-device context. Choose a smaller view.",
                "unavailable",
            ),
            "busy": ("The on-device model is busy. Wait a moment before resuming.", "rate_limit"),
            "declined": (
                "Apple’s on-device model declined this request. Review the task.",
                "unavailable",
            ),
            "unsupported": (
                "The on-device model cannot use this response format.",
                "invalid_response",
            ),
            "language": (
                "The on-device model does not support this language or region.",
                "unavailable",
            ),
            "incomplete": (
                "The on-device model returned an incomplete response. No new action was sent.",
                "invalid_response",
            ),
            "timeout": (
                "The on-device model timed out. Review the target before resuming.",
                "timeout",
            ),
            "unavailable": (
                "The on-device model is unavailable. Check Apple Intelligence settings.",
                "unavailable",
            ),
        }
        return ProviderError(*reasons[self.failure])


LocalChannel = Callable[[str, str, LocalInput], Awaitable[dict[str, Any]]]


def _prepare(
    role: Role,
    observation: SanitizedObservation,
    goal: str,
    history: list[str],
    reference: Landmark | None = None,
    omitted_clicks: tuple[int, ...] = (),
    changed_controls: tuple[int, ...] = (),
) -> tuple[LocalInput, list[str], Grounding | None]:
    instruction, snapshot, recent = observation.outbound(goal, history)
    if "image" in snapshot:
        raise PrivacyBlocked("The on-device model only accepts filtered text.")
    actions = [a for a in snapshot["available_actions"] if a in SUPPORTED]
    if "press" in actions and not (
        role == "planner"
        and snapshot["source"] in {"chrome", "playwright"}
        and _requested_enter(instruction)
        and any(row["role"] in _TEXT_FIELDS for row in snapshot["elements"])
    ):
        actions.remove("press")
    if not any(" · VERIFIED" in item and not item.startswith("wait ·") for item in recent):
        actions = [a for a in actions if a != "finish"]
    controls = [
        VisibleControl(
            number=i,
            role=e["role"],
            text=e["text"],
            enabled=e.get("enabled"),
            selected=e.get("selected"),
            expanded=e.get("expanded"),
            focused=e.get("focused"),
            bounds=e.get("bounds")
            if e["role"] in {"cell", "gridcell", "rowheader", "columnheader"}
            else None,
        )
        for i, e in enumerate(snapshot["elements"], 1)
    ]
    evidence = None
    if role == "planner" and snapshot["source"] in {"chrome", "playwright"} and "scroll" in actions:
        evidence = Grounding.prepare(
            instruction,
            snapshot["origin"],
            snapshot["generation"],
            tuple(c.text for c in controls),
            recent,
            reference,
        )
    request = LocalInput(
        omitted_clicks=[i for i in omitted_clicks if 1 <= i <= len(controls)],
        changed_controls=[i for i in changed_controls if 1 <= i <= len(controls)],
        landmark=evidence.phrase if evidence else None,
        role=role,
        instruction=instruction,
        history=recent[-6:],
        controls=controls,
        actions=actions,
        origin=snapshot["origin"],
        source=snapshot["source"],
    )
    if len(request.model_dump_json(exclude_none=True).encode()) > 36_000:
        raise ProviderError(
            "The local view is too large. Narrow the target or choose another provider.",
            "unavailable",
        )
    return request, [e["id"] for e in snapshot["elements"]], evidence


class AppleProvider:
    capabilities = Capabilities(vision=False, streaming=True, structured=True, local=True)

    def __init__(self, channel: LocalChannel, task_id: str, target: str):
        self._channel, self._task, self._target = channel, task_id, target
        self._closed = False
        self._landmark: Landmark | None = None
        self.metrics = empty_metrics()
        self.metrics["estimated_cost_usd"] = 0.0

    async def close(self) -> None:
        self._closed = True
        self._landmark = None

    async def _generate(
        self,
        role: Role,
        goal: str,
        observation: dict[str, Any],
        history: list[str],
        omitted_clicks: tuple[int, ...] = (),
        changed_controls: tuple[int, ...] = (),
    ) -> Action | Decision:
        if self._closed:
            raise ProviderError("The on-device session is closed.", "closed")
        if not isinstance(observation, SanitizedObservation):
            raise ProviderError("Local inference requires a filtered observation.", "privacy")
        try:
            request, ids, evidence = await asyncio.to_thread(
                _prepare,
                role,
                observation,
                goal,
                history,
                self._landmark,
                omitted_clicks,
                changed_controls,
            )
            if not request.landmark:
                self._landmark = None
            observation.assert_current()
            if self._closed:
                raise ProviderError("The on-device session is closed.", "closed")
            started = monotonic()
            self.metrics["llm_calls"] += 1
            try:
                raw = await self._channel(self._task, self._target, request)
                if isinstance(raw, dict) and "failure" in raw:
                    failure = LocalInferenceFailure.model_validate(raw)
                    observation.assert_current()
                    raise failure.as_error()
                reply = LocalReply.model_validate(raw)
            finally:
                self.metrics["model_ms"] += (monotonic() - started) * 1000
            observation.assert_current()
            self.metrics["input_tokens"] += reply.input_tokens
            self.metrics["output_tokens"] += reply.output_tokens
            self.metrics["model_ttft_ms"] += reply.first_token_ms
            if role == "decision" and reply.decision and not reply.step:
                return reply.decision
            step = reply.step
            if (
                role != "planner"
                or not step
                or reply.decision
                or step.verb not in request.actions
                or step.element > len(ids)
                or (step.verb == "click" and step.element in request.omitted_clicks)
            ):
                raise ValueError("Unexpected output")
            target = Target(type="element", id=ids[step.element - 1]) if step.element else None
            value = None
            if step.verb == "press":
                if (
                    not step.element
                    or step.entry != "Enter"
                    or request.controls[step.element - 1].role not in _TEXT_FIELDS
                    or any(item.startswith("press · VERIFIED") for item in request.history)
                ):
                    raise ValueError("Expected one explicit Enter on a visible browser field")
                value = step.entry
            elif step.verb in {"type", "select", "scroll"}:
                if not step.entry:
                    raise ValueError("Missing value")
                value = step.entry
            elif step.verb in {"finish", "ask_user"}:
                value = step.message
            action = Action(
                action=step.verb,
                target=target,
                value=value,
                expected_result=step.message,
                observation_id=observation["observation_id"],
            )
            self._landmark = evidence.advance(action, step.landmark) if evidence else None
            return action
        except PrivacyBlocked:
            raise ProviderError("The private preview is no longer current.", "privacy") from None
        except (ValidationError, ValueError, KeyError, IndexError):
            raise ProviderError(
                "The local model returned an invalid choice. No action was sent.",
                "invalid_response",
            ) from None
        except (TimeoutError, TargetLost):
            raise ProviderError(
                "Apple’s on-device model could not complete this request. Check availability or use a smaller view.",
                "unavailable",
            ) from None

    async def plan(
        self,
        goal: str,
        observation: dict[str, Any],
        history: list[str],
        *,
        omitted_clicks: tuple[int, ...] = (),
        changed_controls: tuple[int, ...] = (),
    ) -> Action:
        result = await self._generate(
            "planner", goal, observation, history, omitted_clicks, changed_controls
        )
        if not isinstance(result, Action):
            raise ProviderError("Expected a planner response.", "invalid_response")
        return result

    async def decide(self, goal: str, observation: dict[str, Any], history: list[str]) -> Decision:
        result = await self._generate("decision", goal, observation, history)
        if not isinstance(result, Decision):
            raise ProviderError("Expected a decision response.", "invalid_response")
        return result
