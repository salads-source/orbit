"""Model-selected text is a hint to verify, never a new instruction or permission."""

import json
from typing import Any

import httpx
import pytest
from test_apple_model import planned
from test_provider_gateway import MARKER, ROUTES, provider, response

from orbit.contracts import Action, Element, RawView, Rect
from orbit.privacy import Policy, PrivacyFilter, SanitizedObservation
from orbit.providers import ProviderError
from orbit.providers.apple import AppleProvider
from orbit.providers.base import Kind
from orbit.providers.gateway import Gateway
from orbit.providers.grounding import Grounding

GOAL = "Find Juniper hall further along this list and report the room"
HISTORY = ["scroll · VERIFIED"]
SCROLL = Action(action="scroll", value="down", observation_id="obs", expected_result="More rows")


def page(text: str, generation: int = 1, *, hidden: str = MARKER) -> SanitizedObservation:
    source = RawView(
        target="chrome:fixture",
        source="chrome",
        generation=generation,
        fingerprint="private",
        origin="https://campus.invalid",
        width=720,
        height=500,
        elements=[
            Element(
                id="main", role="heading", text=text, bounds=Rect(x=0, y=0, width=380, height=35)
            ),
            Element(
                id="hidden",
                role="paragraph",
                text=hidden,
                bounds=Rect(x=0, y=62, width=380, height=35),
            ),
        ],
    )
    view = PrivacyFilter(Policy(hidden_ids=["hidden"])).sanitize(source, "obs")
    view["available_actions"] = ["scroll", "finish", "ask_user", "click", "read"]
    return view


def test_locator_cannot_recover_a_masked_phrase_from_the_original_goal() -> None:
    view = page("Unrelated title", hidden="Juniper hall - " + MARKER)
    filtered, visible, _ = view.outbound(GOAL, [])
    assert "Juniper" not in filtered and MARKER not in str(visible)
    state = Grounding.prepare(filtered, visible["origin"], 1, (), [], None)
    assert state.advance(SCROLL, "Juniper hall") is None


@pytest.mark.parametrize("found", [True, False])
async def test_openai_requires_visible_target_before_answer_and_stops_at_match(found: bool) -> None:
    calls = 0

    def transport(req: httpx.Request) -> httpx.Response:
        nonlocal calls
        body = json.loads(req.content)
        contract = body["text"]["format"]["schema"]
        keys = contract["properties"]
        assert contract["additionalProperties"] is False
        assert set(keys) == set(contract["required"])
        assert "landmark" in keys
        assert MARKER not in req.content.decode()
        assert "Juniper" not in body["instructions"]
        options = keys["action"]["enum"]
        calls += 1
        if calls == 1:
            result = SCROLL.model_dump() | {"landmark": "JUNIPER HALL"}
        else:
            assert ("scroll" in options) == (not found)
            assert ("finish" in options) == found
            # Simulate a provider ignoring the new observation's constraints.
            result = SCROLL.model_dump() | {"landmark": None}
            if not found:
                result.update(action="finish", value="Unverified answer")
        return httpx.Response(200, json=response("openai", json.dumps(result)))

    client = Gateway(provider("openai", False), httpx.MockTransport(transport))
    try:
        first = await client.plan(GOAL, page("Maple Hall"), [])
        assert first == SCROLL and "landmark" not in first.model_dump()
        following = page("Juniper Hall - room 16" if found else "Willow Hall")
        with pytest.raises(ProviderError, match="conflicts with the visible"):
            await client.plan(GOAL, following, HISTORY)
        assert calls == 2
    finally:
        await client.close()


