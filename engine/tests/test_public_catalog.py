"""Synthetic, offline checks only. No public site, playback, account or model."""

import asyncio
from urllib.parse import quote

import pytest
from playwright.async_api import Route, async_playwright
from pydantic import ValidationError

from orbit.browser import catalog
from orbit.browser.catalog import CatalogCredit, CatalogTrack, _Link, public_tracks

TITLE = "Café Notes"
ARTIST = "Amber Band"


def link(kind: str, letter: str, text: str) -> _Link:
    return _Link(href=f"/{kind}/" + letter * 22, text=text)


def row(letter: str = "L") -> list[_Link]:
    return [
        link("track", letter, TITLE),
        link("artist", "A", ARTIST),
        link("album", "B", "Sample Release"),
    ]


def sample(monkeypatch: pytest.MonkeyPatch, rows: list[list[_Link]]) -> list[str]:
    paths: list[str] = []

    async def capture(site: catalog._ResultsSite, path: str) -> list[list[_Link]]:
        assert site is catalog._SPOTIFY
        paths.append(path)
        return rows

    monkeypatch.setattr(catalog, "_public_rows", capture)
    return paths


def test_references_are_typed_and_strict() -> None:
    credit = CatalogCredit(id="y" * 22, name=ARTIST)
    valid = CatalogTrack(
        id="2" * 22, title=TITLE, credits=[credit], album="New release", album_id="Q" * 22
    ).model_dump()
    for key, bad in [
        ("id", "x" * 21),
        ("id", "_" * 22),
        ("album_id", "y" * 23),
        ("title", "Item\u202e"),
        ("album", "A\nB"),
        ("credits", []),
        ("credits", [credit] * 2),
        ("credits", [CatalogCredit(id=str(i) * 22, name="Band") for i in range(9)]),
        ("uri", "unexpected"),
    ]:
        with pytest.raises(ValidationError):
            CatalogTrack.model_validate({**valid, key: bad})
    with pytest.raises(ValidationError):
        CatalogCredit(id="A" * 22, name="\u200b")


async def test_same_row_exact_match_visible_order_and_cap(monkeypatch: pytest.MonkeyPatch) -> None:
    missing = row("x")
    missing[1] = link("artist", "X", "Amber Bands")
    variant = row("y")
    variant[0] = link("track", "y", TITLE + " (Live)")
    guest = row("G")
    guest.insert(1, link("artist", "H", "Other act"))
    paths = sample(monkeypatch, [missing, variant, guest, guest, *(row(i) for i in "q3Q2maX")])
    matches = await public_tracks("  Cafe\u0301    NOTES  ", "AMBER  Band")
    assert paths == [f"/search/{quote('Café NOTES AMBER Band', safe='')}/tracks"]
    assert [item.id for item in matches] == [letter * 22 for letter in "Gq3Q2m"]
    assert [c.name for c in matches[0].credits] == ["Other act", ARTIST]
    assert matches[0].title == TITLE
    assert matches[0].album_id == "B" * 22
    assert not await public_tracks("Cafe Notes", ARTIST)
    assert not await public_tracks(TITLE, "Amber")


async def test_bad_evidence_cannot_hide_below_cap(monkeypatch: pytest.MonkeyPatch) -> None:
    track, credit, release = row()
    for bad in [
        [track, credit],
        [track, release],
        [credit, release],
        [track, credit, release, track],
        [track, credit, release, credit],
        [track, credit, release, link("album", "Z", "New release")],
        [track, credit, release, link("track", "Y", "Other track")],
        [track, credit, link("album", "B", "Different label")],
        [track, link("artist", "A", "Wrong artist"), release],
        [link("track", "q", TITLE), credit, link("album", "Z", "New release")],
        [link("track", "q", TITLE), link("artist", "Z", "Different act"), release],
    ]:
        sample(monkeypatch, [*(row(i) for i in "q3Q2ma"), bad])
        assert await public_tracks(TITLE, ARTIST) == []
    for href in [
        "https://other.invalid" + track.href,
        track.href + "?tracking=1",
        track.href + "#hash",
        track.href[:-1],
        track.href[:-1] + "_",
        "/other" + track.href,
    ]:
        sample(monkeypatch, [row("X"), [_Link(href=href, text=TITLE), credit, release]])
        assert await public_tracks(TITLE, ARTIST) == []


