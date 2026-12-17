"""Original, offline direction exercises. These tests never send a browser key."""

import asyncio
from collections.abc import AsyncIterator
from math import cos, sin

import pytest
from playwright.async_api import Page, async_playwright

from orbit.browser.cues import CueTracker, _Glyph, _Sample

_TIMES = (0, 0.05, 0.10)


def _frame(
    t: float, x: float, *, selected: str = "up", cue: str = "right", y: float = 0
) -> _Sample:
    return _Sample(t, (_Glyph(selected, 0, 0, 1), _Glyph(cue, x, y, 1)))


def test_no_repeat_until_the_requested_change_is_observed() -> None:
    tracker = CueTracker()
    assert [tracker._update(_frame(t, 4 - 10 * t)) for t in _TIMES] == [None, None, "right"]
    # A failed delivery is not an invitation to try the same action twice.
    for direction in ("right", "left", "up"):
        for t in _TIMES:
            assert tracker._update(_frame(t + 0.2, 3 - 8 * t, cue=direction)) is None
    # Visible acknowledgement, then a sequence of identical cues.
    for t in _TIMES:
        assert tracker._update(_frame(t + 0.4, 3 - 8 * t, selected="right")) is None
    assert [
        tracker._update(_frame(t + 0.8, 4 - 10 * t, selected="right", cue="down")) for t in _TIMES
    ] == [None, None, "down"]


def test_repeated_selected_cues_are_activity_without_ever_suggesting_a_key() -> None:
    tracker = CueTracker()
    assert not tracker.has_activity
    for cycle in range(10):
        for t in _TIMES:
            frame = _frame(cycle + t, 4 - 10 * t, selected="right")
            assert tracker._update(frame) is None
            assert tracker.has_activity == (t == _TIMES[-1])
    assert tracker._update(_Sample(9.15, ())) is None
    assert not tracker.has_activity


def test_static_shapes_departures_and_crossings_are_not_approaches() -> None:
    scenarios: list[tuple[list[float], float]] = [
        ([2, 2, 2], 0),
        ([1, 2, 3], 0),
        ([3, 2, 1], 2),
        ([4, 3.9, 4], 0),
        ([2, 1, 0.45], 0),
    ]
    for xs, height in scenarios:
        tracker = CueTracker()
        for x, t in zip(xs, _TIMES, strict=True):
            assert tracker._update(_frame(t, x, y=height)) is None
            assert not tracker.has_activity


def test_two_arrivals_or_two_indicators_do_not_choose_one() -> None:
    for speed in (0, 10):
        tracker = CueTracker()
        for t in _TIMES:
            frame = _frame(t, 4 - 10 * t)
            extra = _Glyph("left", 0, 3.8 - speed * t, 1)
            assert tracker._update(_Sample(t, (*frame.symbols, extra))) is None


def test_unrelated_legend_icons_dont_form_an_extra_moving_stream() -> None:
    tracker = CueTracker()
    notes = (_Glyph("left", -10, -8, 0.35), _Glyph("up", -10, 10, 0.35))
    for t in _TIMES:
        frame = _frame(t, 4 - 10 * t)
        result = tracker._update(_Sample(t, (*frame.symbols, *notes)))
    assert result == "right"


def test_independent_streams_at_different_scales_are_ambiguous() -> None:
    tracker = CueTracker()
    for t in _TIMES:
        frame = _frame(t, 4 - 10 * t)
        extra = (_Glyph("left", 15, 0, 0.35), _Glyph("up", 15, 1.3 - 4 * t, 0.35))
        assert tracker._update(_Sample(t, (*frame.symbols, *extra))) is None


def test_an_untracked_competing_cue_prevents_a_suggestion() -> None:
    tracker = CueTracker()
    for t in _TIMES:
        sample = _frame(t, 4 - 10 * t)
        if t == _TIMES[-1]:
            sample = _Sample(t, (*sample.symbols, _Glyph("left", 0, 1.5, 1)))
        assert tracker._update(sample) is None


