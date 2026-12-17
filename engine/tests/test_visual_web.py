"""Synthetic diagrams and components. Exercise both controllers with the same page script."""

import asyncio
import base64
import io
import json

import pytest
import test_browser_extension
import test_browser_isolated
from PIL import Image
from playwright.async_api import Page
from test_browser_extension import Chrome

from orbit.browser import ChromeBackend, PlaywrightBackend
from orbit.contracts import Action, BrowserReceipt, Element, RawView, Receipt, Stale, Target, Verb
from orbit.privacy import Policy, PrivacyBlocked, PrivacyFilter

pytestmark = pytest.mark.integration
desk = test_browser_isolated.desk
installed = test_browser_extension.installed
type Browser = ChromeBackend | PlaywrightBackend

STYLE = """<!doctype html><style>
body { margin: 20px; font: 16px system-ui }
section { display:flex; align-items:center; gap:20px; margin:16px }
button { padding:12px } svg { display:block } output { display:block; padding:8px }
orbit-pane { display:block; margin:12px }
</style>"""
DIAGRAM = (
    STYLE
    + """
<section>
  <button id="zoom" aria-controls="status"><svg width="32" height="32">
    <title>Zoom in</title><circle cx="14" cy="14" r="12" fill="blue"/>
  </svg></button>
  <button id="tool" aria-labelledby="short"><span id="short">A7</span></button>
  <output id="status">Overview</output>
</section>
<section>
  <svg width="320" height="130" viewBox="0 0 160 65">
    <g role="button" id="node" aria-controls="detail" transform="translate(8 6)">
      <title>Inspect station</title>
      <rect width="64" height="28" rx="4" fill="navy"/>
      <text x="6" y="17" fill="white">Station</text>
    </g>
    <circle cx="125" cy="20" r="16" role="switch" aria-label="Night" id="night"
      aria-checked="false" fill="purple"/>
    <text id="legend" x="10" y="54">Northbound</text>
  </svg>
  <output id="detail">Choose a station</output>
</section>
<script>(()=>{
  const byId = id => document.getElementById(id);
  byId('zoom').onclick = () => byId('status').textContent = 'Zoomed';
  byId('node').onclick = event => {
    if (!event.isTrusted) byId('detail').textContent = 'Station selected';
  };
  byId('night').onclick = event => event.currentTarget.setAttribute('aria-checked','true');
})()</script>"""
)


async def components(page: Page) -> None:
    await page.set_content(
        STYLE
        + """<output id="state">Outside</output>
        <orbit-pane id="west"></orbit-pane><orbit-pane id="east"></orbit-pane>"""
    )
    await page.evaluate("""() => {
        for (const host of document.querySelectorAll("orbit-pane")) {
            const nested = document.createElement("orbit-search");
            nested.id = "box";
            host.attachShadow({mode:"open"}).append(nested);
            const root = nested.attachShadow({mode:"open"});
            root.innerHTML = '<section><input id="filter" aria-label="Filter ' + host.id + '">' +
                '<button id="find" aria-controls="state">Find ' + host.id + '</button>' +
                '<output id="state">Idle ' + host.id + '</output>' +
                '<input id="auth" type="password" value="NEVER-SAMPLE"></section>';
            root.getElementById("find").onclick = () => {
                root.getElementById("state").textContent = host.id + " result " +
                    root.getElementById("filter").value;
            };
        }
    }""")


def named(view: RawView, text: str, role: str) -> Element:
    found = [e for e in view.elements if e.text == text and e.role == role]
    assert len(found) == 1, [(e.text, e.role) for e in view.elements]
    return found[0]


async def dispatch(
    browser: Browser,
    view: RawView,
    control: Element,
    action: Verb = "click",
    value: str | None = None,
) -> Receipt:
    return await browser.execute(
        Action(
            action=action,
            value=value,
            target=Target(type="element", id=control.id),
            observation_id="fixture",
            expected_result="Check the relevant control",
        ),
        view.generation,
        view.fingerprint,
    )