async def test_local_refusal_before_browser_or_request(monkeypatch: pytest.MonkeyPatch) -> None:
    paths = sample(monkeypatch, [row()])
    for bad in [
        "",
        "    ",
        "a" * 201,
        "A\u200b",
        "A\tB",
        "A\nB",
        "Sample\u2028",
        "A\x00",
        "name@test.invalid",
        "https://test.invalid",
        "../local",
        "S1234567D",
        "private key",
    ]:
        assert await public_tracks(TITLE, bad) == []
        assert await public_tracks(bad, ARTIST) == []
    assert not paths


def test_https_fixed_domain_policy() -> None:
    site = catalog._SPOTIFY
    assert all(
        site.permits(f"https://{host}/asset")
        for host in ["open.spotify.com", "a.b.scdn.co", "c.spotifycdn.com"]
    )
    assert not any(
        site.permits(url)
        for url in [
            "https://evilspotify.com/",
            "https://open.spotify.com.invalid/",
            "https://user@open.spotify.com/",
            "https://open.spotify.com:8888/",
            "http://open.spotify.com/",
            "https://127.0.0.1/",
            "wss://open.spotify.com/socket",
        ]
    )
    url = "https://open.spotify.com/results"
    assert site.allowed_request(url, "GET", "Document")
    assert site.allowed_request(url, "GET", "script")
    assert not site.allowed_request(url, "DELETE", "fetch")
    assert not site.allowed_request("https://other.invalid/resource", "GET", "Script")
    for kind in ["Image", "font", "Media", "WebSocket", "ping"]:
        assert not site.allowed_request(url, "GET", kind)


async def test_cancel_interrupts_lookup_and_releases_it(monkeypatch: pytest.MonkeyPatch) -> None:
    started, closed = asyncio.Event(), asyncio.Event()

    async def wait(*args: object) -> list[list[_Link]]:
        try:
            started.set()
            await asyncio.Event().wait()
            return []
        finally:
            closed.set()

    monkeypatch.setattr(catalog, "_public_rows", wait)
    work = asyncio.create_task(public_tracks(TITLE, ARTIST))
    await asyncio.wait_for(started.wait(), timeout=2)
    work.cancel()
    with pytest.raises(asyncio.CancelledError):
        await work
    assert closed.is_set()


@pytest.mark.integration
async def test_visible_links_stay_on_one_stable_row_without_network() -> None:
    url = "https://fixture.invalid/items"
    anchors = "".join(f'<a href="{item.href}">{item.text}</a>' for item in row())
    markup = (
        '<div role="table"><div role="row">Heading</div>'
        f'<div role="row">{anchors}<a hidden href="/other">Hidden</a></div>'
        f'<div role="row" style="opacity:0">{anchors}</div></div>'
    )

    async def local(route: Route) -> None:
        if route.request.url == url:
            await route.fulfill(status=200, body=markup, content_type="text/html; charset=utf-8")
        else:
            await route.abort()

    async with async_playwright() as driver:
        async with await driver.chromium.launch(headless=True, chromium_sandbox=True) as browser:
            context = await browser.new_context(offline=True, service_workers="block")
            await context.route("**/*", local)
            page = await context.new_page()
            await page.goto(url)
            assert await catalog._stable_rows(page, url) == [row()]
            await page.evaluate(
                """() => setTimeout(() => {
                    document.querySelector('a[href^="/album/"]').href = '/album/' + 'Z'.repeat(22)
                }, 120)"""
            )
            with pytest.raises(ValueError, match="changed"):
                await catalog._stable_rows(page, url)
            await page.evaluate(
                """() => {
                    const anchor = document.querySelector('a[href^="/track/"]');
                    anchor.after(anchor.cloneNode(true));
                }"""
            )
            duplicate = await catalog._stable_rows(page, url)
            with pytest.raises(ValueError, match="repeated"):
                catalog._tracks(duplicate, TITLE, ARTIST)
