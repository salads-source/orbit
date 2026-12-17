"""Exercise native HTML GET form submission using a fresh real loopback browser."""

import asyncio
from collections.abc import AsyncIterator
from contextlib import suppress

import pytest

from orbit.browser import PlaywrightBackend
from orbit.contracts import Action, BrowserReceipt, Receipt, Target, TargetLost, Verb

pytestmark = pytest.mark.integration
SEARCH = """
<form method=get action="/find">
  <fieldset><input type=search name=term placeholder="Look up">
  <button type=submit name=go>Go</button></fieldset>
</form>"""
QUERY = "Café + trees*~"
ENCODED = "Caf%C3%A9+%2B+trees*%7E"
type Site = tuple[PlaywrightBackend, list[str]]


@pytest.fixture
async def site() -> AsyncIterator[Site]:
    visits: list[str] = []

    async def handler(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        try:
            async with asyncio.timeout(3):
                request = await reader.readuntil(b"\r\n\r\n")
                method, path, _ = request.partition(b"\r\n")[0].decode("ascii").split()
                visits.append(method + " " + path)
                code = "200 OK"
                if path.startswith("/jump?"):
                    code = "302 Found\r\nLocation: /changed"
                elif path.startswith("/bad?"):
                    code = "404 Not Found"
                html = '<!doctype html><link rel="icon" href="data:,">'
                html += SEARCH if path == "/" else "<h1>Entries</h1>"
                body = html.encode()
                writer.write(
                    (
                        f"HTTP/1.1 {code}\r\nContent-Type: text/html;charset=utf-8\r\n"
                        f"Content-Length: {len(body)}\r\nConnection: close\r\n\r\n"
                    ).encode("ascii")
                    + body
                )
                await writer.drain()
        except (TimeoutError, OSError, asyncio.IncompleteReadError):
            pass
        finally:
            writer.close()
            with suppress(OSError):
                await writer.wait_closed()

    async with await asyncio.start_server(handler, "127.0.0.1", 0) as server:
        url = f"http://127.0.0.1:{server.sockets[0].getsockname()[1]}/"
        browser = PlaywrightBackend("web", url, True)
        try:
            await browser.observe()
            yield browser, visits
        finally:
            await browser.close()


async def perform(browser: PlaywrightBackend, verb: Verb, value: str | None = None) -> Receipt:
    view = await browser.observe()
    role = "button" if verb == "click" else "textbox"
    field = next(e for e in view.elements if e.role == role)
    action = Action(
        action=verb,
        target=Target(type="element", id=field.id),
        observation_id="view",
        value=value,
        expected_result="Perform exactly one action",
    )
    return await browser.execute(action, view.generation, view.fingerprint)


@pytest.mark.parametrize("enter", [True, False])
@pytest.mark.parametrize("named", [True, False])
async def test_single_get_matches_exact_successful_navigation(
    site: Site, enter: bool, named: bool
) -> None:
    browser, visits = site
    assert browser._page
    if not named:
        await browser._page.evaluate("""() => {
            const input = document.querySelector("input");
            input.type = "text"; input.placeholder = "Quick search";
            document.querySelector("button").removeAttribute("name");
        }""")
    initial = await browser.observe()
    typed = await perform(browser, "type", QUERY)
    assert typed.verified == "VERIFIED" and browser._typed
    assert ENCODED not in repr(browser._typed) and QUERY not in repr(browser._typed)
    sent = await perform(browser, "press", "Enter") if enter else await perform(browser, "click")
    assert isinstance(sent, BrowserReceipt) and sent.verified == "VERIFIED"
    assert sent.generation == initial.generation + 1
    assert visits == [
        "GET /",
        "GET /find?term=" + ENCODED + ("&go=" if named and not enter else ""),
    ]
    assert not browser._typed and not browser._submission
    assert (await browser.observe()).fingerprint == sent.fingerprint
    for output in (
        initial.model_dump_json(),
        typed.model_dump_json(),
        sent.model_dump_json(),
        repr(browser._document),
    ):
        assert QUERY not in output and ENCODED not in output and "/find" not in output


@pytest.mark.parametrize(
    "change",
    [
        "form.method = 'post'",
        "form.removeAttribute('method')",
        "form.action = '/find?preexisting=1'",
        "form.action = '/find#other'",
        "form.insertAdjacentHTML('beforeend', '<input type=hidden name=trace>')",
        "form.insertAdjacentHTML('beforeend', '<input type=password name=secret>')",
        "form.insertAdjacentHTML('beforeend', '<input type=search name=term>')",
        "form.insertAdjacentHTML('beforeend', '<input type=image hidden>')",
        "form.id='table'; form.insertAdjacentHTML('afterend','<input type=image form=table hidden>')",
        "form.insertAdjacentHTML('beforeend', '<button>Other</button>')",
        "button.name = 'term'",
        "button.value = 'extra'",
        "button.formAction = '/other'",
        "button.formMethod = 'post'",
        "button.hidden = true",
        "input.setAttribute('dirname', 'extra')",
        "input.type = 'text'; input.placeholder = 'Details'",
    ],
)
async def test_ambiguous_forms_never_issue_search_evidence(site: Site, change: str) -> None:
    browser, visits = site
    assert browser._page
    await browser._page.evaluate(
        """() => {
        const form = document.forms[0], input = form.querySelector('input');
        const button = form.querySelector('button');
        """
        + change
        + "}"
    )
    typed = await perform(browser, "type", QUERY)
    assert typed.verified == "VERIFIED" and not browser._typed
    assert visits == ["GET /"]


@pytest.mark.parametrize(
    "change",
    [
        "input.value = 'changed'",
        "input.hidden = true",
        "input.type = 'password'",
        "input.name = 'different'",
        "input.replaceWith(input.cloneNode(true))",
        "form.action = '/changed'",
        "form.action = 'https://other.invalid/'",
        "form.insertAdjacentHTML('beforeend', '<input type=hidden name=trace>')",
        "form.insertAdjacentHTML('beforeend', '<input type=password name=secret>')",
        "form.method = 'post'",
        "button.formAction = '/changed'",
        "button.value = 'new'",
    ],
)
async def test_bound_form_or_value_changed_before_review_refuses_dispatch(
    site: Site, change: str
) -> None:
    browser, visits = site
    assert browser._page
    assert (await perform(browser, "type", QUERY)).verified == "VERIFIED"
    assert browser._typed
    await browser._page.evaluate(
        """() => {
        const form = document.forms[0], input = form.querySelector('input');
        const button = form.querySelector('button');
        button.onclick = () => { window.hit = true };
        """
        + change
        + "}"
    )
    result = await perform(browser, "click")
    assert result.verified == "FAILED"
    assert not await browser._page.evaluate("!!window.hit")
    assert visits == ["GET /"]


@pytest.mark.parametrize(
    "change",
    [
        "input.value = 'changed'",
        "form.action = '/changed'",
        "form.action = 'https://other.invalid/'",
        "form.method = 'post'",
        "event.preventDefault(); location.assign('/find?term=Test&go=')",
        "form.insertAdjacentHTML('beforeend','<input type=hidden name=trace>')",
    ],
)
async def test_changed_on_submit_cannot_send_another_request(site: Site, change: str) -> None:
    browser, visits = site
    assert browser._page
    await browser._page.evaluate(
        """() => {
        const form = document.forms[0], input = form.querySelector('input');
        form.onsubmit = event => {"""
        + change
        + "}}"
    )
    assert (await perform(browser, "type", "Test")).verified == "VERIFIED"
    with pytest.raises(TargetLost):
        await perform(browser, "click")
    assert visits == ["GET /"]


@pytest.mark.parametrize("path", ["/jump", "/bad"])
async def test_redirect_or_error_does_not_establish_success(site: Site, path: str) -> None:
    browser, visits = site
    assert browser._page
    await browser._page.evaluate("path => document.forms[0].action = path", path)
    assert (await perform(browser, "type", QUERY)).verified == "VERIFIED"
    with pytest.raises(TargetLost):
        await perform(browser, "press", "Enter")
    assert visits == ["GET /", "GET " + path + "?term=" + ENCODED]


async def test_input_handler_cannot_bind_a_different_search_destination(site: Site) -> None:
    browser, visits = site
    assert browser._page
    await browser._page.evaluate("""() => {
        document.querySelector('input').oninput = () => document.forms[0].action = '/changed';
    }""")
    assert (await perform(browser, "type", "Test")).verified == "VERIFIED"
    assert (await perform(browser, "click")).verified == "FAILED"
    assert visits == ["GET /"]


async def test_formdata_handler_cannot_add_a_value_or_run_during_evidence_collection(
    site: Site,
) -> None:
    browser, visits = site
    assert browser._page
    await browser._page.evaluate("""() => {
        window.calls = 0;
        document.forms[0].onformdata = event => {
            window.calls++;
            event.formData.append("extra", "changed");
        };
    }""")
    assert (await perform(browser, "type", "Example")).verified == "VERIFIED"
    assert await browser._page.evaluate("window.calls") == 0
    with pytest.raises(TargetLost):
        await perform(browser, "click")
    assert visits == ["GET /"]


async def test_pushstate_cannot_simulate_the_exact_url(site: Site) -> None:
    browser, visits = site
    assert browser._page
    await browser._page.evaluate("""() => {
        document.forms[0].onsubmit = event => {
            event.preventDefault(); history.pushState({}, "", "/find?term=Test&go=");
        };
    }""")
    assert (await perform(browser, "type", "Test")).verified == "VERIFIED"
    assert (await perform(browser, "click")).verified == "INCONCLUSIVE"
    assert visits == ["GET /"]


async def test_existing_field_value_cannot_prove_agent_submission(site: Site) -> None:
    browser, visits = site
    assert browser._page
    await browser._page.evaluate("document.querySelector('input').value = 'existing'")
    assert (await perform(browser, "click")).verified == "INCONCLUSIVE"
    assert visits == ["GET /", "GET /find?term=existing&go="]
