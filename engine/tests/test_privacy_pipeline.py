"""Acceptance E/F with synthetic pixels and duplicate semantic channels."""

from __future__ import annotations

import base64
import copy
import io
import json
from pathlib import Path
from typing import Any

import pytest
from PIL import Image, PngImagePlugin
from pydantic import ValidationError

from orbit.contracts import Element, RawView, Rect
from orbit.privacy import Policy, PrivacyBlocked, PrivacyFilter

SAMPLES = json.loads(
    (Path(__file__).resolve().parents[2] / "fixtures/privacy/synthetic.json").read_text()
)
TOKEN = "SYNTHETIC_MARKER"
RECT = Rect(x=10, y=5, width=20, height=10)


def image(size: tuple[int, int] = (200, 120)) -> str:
    buffer = io.BytesIO()
    metadata = PngImagePlugin.PngInfo()
    metadata.add_text("Comment", TOKEN)
    src = Image.new("RGBA", size, (255, 150, 90, 255))
    src.putpixel((0, 0), (100, 100, 100, 0))
    src.save(buffer, "PNG", pnginfo=metadata)
    return base64.b64encode(buffer.getvalue()).decode()


def view(elements: list[Element], **overrides: Any) -> RawView:
    fields = {
        "target": "chrome:fixture",
        "generation": 1,
        "fingerprint": TOKEN,
        "source": "browser",
        "width": 100,
        "height": 60,
        "scale": 2.0,
        "origin": f"https://example.invalid/path?private={TOKEN}#fragment",
        "elements": elements,
    }
    fields.update(overrides)
    return RawView.model_validate(fields)


def item(
    element_id: str = "control", text: str = TOKEN, bounds: Rect | None = RECT, **kw: Any
) -> Element:
    return Element(id=element_id, role="label", text=text, bounds=bounds, **kw)


def pixels(preview: dict[str, Any]) -> Image.Image:
    raw = base64.b64decode(preview["image"])
    assert TOKEN.encode() not in raw
    return Image.open(io.BytesIO(raw))


@pytest.mark.parametrize("case", SAMPLES)
def test_individual_detection_categories(case: dict[str, str]) -> None:
    privacy = PrivacyFilter(Policy.model_validate({"categories": [case["category"]]}))
    assert privacy.redact(case["sample"]) == "[redacted]"


def test_manual_masks_match_the_exact_outbound_preview() -> None:
    privacy = PrivacyFilter(Policy(masks=[RECT], share_image=True))
    raw = view(
        [
            item(),
            item("duplicate", f"Copy of {TOKEN}", Rect(x=35, y=5, width=20, height=10)),
            item("unlocated", "no geometry", None),
            item("safe", "Continue", Rect(x=60, y=40, width=20, height=10)),
        ],
        image=image(),
        ocr_complete=True,
    )
    preview = privacy.sanitize(raw, "obs_1")
    preview["available_actions"] = ["read"]
    assert TOKEN not in json.dumps(preview)
    assert preview["origin"] == "https://example.invalid"
    assert "control" not in {e["id"] for e in preview["elements"]}
    assert "no geometry" not in json.dumps(preview)
    assert "Continue" in json.dumps(preview)
    assert preview["shared_categories"] == ["ui_text", "screen_image"]
    result = pixels(preview)
    assert result.mode == "RGB" and not result.info
    assert result.getpixel((20, 10)) == result.getpixel((59, 29)) == (0, 0, 0)
    assert result.getpixel((19, 10)) == result.getpixel((60, 30)) == (255, 150, 90)
    assert result.getpixel((70, 10)) == (0, 0, 0)
    assert result.getpixel((0, 0)) == (0, 0, 0)
    assert privacy.metrics["privacy_redactions"] > 0
    goal, outgoing, records = preview.outbound("read " + TOKEN, [f"history {TOKEN}"])
    assert outgoing == preview == copy.deepcopy(preview)
    assert TOKEN not in goal + str(records)
    assert privacy.redact(TOKEN) == "[redacted]"
    assert PrivacyFilter(Policy()).redact(TOKEN) == TOKEN