async def test_targeted_key_reports_both_modern_and_legacy_properties_once(
    desk: PlaywrightBackend,
) -> None:
    await desk.observe()
    assert desk._page
    await desk._page.set_content(
        STYLE
        + """
        <section><input placeholder="Filter"><output id="notice">Ready</output></section>
        <script>
        let presses = 0;
        document.querySelector('input').onkeydown = ev => {
          presses++;
          if (ev.key === "Enter" && ev.code === "Enter" && !ev.isTrusted &&
              ev.which === 13 && ev.keyCode === 13) {
            document.querySelector('output').textContent = "Loaded row " + presses;
          }
        };
        </script>"""
    )
    view = await desk.observe()
    field = named(view, "Filter", "textbox")
    receipt = await dispatch(desk, view, field, "press", "Enter")
    assert receipt.verified == "VERIFIED"
    assert any(item.text == "Loaded row 1" for item in (await desk.observe()).elements)


async def test_formatted_lines_are_filtered_separately_and_never_clickable(
    desk: PlaywrightBackend,
) -> None:
    await desk.observe()
    assert desk._page
    await desk._page.set_content(
        STYLE
        + """<pre>Studio notes
Edition <a href="/view">Seven</a>      March 2021
Office 1234-5678
<span hidden>hidden draft</span>
Evening session
<a href="/reference">https://example.invalid/ignored</a></pre>"""
    )
    view = await desk.observe()
    assert view.image is None
    date = named(view, "March 2021", "text")
    assert date.id.startswith("volatile_pre_") and date.bounds
    assert all("hidden draft" not in item.text for item in view.elements)
    assert (await dispatch(desk, view, date)).verified == "FAILED"
    assert (await desk.observe()).fingerprint == view.fingerprint
    clean = PrivacyFilter(Policy()).sanitize(view, "read")
    labels = {row["text"] for row in clean["elements"]}
    assert {"Studio notes", "Seven", "March 2021", "Evening session"} <= labels
    assert "1234-5678" not in str(clean)
    assert "example.invalid" not in str(clean)
    masked = PrivacyFilter(Policy(masks=[date.bounds])).sanitize(view, "masked")
    assert "March 2021" not in str(masked) and "Evening session" in str(masked)
    with pytest.raises(PrivacyBlocked):
        PrivacyFilter(Policy(hidden_ids=[date.id])).sanitize(view, "volatile")


@pytest.mark.parametrize("style", ["height:20px;overflow:hidden", "position:absolute;top:790px"])
async def test_clipped_document_does_not_expose_text_off_screen(
    desk: PlaywrightBackend, style: str
) -> None:
    await desk.observe()
    assert desk._page
    await desk._page.set_content(
        STYLE + f'<div style="{style}"><pre>Start\nHidden under clip</pre></div>'
    )
    view = await desk.observe()
    assert all("Hidden under clip" not in item.text for item in view.elements)


async def use_diagram(browser: Browser) -> None:
    initial = await browser.observe()
    zoom = named(initial, "Zoom in", "button")
    assert (await dispatch(browser, initial, zoom)).verified == "VERIFIED"
    view = await browser.observe()
    assert "Zoomed" in {e.text for e in view.elements}
    station = named(view, "Inspect station", "button")
    assert station.bounds and station.bounds.width == 128 and station.bounds.height == 56
    result = await dispatch(browser, view, station)
    assert isinstance(result, BrowserReceipt) and result.verified == "VERIFIED"
    after = await browser.observe()
    assert next(e.text for e in after.elements if e.id == result.element) == "Station selected"
    legend = named(after, "Northbound", "text")
    assert (await dispatch(browser, after, legend)).verified == "FAILED"
    current = await browser.observe()
    night = named(current, "Night: unchecked", "switch")
    assert (await dispatch(browser, current, night)).verified == "VERIFIED"
    assert named(await browser.observe(), "Night: checked", "switch").id == night.id


