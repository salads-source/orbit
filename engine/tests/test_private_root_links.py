"""A bare root printed in a visible public paragraph must stay omitted."""

from __future__ import annotations

import json

import pytest
from test_privacy_pipeline import RECT, item, view

from orbit.contracts import Element, Rect
from orbit.privacy import Policy, PrivacyFilter

ORIGIN = "https://docs.compass.invalid"
ROOT = "https://www.compass.invalid/"
DISTANT = Rect(x=62, y=40, width=20, height=10)


def sample(value: str = ROOT, *, sensitive: bool = False) -> list[Element]:
    return [
        item("paragraph", "Read the Compass language primer"),
        Element(id="url", role="link", text=value, bounds=RECT, sensitive=sensitive),
        item("heading", "Compass tutorial", DISTANT),
    ]


@pytest.mark.parametrize("value", [ROOT, ORIGIN + "/"])
def test_root_keeps_host_without_exporting_the_link(value: str) -> None:
    privacy = PrivacyFilter(Policy(allowed_origins=[ORIGIN]))
    raw = view(sample(value), target="web", source="playwright", origin=ORIGIN)
    for name in ("first", "second"):
        preview = privacy.sanitize(raw, name)
        assert [e["id"] for e in preview["elements"]] == ["heading"]
        assert preview["origin"] == ORIGIN
        assert preview["masked_regions"] == [RECT.model_dump()]
        assert value not in json.dumps(preview)
        assert privacy.redact("What is the Compass language?") == "What is the Compass language?"


@pytest.mark.parametrize(
    "value",
    [
        ROOT + "?pass=bound",
        ROOT + "#details",
        ROOT + "private",
        ROOT + "..",
        ROOT.replace("www", "team"),
        ROOT.replace("www", "user@www"),
        ROOT.replace("https", "http"),
        ROOT.replace("invalid", "invalid:8080"),
        ROOT.replace("www", "wwｗ"),
        ROOT.replace("compass", "compass.secret"),
        "prefix " + ROOT,
    ],
)
def test_unrecognised_urls_still_seed_aliases(value: str) -> None:
    privacy = PrivacyFilter(Policy(allowed_origins=[ORIGIN]))
    raw = view(sample(value), target="web", source="playwright", origin=ORIGIN)
    preview = privacy.sanitize(raw, "other")
    assert not preview["origin"] and not preview["elements"]
    assert privacy.redact("Compass") == "[redacted]"


@pytest.mark.parametrize(
    "scenario",
    [
        "pattern",
        "region",
        "element",
        "image",
        "attached",
        "ungranted",
        "sensitive",
        "other",
        "ocr",
        "remembered",
    ],
)
def test_privacy_grants_and_related_content_remain_protected(scenario: str) -> None:
    policy = Policy(
        allowed_origins=[] if scenario == "ungranted" else [ORIGIN],
        patterns=["private"] if scenario == "pattern" else [],
        masks=[RECT] if scenario == "region" else [],
        hidden_ids=["url"] if scenario == "element" else [],
        share_image=scenario == "image",
    )
    privacy = PrivacyFilter(policy)
    rows = sample(sensitive=scenario == "sensitive")
    if scenario == "other":
        rows.append(item("field", "person@example.invalid", DISTANT))
    raw = view(
        rows,
        target="web",
        source="chrome" if scenario == "attached" else "playwright",
        origin=ORIGIN,
        ocr=[item("ocr", "ocr line")] if scenario == "ocr" else [],
    )
    if scenario == "remembered":
        first = raw.model_copy(update={"elements": [item("old", "Compass", sensitive=True)]})
        privacy.sanitize(first, "first")
    preview = privacy.sanitize(raw, "other")
    assert not preview["origin"] and not preview["elements"]
    assert privacy.redact("Compass") == "[redacted]"