def test_persistent_identity_moves_with_viewport_then_fails_closed() -> None:
    privacy = PrivacyFilter(Policy(hidden_ids=["control"], share_image=True))
    first = privacy.sanitize(view([item()], image=image(), ocr_complete=True), "obs_1")
    moved = Rect(x=54.1, y=13.3, width=15.3, height=7.2)
    second = privacy.sanitize(
        view(
            [item(bounds=moved)], width=120, height=90, image=image((240, 180)), ocr_complete=True
        ),
        "obs_2",
    )
    assert pixels(first).getpixel((20, 10)) == (0, 0, 0)
    assert pixels(second).getpixel((20, 10)) != (0, 0, 0)
    assert pixels(second).getpixel((108, 26)) == (0, 0, 0)
    assert pixels(second).getpixel((138, 40)) == (0, 0, 0)
    assert not second["elements"]
    for missing in (
        [],
        [item(bounds=None)],
        [item(bounds=Rect(x=1, y=1, width=0, height=5))],
        [item().model_copy(update={"role": "button"})],
    ):
        with pytest.raises(PrivacyBlocked):
            privacy.sanitize(view(missing), "obs_3")
    with pytest.raises(PrivacyBlocked):
        second.outbound("continue", [])
    assert privacy.metrics["privacy_blocked"] == 4


def test_ocr_and_semantic_auto_masks() -> None:
    privacy = PrivacyFilter(Policy(share_image=True))
    private = Rect(x=30, y=20, width=10, height=10)
    screen = view(
        [item(text="user@example.invalid")],
        ocr=[item("ocr1", "T1234567A", private)],
        ocr_complete=True,
        image=image(),
    )
    preview = privacy.sanitize(screen, "obs")
    assert "user@example.invalid" not in json.dumps(preview)
    assert "T1234567A" not in json.dumps(preview)
    assert pixels(preview).getpixel((20, 10)) == (0, 0, 0)
    assert pixels(preview).getpixel((61, 41)) == (0, 0, 0)
    assert len(preview["masked_regions"]) == 2


@pytest.mark.parametrize(
    "missing",
    [
        {"ocr_complete": False},
        {"elements": [item(sensitive=True, bounds=None)]},
        {"ocr": [item("ocr1", "user@example.invalid", None)]},
    ],
)
def test_uncertain_geometry_or_ocr_withholds_pixels(missing: dict[str, Any]) -> None:
    privacy = PrivacyFilter(Policy(share_image=True))
    base = view([], ocr_complete=True, image=image())
    result = privacy.sanitize(base.model_copy(update=missing), "obs")
    assert "image" not in result and privacy.metrics["images_withheld"] == 1


def test_malformed_or_misaligned_images_rejected_and_default_is_semantic_only() -> None:
    for encoded in ("garbage", base64.b64encode(b"x").decode(), image((100, 100))):
        raw = view([], image=encoded, ocr_complete=True)
        with pytest.raises(PrivacyBlocked):
            PrivacyFilter(Policy(share_image=True)).sanitize(raw, "obs")
        assert "image" not in PrivacyFilter(Policy()).sanitize(raw, "obs")


def test_password_and_url_controls_never_opt_out() -> None:
    privacy = PrivacyFilter(Policy(categories=[]))
    assert privacy.redact("test@example.invalid") == "test@example.invalid"
    assert privacy.redact("password: secret marker") == "[redacted]"
    assert privacy.redact("https://example.invalid/token?q=42#data") == "[redacted]"
    assert privacy.redact("file:///Users/Fake/Private") == "[redacted]"
    assert privacy.permits_value("navigate", "https://example.invalid/list")
    assert not privacy.permits_value("navigate", "https://example.invalid/list?q=private")
    assert not privacy.permits_value("navigate", "https://test@website.invalid/")
    assert not privacy.permits_value("navigate", "https://website.invalid/token%3Dabc")
    assert not privacy.permits_value("type", "Copy [redacted] here")
    assert privacy.permits_value("type", "Ordinary text")
    assert not privacy.sanitize(view([item(sensitive=True)]), "one")["elements"]