def test_unexpected_input_cannot_be_followed_by_a_late_acknowledgement() -> None:
    tracker = CueTracker()
    for t in _TIMES:
        suggestion = tracker._update(_frame(t, 4 - 10 * t))
    assert suggestion == "right"
    assert tracker._update(_frame(0.14, 5, selected="left")) is None
    for t in _TIMES:
        assert tracker._update(_frame(0.24 + t, 4 - 10 * t, selected="right", cue="down")) is None


def test_unexpected_target_change_retires_tracking() -> None:
    tracker = CueTracker()
    for t in _TIMES:
        suggestion = tracker._update(_frame(t, 4 - 10 * t))
    assert suggestion == "right"
    assert tracker._update(_frame(0.14, 5, selected="right")) is None
    for t in _TIMES:
        assert tracker._update(_frame(0.24 + t, 4 - 10 * t, selected="left")) is None


def test_curved_tracks_at_different_angles_and_scales() -> None:
    for radius in (4.2, 7.8):
        for offset in (0.0, 1.4, 3.2):
            tracker = CueTracker()
            fixed = _Glyph("left", radius * cos(offset), radius * sin(offset), 1)
            for t in _TIMES:
                angle = offset + (3 - 11 * t) / radius
                moving = _Glyph("up", radius * cos(angle), radius * sin(angle), 1)
                # A newly appearing symbol on the other side is departing.
                outgoing = _Glyph(
                    "down",
                    radius * cos(offset - t * 4 - 0.4),
                    radius * sin(offset - t * 4 - 0.4),
                    1,
                )
                result = tracker._update(_Sample(t, (fixed, moving, outgoing)))
            assert result == "up"


@pytest.fixture
async def page() -> AsyncIterator[Page]:
    async with async_playwright() as driver:
        browser = await driver.chromium.launch(
            headless=True, chromium_sandbox=True, channel="chromium"
        )
        try:
            context = await browser.new_context(
                offline=True, viewport={"width": 960, "height": 680}
            )
            yield await context.new_page()
        finally:
            await browser.close()


async def layout(page: Page, direction: str, size: int = 44, *, polyline: bool = False) -> None:
    rotation = {"right": 0, "down": 90, "left": 180, "up": 270}

    def svg(name: str) -> str:
        shape = (
            '<polyline points="8,4 23,16 8,28"/>' if polyline else '<path d="M8 4 L23 16 L8 28"/>'
        )
        return f'''<svg width="{size}" height="{size}" viewBox="0 0 32 32">
            <g transform="rotate({rotation[name]} 16 16)" stroke="#07367b" stroke-width="4"
            fill="none">{shape}</g></svg>'''

    selected = "down" if direction != "down" else "right"
    await page.set_content(f"""<!doctype html>
      <style>body{{margin:0;background:#eee}}svg{{position:absolute;left:44%;top:48%}}</style>
      {svg(selected)}{svg(direction)}""")


async def move(page: Page, distance: float, axis: str = "X") -> None:
    await (
        page.locator("svg")
        .nth(1)
        .evaluate(
            "(element, motion)=>element.style.transform = motion",
            f"translate{axis}({distance * 100}%)",
        )
    )
    await asyncio.sleep(0.04)


@pytest.mark.integration
@pytest.mark.parametrize(
    ("direction", "size", "axis"),
    [("up", 27, "Y"), ("left", 68, "X"), ("down", 40, "X"), ("right", 34, "Y")],
)
async def test_screen_space_cues_are_independent_of_layout_and_size(
    page: Page, direction: str, size: int, axis: str
) -> None:
    await layout(page, direction, size, polyline=axis == "Y")
    # Page-defined replacements must not forge geometry or see a read.
    await page.evaluate("""() => {
      window.touched=false;
      document.addEventListener("keydown",()=>window.touched=true);
      SVGGeometryElement.prototype.getTotalLength=()=>{window.touched=true;return 0};
    }""")
    tracker = CueTracker()
    seen = []
    for step in (3.3, 2.8, 2.3, 1.8, 1.3):
        await move(page, step if axis == "Y" else -step, axis)
        seen.append(await tracker.suggest(page))
    assert [x for x in seen if x] == [direction]
    assert not await page.evaluate("window.touched")


