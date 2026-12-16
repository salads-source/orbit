"""Deterministic offline provider. This module does not open a network client."""

from __future__ import annotations

import re
from typing import Any, get_args

from orbit.contracts import Action, Target, Verb

from .base import Capabilities, Decision, ProviderError, empty_metrics

_SEARCH = re.compile(r"(?:please\s+)?search(?:\s+for)?\s+(.{1,128})", re.IGNORECASE)
_DEMO = re.compile(
    r"(?:please\s+)?(?:(?:run|start)\s+(?:the\s+)?)?(?:offline\s+)?(?:search\s+)?demo",
    re.IGNORECASE,
)
_READ = re.compile(r"(?:read|show|describe|extract)\b", re.IGNORECASE)
_TYPE = re.compile(r"""type\s+["']?(.{1,512}?)["']?\s+(?:in|into)\s+(.+)""", re.IGNORECASE)
_CLICK = re.compile(r"(click|highlight)\s+(.+)", re.IGNORECASE)
# The engine adds a separate, prefixed context item for any untrusted text.
_VERIFIED: dict[str, str] = {f"{verb} · VERIFIED": verb for verb in get_args(Verb)}


class MockProvider:
    """A small fixture script plus exact commands, never a simulated AI answer."""

    capabilities = Capabilities(vision=False, streaming=False, structured=True, local=True)

    def __init__(self) -> None:
        self.metrics = empty_metrics()
        self._closed = False

    async def close(self) -> None:
        self._closed = True

    async def decide(self, goal: str, observation: dict[str, Any], history: list[str]) -> Decision:
        if self._closed:
            raise ProviderError("The mock provider is closed", "closed")
        read = _READ.match(goal.strip()) is not None
        return Decision(
            intent="read" if read else "unclear",
            likely_complete=bool(history and history[-1] in _VERIFIED),
            possibly_stale=False,
            risk="low" if read else "unknown",
        )

    async def plan(self, goal: str, observation: dict[str, Any], history: list[str]) -> Action:
        if self._closed:
            raise ProviderError("The mock provider is closed", "closed")
        elements = {e["id"]: e for e in observation.get("elements", [])}
        goal = goal.strip().removesuffix(".")
        previous = [_VERIFIED[record] for record in history if record in _VERIFIED]

        def emit(
            verb: Verb, expected: str, element: str | None = None, value: str | None = None
        ) -> Action:
            return Action(
                action=verb,
                observation_id=observation["observation_id"],
                target=Target(type="element", id=element) if element else None,
                value=value,
                expected_result=expected,
            )

        def finish() -> Action:
            return emit("finish", "The requested step has been verified.")

        def clarify() -> Action:
            return emit("ask_user", "Specify one visible element or run the offline search demo.")

        if _READ.match(goal):
            if previous and previous[-1] in {"read", "extract"}:
                return finish()
            return emit("read", "Read the authorised view.")
        click = _CLICK.fullmatch(goal)
        typing = _TYPE.fullmatch(goal)
        if click or typing:
            if previous:
                command = click[1].casefold() if click else "type"
                return finish() if previous[-1] == command else clarify()
            match = click or typing
            assert match is not None
            name = match[2].strip().strip("\"'").casefold()
            matches = [
                item
                for item in elements.values()
                if name in {item["id"].casefold(), item["text"].casefold()}
                and (
                    not typing
                    or item["role"].casefold()
                    in {"textbox", "searchbox", "axtextfield", "axtextarea", "input", "textarea"}
                )
            ]
            if click and click[1].casefold() == "click":
                buttons = [e for e in matches if e["role"].casefold() in {"button", "axbutton"}]
                matches = buttons or matches
            if len(matches) != 1:
                return clarify()
            identifier = matches[0]["id"]
            if typing:
                return emit("type", "The field contains the requested text.", identifier, typing[1])
            if click and click[1].casefold() == "highlight":
                return emit("highlight", "Mark this visible element.", identifier)
            return emit("click", "The selected control responds.", identifier)
        # Never run this script against a lookalike page or a masked control.
        if observation.get("origin") != "https://demo.orbit.invalid":
            return clarify()
        if not {"search", "submit", "results"} <= elements.keys():
            return clarify()
        search = _SEARCH.fullmatch(goal)
        if _DEMO.fullmatch(goal):
            term = "Orbit"
        elif search:
            term = search[1].strip("\"' ")
        else:
            return clarify()
        if not term or term.casefold() == "for" or "[" in term or "<" in term:
            return clarify()
        if not previous:
            return emit("type", "The search field shows the query.", "search", term)
        if previous[-1] == "type" and elements["search"]["text"] == f"Search: {term}":
            return emit("click", "The offline fixture shows matching results.", "submit")
        if elements["results"]["text"] == f"Results for {term}":
            if previous[-1] == "click":
                return emit("read", "Read the matching result.", "results")
            if previous[-1] == "read":
                return finish()
        return clarify()
