"""The real isolated-world function uses the same limits before and after planning."""

from collections.abc import AsyncIterator

import pytest

from orbit.browser import PlaywrightBackend
from orbit.browser.wire import DEMO
from orbit.contracts import Action, RawView, Stale, Target, Verb

pytestmark = pytest.mark.integration


@pytest.fixture
async def browser() -> AsyncIterator[PlaywrightBackend]:
    backend = PlaywrightBackend("demo", "demo", True)
    try:
        await backend.observe()
        yield backend
    finally:
        await backend.close()


async def fixture(backend: PlaywrightBackend, markup: str) -> RawView:
    page = backend._page
    assert page and page.url == DEMO + "/"
    # Test pages never leave the intercepted local demo. Even an accidentally
    # dispatched event becomes a visible assertion failure, not a submission.
    await page.set_content(
        """<!doctype html><style>body{font:18px system-ui}
        form,div{margin-bottom:12px}a,button,input{margin-right:12px}</style>"""
        + markup
        + '<output id="result">Untouched</output>'
    )
    await page.evaluate("""() => {
        for (const name of ["click","dblclick","submit","input","keydown","change"]) {
            document.addEventListener(name, event => {
                event.preventDefault();
                document.getElementById("result").textContent = name + " " + event.target.id;
            }, true);
        }
    }""")
    return await backend.observe()


async def act(
    backend: PlaywrightBackend, view: RawView, element: str, verb: Verb, value: str | None = None
) -> str:
    action = Action(
        action=verb,
        target=Target(type="element", id=element),
        value=value,
        expected_result="Check the synthetic page",
        observation_id="test",
    )
    return (await backend.execute(action, view.generation, view.fingerprint)).verified


def reasons(view: RawView) -> dict[str, str]:
    raw = view.model_dump_json()
    assert "destination.invalid" not in raw and "PRIVATE" not in raw
    return {e.id: e.write_restriction for e in view.elements if e.write_restriction}


async def test_links_are_readable_but_cannot_mutate(browser: PlaywrightBackend) -> None:
    view = await fixture(
        browser,
        """
      <div><a id="external" href="https://destination.invalid/?key=PRIVATE">Learn more</a>
      <a id="wrapper" href="//destination.invalid/x"><span id="child">Details</span></a></div>
      <div><a id="popup" target="_blank" href="/?value=PRIVATE">New window</a>
      <a id="named" target="sibling" href="/about">Other context</a>
      <a id="file" download href="/notes">Download</a></div>
      <div><a id="credentials" href="https://visitor@demo.orbit.invalid/">Account</a>
      <a id="broken" href="https://[">Broken</a>
      <a id="scheme" href="mailto:marker@destination.invalid">Email</a>
      <a id="local" target="_self" href="/detail.html">Open details</a></div>
    """,
    )
    restrictions = reasons(view)
    assert restrictions == {
        "external": "external_link",
        "wrapper": "external_link",
        "child": "external_link",
        "popup": "new_context",
        "named": "new_context",
        "file": "download",
        "credentials": "external_link",
        "broken": "external_link",
        "scheme": "external_link",
    }
    for identifier in restrictions:
        assert await act(browser, view, identifier, "click") == "FAILED"
    assert await act(browser, view, "child", "double_click") == "FAILED"
    for verb in ("read", "extract", "highlight"):
        assert await act(browser, view, "external", verb) == "VERIFIED"
    assert browser._page
    assert await browser._page.locator("#result").inner_text() == "Untouched"
    assert await act(browser, view, "local", "click") == "VERIFIED"
    assert await browser._page.locator("#result").inner_text() == "click local"


async def test_associated_forms_and_ax_revalidation_keep_restrictions(
    browser: PlaywrightBackend,
) -> None:
    browser.capture_image = True
    view = await fixture(
        browser,
        """
      <form id="external" action="https://destination.invalid/?key=PRIVATE">
        <input id="field" name="action" aria-label="Display name">
        <input id="level" type="range" value="64">
      </form>
      <div><button id="outside" form="external">Send</button>
      <label id="linked" for="field">Display name</label></div>
      <form action="/check">
        <button id="submit" formaction="//destination.invalid/?private=PRIVATE">
          <span id="nested">Save</span>
        </button>
        <button id="window" formtarget="_blank">Open</button>
        <input id="allowed" aria-label="Local query">
      </form>
      <form action="/check" target="another"><button id="elsewhere">Finish</button></form>
    """,
    )
    assert view.image and next(e.role for e in view.elements if e.id == "level") == "slider"
    restricted = reasons(view)
    for identifier in (
        "field",
        "level",
        "outside",
        "linked",
        "submit",
        "nested",
        "window",
        "elsewhere",
    ):
        assert restricted[identifier] == "unsafe_form"
        assert await act(browser, view, identifier, "click") == "FAILED"
    assert await act(browser, view, "field", "type", "denied") == "FAILED"
    assert await act(browser, view, "field", "press", "Enter") == "FAILED"
    assert await act(browser, view, "outside", "read") == "VERIFIED"
    assert browser._page
    assert await browser._page.locator("#result").inner_text() == "Untouched"
    assert "allowed" not in restricted
    assert await act(browser, view, "allowed", "type", "Local") == "VERIFIED"


async def test_base_url_and_effective_targets(browser: PlaywrightBackend) -> None:
    view = await fixture(
        browser,
        """
      <base href="https://destination.invalid/PRIVATE/" target="_blank">
      <div><a id="relative" href="article">Local-looking</a>
      <a id="inherited" href="https://demo.orbit.invalid/details">Inherit</a>
      <a id="local" target="_self" href="https://demo.orbit.invalid/details">Self</a></div>
      <form action="https://demo.orbit.invalid/check"><button id="new">Check</button></form>
      <form target="_self"><button id="named" formaction="process">Submit</button>
      <button id="plain">Default action</button></form>
    """,
    )
    restrictions = reasons(view)
    assert restrictions["relative"] == "external_link"
    assert restrictions["inherited"] == "new_context"
    assert restrictions["new"] == restrictions["named"] == "unsafe_form"
    assert "plain" not in restrictions and "local" not in restrictions
    for identifier in ("relative", "inherited", "new", "named"):
        assert await act(browser, view, identifier, "click") == "FAILED"
    assert await act(browser, view, "local", "click") == "VERIFIED"


async def test_changed_destination_or_base_invalidates_prior_consent(
    browser: PlaywrightBackend,
) -> None:
    view = await fixture(
        browser,
        """
      <base target="_self">
      <form action="/same"><button id="send" formaction="/one">Confirm</button></form>
      <a id="local" href="/next">Next</a>
    """,
    )
    assert browser._page and not reasons(view)
    await browser._page.locator("#send").evaluate("el=>el.formAction='/two?hidden=PRIVATE'")
    with pytest.raises(Stale):
        await act(browser, view, "send", "click")
    current = await browser.observe()
    assert not reasons(current)
    await browser._page.locator("base").evaluate("el=>el.target='_blank'")
    with pytest.raises(Stale):
        await act(browser, current, "local", "click")
    changed = await browser.observe()
    assert reasons(changed)["local"] == "new_context"
    assert await act(browser, changed, "local", "click") == "FAILED"
    assert await browser._page.locator("#result").inner_text() == "Untouched"