async def use_component(browser: Browser) -> None:
    first = await browser.observe()
    assert "NEVER-SAMPLE" not in first.model_dump_json()
    assert sum(e.sensitive and e.text == "" for e in first.elements) == 2
    east = named(first, "Filter east", "textbox")
    assert east.id.startswith("e_") and named(first, "Filter west", "textbox").id != east.id
    assert (await dispatch(browser, first, east, "type", "Lime")).verified == "VERIFIED"
    second = await browser.observe()
    assert named(second, "Filter east: Lime", "textbox").id == east.id
    result = await dispatch(browser, second, named(second, "Find east", "button"))
    assert isinstance(result, BrowserReceipt) and result.verified == "VERIFIED"
    after = await browser.observe()
    assert next(e.text for e in after.elements if e.id == result.element) == "east result Lime"
    assert {"Filter west", "Idle west", "Outside"} <= {e.text for e in after.elements}


async def test_accessible_diagram_and_icon_actions(desk: PlaywrightBackend) -> None:
    await desk.observe()
    assert desk._page
    await desk._page.set_content(DIAGRAM)
    await use_diagram(desk)


async def test_visible_single_box_names_only(desk: PlaywrightBackend) -> None:
    await desk.observe()
    assert desk._page
    await desk._page.set_content(
        DIAGRAM
        + """
        <button id="hidden" aria-labelledby="title"><span hidden id="title">NEVER-hidden</span></button>
        <button id="separate" aria-labelledby="away"></button><span id="away">B3</span>
        <button id="dupe" aria-labelledby="name"><span id="name">R5</span></button>
        <span id="name" hidden>NEVER-ambiguous</span>
        <button id="muted"><svg aria-hidden="true" width="15" height="20">
          <title>NEVER-muted</title></svg></button>
        <button id="ambiguous"><svg width="15" height="20">
          <title>NEVER-one</title><title>NEVER-two</title></svg></button>
        <button id="linked" aria-labelledby="secret"></button>
        <input id="secret" type="password" value="NEVER-field">
        <span id="reference">Passphrase</span>
        <input id="credential" aria-labelledby="reference" value="NEVER-labelled">
        <div contenteditable="true">Visible<span hidden>NEVER-child</span></div>
        <span style="-webkit-text-security:disc">NEVER-obscured</span>"""
    )
    view = await desk.observe()
    assert "NEVER" not in view.model_dump_json()
    by_id = {e.id: e for e in view.elements}
    assert by_id["credential"].sensitive and not by_id["credential"].text
    for name in ("hidden", "separate", "dupe", "muted", "ambiguous", "linked"):
        assert by_id[name].text == ""
    assert by_id["short"].text == by_id["tool"].text == "A7"
    # Even a short name covered on the source must disappear from the control.
    box = by_id["short"].bounds
    assert box
    for policy in (Policy(hidden_ids=["short"]), Policy(masks=[box])):
        safe = PrivacyFilter(policy).sanitize(view, "view")
        assert not {"short", "tool"} & {e["id"] for e in safe["elements"]}
        assert "A7" not in json.dumps(safe.outbound("Read", []))


async def test_svg_titles_and_visible_caption_require_exact_ownership(
    desk: PlaywrightBackend,
) -> None:
    await desk.observe()
    assert desk._page
    await desk._page.set_content(
        STYLE
        + """
        <section>
        <button id="own" aria-labelledby="own-title">
          <svg width="40" height="40"><title id="own-title">Export</title>
            <rect width="40" height="40"/></svg></button>
        <button id="borrow" aria-labelledby="own-title"></button>
        <svg width="220" height="60"><g id="apply" role="button">
          <rect width="130" height="55" fill="navy"/>
          <text x="15" y="31" fill="white">Apply filter</text>
        </g></svg></section>"""
    )
    view = await desk.observe()
    assert named(view, "Export", "button").id == "own"
    assert next(e.text for e in view.elements if e.id == "borrow") == ""
    assert named(view, "Apply filter", "button").id.startswith("e_")


