"""Read stable public result rows in an empty browser. No accounts, clicks or playback."""

from __future__ import annotations

import asyncio
import re
import unicodedata
from contextlib import suppress
from dataclasses import dataclass
from typing import Annotated, Any, Self
from urllib.parse import quote, urlsplit

from playwright.async_api import Error, Page, Route, WebSocketRoute, async_playwright
from pydantic import AfterValidator, Field, TypeAdapter, model_validator

from orbit.contracts import Strict
from orbit.privacy import PrivacyBlocked
from orbit.privacy.flow import infer


def _label(text: str) -> str:
    if not 1 <= len(text) <= 200 or any(
        unicodedata.category(c).startswith("C") or c in "\u2028\u2029" for c in text
    ):
        raise ValueError("Invalid display label")
    value = unicodedata.normalize("NFC", " ".join(text.split()))
    if not value or len(value) > 200:
        raise ValueError("Invalid display label")
    return value


def _key(text: str) -> str:
    return unicodedata.normalize("NFC", text.casefold())


_Name = Annotated[str, AfterValidator(_label)]
_ID = Annotated[str, Field(pattern=r"^[A-Za-z0-9]{22}$", min_length=22, max_length=22)]


class CatalogCredit(Strict):
    id: _ID
    name: _Name


class CatalogTrack(Strict):
    id: _ID
    title: _Name
    credits: list[CatalogCredit] = Field(min_length=1, max_length=8)
    album: _Name
    album_id: _ID

    @model_validator(mode="after")
    def unique_credits(self) -> Self:
        if len({c.id for c in self.credits}) != len(self.credits):
            raise ValueError("Repeated credit")
        return self


# A site is defined in code, never decoded from an IPC message. The sampler
# knows only about ordered rows of visible anchors, not the item schema.
@dataclass(frozen=True, slots=True)
class _ResultsSite:
    origin: str
    domains: tuple[str, ...]
    ready_link: str

    def permits(self, url: str) -> bool:
        try:
            parsed = urlsplit(url)
            host = parsed.hostname or ""
            return (
                url.startswith("https://")
                and parsed.netloc == host
                and re.fullmatch(r"(?:[a-z0-9-]+\.)+[a-z]+", host) is not None
                and any(host.endswith("." + domain) for domain in self.domains)
            )
        except ValueError:
            return False

    def allowed_request(self, url: str, method: str, resource: str) -> bool:
        return (
            resource.lower() not in {"image", "font", "media", "websocket", "ping"}
            and method in {"GET", "POST", "OPTIONS"}
            and self.permits(url)
        )


class _Link(Strict):
    href: str = Field(min_length=1, max_length=240)
    text: _Name


_Rows = list[list[_Link]]
_ROWS = TypeAdapter(list[Annotated[list[_Link], Field(min_length=1, max_length=10)]])

# Capture each sample in one DOM turn. Reject overflow or ambiguous base URLs
# instead of silently dropping a second link. Empty headings have no anchors.
_SAMPLE = """
rows => {
  const result = [];
  const visible = el => {
    if (!el.getClientRects().length || getComputedStyle(el).visibility !== 'visible') return false;
    for (let node = el; node; node = node.parentElement) {
      if (getComputedStyle(node).opacity === '0') return false;
    }
    return true;
  };
  for (const row of rows.slice(0, 24)) {
    if (!visible(row)) continue;
    const links = [];
    for (const a of row.querySelectorAll('a[href]')) {
      if (!visible(a)) continue;
      const href = a.getAttribute('href');
      const text = a.innerText;
      if (links.length >= 10 || !href || href.length > 240 || !text || text.length > 200
          || a.closest('[role="row"],tr') !== row
          || a.href !== new URL(href, location.href).href) return null;
      links.push({href, text});
    }
    if (links.length) result.push(links);
    if (result.length === 12) break;
  }
  return result;
}
"""


async def _stable_rows(page: Page, url: str) -> _Rows:
    rows = page.get_by_role("row")

    async def sample() -> _Rows:
        values = _ROWS.validate_python(await rows.evaluate_all(_SAMPLE), strict=True)
        if not values or len(values) > 12 or page.url != url:
            raise ValueError("Unexpected results page")
        return values

    first = await sample()
    await asyncio.sleep(0.35)
    if first != await sample():
        raise ValueError("Results changed")
    return first


async def _deny_socket(socket: WebSocketRoute) -> None:
    await socket.close()


