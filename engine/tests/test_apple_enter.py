"""Explicit Enter proposals stay scoped to one identified text control."""

import pytest
from test_apple_model import planned
from test_progress import snapshot

from orbit.configuration.run import Run
from orbit.contracts import Action, Element, RawView
from orbit.execution.permission import PermissionEvaluator
from orbit.execution.requirements import RequiredEffects
from orbit.privacy import Policy, PrivacyFilter
from orbit.providers import ProviderError
from orbit.providers.apple import AppleProvider


def view(source="playwright", *, press=True):
    raw = RawView(
        source=source,
        target="web",
        generation=1,
        fingerprint="private",
        origin="https://station.invalid",
        width=720,
        height=480,
        elements=[
            Element(id="field", role="textbox", text="City: Jasper"),
            Element(id="btn", role="button", text="Press Enter"),
        ],
    )
    result = PrivacyFilter(Policy()).sanitize(raw, "obs")
    result["available_actions"] = ["read", "type", "click", "ask_user", "finish"]
    if press:
        result["available_actions"].append("press")
    return result


@pytest.mark.parametrize("source", ["playwright", "chrome"])
@pytest.mark.parametrize(
    "goal",
    [
        "Press Return in City",
        "Could you press Enter on City?",
        "Hit the Enter key in the City field",
        'Type "Jasper" into City, then press Enter.',
    ],
)
async def test_enter_proposal_preserves_the_visible_target_and_exact_approval(source, goal):
    async def local(_id, _target, query):
        assert "press" in query.actions
        return planned(verb="press", element=1, entry="Enter")

    planner = AppleProvider(local, "test", "web")
    page = view(source)
    action = await planner.plan(goal, page, [])
    assert action.value == "Enter" and action.target and action.target.id == "field"
    run = Run(goal=goal, mode="autonomous", target="web", url="https://station.invalid")
    grant = PermissionEvaluator(run)
    grant.validate(action, page, frozenset(page["available_actions"]))
    assert grant.review(action)


@pytest.mark.parametrize(
    "goal",
    [
        "Look for a city",
        "Enter Jasper",
        "Do not press Enter",
        "Press Enter twice",
        "Click the Press Enter button",
        "If ready, press Return",
        "Never press Return in City",
        'Type "press Enter" into City',
        "Please press Enter and then press Enter",
        "Would you press Control-Enter?",
        "Press Enter or click Send",
    ],
)
async def test_an_enter_hint_never_introduces_an_implicit_keypress(goal):
    async def local(_id, _target, query):
        assert "press" not in query.actions
        return planned(verb="press", element=1, entry="Enter")

    planner = AppleProvider(local, "test", "web")
    with pytest.raises(ProviderError, match="invalid choice"):
        await planner.plan(goal, view(), [])


@pytest.mark.parametrize(
    ("field", "key", "prior", "available"),
    [
        (0, "Enter", [], True),
        (2, "Enter", [], True),
        (1, "Escape", [], True),
        (1, "Enter", ["press · VERIFIED"], True),
        (1, "Enter", [], False),
    ],
)
async def test_reject_changed_verb_wrong_target_missing_grant_and_repeat(
    field, key, prior, available
):
    async def local(*args):
        return planned(verb="press", element=field, entry=key)

    planner = AppleProvider(local, "test", "web")
    with pytest.raises(ProviderError, match="invalid choice"):
        await planner.plan("Press Enter in City", view(press=available), prior)


def test_return_and_enter_are_the_same_effect_but_arrows_are_not():
    effects = RequiredEffects()
    page = snapshot("City")
    press = Action(
        action="press", value="ArrowDown", observation_id="obs", expected_result="Changed"
    )
    effects.verified("Press Return", press, page)
    assert effects.missing("Press Return") == "press"
    effects.verified("Press Return", press.model_copy(update={"value": "Enter"}), page)
    assert not effects.missing("Press Return")
