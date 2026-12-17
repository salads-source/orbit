"""The second initial root is unavailable to later links and to other sites."""

import asyncio
from collections.abc import AsyncIterator
from contextlib import AsyncExitStack, suppress
from typing import Any

import pytest
from playwright.async_api import CDPSession, Error
from pydantic import ValidationError

from orbit.browser import PlaywrightBackend
from orbit.browser.wire import web_origin, www_alias
from orbit.configuration.run import Run
from orbit.contracts import Action, TargetLost
from orbit.privacy import Policy

ROOT = "https://landing.test"
ALIAS = "https://www.landing.test"
OTHER = "https://third-party.invalid"
CANARY = "RESPONSE-PRIVATE-CANARY"
type Sites = tuple[dict[str, str], dict[str, str], list[str]]


@pytest.fixture
async def sites() -> AsyncIterator[Sites]:
    """Use three distinct loopback origins without external DNS, TLS overrides or a proxy."""
    origins: dict[str, str] = {}
    redirects: dict[str, str] = {}
    requests: list[str] = []

    async def serve(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        try:
            async with asyncio.timeout(3):
                headers = await reader.readuntil(b"\r\n\r\n")
                method, path, _ = headers.partition(b"\r\n")[0].decode("ascii").split()
                if method not in ("GET", "POST") or not path.startswith("/"):
                    return
                address = f"http://127.0.0.1:{writer.get_extra_info('sockname')[1]}{path}"
                requests.append(address)
                if method == "POST":
                    length = next(
                        (
                            int(line.split(b":", 1)[1])
                            for line in headers.splitlines()
                            if line.lower().startswith(b"content-length:")
                        ),
                        0,
                    )
                    if not 0 <= length <= 4096:
                        return
                    await reader.readexactly(length)
                if destination := redirects.get(address):
                    code = "307 Temporary Redirect" if method == "POST" else "302 Found"
                    status = f"{code}\r\nLocation: {destination}"
                    body = b""
                else:
                    status = "200 OK"
                    body = (
                        b'<!doctype html><link rel="icon" href="data:,"><h1>Verified landing</h1>'
                    )
                writer.write(
                    (
                        f"HTTP/1.1 {status}\r\nConnection: close\r\nCache-Control: no-store\r\n"
                        f"X-Synthetic: {CANARY}\r\n"
                        f"Content-Type: text/html\r\nContent-Length: {len(body)}\r\n\r\n"
                    ).encode("ascii")
                    + body
                )
                await writer.drain()
        except (
            ValueError,
            TimeoutError,
            OSError,
            asyncio.IncompleteReadError,
            asyncio.LimitOverrunError,
        ):
            pass
        finally:
            writer.close()
            with suppress(OSError):
                await writer.wait_closed()

    async with AsyncExitStack() as stack:
        for name in (ROOT, ALIAS, OTHER):
            server = await stack.enter_async_context(
                await asyncio.start_server(serve, "127.0.0.1", 0, limit=16384)
            )
            origins[name] = f"http://127.0.0.1:{server.sockets[0].getsockname()[1]}"
        yield origins, redirects, requests


def test_require_two_exact_initial_grants() -> None:
    policy = Policy(allowed_origins=[ALIAS, ROOT])
    spec = Run(
        target="web",
        url=ROOT,
        goal="Read",
        mode="autonomous",
        allow_www_redirect=True,
        policy=policy,
    )
    assert spec.allow_www_redirect
    for origins in ([], [ROOT], [ROOT, ROOT], [ROOT, "https://shop.landing.test"]):
        with pytest.raises(ValidationError):
            Run(
                target="web",
                url=ROOT,
                goal="Read",
                allow_www_redirect=True,
                policy=Policy(allowed_origins=origins),
            )
    with pytest.raises(ValidationError):
        Run(
            target="web",
            url=ROOT,
            goal="Read",
            allow_www_redirect=True,
            policy=policy.model_copy(update={"hidden_ids": ["protected"]}),
        )
    with pytest.raises(ValidationError):
        Run(target="web", url=ROOT + "/sales", goal="Read", allow_www_redirect=True, policy=policy)


def redirect_response(location: str, **options: Any) -> dict[str, Any]:
    return {
        "resourceType": "Document",
        "frameId": "main",
        "request": {"url": ROOT + "/", "method": "GET"},
        "responseStatusCode": 302,
        "responseHeaders": [
            {"name": "Set-Cookie", "value": CANARY},
            {"name": "loCaTioN", "value": location},
        ],
        **options,
    }


def test_only_first_root_get_response_can_claim_the_alias() -> None:
    for code in (301, 302, 303, 307, 308):
        backend = PlaywrightBackend("web", ROOT, True, allow_www_redirect=True)
        backend._opening_frame = "main"
        assert backend._allow_response(redirect_response(ALIAS + "/", responseStatusCode=code))
        assert backend._origin == ALIAS
        assert not backend._allow_response(
            redirect_response(ROOT + "/", request={"url": ALIAS + "/", "method": "GET"})
        )
    for first in (
        redirect_response("/intermediate"),
        redirect_response("", responseStatusCode=200),
    ):
        backend = PlaywrightBackend("web", ROOT, True, allow_www_redirect=True)
        backend._opening_frame = "main"
        assert backend._allow_response(first)
        assert not backend._allow_response(redirect_response(ALIAS + "/"))


def test_ambiguous_or_unrelated_redirects_never_expand_scope() -> None:
    for invalid in (
        redirect_response(ALIAS, resourceType="Script"),
        redirect_response(ALIAS, frameId="subframe"),
        redirect_response(ALIAS, request={"url": ROOT + "/", "method": "POST"}),
        redirect_response(ALIAS, request={"url": ROOT + "/later", "method": "GET"}),
        redirect_response(ALIAS, redirectedRequestId="prior"),
        redirect_response(ALIAS, responseStatusCode=300),
        redirect_response(ALIAS, responseStatusCode=True),
        redirect_response(ALIAS, responseHeaders=None),
        redirect_response(ALIAS, responseHeaders=[]),
        redirect_response(
            ALIAS,
            responseHeaders=[
                {"name": "Location", "value": ROOT},
                {"name": "location", "value": OTHER},
            ],
        ),
        redirect_response("//third-party.invalid"),
        redirect_response("///third-party.invalid"),
        redirect_response("https://test@landing.test"),
        redirect_response("javascript:void(0)"),
        redirect_response("/\\third-party.invalid"),
        redirect_response("/\t/third-party.invalid"),
        redirect_response(ALIAS + "/?secret=" + CANARY),
    ):
        backend = PlaywrightBackend("web", ROOT, True, allow_www_redirect=True)
        backend._opening_frame = "main"
        assert not backend._allow_response(invalid)
        assert backend._origin == ROOT and CANARY not in repr(vars(backend))


@pytest.mark.integration
@pytest.mark.parametrize(
    "redirect,grant,success",
    [
        (ALIAS + "/", True, True),
        (None, True, True),
        (ALIAS + "/", False, False),
        (ALIAS + "/elsewhere", True, False),
        (OTHER + "/", True, False),
        (ALIAS + "/?test=1", True, False),
        (ROOT + "/hop", True, False),
    ],
)
async def test_one_root_redirect(
    redirect: str | None,
    grant: bool,
    success: bool,
    monkeypatch: pytest.MonkeyPatch,
    sites: Sites,
) -> None:
    origins, redirects, requested = sites
    root, alias = origins[ROOT], origins[ALIAS]
    if redirect:
        host = web_origin(redirect)
        redirects[root + "/"] = origins[host] + redirect.removeprefix(host)
        if redirect == ROOT + "/hop":
            redirects[root + "/hop"] = alias + "/"

    # Substitute only the test origins. The policy checks, browser context,
    # request/redirect events, response, navigation and observation are real.
    def loopback_alias(url: str) -> str | None:
        assert url == root
        permitted = www_alias(ROOT)
        return origins[permitted] if permitted else None

    monkeypatch.setattr("orbit.browser.isolated.www_alias", loopback_alias)
    backend = PlaywrightBackend("web", root, True, allow_www_redirect=grant)
    try:
        if not success:
            with pytest.raises(TargetLost):
                await backend.observe()
            assert requested.count(root + "/") == 1
            assert all(web_origin(address) == root for address in requested), requested
            return
        view = await backend.observe()
        assert view.origin == (alias if redirect else root)
        assert CANARY not in view.model_dump_json()
        assert requested == ([root + "/", alias + "/"] if redirect else [root + "/"])
        assert any(item.text == "Verified landing" for item in view.elements)
        # Going to the other granted origin later is forbidden in both directions.
        action = Action(
            action="navigate",
            value=root if redirect else alias,
            observation_id="o",
            expected_result="Try the alternate origin",
        )
        receipt = await backend.execute(action, view.generation, view.fingerprint)
        assert receipt.verified == "FAILED"
        assert (await backend.observe()).origin == view.origin
        assert requested == ([root + "/", alias + "/"] if redirect else [root + "/"])
    finally:
        await backend.close()


@pytest.mark.integration
@pytest.mark.parametrize("worker", [False, True])
async def test_same_origin_subresource_redirects_only(sites: Sites, worker: bool) -> None:
    origins, redirects, requested = sites
    root, outside = origins[ROOT], origins[OTHER]
    redirects[root + "/relative"] = "/next"
    redirects[root + "/next"] = root + "/allowed"
    redirects[root + "/blocked"] = outside + "/private"
    backend = PlaywrightBackend("web", root, True)
    try:
        assert (await backend.observe()).origin == root
        page = backend._page
        assert page
        result = await page.evaluate(
            """async worker => {
                const run = async base => {
                    const check = p => fetch(base+p).then(r => r.status, () => -1);
                    return [await check('/relative'), await check('/blocked')];
                };
                if (!worker) return await run(location.origin);
                const code = 'onmessage=async e=>postMessage(await ('+run+')(e.data))';
                const blob = URL.createObjectURL(new Blob([code], {type:'text/javascript'}));
                const w = new Worker(blob);
                try {
                    return await new Promise((resolve,reject) => {
                        w.onmessage = e => resolve(e.data);
                        w.onerror = () => reject(new Error("Worker failed"));
                        w.postMessage(location.origin);
                    });
                } finally { w.terminate(); URL.revokeObjectURL(blob); }
            }""",
            worker,
        )
        assert result == [200, -1]
        assert requested == [
            root + path for path in ("/", "/relative", "/next", "/allowed", "/blocked")
        ]
        assert (await backend.observe()).origin == root
    finally:
        await backend.close()


@pytest.mark.integration
async def test_post_redirect_never_forwards_form_data_off_site(sites: Sites) -> None:
    origins, redirects, requested = sites
    root, outside = origins[ROOT], origins[OTHER]
    redirects[root + "/inside"] = "/receipt"
    redirects[root + "/send"] = outside + "/leak"
    backend = PlaywrightBackend("web", root, True)
    try:
        await backend.observe()
        page = backend._page
        assert page
        result = await page.evaluate(
            """async marker => {
                const submit = path => fetch(path, {
                    method: 'POST', body: new URLSearchParams({value: marker})
                }).then(r => r.status, () => -1);
                return [await submit('/inside'), await submit('/send')];
            }""",
            CANARY,
        )
        assert result == [200, -1]
        # A CORS failure alone would not prove the body was never sent.
        assert requested == [root + path for path in ("/", "/inside", "/receipt", "/send")]
        assert CANARY not in (await backend.observe()).model_dump_json()
    finally:
        await backend.close()


@pytest.mark.integration
async def test_direct_foreign_embed_is_blocked_without_losing_the_parent(sites: Sites) -> None:
    origins, _, requested = sites
    root, outside = origins[ROOT], origins[OTHER]
    backend = PlaywrightBackend("web", root, True, capture_image=True)
    lost = asyncio.Event()
    backend.on_lost = lost.set
    try:
        before = await backend.observe()
        assert before.image and before.origin == root
        page = backend._page
        assert page
        async with page.expect_event(
            "requestfailed", predicate=lambda r: r.url.startswith(outside)
        ):
            await page.evaluate(
                """url => {
                    const frame = document.createElement("iframe");
                    frame.src = url;
                    document.body.appendChild(frame);
                }""",
                outside + "/unauthorised",
            )
        after = await backend.observe()
        assert after.origin == root and after.generation == before.generation
        assert not after.image and not lost.is_set()
        assert "Verified landing" in [item.text for item in after.elements]
        assert outside not in after.model_dump_json()
        assert requested == [root + "/"]
        # The very same URL is still fatal when it replaces the assigned page.
        with suppress(Error):
            await page.goto(outside + "/unauthorised")
        await asyncio.wait_for(lost.wait(), 3)
        with pytest.raises(TargetLost):
            await backend.observe()
        assert requested == [root + "/"]
    finally:
        await backend.close()


@pytest.mark.integration
@pytest.mark.parametrize("context", ["popup", "iframe"])
async def test_separate_document_cannot_redirect_out_of_scope(sites: Sites, context: str) -> None:
    origins, redirects, requested = sites
    root, outside = origins[ROOT], origins[OTHER]
    redirects[root + "/nested"] = outside + "/forbidden"
    backend = PlaywrightBackend("web", root, True)
    lost = asyncio.Event()
    backend.on_lost = lost.set
    try:
        assert (await backend.observe()).origin == root
        page = backend._page
        assert page
        await page.evaluate(
            """kind => {
                if (kind === 'popup') { window.open('/nested'); return; }
                const frame = document.createElement('iframe');
                frame.src = '/nested';
                document.body.appendChild(frame);
            }""",
            context,
        )
        await asyncio.wait_for(lost.wait(), 3)
        with pytest.raises(TargetLost):
            await backend.observe()
    finally:
        await backend.close()
    assert requested and all(web_origin(item) == root for item in requested), requested


@pytest.mark.integration
async def test_response_hook_failure_never_retries_without_validation(
    sites: Sites, monkeypatch: pytest.MonkeyPatch
) -> None:
    origins, _, requested = sites
    original = CDPSession.send

    async def fail(
        session: CDPSession, method: str, params: dict[str, Any] | None = None
    ) -> dict[str, Any]:
        if method == "Fetch.enable":
            raise Error(CANARY)
        return await original(session, method, params)

    monkeypatch.setattr(CDPSession, "send", fail)
    backend = PlaywrightBackend("web", origins[ROOT], True)
    try:
        for _ in range(2):
            with pytest.raises(TargetLost) as lost:
                await backend.observe()
            assert CANARY not in str(lost.value)
        assert requested == []
        assert not backend._responses and backend._context is None
    finally:
        await backend.close()


@pytest.mark.integration
async def test_cancel_while_a_redirect_is_paused(
    sites: Sites, monkeypatch: pytest.MonkeyPatch
) -> None:
    origins, redirects, requested = sites
    root = origins[ROOT]
    redirects[root + "/"] = "/delayed"
    original = CDPSession.send
    paused = asyncio.Event()

    async def wait(
        session: CDPSession, method: str, params: dict[str, Any] | None = None
    ) -> dict[str, Any]:
        if method == "Fetch.continueRequest":
            paused.set()
            await asyncio.Event().wait()
        return await original(session, method, params)

    monkeypatch.setattr(CDPSession, "send", wait)
    backend = PlaywrightBackend("web", root, True)
    pending = asyncio.create_task(backend.observe())
    try:
        await asyncio.wait_for(paused.wait(), 5)
        pending.cancel()
        with pytest.raises(asyncio.CancelledError):
            await asyncio.wait_for(pending, 1.5)
        assert requested == [root + "/"]
        assert not backend._responses and backend._context is None
    finally:
        pending.cancel()
        await asyncio.gather(pending, return_exceptions=True)
        await backend.close()