async def _public_rows(site: _ResultsSite, path: str) -> _Rows:
    url = site.origin + path
    if not path.startswith("/") or not site.permits(url):
        raise ValueError("Invalid public destination")
    async with async_playwright() as playwright:
        browser = await playwright.chromium.launch(headless=True, chromium_sandbox=True)
        try:
            context = await browser.new_context(
                locale="en-US", accept_downloads=False, service_workers="block"
            )
            page = await context.new_page()
            session = await context.new_cdp_session(page)
            navigating = False
            invalid = False
            seen = 0

            # Playwright routes cover popups and workers, but are not called
            # again for redirects. Chromium's Fetch domain pauses every hop
            # *before* it leaves the page, preserving native request semantics.
            async def inspect(event: dict[str, Any]) -> None:
                nonlocal invalid, seen
                seen += 1
                if seen > 512:
                    invalid = True
                request = event["request"]
                kind = event["resourceType"]
                allowed = not invalid and site.allowed_request(
                    request["url"], request["method"], kind
                )
                if kind == "Document" and (request["url"] != url or "redirectedRequestId" in event):
                    allowed = False
                params = {"requestId": event["requestId"]}
                try:
                    async with asyncio.timeout(2):
                        if allowed:
                            await session.send("Fetch.continueRequest", params)
                        else:
                            params["errorReason"] = "BlockedByClient"
                            await session.send("Fetch.failRequest", params)
                except (Error, TimeoutError):
                    if not page.is_closed():
                        invalid = True

            async def intercept(route: Route) -> None:
                nonlocal navigating, invalid
                request = route.request
                if invalid or not site.allowed_request(
                    request.url, request.method, request.resource_type
                ):
                    await route.abort()
                    return
                # Requests from another target do not have our CDP guard.
                try:
                    if request.frame != page.main_frame:
                        await route.abort()
                        return
                except Error:
                    await route.abort()
                    return
                if request.is_navigation_request():
                    if navigating or request.url != url or request.method != "GET":
                        invalid = True
                        await route.abort()
                        return
                    navigating = True
                await route.continue_()

            await context.route("**/*", intercept)
            await context.route_web_socket("**/*", _deny_socket)
            session.on("Fetch.requestPaused", inspect)
            await session.send("Fetch.enable", {"patterns": [{"urlPattern": "*"}]})
            response = await page.goto(url, wait_until="domcontentloaded", timeout=10000)
            if not response or not response.ok or response.url != url or not navigating:
                raise ValueError("Results page unavailable")
            await page.wait_for_selector(site.ready_link, state="visible", timeout=10000)
            rows = await _stable_rows(page, url)
            if invalid or not seen or context.pages != [page]:
                raise ValueError("Unexpected navigation")
            return rows
        finally:
            with suppress(Error):
                await browser.close()


_SPOTIFY = _ResultsSite(
    "https://open.spotify.com",
    ("spotify.com", "scdn.co", "spotifycdn.com"),
    "a[href*='/track/']",
)
_REFERENCE = re.compile(r"/(track|artist|album)/([A-Za-z0-9]{22})")


def _tracks(rows: _Rows, title: str, artist: str) -> list[CatalogTrack]:
    references: dict[str, str] = {}
    tracks: dict[str, CatalogTrack] = {}
    for row in rows:
        parts: dict[str, list[tuple[str, str]]] = {"track": [], "artist": [], "album": []}
        for link in row:
            match = _REFERENCE.fullmatch(link.href)
            if not match or references.setdefault(link.href, link.text) != link.text:
                raise ValueError("Ambiguous catalog reference")
            kind, identifier = match.groups()
            parts[kind].append((identifier, link.text))
        if len(parts["track"]) != 1 or len(parts["album"]) != 1:
            raise ValueError("Missing or repeated item reference")
        track_id, name = parts["track"][0]
        release_id, release = parts["album"][0]
        item = CatalogTrack(
            id=track_id,
            title=name,
            credits=[CatalogCredit(id=i, name=n) for i, n in parts["artist"]],
            album=release,
            album_id=release_id,
        )
        if tracks.setdefault(item.id, item) != item:
            raise ValueError("Inconsistent catalog row")
    # Validate *all* sampled evidence, even after the candidate cap is met.
    return [
        item
        for item in tracks.values()
        if _key(item.title) == _key(title)
        and any(_key(c.name) == _key(artist) for c in item.credits)
    ][:6]


async def public_tracks(title: str, artist: str) -> list[CatalogTrack]:
    """Look up one explicitly consented name pair. Cancel propagates to Chromium."""
    try:
        if not isinstance(title, str) or not isinstance(artist, str):
            return []
        title, artist = _label(title), _label(artist)
        query = f"{title} {artist}"
        if (
            not all(any(c.isalnum() for c in part) for part in (title, artist))
            or re.search(r"://|[\\@<>]|(?:^|\s)\.\./", query)
            or infer(query) != {"PUBLIC"}
        ):
            return []
        path = f"/search/{quote(query, safe='')}/tracks"
        async with asyncio.timeout(15):
            rows = await _public_rows(_SPOTIFY, path)
            return _tracks(rows, title, artist)
    except (Error, TimeoutError, PrivacyBlocked, ValueError):
        return []