@pytest.mark.parametrize("kind", ["closed", "nested-frame", "slot", "depth"])
async def test_uncertain_component_suppresses_pixels(desk: PlaywrightBackend, kind: str) -> None:
    before = await desk.observe()
    assert before.image and desk._page
    await desk._page.set_content(
        STYLE + '<button>Outside</button><orbit-pane id="root"></orbit-pane>'
    )
    await desk._page.evaluate(
        """kind => {
        let host = document.getElementById("root");
        if (kind === "depth") {
            for (let i=0;i<6;i++) {
                const child = document.createElement("orbit-level");
                host.attachShadow({mode:"open"}).append(child);
                host = child;
            }
        }
        const root = host.attachShadow({mode: kind === "closed" ? "closed" : "open"});
        if (kind === "nested-frame") root.innerHTML = '<iframe srcdoc="NEVER-frame"></iframe>';
        else if (kind === "slot") {
            host.innerHTML = '<button>NEVER-projection</button>';
            root.innerHTML = '<slot></slot>';
        } else root.innerHTML = '<button>NEVER-internal</button>';
    }""",
        kind,
    )
    view = await desk.observe()
    assert named(view, "Outside", "button")
    assert not view.image and "NEVER" not in view.model_dump_json()


async def test_scope_boundaries_and_frame_exclusion(desk: PlaywrightBackend) -> None:
    await desk.observe()
    page = desk._page
    assert page
    await page.set_content(
        STYLE
        + """
        <a href="https://offsite.invalid/"><orbit-pane id="wrapped"></orbit-pane></a>
        <div aria-hidden="true"><orbit-pane id="concealed"></orbit-pane></div>
        <orbit-pane id="closed"></orbit-pane>
        <orbit-pane id="projection"><span>NEVER-projected</span></orbit-pane>
        <orbit-pane id="main"></orbit-pane>
        <svg width="250" height="80" xmlns:xlink="http://www.w3.org/1999/xlink">
          <a xlink:href="https://offsite.invalid/">
            <rect role="button" aria-label="NEVER-svg-link" width="40" height="40"/>
          </a>
          <rect x="100" width="40" height="40" aria-label="NEVER-shape"/>
          <g role="button" aria-hidden="true" aria-label="NEVER-svg-hidden">
            <rect x="160" width="40" height="40"/>
          </g>
        </svg>"""
    )
    await page.evaluate("""() => {
        for (const id of ["closed","concealed","wrapped","main","projection"]) {
            const tree = document.getElementById(id).attachShadow({
                mode: id === "closed" ? "closed" : "open"
            });
            if (id === "projection") tree.innerHTML = "<slot>NEVER-slot</slot>";
            else if (id === "main") tree.innerHTML =
                '<a href="https://offsite.invalid/" id="off">External</a>' +
                '<iframe srcdoc="<button>NEVER-frame</button>"></iframe>';
            else tree.innerHTML = "<button>NEVER-" + id + "</button>";
        }
    }""")
    view = await desk.observe()
    assert "NEVER" not in view.model_dump_json()
    assert not view.image
    external = named(view, "External", "link")
    assert external.write_restriction == "external_link"
    assert (await dispatch(desk, view, external)).verified == "FAILED"


@pytest.mark.parametrize("replacement", ["cover", "recreate"])
async def test_shadow_old_plan_does_not_cross_host_boundaries(
    desk: PlaywrightBackend, replacement: str
) -> None:
    await desk.observe()
    page = desk._page
    assert page
    await components(page)
    before = await desk.observe()
    button = named(before, "Find east", "button")
    await page.evaluate(
        """mode => {
        const old = document.getElementById("east");
        if (mode === "cover") {
            const obscurer = document.createElement("div");
            obscurer.style.cssText = "position:fixed;inset:0;z-index:10;background:white";
            document.body.append(obscurer);
        } else {
            // Keep the exact same inner nodes, IDs, text and geometry.
            const fresh = old.cloneNode(false);
            fresh.attachShadow({mode:"open"}).append(old.shadowRoot.firstElementChild);
            old.replaceWith(fresh);
        }
    }""",
        replacement,
    )
    with pytest.raises(Stale):
        await dispatch(desk, before, button)
    assert await page.locator("#east output").inner_text() == "Idle east"


