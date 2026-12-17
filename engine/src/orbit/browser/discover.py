"""Look up a consented, short public name. Never contact a suggested destination."""

from __future__ import annotations

import asyncio
import json
import re
import xml.etree.ElementTree as ET
from urllib.parse import urlsplit

import httpx

from orbit.browser.wire import opening_origin
from orbit.privacy import PrivacyBlocked
from orbit.privacy.flow import infer

_BING = "https://www.bing.com/search"
_PROJECTS = "https://api.github.com/search/repositories"
_LIMIT = 128 * 1024
_NAME = re.compile(r"[A-Za-z0-9]{1,22}(?:[ '-][A-Za-z0-9]{1,22}){0,6}")
_PATH = re.compile(r"(?:/[A-Za-z0-9][A-Za-z0-9_-]{0,47}){0,5}(?:\.html?)?/?")
_SENSITIVE = re.compile(
    r"\b(?:private|personal|secrets?|internal|tokens?|cookies?|bearer|credentials?|keys?|"
    r"passwords?|passwd|passcodes?|otp|pin|sessions?|auth(?:enticate|entication|orize|orization)?|"
    r"oauth2?|(?:log|sign)[ -]?(?:in|out|on|up)|saml2?|sso|accounts?|inbox|bank|card|"
    r"wallet|billing|payments?|address|phone|email|nric|ssn|username|profile|"
    r"localhost|intranet|admin|dashboard|reset|verify|verification)\b",
    re.I,
)
_INSTRUCTION = re.compile(
    r"\b(?:my|me|open|click|paste|enter|ignore|instructions?|override|allow|approve|"
    r"send|submit|install|delete|upload|download|please|then|visit|find|search)\b",
    re.I,
)
_RESERVED = re.compile(
    r"\b(?:local|localhost|localtest|lan|home|test|example|invalid|corp|onion|arpa|alt|"
    r"redirect|redirector|redir|track|tracking|tracker|out|goto|forward|jump|linkout|"
    r"callback|click|unsubscribe|register|checkout|ads?|adclick|pixel|"
    r"search|ck|go|url|proxy|link|short|affiliate|aff|utm|api)\b",
    re.I,
)


def _public_name(name: str) -> bool:
    return (
        2 <= len(name) <= 70
        and _NAME.fullmatch(name) is not None
        and sum(c.isalpha() for c in name) >= 2
        and sum(c.isdigit() for c in name) <= 4
        and not re.search(r"[a-f0-9]{16}|\b[a-zA-Z0-9]{9,}\d+[a-zA-Z]+", name, re.I)
        and not _SENSITIVE.search(name)
        and not _INSTRUCTION.search(name)
        and infer(name) == {"PUBLIC"}
    )


def _safe_url(url: str) -> bool:
    # No decoding, URL shortening, DNS lookup, tracking wrapper or redirect handling.
    if len(url) > 240 or not url.startswith("https://"):
        return False
    try:
        host = opening_origin(url).removeprefix("https://")
    except ValueError:
        return False
    path = urlsplit(url).path
    visible = url.removeprefix("https://").replace("_", "-")
    return (
        re.fullmatch(r"(?:[a-z0-9-]+\.){1,5}[a-z]{2,24}", host) is not None
        and "xn--" not in host
        and not re.search(r"(?:^|[.-])(?:0x[0-9a-f]+|\d+)[.-]", host)
        and _PATH.fullmatch(path) is not None
        and not _SENSITIVE.search(visible)
        and not _RESERVED.search(visible)
        and not re.search(r"\d{6}|[a-f0-9]{16}|[a-zA-Z0-9]{32}", visible, flags=re.I)
        and infer(visible) == {"PUBLIC"}
    )


def _words(text: str) -> list[str]:
    # Preserve other scripts in result titles. Dropping them can turn a partial
    # match into an apparent exact match for an ASCII name.
    return re.findall(r"[^\W_]+", text.lower())


def _candidates(name: str, pairs: list[tuple[str, str]]) -> list[dict[str, str]]:
    terms = _words(name)
    key = "".join(terms)
    ranked: list[tuple[int, str, str]] = []
    for title, url in pairs:
        if (
            not re.fullmatch(r"[\w .,'’!()&:|–—-]{2,100}", title)
            or _SENSITIVE.search(title)
            or _INSTRUCTION.search(title)
            or infer(title) != {"PUBLIC"}
            or not _safe_url(url)
        ):
            continue
        words = _words(title)
        exact = " ".join(title.split()).lower() == name.lower()
        if not exact and not any(words[i : i + len(terms)] == terms for i in range(len(words))):
            continue
        # A title alone is weak evidence. Require a matching site label or path.
        parts = urlsplit(url)
        domains = {"".join(_words(label)) for label in parts.netloc.split(".")[:-1]}
        paths = {"".join(_words(label)) for label in parts.path.split("/")}
        matches = domains | paths
        if key not in matches and not any(t in matches and len(t) >= 4 for t in terms):
            continue
        score = 8 * exact + 4 * (parts.path in {"", "/"}) + 2 * (key in domains) + (key in paths)
        ranked.append((score, url, " ".join(title.split())))
    results: dict[str, dict[str, str]] = {}
    for _, url, title in sorted(ranked, key=lambda row: row[0], reverse=True):
        site = urlsplit(url).netloc.removeprefix("www.")
        results.setdefault(site, {"url": url, "title": title})
        if len(results) == 4:
            break
    return list(results.values())