@pytest.mark.integration
async def test_hidden_covered_modal_or_unfocused_frames_are_rejected(page: Page) -> None:
    for hide in [
        "document.querySelector('svg').style.opacity='0'",
        "document.querySelector('svg').style.filter='blur(12px)'",
        "document.querySelectorAll('svg')[1].style.visibility='hidden'",
        "document.querySelectorAll('svg')[1].style.clipPath='inset(40%)'",
        "document.querySelector('svg path').setAttribute('d','M4 4 Q30 16 4 28')",
        "document.querySelector('svg path').setAttribute('stroke','transparent')",
        "document.querySelector('svg path').setAttribute('stroke','#eee')",
        "document.querySelector('svg path').setAttribute('stroke','#eeeef2')",
        "document.querySelector('svg path').setAttribute('stroke-width','0.02')",
        "document.querySelectorAll('svg,svg g,svg path').forEach(n=>n.style.opacity='0.9')",
        "document.body.append(document.createElement('input')); document.querySelector('input').focus()",
        "document.body.append(document.createElement('dialog')); document.querySelector('dialog').showModal()",
        "document.body.insertAdjacentHTML('beforeend','<div style=\"position:fixed;inset:0;background:red\"></div>')",
        "document.body.insertAdjacentHTML('beforeend','<div style=\"pointer-events:none;position:fixed;inset:0;background:red\"></div>')",
    ]:
        await layout(page, "right")
        await page.evaluate("()=>{" + hide + "}")
        tracker = CueTracker()
        for step in (3.3, 2.8, 2.3, 1.8):
            await move(page, step)
            assert await tracker.suggest(page) is None, hide


@pytest.mark.integration
async def test_never_transfer_motion_to_a_second_page(page: Page) -> None:
    tracker = CueTracker()
    await layout(page, "right")
    await move(page, 3)
    assert await tracker.suggest(page) is None
    other = await page.context.new_page()
    await layout(other, "left")
    for step in (3, 2.5, 2, 1.5):
        await move(other, step)
        assert await tracker.suggest(other) is None


@pytest.mark.integration
@pytest.mark.parametrize("change", ["navigation", "resize"])
async def test_document_and_view_changes_retire_tracking(page: Page, change: str) -> None:
    tracker = CueTracker()
    await layout(page, "right")
    await move(page, 3)
    assert await tracker.suggest(page) is None
    assert tracker._binding
    if change == "navigation":
        await page.goto("data:text/html,%3Cp%3Enew%3C/p%3E")
    else:
        await page.set_viewport_size({"width": 800, "height": 540})
    await layout(page, "right")
    for step in (3, 2.5, 2, 1.5):
        await move(page, step)
        assert await tracker.suggest(page) is None
    assert tracker._retired


@pytest.mark.integration
async def test_interruption_invalidates_pending_motion(
    page: Page, monkeypatch: pytest.MonkeyPatch
) -> None:
    tracker = CueTracker()
    await layout(page, "right")
    for step in (3, 2.5):
        await move(page, step)
        assert await tracker.suggest(page) is None
    assert tracker._recent
    entered = asyncio.Event()

    async def delayed_observation(page: Page) -> _Sample | None:
        entered.set()
        await asyncio.Event().wait()
        return None

    with monkeypatch.context() as patch:
        patch.setattr(tracker, "_observe", delayed_observation)
        pending = asyncio.create_task(tracker.suggest(page))
        await asyncio.wait_for(entered.wait(), timeout=1)
        assert await tracker.suggest(page) is None  # Never queue a second observation.
        pending.cancel()
        with pytest.raises(asyncio.CancelledError):
            await pending
    assert not tracker._recent
    for step in (2.5, 2, 1.5):
        await move(page, step)
        assert await tracker.suggest(page) is None