async def test_nested_components_and_mask_identity(desk: PlaywrightBackend) -> None:
    await desk.observe()
    page = desk._page
    assert page
    await components(page)
    await use_component(desk)
    first = await desk.observe()
    selected = named(first, "Filter east: Lime", "textbox")
    privacy = PrivacyFilter(Policy(hidden_ids=[selected.id], share_image=True))
    assert first.image
    # Synthetic page, known text: the OCR completion flag is local to this test.
    safe = privacy.sanitize(first.model_copy(update={"ocr_complete": True}), "sample")
    assert "Lime" not in json.dumps(safe.outbound("Read", []))
    assert selected.bounds
    with Image.open(io.BytesIO(base64.b64decode(safe["image"]))) as image:
        p = selected.bounds
        x = int((p.x + p.width / 2) * image.width / first.width)
        y = int((p.y + p.height / 2) * image.height / first.height)
        assert image.convert("RGB").getpixel((x, y)) == (0, 0, 0)
    await page.evaluate("document.body.prepend(document.querySelector('#east'))")
    moved = await desk.observe()
    current = named(moved, "Filter east: Lime", "textbox")
    assert current.id == selected.id and current.bounds != selected.bounds
    assert "Lime" not in json.dumps(privacy.sanitize(moved, "moved"))
    await page.evaluate("document.querySelector('#east').id='west'")
    with pytest.raises(PrivacyBlocked):
        privacy.sanitize(await desk.observe(), "ambiguous")


@pytest.mark.parametrize("diagram", [True, False])
async def test_visual_controls_stay_on_the_assigned_tab(installed: Chrome, diagram: bool) -> None:
    if diagram:
        await installed.page.set_content(DIAGRAM)
    else:
        await components(installed.page)
    binding = await installed.assign()
    backend = installed.hub.bind("chrome:" + binding, "visual")
    other = await installed.context.new_page()
    await other.goto(installed.url)
    await other.bring_to_front()
    await other.locator("#search").fill("OTHER-WINDOW")
    if diagram:
        await use_diagram(backend)
    else:
        await use_component(backend)
    assert await other.locator("#search").input_value() == "OTHER-WINDOW"
    assert await other.evaluate("document.visibilityState") == "visible"
    if not diagram:
        # A real page input, even when retargeted by two shadow boundaries,
        # must still notify the isolated-world intervention listener.
        lost = asyncio.Event()
        backend.on_lost = lost.set
        await installed.page.bring_to_front()
        await installed.page.locator("#east #filter").click()
        await asyncio.wait_for(lost.wait(), 5)


TABLE = (
    STYLE
    + """
<table id="rates">
  <thead><tr>
    <th scope="col"><span>Region</span></th><th scope="colgroup">Count</th>
  </tr></thead>
  <tbody>
    <tr><th scope="row" id="port"><span id="name"><b id="word">West</b></span></th>
      <td><span>1</span><span>7</span></td></tr>
    <tr><th scope="ROWGROUP">East</th><td>23</td></tr>
  </tbody>
</table>
<div role="grid" id="grid">
  <div role="row"><div role="columnheader">Site</div><div role="columnheader">Size</div></div>
  <div role="row"><div role="rowheader">Jetty</div>
    <div role="gridcell"><span>6</span> <strong>km</strong></div></div>
  <div role="row"><div role="rowheader">Bay</div><div role="gridcell">4 km</div></div>
</div>
<style>[role=row]{display:grid;grid-template-columns:120px 90px}</style>
"""
)


