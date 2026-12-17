"""Read static document fragments in intercepted Chromium pages, no live sites."""

import pytest
import test_browser_isolated

from orbit.browser import PlaywrightBackend
from orbit.privacy import Policy, PrivacyFilter

pytestmark = pytest.mark.integration
desk = test_browser_isolated.desk

STYLE = """<!doctype html><style>
body { margin: 20px }
pre { font: 16px/22px monospace }
</style>"""


async def test_nested_document_words_in_order_without_link_authority(
    desk: PlaywrightBackend,
) -> None:
    await desk.observe()
    assert desk._page
    await desk._page.set_content(
        STYLE
        + """<main role="main"><pre>Edition <a id="route" href="/NEVER-visit"
             title="NEVER-title"><strong>Seven</strong></a>  April
<code>Plot <span>the curve</span></code><br><span hidden>NEVER-echo</span>End</pre></main>"""
    )
    view = await desk.observe()
    words = [row for row in view.elements if row.text]
    assert [row.text for row in words] == ["Edition", "Seven", "April", "Plot", "the curve", "End"]
    group = words[0].id.rpartition("_")[0]
    assert group.startswith("volatile_pre_")
    assert [row.id for row in words] == [f"{group}_{i}" for i in range(len(words))]
    assert all(row.role == "text" and row.bounds for row in words)
    assert not any(row.id == "route" or row.role == "link" for row in view.elements)
    assert "NEVER" not in view.model_dump_json()
    assert view.image is None
    for identifier in ("route", words[1].id):
        result = await test_browser_isolated.act(desk, view, "click", identifier)
        assert result.verified == "FAILED"
        assert (await desk.observe()).fingerprint == view.fingerprint
    await desk._page.locator("strong").evaluate("el => el.textContent = 'Eight'")
    assert (await desk.observe()).fingerprint != view.fingerprint


async def test_inline_fragments_share_the_same_privacy_scan(desk: PlaywrightBackend) -> None:
    await desk.observe()
    assert desk._page
    await desk._page.set_content(
        STYLE
        + """<pre>Password: <span><b>VIOLET-SIGNAL</b></span></pre>
        <pre>ALPHA<a href="/detail">BRAVO</a>CHARLIE</pre>
        <pre>Start
S123<em>4567A</em>
Finish</pre>"""
    )
    view = await desk.observe()
    assert [e.text for e in view.elements] == [
        "Password:",
        "VIOLET-SIGNAL",
        "ALPHA",
        "BRAVO",
        "CHARLIE",
        "Start",
        "S123",
        "4567A",
        "Finish",
    ]
    privacy = PrivacyFilter(Policy(patterns=["ALPHABRAVOCHARLIE"]), allowed_labels=["PUBLIC"])
    for _ in range(2):
        safe = privacy.sanitize(view, "read")
        assert [row["text"] for row in safe["elements"]] == ["Start", "Finish"]


async def test_rejected_document_cannot_escape_through_a_child_or_label(
    desk: PlaywrightBackend,
) -> None:
    await desk.observe()
    assert desk._page
    # The horizontal case has a visible midpoint. A center hit alone would
    # reveal the hidden suffix. A separate child is visible in every case.
    start = '<a href="/unsupported">NEVER</a> '
    for case in (
        *(
            f'<pre style="width:19ch;overflow:{mode}">{start}VISIBLE-PREFIX-SECRET-DATA</pre>'
            for mode in ("hidden", "auto", "clip")
        ),
        f'<pre style="height:24px;overflow:hidden">{start}\nNEVER</pre>',
        f'<pre style="white-space:pre-wrap">{start}NEVER</pre>',
        f"<pre contenteditable>{start}NEVER</pre>",
        f'<pre role="button">{start}NEVER</pre>',
        f'<pre>{start}<input type="password" value="NEVER"></pre>',
        f'<pre>{start}<span style="-webkit-text-security:disc">NEVER</span></pre>',
        f'<pre>{start}<span style="color:transparent">NEVER</span></pre>',
        f'<pre>{start}<span style="background:white;color:white">NEVER</span></pre>',
        f'<div style="filter:opacity(0)"><pre>{start}NEVER</pre></div>',
        f'<div style="mask-image:linear-gradient(transparent,transparent)"><pre>{start}</pre></div>',
        f'<style>pre::before {{content:"Password: "}}</style><pre>{start}</pre>',
        f'<pre>{start}<span style="position:absolute;left:2px">NEVER</span></pre>',
        f'<pre>{start}<span aria-hidden="true">NEVER</span></pre>',
        f'<div style="height:24px;overflow:hidden"><pre>{start}\nNEVER</pre></div>',
        '<button aria-labelledby="internal"><pre><span id="internal">NEVER</span></pre></button>',
        f"<pre>{start}" + "x" * 451 + "</pre>",
        f"<pre>{start}" + "<span>" * 10 + "NEVER" + "</span>" * 10 + "</pre>",
    ):
        await desk._page.set_content(STYLE + "<p>Outside</p>" + case)
        view = await desk.observe()
        assert view.image is None
        assert [row.text for row in view.elements if row.text] == ["Outside"], case[:100]
        assert not any(row.role == "link" for row in view.elements)


async def test_document_budget_never_releases_a_partial_group(desk: PlaywrightBackend) -> None:
    await desk.observe()
    assert desk._page
    # Keep every line visible to isolate the per-block privacy scan limit.
    block = "<span>A\nB\nC</span>" * 21 + "<span>X</span>" * 2
    await desk._page.set_content(
        STYLE + '<pre style="font:10px/12px monospace">' + block + "</pre><p>Outside</p>"
    )
    rect = await desk._page.locator("pre").bounding_box()
    assert rect and rect["y"] + rect["height"] < 800
    assert [row.text for row in (await desk.observe()).elements] == ["Outside"]
    await desk._page.locator("pre span").last.evaluate("el => el.remove()")
    view = await desk.observe()
    assert len([row for row in view.elements if row.id.startswith("volatile_pre_")]) == 64

    # A page can hold several independent blocks. If the next block
    # crosses the 160-fragment page budget, none of its text can escape.
    for count, expected in [(32, 160), (33, 128)]:
        blocks = "".join("<pre>" + "Q\n" * size + "</pre>" for size in (64, 64, count))
        await desk._page.set_content(
            STYLE + "<style>pre { font: 8px/10px monospace }</style>"
            '<section style="display:flex;gap:12px">' + blocks + "</section>"
        )
        view = await desk.observe()
        assert len(view.elements) == expected
        assert all(row.id.startswith("volatile_pre_") for row in view.elements)
