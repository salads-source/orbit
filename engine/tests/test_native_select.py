"""A native row is itself selected. A browser dropdown supplies its own option list."""

import pytest

from orbit.configuration.run import Run
from orbit.contracts import Action, Element, RawView, Rect, Target
from orbit.execution.permission import Denied, PermissionEvaluator, describe
from orbit.privacy import Policy, PrivacyFilter, SanitizedObservation

APP = "native:org.orbit.fixture"
SELECT = frozenset({"select"})
VISIBLE = Rect(x=2, y=8, width=72, height=20)


def select(value="Blue"):
    return Action(
        action="select",
        target=Target(type="element", id="chosen"),
        value=value,
        observation_id="obs",
        expected_result="The item is selected.",
    )


def view(text="Blue", *, role="AXRow", bounds=VISIBLE, sensitive=False, extra=()):
    source = RawView(
        target=APP,
        source="accessibility",
        generation=1,
        fingerprint="fixture",
        width=180,
        height=75,
        elements=[
            Element(id="chosen", role=role, text=text, bounds=bounds, sensitive=sensitive),
            *extra,
        ],
    )
    filtered = PrivacyFilter(Policy()).sanitize(source, "obs")
    filtered["available_actions"] = ["select"]
    return filtered


@pytest.mark.parametrize("role", ["AXRow", "AXCell"])
def test_select_matches_unique_exact_item_before_review_and_on_revalidation(role):
    gate = PermissionEvaluator(Run(goal="Select Blue", target=APP, mode="background"))
    current = view(role=role)
    gate.validate(select(), current, SELECT)
    assert gate.review(select())
    assert describe(select(), current, APP) == f"Select “Blue” → {APP} · {role} “Blue” (chosen)"
    for value in ["Red", "blue", "Blu", "Blue ", ""]:
        with pytest.raises(Denied):
            gate.validate(select(value), current, SELECT)
    other = Element(id="other", role="AXCell", text="Blue", bounds=VISIBLE)
    for changed in [view("Red"), view("Red", extra=[other]), view(extra=[other])]:
        with pytest.raises(Denied):
            gate.validate(select(), changed, SELECT)


@pytest.mark.parametrize(
    "updates",
    [
        {"role": "AXButton"},
        {"role": "combobox"},
        {"sensitive": True},
        {"bounds": None},
        {"bounds": Rect(x=10, y=8, width=0, height=20)},
        {"bounds": Rect(x=10, y=80, width=40, height=20)},
        {"text": " "},
        {"text": "Blue\nRed"},
        {"text": "a" * 161},
    ],
)
def test_unreviewable_item_is_denied(updates):
    gate = PermissionEvaluator(Run(goal="Select Blue", target=APP, mode="companion"))
    with pytest.raises(Denied):
        gate.validate(select(updates.get("text", "Blue")), view(**updates), SELECT)


@pytest.mark.parametrize("target,mode", [("web", "autonomous"), ("chrome:fixture", "background")])
def test_web_options_can_differ_from_dropdown_label(target, mode):
    origin = "https://fixture.invalid"
    gate = PermissionEvaluator(
        Run(goal="Select Blue", target=target, mode=mode, url=origin if target == "web" else "")
    )
    observed = {
        "observation_id": "obs",
        "origin": origin,
        "elements": [{"id": "chosen", "role": "combobox", "text": "Colour"}],
    }
    gate.validate(select(), observed, SELECT)
    assert gate.review(select())


def test_filtered_point_requires_an_explicit_boolean_grant():
    policy = Policy(share_image=True)
    gate = PermissionEvaluator(
        Run(goal="Click here", target=APP, mode="companion", policy=policy, allow_visual_input=True)
    )
    click = Action(
        action="click",
        target=Target(type="point", x=12, y=16),
        observation_id="obs",
        expected_result="The control responds.",
    )
    available = frozenset({"click"})
    pixels = {
        "image": "synthetic",
        "width": 100,
        "height": 90,
        "observation_id": "obs",
        "available_actions": ["click"],
    }
    owner = PrivacyFilter(policy)
    invalid_grants: list[dict[str, object]] = [
        {},
        {"allow_points": False},
        {"allow_points": 1},
        {"allow_points": "true"},
    ]
    for grant in invalid_grants:
        with pytest.raises(Denied):
            gate.validate(click, SanitizedObservation(pixels | grant, owner), available)
    gate.validate(click, SanitizedObservation(pixels | {"allow_points": True}, owner), available)
    gate.validate(click, pixels, available)