def test_custom_patterns_metadata_and_binding_checks() -> None:
    privacy = PrivacyFilter(Policy(patterns=[TOKEN], allowed_sources=["browser"]))
    safe = privacy.sanitize(view([item(), item(TOKEN, "innocent")]), "obs")
    assert TOKEN not in json.dumps(safe)
    with pytest.raises(PrivacyBlocked):
        privacy.sanitize(view([], target="chrome:another"), "two")
    with pytest.raises(PrivacyBlocked):
        privacy.sanitize(view([], origin="https://other.invalid/"), "two")
    for policy in (
        Policy(allowed_origins=["https://other.invalid"]),
        Policy(allowed_targets=["chrome:other"]),
        Policy(excluded_targets=["chrome:fixture"]),
        Policy(allowed_sources=["native"]),
    ):
        with pytest.raises(PrivacyBlocked):
            PrivacyFilter(policy).sanitize(view([]), "three")
    for pattern in ["[", "x*", "+"]:
        with pytest.raises(ValidationError):
            Policy(patterns=[pattern])
    with pytest.raises(ValidationError):
        Policy(masks=[Rect(x=0, y=0, width=0, height=1)])


def test_unfiltered_mutations_are_never_sent() -> None:
    privacy = PrivacyFilter(Policy())
    obs = privacy.sanitize(view([item(text="Continue")]), "obs")
    obs["elements"][0]["text"] = TOKEN
    with pytest.raises(PrivacyBlocked):
        obs.outbound("continue", [])
    other = privacy.sanitize(view([]), "obs2")
    other["available_actions"] = ["shell"]
    with pytest.raises(PrivacyBlocked):
        other.outbound("continue", [])


def test_ocr_detection_suppresses_an_unrelated_semantic_alias_and_masks_pixels() -> None:
    # A DOM label is not guaranteed to match what Vision saw in that location.
    # Either channel must be able to veto disclosure of the other.
    raw = view(
        [item(text="Equivalent plain label")],
        image=image(),
        ocr_complete=True,
        ocr=[item("ocr", "S1234567R")],
    )
    filtered = PrivacyFilter(Policy(share_image=True)).sanitize(raw, "one")
    assert not filtered["elements"]
    assert "Equivalent" not in json.dumps(filtered)
    assert pixels(filtered).getpixel((21, 11)) == (0, 0, 0)


def test_ocr_labels_follow_user_enabled_categories() -> None:
    raw = view([], image=image(), ocr_complete=True, ocr=[item("ocr", "SGD 100")])
    visible = PrivacyFilter(Policy(share_image=True, categories=[])).sanitize(raw, "one")
    assert "FINANCIAL" in visible["labels"]
    masked = PrivacyFilter(Policy(share_image=True)).sanitize(raw, "two")
    assert "FINANCIAL" not in masked["labels"]
    assert pixels(masked).getpixel((21, 11)) == (0, 0, 0)


def test_data_cannot_be_smuggled_in_a_semantic_role_or_expand_redactions_on_revalidation() -> None:
    raw = view(
        [
            item("first", "button"),
            item("second", "Continue", Rect(x=35, y=5, width=20, height=10)).model_copy(
                update={"role": "button"}
            ),
            item("third", "Safe", Rect(x=65, y=5, width=20, height=10)).model_copy(
                update={"role": TOKEN}
            ),
            item("fourth", "Alias of button", Rect(x=65, y=15, width=20, height=10)),
            item("fifth", "Alias of Heading", Rect(x=65, y=25, width=20, height=10)),
        ]
    )
    privacy = PrivacyFilter(Policy(hidden_ids=["first"]))
    first = privacy.sanitize(raw, "same")
    for _ in range(3):
        assert first == privacy.sanitize(raw, "same")
    assert TOKEN not in json.dumps(first)
    assert [e["id"] for e in first["elements"]] == ["second", "third", "fifth"]
    assert first["elements"][0]["role"] == "button"
    assert first["elements"][1]["role"] == "control"