def check_table(view: RawView) -> None:
    safe = PrivacyFilter(Policy()).sanitize(view, "table")
    rows = [(entry["role"], entry["text"]) for entry in safe["elements"]]
    for name, heading, role, data in [
        ("table", ["Region", "Count"], "cell", ["West", "17", "East", "23"]),
        ("grid", ["Site", "Size"], "gridcell", ["Jetty", "6 km", "Bay", "4 km"]),
    ]:
        start = rows.index((name, "")) + 1
        assert rows[start : start + 6] == [
            ("columnheader", heading[0]),
            ("columnheader", heading[1]),
            ("rowheader", data[0]),
            (role, data[1]),
            ("rowheader", data[2]),
            (role, data[3]),
        ]
        cells = view.elements[start : start + 6]
        for cell, column in zip(cells[2:], cells[:2] * 2, strict=True):
            assert cell.bounds and column.bounds
            assert (cell.bounds.x, cell.bounds.width) == (column.bounds.x, column.bounds.width)


async def test_visible_headers_cells_and_source_masks(desk: PlaywrightBackend) -> None:
    await desk.observe()
    page = desk._page
    assert page
    await page.set_content(TABLE)
    first = await desk.observe()
    check_table(first)
    word = named(first, "West", "text")
    assert word.id == "word" and word.bounds
    for mask in (Policy(hidden_ids=[word.id]), Policy(masks=[word.bounds])):
        protected = PrivacyFilter(mask).sanitize(first, "table")
        assert "West" not in json.dumps(protected.outbound("Read", []))
        assert not {"word", "port"} & {e["id"] for e in protected["elements"]}
    await page.evaluate("document.querySelector('td').innerHTML='<button>Details</button>'")
    mixed = await desk.observe()
    assert named(mixed, "Details", "button")
    assert not any(e.text == "Details" and e.role == "cell" for e in mixed.elements)


async def test_same_box_formatting_does_not_merge_other_controls(desk: PlaywrightBackend) -> None:
    await desk.observe()
    page = desk._page
    assert page
    await page.set_content(
        STYLE
        + """
      <button id="apply" aria-controls="state">
        <svg aria-hidden="true" width="14" height="14"><title>NEVER</title></svg>
        <span>Show <b id="focus">report</b></span>
      </button>
      <label for="token">Passphrase</label><input id="token" value="NEVER-token">
      <div id="box" role="button" aria-labelledby="caption" style="width:fit-content">
        <button><span id="caption">Child</span></button>
      </div>
      <button disabled><span id="nested">Unavailable</span></button>
      <output id="state">Idle</output>
      <script>document.querySelector("#apply").onclick=()=>{
        document.querySelector("#state").textContent="Ready"
      }</script>"""
    )
    view = await desk.observe()
    assert "NEVER" not in view.model_dump_json()
    by_id = {item.id: item for item in view.elements}
    assert by_id["token"].sensitive and not by_id["box"].text
    assert by_id["apply"].text == "Show report"
    assert "report" not in json.dumps(
        PrivacyFilter(Policy(hidden_ids=["focus"])).sanitize(view, "view")
    )
    for target in ["nested", "box"]:
        assert (await dispatch(desk, view, by_id[target])).verified == "FAILED"
    assert (await dispatch(desk, view, by_id["apply"])).verified == "VERIFIED"
    assert await page.locator("output").text_content() == "Ready"


async def scroll(browser: Browser, view: RawView, direction: str = "down") -> str:
    result = await browser.execute(
        Action(
            action="scroll",
            value=direction,
            observation_id="view",
            expected_result="Move the assigned viewport",
        ),
        view.generation,
        view.fingerprint,
    )
    return result.verified


SHELL = """<!doctype html>
<style>
html,body { margin:0; height:100%; overflow:hidden }
main { height:65vh; overflow-y:auto }
main>div { height:42vh }
button { display:block; height:6vh }
</style>
<main><div id="early">First line</div>
  <button id="edge" style="height:25vh">PARTIAL</button>
  <div id="late" style="height:34vh">Second line</div><div></div><div></div><div></div>
</main>"""