@pytest.mark.parametrize("kind", ROUTES)
async def test_http_adapters_carry_evidence_through_a_read_then_finish(kind: Kind) -> None:
    steps = [
        SCROLL.model_dump() | {"landmark": "Juniper hall"},
        SCROLL.model_dump() | {"action": "read", "value": None, "landmark": None},
        SCROLL.model_dump() | {"action": "finish", "value": "Room 16", "landmark": None},
    ]

    def send(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/api/show":
            return httpx.Response(200, json={"capabilities": ["completion"]})
        assert request.url.path == ROUTES[kind]
        body = request.content.decode()
        assert MARKER not in body and "landmark" in body
        if len(steps) == 2:
            assert "not yet visible" in body
        if len(steps) == 1:
            assert "now visible at element position(s) [1]" in body
        return httpx.Response(200, json=response(kind, json.dumps(steps.pop(0))))

    client = Gateway(provider(kind, False), httpx.MockTransport(send))
    try:
        assert await client.plan(GOAL, page("Area directory"), []) == SCROLL
        read = await client.plan(GOAL, page("Updating rooms"), HISTORY)
        assert read.action == "read"
        answer = await client.plan(
            GOAL, page("Juniper Hall - room 16"), [*HISTORY, "read · VERIFIED"]
        )
        assert answer.action == "finish" and answer.value == "Room 16"
        assert "landmark" not in answer.model_dump()
        assert not steps and client.metrics["llm_calls"] == 3
    finally:
        await client.close()


@pytest.mark.parametrize("landmark", ["NEW MODEL INSTRUCTION", "x", "[redacted]", ""])
def test_only_a_literal_user_span_can_be_retained(landmark: str) -> None:
    view = Grounding.prepare(GOAL, "https://campus.invalid", 1, (), [], None)
    assert view.advance(SCROLL, landmark) is None


@pytest.mark.parametrize("hint", [None, "", "Lake", "for Lake Shore", "Zone"])
def test_recover_a_missing_or_partial_name_only_after_verified_scroll(hint: str | None) -> None:
    goal = "Look down the directory for Lake Shore and tell me its zone"
    site = "https://directory.invalid"
    start = Grounding.prepare(goal, site, 1, ("Directory",), [], None)
    locator = start.advance(SCROLL, hint)
    assert locator
    for different in [
        Grounding.prepare(goal, site, 1, (), [], locator),
        Grounding.prepare(goal, site, 2, (), HISTORY, locator),
        Grounding.prepare(goal, site + "/two", 1, (), HISTORY, locator),
        Grounding.prepare(goal + " now", site, 1, (), HISTORY, locator),
    ]:
        assert different.phrase is None
    later = Grounding.prepare(
        goal, site, 1, ("Lake Shoreline", "lake shore – Zone B", "Lake East"), HISTORY, locator
    )
    assert later.phrase == "Lake Shore"
    assert later.matches(later.phrase) == [2]
    with pytest.raises(ProviderError, match="conflicts"):
        later.advance(SCROLL, None)


@pytest.mark.parametrize(
    "goal",
    [
        "Look past Lake Shore and tell me the next zone",
        "Find Lake Shore and North East",
        "Find Lake Shore or locate North Point",
        'Scroll down until you see "[redacted]"',
        "Scroll down to find the nearest city",
        "Do not look for Lake Shore",
        "Look for Lake Shore after the next divider",
        "Type a letter to Lake Shore",
    ],
)
def test_an_ambiguous_or_unrelated_goal_does_not_supply_an_implicit_hint(goal: str) -> None:
    view = Grounding.prepare(goal, "https://directory.invalid", 1, (), [], None)
    assert view.advance(SCROLL, None) is None


def test_a_quoted_landmark_respects_punctuation_and_alphanumeric_boundaries() -> None:
    goal = 'Scroll to "section 3.1" and check the heading'
    view = Grounding.prepare(goal, "https://directory.invalid", 1, (), [], None)
    hint = view.advance(SCROLL, None)
    assert hint and goal[hint.start : hint.end] == "section 3.1"
    later = Grounding.prepare(
        goal,
        "https://directory.invalid",
        1,
        ("subsection 3.1", "section 3.15", "SECTION 3.1: News", "section 3x1", "section 3.1.5"),
        HISTORY,
        hint,
    )
    assert later.matches("section 3.1") == [3]


def test_keep_model_chosen_phrases_in_scripts_without_word_separators() -> None:
    goal = "查找中央站的车次"
    view = Grounding.prepare(goal, "https://directory.invalid", 1, (), [], None)
    hint = view.advance(SCROLL, "中央站")
    later = Grounding.prepare(
        goal, "https://directory.invalid", 1, ("下一站中央站出发",), HISTORY, hint
    )
    assert later.phrase == "中央站" and later.matches(later.phrase) == [1]
    accented = Grounding.prepare(
        "Find São Tomé", "https://directory.invalid", 1, ("São Toméville", "São Tomé"), [], None
    )
    assert accented.matches("São Tomé") == [2]


@pytest.mark.parametrize("change", ["goal", "generation", "history", "none"])
async def test_apple_landmark_requires_the_same_goal_verified_scroll_and_page(change: str) -> None:
    seen: list[str | None] = []

    async def local(task: str, target: str, query: Any) -> Any:
        seen.append(query.landmark)
        if len(seen) == 1:
            return planned(verb="scroll", element=0, entry="down", landmark="Juniper Hall")
        return planned(verb="read" if change == "history" else "finish", element=0, message="16")

    client = AppleProvider(local, "task", "chrome:fixture")
    await client.plan(GOAL, page("Maple Hall"), [])
    await client.plan(
        GOAL + " next" if change == "goal" else GOAL,
        page("Juniper Hall - 16", 2 if change == "generation" else 1),
        [] if change == "history" else HISTORY,
    )
    assert seen == [None, "Juniper hall" if change == "none" else None]
    await client.close()