async def _request(
    client: httpx.AsyncClient, endpoint: str, params: dict[str, str], media: str
) -> str:
    # Standalone request deliberately skips an injected client's default headers,
    # cookies, query parameters and credentials, even on the second lookup.
    request = httpx.Request(
        "GET",
        endpoint,
        params=params,
        headers={"User-Agent": "Orbit", "Accept": media, "Accept-Encoding": "identity"},
    )
    async with asyncio.timeout(4.5):
        response = await client.send(request, auth=None, follow_redirects=False, stream=True)
        try:
            if (
                response.status_code != 200
                or response.headers.get("content-encoding", "identity") != "identity"
                or int(response.headers.get("content-length", "0")) > _LIMIT
            ):
                raise ValueError("Public search unavailable")
            body = bytearray()
            async for chunk in response.aiter_bytes():
                if len(body) + len(chunk) > _LIMIT:
                    raise ValueError("Public search response too large")
                body.extend(chunk)
            return body.decode("utf-8")
        finally:
            await response.aclose()


async def _lookup(name: str, client: httpx.AsyncClient) -> list[dict[str, str]]:
    # RSS contains direct destination links. Discard every description and snippet.
    feed = await _request(client, _BING, {"q": name, "format": "rss"}, "application/rss+xml")
    if "<!DOCTYPE" in feed or "<!ENTITY" in feed or "\0" in feed:
        return []
    rss = ET.fromstring(feed)
    if rss.tag != "rss" or rss.find("channel") is None:
        return []
    hits = [
        (item.findtext("title") or "", item.findtext("link") or "")
        for item in rss.findall("channel/item")[:20]
        if len(item.findall("title")) == len(item.findall("link")) == 1
        and not item.findall("title/*")
        and not item.findall("link/*")
    ]
    if websites := _candidates(name, hits):
        return websites

    # Only the repository owner's explicit public homepage can supply a URL.
    # Do not construct a site from the owner's name, repository path or README.
    projects = json.loads(
        await _request(client, _PROJECTS, {"q": name, "per_page": "8"}, "application/json")
    )
    if not isinstance(projects, dict) or not isinstance(projects.get("items"), list):
        return []
    pages: list[tuple[str, str]] = []
    for repo in projects["items"][:8]:
        if not isinstance(repo, dict) or any(
            repo.get(field) is not False for field in ("private", "fork", "disabled", "archived")
        ):
            continue
        title, url = repo.get("name"), repo.get("homepage")
        if (
            not isinstance(title, str)
            or not isinstance(url, str)
            or not 2 <= len(title) <= 70
            or not re.fullmatch(r"[a-zA-Z0-9]+(?:[-_][a-zA-Z0-9]+)*", title)
            or _words(title) != _words(name)
        ):
            continue
        # Legacy project metadata can declare HTTP. Offer only its HTTPS equivalent.
        if len(url) > 240:
            continue
        if url.startswith("http://"):
            url = "https://" + url.removeprefix("http://")
        if not any(
            "".join(_words(part)) == "".join(_words(name))
            for part in re.split(r"[./]", url.removeprefix("https://"))
        ):
            continue
        # The label comes from the matched project slug, not an echo of the query.
        heading = title.replace("-", " ").replace("_", " ")
        pages.append((heading.title() if heading.islower() else heading, url))
    return _candidates(name, pages)


async def discover(query: str, *, client: httpx.AsyncClient | None = None) -> list[dict[str, str]]:
    """Return untrusted suggestions for review, never a grant or a verified identity."""
    try:
        if not _public_name(query):
            return []
        if client is not None:
            return await _lookup(query, client)
        async with httpx.AsyncClient(trust_env=False) as isolated:
            return await _lookup(query, isolated)
    except (
        TimeoutError,
        httpx.HTTPError,
        httpx.InvalidURL,
        ValueError,
        ET.ParseError,
        PrivacyBlocked,
        RecursionError,
    ):
        return []