async def check_main(browser: Browser, page: Page) -> None:
    view = await browser.observe()
    assert view.scrollable is True
    assert "Second line" not in view.model_dump_json()
    assert "PARTIAL" not in view.model_dump_json()
    first = named(view, "First line", "text")
    hidden = PrivacyFilter(Policy(hidden_ids=[first.id]))
    assert "First line" not in json.dumps(hidden.sanitize(view, "top"))
    partial = named(view, "", "button")
    assert (await dispatch(browser, view, partial)).verified == "FAILED"
    assert await scroll(browser, await browser.observe(), "up") == "INCONCLUSIVE"
    assert await scroll(browser, await browser.observe()) == "VERIFIED"
    assert await page.evaluate("scrollY === 0 && document.querySelector('main').scrollTop > 0")
    second = await browser.observe()
    assert second.scrollable and second.fingerprint != view.fingerprint
    assert named(second, "Second line", "text")
    with pytest.raises(PrivacyBlocked):
        hidden.sanitize(second, "scrolled")
    assert await scroll(browser, second, "up") == "VERIFIED"
    assert await page.evaluate("document.querySelector('main').scrollTop") == 0


async def test_primary_viewport_clips_and_scrolls(desk: PlaywrightBackend) -> None:
    await desk.observe()
    assert desk._page
    await desk._page.set_content(SHELL)
    await check_main(desk, desk._page)


async def test_background_table_then_scroll_stays_on_assigned_tab(installed: Chrome) -> None:
    await installed.page.set_content(TABLE)
    backend = installed.hub.bind("chrome:" + await installed.assign(), "table")
    other = await installed.context.new_page()
    await other.goto(installed.url)
    await other.bring_to_front()
    check_table(await backend.observe())
    await installed.page.set_content(SHELL)
    await check_main(backend, installed.page)
    assert await other.evaluate("document.visibilityState === 'visible' && scrollY === 0")


async def test_nested_surfaces_do_not_widen_routine_navigation(installed: Chrome) -> None:
    await installed.page.set_content("""<!doctype html>
      <section role="region" id="page"><p id="result">Page one</p></section>
      <button type="button" id="advance" aria-controls="page">Next page</button>""")
    backend = installed.hub.bind("chrome:" + await installed.assign(), "routine")
    assert named(await backend.observe(), "Next page", "button").navigation
    await installed.page.evaluate("""() => {
        const box=document.createElement('aside');
        box.style.cssText='height:20px;overflow:auto';
        box.innerHTML='<div style="height:40px"></div><button>Delete</button>';
        document.body.append(box);
    }""")
    for mode in ["auto", "hidden"]:
        await installed.page.evaluate(
            "mode=>document.querySelector('aside').style.overflow=mode", mode
        )
        view = await backend.observe()
        assert "Delete" not in view.model_dump_json()
        assert named(view, "Next page", "button").navigation is None


async def test_document_scroll_range_and_edges(desk: PlaywrightBackend) -> None:
    await desk.observe()
    page = desk._page
    assert page
    await page.set_content("""<!doctype html><style>body{margin:0}</style>
      <h1 style="position:fixed">Heading</h1><div id="spacer"></div>""")
    for size in ["1px", "100vh", "calc(100vh + 1px)", "350vh"]:
        await page.evaluate("height=>document.querySelector('#spacer').style.height=height", size)
        before = await desk.observe()
        available = size not in ("1px", "100vh")
        assert before.scrollable is available
        assert await scroll(desk, before, "up") == "INCONCLUSIVE"
        if not available:
            assert await scroll(desk, before) == "INCONCLUSIVE"
            assert await page.evaluate("scrollY") == 0
            continue
        assert await scroll(desk, before) == "VERIFIED"
        moved = await desk.observe()
        assert moved.elements == before.elements and moved.fingerprint != before.fingerprint
        assert await page.evaluate("scrollY") > 0
        await page.evaluate("scrollTo(0,document.documentElement.scrollHeight)")
        bottom = await desk.observe()
        assert bottom.scrollable is True
        assert await scroll(desk, bottom) == "INCONCLUSIVE"
        assert await scroll(desk, bottom, "up") == "VERIFIED"
        await page.evaluate("scrollTo(0,0)")
    await page.evaluate("document.documentElement.style.overflowY='hidden'")
    assert (await desk.observe()).scrollable is False


