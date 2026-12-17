"""Real inline layout and hit testing on the intercepted isolated origin."""

import pytest
import test_browser_isolated as browser
from playwright.async_api import Page

from orbit.browser import PlaywrightBackend
from orbit.browser.wire import DEMO
from orbit.contracts import BrowserReceipt, RawView, Stale

pytestmark = pytest.mark.integration
desk = browser.desk


async def arrange(
    desk: PlaywrightBackend, *, text: str = "Canyon almanac", variant: str = ""
) -> tuple[Page, RawView]:
    await desk.observe()
    page = desk._page
    assert page
    await page.set_content(
        """<!doctype html>
        <style>
        h2 { margin: 16px; width: 8ch; font: 20px/2 monospace; text-align: center; }
        </style>
        <h2><a id="entry" href="/detail.html"></a></h2>"""
    )
    await page.evaluate(
        """([text, variant]) => {
            const a = document.links[0], parent = a.parentElement;
            a.textContent = text;
            window.calls = 0;
            a.addEventListener("click", () => ++window.calls);
            if (variant === "widget") parent.setAttribute("role", "button");
            if (variant === "nested") a.innerHTML = "<em>Canyon almanac</em>";
            if (variant === "overlap") {
                // A pseudo-element may hit the noninteractive parent even
                // though the line boxes themselves actually overlap.
                parent.style.cssText = "position:relative;line-height:15px";
                document.styleSheets[0].insertRule(
                    'h2::after {content:"";position:absolute;inset:12px 0;z-index:1}'
                );
            }
            if (variant === "blank") a.target = "_blank";
            if (variant === "download") a.download = "example";
            if (variant === "external") a.href = "https://outside.invalid/";
            if (variant === "clipped") parent.style.cssText =
                "overflow:hidden;height:65px";
            if (variant === "viewport") parent.style.cssText =
                "position:fixed;margin:0;top:calc(100vh - 65px)";
        }""",
        [text, variant],
    )
    return page, await desk.observe()


@pytest.mark.parametrize(
    ("text", "lines"), [("Canyon almanac", 2), ("Harbor walking trail journal", 4)]
)
async def test_visible_link_across_a_line_gap(
    desk: PlaywrightBackend, text: str, lines: int
) -> None:
    page, before = await arrange(desk, text=text)
    link = next(item for item in before.elements if item.id == "entry")
    assert link.text == text and link.bounds
    layout = await page.evaluate(
        """({x,y,width,height}) => {
            const a = document.links[0];
            const top = document.elementFromPoint(x+width/2,y+height/2);
            return [top===a.parentElement, a.getClientRects().length];
        }""",
        link.bounds.model_dump(),
    )
    assert layout == [True, lines]
    result = await browser.act(desk, before, "click", link.id)
    assert isinstance(result, BrowserReceipt) and result.verified == "VERIFIED"
    after = await desk.observe()
    assert result.generation == after.generation == before.generation + 1
    assert page.url == DEMO + "/detail.html"
    assert browser.item(after, "heading") == "Catalogue details"


@pytest.mark.parametrize(
    "variant", ["gap", "line", "edge", "single", "widget", "viewport", "overlap", "nested"]
)
async def test_covered_lines_or_unsafe_gap_never_click(
    desk: PlaywrightBackend, variant: str
) -> None:
    text = "Canyon" if variant == "single" else "Canyon almanac"
    page, before = await arrange(desk, text=text, variant=variant)
    if variant in {"gap", "line", "edge", "single"}:
        # Insert an overlay with no semantic text after planning. It can
        # occlude the point without changing any observed row or fingerprint.
        await page.evaluate(
            """(kind) => {
                const a = document.links[0];
                const rect = kind === "line" ? a.getClientRects()[1] :
                    kind === "edge" ? a.getClientRects()[0] : a.getBoundingClientRect();
                const x = kind === "edge" ? rect.left + 1 : rect.x + rect.width / 2;
                const y = rect.y + rect.height / 2;
                const overlay = document.createElement("div");
                Object.assign(overlay.style, {position:"fixed",zIndex:"3",
                    left:(x-3)+"px",top:(y-3)+"px",width:"6px",height:"6px"});
                document.body.append(overlay);
                if (document.elementFromPoint(x,y) !== overlay) throw new Error("bad fixture");
            }""",
            variant,
        )
        assert (await desk.observe()).fingerprint == before.fingerprint
    with pytest.raises(Stale):
        await browser.act(desk, before, "click", "entry")
    assert page.url == DEMO + "/" and await page.evaluate("window.calls") == 0


async def test_line_gap_is_not_a_general_coordinate_fallback(desk: PlaywrightBackend) -> None:
    page, before = await arrange(desk)
    with pytest.raises(Stale):
        await browser.act(desk, before, "double_click", "entry")
    assert page.url == DEMO + "/" and await page.evaluate("window.calls") == 0


@pytest.mark.parametrize("variant", ["clipped", "external", "blank", "download"])
async def test_multiline_remains_subject_to_restrictions(
    desk: PlaywrightBackend, variant: str
) -> None:
    page, before = await arrange(desk, variant=variant)
    assert (await browser.act(desk, before, "click", "entry")).verified == "FAILED"
    assert page.url == DEMO + "/" and await page.evaluate("window.calls") == 0
