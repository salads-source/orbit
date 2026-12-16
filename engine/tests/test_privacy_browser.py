"""Real isolated Chromium pixels and controls, with a synthetic OCR completion flag.

Tests cross-channel masking and reattachment. Actual OCR is tested by OrbitCapture.
"""

from __future__ import annotations

import base64
import io
import json
import math

import pytest
from PIL import Image

from orbit.browser import PlaywrightBackend
from orbit.contracts import Action, RawView, Rect, Target, Verb
from orbit.privacy import Policy, PrivacyBlocked, PrivacyFilter
from orbit.providers import MockProvider

pytestmark = pytest.mark.integration


async def _act(
    backend: PlaywrightBackend,
    view: RawView,
    verb: Verb,
    *,
    element: str | None = None,
    value: str | None = None,
) -> RawView:
    result = await backend.execute(
        Action(
            action=verb,
            observation_id="local",
            expected_result="Update the fixture",
            target=Target(type="element", id=element) if element else None,
            value=value,
        ),
        view.generation,
        view.fingerprint,
    )
    assert result.verified == "VERIFIED"
    return await backend.observe()


async def test_moving_fixture_mask_rejects_missing_reference_and_hides_equivalent_channels() -> (
    None
):
    desk = PlaywrightBackend("demo", "demo", True, True)
    try:
        first = await _act(desk, await desk.observe(), "scroll", value="down")
        policy = Policy(hidden_ids=["secret"], share_image=True)
        privacy = PrivacyFilter(policy)

        def check(view: RawView) -> Rect:
            element = next(e for e in view.elements if e.id == "secret")
            assert element.bounds is not None and element.text.startswith("RESTRICTED")
            assert view.image
            incomplete = privacy.sanitize(view, "without_ocr")
            assert "image" not in incomplete
            # This isolated, known fixture uses the DOM as its text index.
            # No real-world image leaves the engine absent a successful OCR invocation.
            synthetic = view.model_copy(update={"ocr_complete": True})
            preview = privacy.sanitize(synthetic, "fixture")
            outgoing = preview.outbound("read " + element.text, [element.text])
            for denied in (
                "RESTRICTED-CANARY-73",
                "taylor@example.invalid",
                "S1234567D",
                "4111 1111",
                "DO-NOT-READ-TEST-ONLY",
            ):
                assert denied not in json.dumps(outgoing)
            assert "pw" not in {e["id"] for e in preview["elements"]}
            assert "secret" not in {e["id"] for e in preview["elements"]}
            assert "move" in {e["id"] for e in preview["elements"]}
            with Image.open(io.BytesIO(base64.b64decode(preview["image"]))) as bitmap:
                rect = element.bounds
                sx, sy = bitmap.width / view.width, bitmap.height / view.height
                region = bitmap.crop(
                    (
                        math.floor(rect.x * sx),
                        math.floor(rect.y * sy),
                        math.ceil((rect.x + rect.width) * sx),
                        math.ceil((rect.y + rect.height) * sy),
                    )
                )
                assert region.getbbox() is None
            return element.bounds

        start = check(first)
        moved = await _act(desk, first, "click", element="move")
        assert check(moved) != start
        assert desk._page is not None
        await desk._page.set_viewport_size({"width": 940, "height": 715})
        resized = await desk.observe()
        check(resized)
        erased = await _act(desk, resized, "click", element="remove")
        with pytest.raises(PrivacyBlocked):
            privacy.sanitize(erased, "missing")
    finally:
        await desk.close()


async def test_offline_demo_does_not_act_through_a_hidden_control() -> None:
    desk = PlaywrightBackend("demo", "demo", True)
    try:
        view = await desk.observe()
        privacy = PrivacyFilter(Policy(hidden_ids=["search"]))
        preview = privacy.sanitize(view, "obs")
        assert "search" not in {e["id"] for e in preview["elements"]}
        command = await MockProvider().plan("Search for Orbit", preview, [])
        assert command.action == "ask_user"
    finally:
        await desk.close()