async def test_no_fallback_to_nested_viewport_at_document_edge(desk: PlaywrightBackend) -> None:
    await desk.observe()
    page = desk._page
    assert page
    await page.set_content("""<!doctype html>
      <style>body{margin:0;height:150vh}main{position:fixed;inset:0;overflow:auto}</style>
      <main><div style="height:220vh">Panel top</div></main>""")
    await page.evaluate("scrollTo(0,document.documentElement.scrollHeight)")
    view = await desk.observe()
    assert view.scrollable is True
    assert await scroll(desk, view) == "INCONCLUSIVE"
    assert await page.evaluate("document.querySelector('main').scrollTop") == 0
    assert await scroll(desk, view, "up") == "VERIFIED"
    assert await page.evaluate("scrollY === 0 && document.querySelector('main').scrollTop === 0")


async def test_panel_offsets_range_and_identity_invalidate_old_plans(
    desk: PlaywrightBackend,
) -> None:
    await desk.observe()
    page = desk._page
    assert page
    await page.set_content("""<!doctype html><style>body{margin:0}</style>
      <div role="main" id="pane" style="height:100vh;overflow:auto">
        <div id="filler" style="height:250vh"></div>
      </div>""")
    before = await desk.observe()
    assert before.scrollable and await scroll(desk, before) == "VERIFIED"
    for statement in [
        "document.querySelector('#pane').scrollTop += 3",
        "document.querySelector('#filler').style.height = '270vh'",
    ]:
        old = await desk.observe()
        await page.evaluate(statement)
        fresh = await desk.observe()
        assert old.elements == fresh.elements and fresh.fingerprint != old.fingerprint
        with pytest.raises(Stale):
            await scroll(desk, old)
    await page.evaluate("document.querySelector('#pane').scrollTop = 99999")
    bottom = await desk.observe()
    assert bottom.scrollable and await scroll(desk, bottom) == "INCONCLUSIVE"
    await page.evaluate("""() => {
      const panel=document.querySelector('#pane');
      panel.replaceWith(panel.cloneNode(true));
    }""")
    replaced = await desk.observe()
    assert replaced.scrollable is False
    assert await scroll(desk, replaced) == "INCONCLUSIVE"
    assert await page.evaluate("document.querySelector('#pane').scrollTop") == 0


async def test_nested_widgets_and_ambiguous_scrollers_stay_inert(desk: PlaywrightBackend) -> None:
    await desk.observe()
    page = desk._page
    assert page
    for variant in [
        "<style>main{height:20vh}</style>",
        "<style>main{overflow:hidden}</style>",
        "<style>main{white-space:nowrap}main>div{height:2px;width:200vw}</style>",
        "<style>main{display:flex;flex-direction:column-reverse}main>div{flex:none}</style>",
        '<aside style="height:20vh;overflow:auto"><div style="height:80vh"></div></aside>',
        '<div role="main">Second main</div>',
        "<dialog open>Confirmation</dialog>",
        '<div style="position:fixed;inset:0">Covered</div>',
        '<script>document.querySelector("main").contentEditable="true"</script>',
        '<script>document.querySelector("main").role="region"</script>',
    ]:
        await page.set_content(SHELL + variant)
        before = await desk.observe()
        assert before.scrollable is False, variant
        assert await scroll(desk, before) == "INCONCLUSIVE"
        assert await page.evaluate(
            "scrollY === 0 && document.querySelector('main').scrollTop === 0"
        )
