"""Only synthetic display rows and a flat test image. No system display is accessed."""

from __future__ import annotations

import base64
import io
import json

import pytest
from PIL import Image

from orbit.contracts import Element, RawView, Rect
from orbit.privacy import Classified, FlowPolicy, Policy, PrivacyBlocked, PrivacyFilter

PRIVATE = "AlphaSyntheticCanary"
PERSONAL = "fixture@example.invalid"
FINANCIAL = "USD 123.45"


def display(target: str = "display:all") -> RawView:
    data = io.BytesIO()
    Image.new("RGB", (320, 160), (53, 133, 241)).save(data, "PNG")
    labels = [PRIVATE, PERSONAL, FINANCIAL, "Continue"]
    ocr = [
        Element(
            role="ocr",
            id=f"ocr_{i}",
            text=text,
            bounds=Rect(x=2.5, y=4.5 + i * 18, width=100, height=10),
        )
        for i, text in enumerate(labels)
    ]
    rows = [line.model_copy(update={"id": f"volatile_{i}"}) for i, line in enumerate(ocr)]
    return RawView(
        target=target,
        source="display",
        width=160,
        height=80,
        scale=2,
        generation=1,
        fingerprint="local",
        image=base64.b64encode(data.getvalue()).decode(),
        ocr_complete=True,
        ocr=ocr,
        elements=rows,
    )


@pytest.mark.parametrize("target", ["display:all", "display:42"])
def test_display_matching_semantics_and_ocr_hide_the_same_rows(target: str) -> None:
    fixture = display(target)
    box = Rect(x=6, y=6, width=2, height=2)
    gate = PrivacyFilter(
        Policy(allowed_targets=[target], allowed_sources=["display"], masks=[box], share_image=True)
    )
    safe = gate.sanitize(fixture, "one")
    assert safe["labels"] == ["PUBLIC"]
    assert safe["source"] == "display" and safe["origin"] == ""
    assert [(e["id"], e["text"]) for e in safe["elements"]] == [("volatile_3", "Continue")]
    assert len(safe["masked_regions"]) == 4  # Three unique lines plus the manual patch.
    png = Image.open(io.BytesIO(base64.b64decode(safe["image"])))
    for i in range(3):
        assert png.getpixel((100, 14 + i * 36)) == (0, 0, 0)
    assert png.getpixel((100, 122)) == (53, 133, 241)
    goal, outbound, context = safe.outbound("Read " + PRIVATE, [PRIVATE, FINANCIAL, PERSONAL])
    full = json.dumps([goal, outbound, context])
    for marker in (PRIVATE, FINANCIAL, PERSONAL):
        assert marker not in full
    FlowPolicy().check_local(Classified("", frozenset(safe["labels"])))
    # Rechecking a matching frame must not increase exposure or compound masks.
    assert gate.sanitize(fixture, "one") == safe
    with pytest.raises(PrivacyBlocked):
        gate.sanitize(display("display:999"), "two")


@pytest.mark.parametrize("images", [False, True])
def test_local_display_labels_survive_disabled_detectors(images: bool) -> None:
    safe = PrivacyFilter(Policy(share_image=images, categories=[])).sanitize(display(), "one")
    assert ("image" in safe) is images
    assert set(safe["labels"]) == {"PUBLIC", "PERSONAL", "FINANCIAL"}
    observation = Classified("", frozenset(safe["labels"]))
    for limited in (FlowPolicy(), FlowPolicy(["PERSONAL"]), FlowPolicy(["FINANCIAL"])):
        with pytest.raises(PrivacyBlocked):
            limited.check_local(observation)
    local = FlowPolicy(["FINANCIAL", "PERSONAL"])
    local.check_local(observation)
    with pytest.raises(PrivacyBlocked):
        local.check_external(observation)
    FlowPolicy(["FINANCIAL", "PERSONAL"], ["FINANCIAL", "PERSONAL"]).check_external(observation)


@pytest.mark.parametrize("source", ["display", "native"])
def test_never_treat_a_volatile_display_row_as_persistent(source: str) -> None:
    current = display().model_copy(update={"source": source})
    with pytest.raises(PrivacyBlocked):
        PrivacyFilter(Policy(hidden_ids=["volatile_0"])).sanitize(current, "first")


def test_credentials_and_local_context_cannot_override_agent_grants() -> None:
    policy = FlowPolicy()
    for goal in ("Confidential notice", PERSONAL, FINANCIAL):
        with pytest.raises(PrivacyBlocked):
            policy.check_local(policy.derive(goal))
    with pytest.raises(PrivacyBlocked):
        FlowPolicy(["CREDENTIAL"]).check_local(Classified("api_key=synthetic"))


def test_agent_grants_mask_rows_even_when_detection_categories_are_disabled() -> None:
    policy = Policy(categories=[], share_image=True)
    fixture = display()
    public = PrivacyFilter(policy, allowed_labels=["PUBLIC"])
    for active in (public, public.reconfigure(policy)):
        safe = active.sanitize(fixture, "one")
        assert safe["labels"] == ["PUBLIC"]
        assert [e["text"] for e in safe["elements"]] == [PRIVATE, "Continue"]
        assert len(safe["masked_regions"]) == 2
        with Image.open(io.BytesIO(base64.b64decode(safe["image"]))) as png:
            assert png.getpixel((100, 50)) == png.getpixel((100, 86)) == (0, 0, 0)
            assert png.getpixel((100, 14)) == png.getpixel((100, 122)) == (53, 133, 241)
    allowed = PrivacyFilter(policy, allowed_labels=["PERSONAL"]).sanitize(fixture, "one")
    assert allowed["labels"] == ["PERSONAL", "PUBLIC"]
    assert [e["text"] for e in allowed["elements"]] == [PRIVATE, PERSONAL, "Continue"]


def test_unlocated_denied_row_withholds_image_but_keeps_authorised_semantic_text() -> None:
    original = display()
    missing = Element(id="unlocated", role="label", text="Confidential document")
    fixture = original.model_copy(update={"elements": [original.elements[3], missing], "ocr": []})
    protected = PrivacyFilter(Policy(share_image=True), allowed_labels=["PUBLIC"])
    safe = protected.sanitize(fixture, "first")
    assert "image" not in safe
    assert [e["text"] for e in safe["elements"]] == ["Continue"]


def test_neutral_password_label_does_not_block_public_controls() -> None:
    original = display()
    phrases = ["Password", "RESTRICTED-CANARY-73", "Continue"]
    rows = [
        row.model_copy(update={"text": text})
        for row, text in zip(original.elements[:3], phrases, strict=True)
    ]
    fixture = original.model_copy(update={"elements": rows, "ocr": rows})
    safe = PrivacyFilter(Policy(share_image=True), allowed_labels=["PUBLIC"]).sanitize(
        fixture, "first"
    )
    assert [e["text"] for e in safe["elements"]] == ["Continue"]
    assert safe["labels"] == ["PUBLIC"] and len(safe["masked_regions"]) == 2