def test_large_non_sensitive_fields_and_constrained_custom_patterns() -> None:
    text = "a" * 16384
    privacy = PrivacyFilter(Policy())
    assert privacy.redact(text) == text
    assert len(privacy.sanitize(view([item(text=text)]), "obs")["elements"][0]["text"]) == 2048
    malicious = PrivacyFilter(Policy(patterns=[r"(a+)+$"]))
    with pytest.raises(PrivacyBlocked):
        malicious.redact(text + "!")


def test_relative_mask_covers_original_and_resized_positions() -> None:
    policy = Policy(masks=[RECT], mask_width=100, mask_height=60, share_image=True)
    privacy = PrivacyFilter(policy)
    raw = view(
        [item("fixed"), item("scaled", bounds=Rect(x=20, y=10, width=40, height=20))],
        width=200,
        height=120,
        image=image((400, 240)),
        ocr_complete=True,
    )
    result = privacy.sanitize(raw, "larger")
    assert result["masked_regions"] == [{"x": 10, "y": 5, "width": 50, "height": 25}]
    assert not result["elements"]
    bitmap = pixels(result)
    assert bitmap.getpixel((20, 10)) == bitmap.getpixel((119, 59)) == (0, 0, 0)
    smaller = view([], width=50, height=30, image=image((100, 60)), ocr_complete=True)
    reduced = privacy.sanitize(smaller, "smaller")
    assert reduced["masked_regions"] == [{"x": 5, "y": 2.5, "width": 25, "height": 12.5}]
    with pytest.raises(ValidationError):
        Policy(masks=[RECT], mask_width=20)


def test_manual_mask_also_hides_identifiers_embedded_in_other_channels() -> None:
    privacy = PrivacyFilter(Policy(hidden_ids=["masked"]))
    preview = privacy.sanitize(
        view(
            [
                item("masked", TOKEN),
                item("alias", f"summary{TOKEN}today", Rect(x=60, y=40, width=20, height=10)),
            ],
            source=TOKEN,
            origin=f"https://prefix{TOKEN.lower()}.invalid/",
        ),
        "one",
    )
    assert not preview["elements"] and not preview["origin"]
    assert TOKEN.lower() not in json.dumps(preview).lower()
    assert TOKEN not in privacy.redact(f"alias-{TOKEN}-suffix")


def test_long_secrets_have_no_unfiltered_tail_and_invalid_origins_are_not_normalized() -> None:
    privacy = PrivacyFilter(Policy())
    value = "Z" * 4_000 + TOKEN
    for prefix in ["password: ", "Api_Key=", "Authorization: Bearer ", "IBAN: "]:
        assert privacy.redact(prefix + value) == "[redacted]"
    assert not privacy.permits_value("navigate", "https://@example.invalid")
    assert not privacy.permits_value("navigate", "https://example.invalid:0/path")


def test_excessive_manual_and_persistent_mask_budget_fails_closed() -> None:
    explicit = Rect(x=0, y=11, width=1, height=1)
    hidden = [
        item(f"hidden-{i}", str(i), Rect(x=i % 95, y=i // 95, width=1, height=1))
        for i in range(256)
    ]
    privacy = PrivacyFilter(Policy(masks=[explicit], hidden_ids=[e.id for e in hidden]))
    with pytest.raises(PrivacyBlocked):
        privacy.sanitize(view(hidden), "obs")


def test_strengthening_policy_keeps_hidden_role_and_alias_history() -> None:
    original = PrivacyFilter(Policy(hidden_ids=["masked"]))
    original.sanitize(view([item("masked")]), "old")
    updated = original.reconfigure(Policy(hidden_ids=["masked"], patterns=["AnotherMarker"]))
    changed = item("masked", "Unrelated")
    echo = item("copy", "Alias of " + TOKEN, Rect(x=55, y=5, width=30, height=25))
    assert not updated.sanitize(view([changed, echo]), "new")["elements"]
    with pytest.raises(PrivacyBlocked):
        updated.sanitize(view([changed.model_copy(update={"role": "heading"})]), "newer")
