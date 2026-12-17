"""Any table sent to inference is recoverable from the filtered preview alone."""

import json

import pytest
from test_provider_gateway import provider

from orbit.contracts import Action, Element, RawView, Rect
from orbit.privacy import Policy, PrivacyBlocked, PrivacyFilter
from orbit.providers.requests import encode


def grid():
    return RawView(
        source="playwright",
        origin="https://tables.invalid",
        target="web",
        width=600,
        height=500,
        generation=1,
        fingerprint="initial",
        elements=[
            Element(
                id=f"k{r}{c}",
                role="columnheader" if not r else ("cell" if c else "rowheader"),
                text=text,
                bounds=Rect(x=c * 50, y=r * 30, width=51, height=31),
            )
            for r, labels in enumerate([["Unit", "Quantity"], ["Mica", "99"], ["Glass", "47"]])
            for c, text in enumerate(labels)
        ],
    )


def test_geometry_preserves_filtered_element_identity_and_integrity():
    raw = grid()
    raw.elements.reverse()
    view = PrivacyFilter(Policy()).sanitize(raw, "fresh")
    assert view["visible_table_positions"] == [[6, 5], [4, 3], [2, 1]]
    view["available_actions"] = ["click", "type", "read", "finish", "ask_user"]
    request = encode(provider("openai", True), Action, "Choose the largest lot", view, [])
    assert "visible_table_positions" in request.body["instructions"]
    assert "visible_table_positions" in json.dumps(request.body["input"])
    view["visible_table_positions"][0][0] = 1
    with pytest.raises(PrivacyBlocked):
        view.outbound("Choose the largest lot", [])


@pytest.mark.parametrize(
    "case", ["missing", "overlap", "hidden", "extra", "native", "misaligned", "header", "private"]
)
def test_ambiguous_or_incomplete_table_has_no_hint(case):
    raw = grid().model_dump()
    items = raw["elements"]
    policy = Policy()
    if case == "missing":
        items.pop()
    elif case == "overlap":
        items[-1]["bounds"]["x"] = 45
    elif case == "hidden":
        policy = Policy(hidden_ids=["k21"])
    elif case == "extra":
        items[-1]["role"] = "columnheader"
    elif case == "native":
        raw["source"] = "native"
    elif case == "misaligned":
        items[-1]["bounds"]["y"] = 99
    elif case == "header":
        items[1]["text"] = items[0]["text"]
    elif case == "private":
        items[2]["sensitive"] = True
    view = PrivacyFilter(policy).sanitize(RawView.model_validate(raw), "fresh")
    assert "visible_table_positions" not in view
    if case == "private":
        assert "Mica" not in str(view)
