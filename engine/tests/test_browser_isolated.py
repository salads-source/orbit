"""Real Chromium, synthetic intercepted website, temporary browser data."""

from __future__ import annotations

import asyncio
import base64
from collections.abc import AsyncIterator
from io import BytesIO

import pytest
from PIL import Image

from orbit.browser import PlaywrightBackend
from orbit.browser.wire import DEMO
from orbit.contracts import Action, RawView, Receipt, Stale, Target, TargetLost, Verb

pytestmark = pytest.mark.integration


@pytest.fixture
async def desk() -> AsyncIterator[PlaywrightBackend]:
    backend = PlaywrightBackend("demo", "demo", True, True)
    try:
        yield backend
    finally:
        await backend.close()


async def act(
    backend: PlaywrightBackend,
    observed: RawView,
    verb: Verb,
    id: str | None = None,
    value: str | None = None,
) -> Receipt:
    action = Action(
        action=verb,
        target=Target(type="element", id=id) if id else None,
        value=value,
        observation_id="test",
        expected_result="Validate browser effect",
    )
    return await backend.execute(action, observed.generation, observed.fingerprint)


def item(view: RawView, id: str) -> str:
    return next(x.text for x in view.elements if x.id == id)


async def test_search_verify_stale_and_capture(desk: PlaywrightBackend) -> None:
    start = await desk.observe()
    assert start.origin == DEMO
    assert start.image
    with Image.open(BytesIO(base64.b64decode(start.image))) as image:
        assert image.size == (start.width, start.height)
    assert item(start, "results") == "Ready"
    assert item(start, "search") == "Search"
    assert (await act(desk, start, "type", "search", "Kyoto")).verified == "VERIFIED"
    with pytest.raises(Stale):
        await act(desk, start, "click", "submit")
    typed = await desk.observe()
    assert item(typed, "search") == "Search: Kyoto"
    assert (await act(desk, typed, "click", "submit")).verified == "VERIFIED"
    searched = await desk.observe()
    assert item(searched, "results") == "Results for Kyoto"
    assert (await act(desk, searched, "read", "results")).verified == "VERIFIED"
    assert (await act(desk, searched, "select", "region", "Asia")).verified == "VERIFIED"
    assert item(await desk.observe(), "region") == "Region: Asia"


async def test_dropdown_uses_unique_label_and_respects_restricted_options(
    desk: PlaywrightBackend,
) -> None:
    await desk.observe()
    page = desk._page
    assert page
    await page.evaluate("""() => {
        const field = document.querySelector('#region');
        field.innerHTML = '<option value="start">Default</option>' +
            '<option value="shared">Cedar</option>' +
            '<option value="shared" label="Pine">Private inner text</option>' +
            '<optgroup label="locked" disabled><option>Birch</option></optgroup>' +
            '<option hidden>Oak</option><option aria-disabled="true">Ash</option>' +
            '<option>Willow</option><option disabled>Willow</option>';
        window.events = [];
        for (const name of ['input','change']) {
            field.addEventListener(name, () => window.events.push([name, field.selectedIndex]));
        }
    }""")
    view = await desk.observe()
    for blocked in ("shared", "Birch", "Oak", "Ash", "Willow", "Private inner text"):
        assert (await act(desk, view, "select", "region", blocked)).verified == "FAILED"
    assert await page.evaluate("window.events") == []
    assert (await act(desk, view, "select", "region", "Pine")).verified == "VERIFIED"
    assert await page.evaluate("window.events") == [["input", 2], ["change", 2]]
    selected = await desk.observe()
    assert item(selected, "region") == "Region: Pine"
    assert "Private inner text" not in selected.model_dump_json()


async def test_closed_or_cross_origin_never_falls_back(desk: PlaywrightBackend) -> None:
    start = await desk.observe()
    requests: list[tuple[Verb, str | None, str | None]] = [
        ("navigate", None, "https://forbidden.example.invalid"),
        ("click", "popup", None),
        ("click", "download", None),
    ]
    for request in requests:
        assert (await act(desk, start, *request)).verified == "FAILED"
    assert (await act(desk, start, "navigate", value=DEMO + "/detail.html")).verified == "VERIFIED"
    changed = await desk.observe()
    assert changed.generation > start.generation
    assert item(changed, "heading") == "Catalogue details"
    with pytest.raises(Stale):
        await act(desk, start, "click", "submit")
    await desk.close()
    with pytest.raises(TargetLost):
        await desk.observe()


async def test_sensitive_fields_and_moving_controls(desk: PlaywrightBackend) -> None:
    start = await desk.observe()
    assert (await act(desk, start, "scroll", value="down")).verified == "VERIFIED"
    view = await desk.observe()
    field = next(e for e in view.elements if e.id == "pw")
    assert field.sensitive and field.text == "" and field.bounds
    assert "DO-NOT-READ" not in view.model_dump_json()
    assert (await act(desk, view, "type", "pw", "refuse")).verified == "FAILED"
    before = next(e for e in view.elements if e.id == "secret")
    assert (await act(desk, view, "click", "move")).verified == "VERIFIED"
    changed = await desk.observe()
    after = next(e for e in changed.elements if e.id == "secret")
    assert before.id == after.id and before.bounds != after.bounds


async def test_intervention_ends_only_current_workspace(desk: PlaywrightBackend) -> None:
    lost = asyncio.Event()
    desk.on_lost = lost.set
    await desk.observe()
    assert desk._page
    await desk._page.mouse.click(5, 5)
    await asyncio.wait_for(lost.wait(), 3)
    with pytest.raises(TargetLost):
        await desk.observe()


async def test_three_isolated_agents_cancel_one() -> None:
    backends = [PlaywrightBackend("demo", "demo", True) for _ in range(3)]
    try:
        views = await asyncio.gather(*(backend.observe() for backend in backends))
        assert all(not view.image for view in views)
        await asyncio.gather(
            *(
                act(b, v, "type", "search", str(i))
                for i, (b, v) in enumerate(zip(backends, views, strict=True))
            )
        )
        await backends[1].close()
        for i in (0, 2):
            assert item(await backends[i].observe(), "search") == f"Search: {i}"
    finally:
        await asyncio.gather(*(backend.close() for backend in backends))


async def test_partial_accessibility_roles_no_hidden_ax_text(desk: PlaywrightBackend) -> None:
    first = await desk.observe()
    assert (
        await act(desk, first, "navigate", value=DEMO + "/accessibility.html")
    ).verified == "VERIFIED"
    observed = await desk.observe()
    assert observed.image
    roles = {entry.text: entry.role for entry in observed.elements}
    assert roles["47"] == "slider"
    assert roles["Task progress"] == "progressbar"
    assert roles["Capacity"] == "meter"
    assert roles["Advanced options"] == "button"
    assert roles["66"] == "range"
    assert "PRIVATE" not in observed.model_dump_json()
    assert all(entry.text == "" for entry in observed.elements if entry.sensitive)
    fresh = await desk.observe()
    assert fresh.fingerprint == observed.fingerprint
