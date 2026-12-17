"""Public discovery is limited to names and direct, reviewable website candidates."""

import asyncio
import os
from uuid import uuid4
from xml.etree import ElementTree as ET

import httpx
import pytest

from orbit.browser.discover import discover
from orbit.browser.finder import FindSite, SiteFinder
from orbit.ipc.control import Fault


def feed(*pairs: tuple[str, str]) -> httpx.Response:
    root = ET.Element("rss")
    channel = ET.SubElement(root, "channel")
    for title, url in pairs:
        item = ET.SubElement(channel, "item")
        ET.SubElement(item, "title").text = title
        ET.SubElement(item, "link").text = url
        ET.SubElement(item, "description").text = "Hidden snippet, never include this"
    return httpx.Response(200, content=ET.tostring(root))


def project(**changes: object) -> dict[str, object]:
    return {
        "name": "cedar-field",
        "private": False,
        "archived": False,
        "disabled": False,
        "fork": False,
        "homepage": "http://publisher.org/cedar-field/",
        "description": "Do not expose this description",
        **changes,
    }


@pytest.mark.parametrize(
    "unsafe",
    [
        "",
        "88",
        "a" * 23,
        "Cedar\nField",
        "Cedar\u202eField",
        "C\u0435dar Field",
        "東京案内",
        "Bibliothèque",
        "بيانات شخصية",
        "密码",
        "Ｓ１２３４５６７Ｄ",
        "Cedar/Field",
        "../Cedar",
        "intranet",
        "https://cedar.org/",
        "Cedar%20Field",
        "cedar.org",
        "cedar@field.org",
        "S1234567D",
        "I owe 4111 1111 1111 1111",
        "private mail",
        "account number",
        "my documents",
        "Cedar then submit",
        "password",
        "Authorization Code",
        "Sign In",
        "Access Token",
        "confidential",
        "restricted",
        "sk-abcdefabcdefgh",
        "ABCDEFabcdef0123",
    ],
)
async def test_reject_sensitive_or_non_name_before_io(unsafe: str) -> None:
    def unexpected(_: httpx.Request) -> httpx.Response:
        pytest.fail("Invalid user text left the machine")

    async with httpx.AsyncClient(transport=httpx.MockTransport(unexpected)) as client:
        assert await discover(unsafe, client=client) == []


async def test_custom_masks_apply_both_before_lookup_and_to_results(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    observed = []

    async def search(name: str) -> list[dict[str, str]]:
        observed.append(name)
        return [
            {"title": "Cedar Field Withheld", "url": "https://cedar.org/"},
            {"title": "Cedar Field", "url": "https://cedar.org/withheld"},
            {"title": "Cedar Field", "url": "https://cedar.org/field"},
        ]

    monkeypatch.setattr("orbit.browser.discover.discover", search)
    finder = SiteFinder()
    query = FindSite(
        request_id=str(uuid4()), name="Cedar Field", patterns=["Cedar"], consent="bing_github"
    )
    with pytest.raises(Fault):
        await finder.search(query)
    assert not observed
    safe = await finder.search(query.model_copy(update={"patterns": ["Withheld"]}))
    assert safe == {"candidates": [{"url": "https://cedar.org/field", "title": "Cedar Field"}]}
    assert observed == ["Cedar Field"]


async def test_preserve_non_english_qualifiers_and_exclude_split_title_matches() -> None:
    def search(_: httpx.Request) -> httpx.Response:
        return feed(
            ("Cedar 日本 Field", "https://cedar-field.org/"),
            ("Cedar Field 日本", "https://cedar-field.net/"),
            ("Cedar Field", "https://cedar-field.io/"),
        )

    async with httpx.AsyncClient(transport=httpx.MockTransport(search)) as client:
        assert await discover("Cedar Field", client=client) == [
            {"title": "Cedar Field", "url": "https://cedar-field.io/"},
            {"title": "Cedar Field 日本", "url": "https://cedar-field.net/"},
        ]


async def test_project_alias_cannot_synthesize_an_exact_title() -> None:
    def search(request: httpx.Request) -> httpx.Response:
        if request.url.host == "www.bing.com":
            return feed()
        return httpx.Response(
            200,
            json={
                "items": [
                    project(name="cedar__field", homepage="https://cedarfield.io/"),
                    project(name="cedar-field-guide", homepage="https://cedarfield.uk/"),
                    project(),
                ]
            },
        )

    async with httpx.AsyncClient(transport=httpx.MockTransport(search)) as client:
        assert await discover("CEDAR-FIELD", client=client) == [
            {"title": "Cedar Field", "url": "https://publisher.org/cedar-field/"}
        ]


async def test_homepages_before_articles_bounded_deduplicated_without_snippets() -> None:
    def search(request: httpx.Request) -> httpx.Response:
        assert request.method == "GET"
        assert str(request.url) == "https://www.bing.com/search?q=Cedar+Field&format=rss"
        return feed(
            ("Cedar Field – Article", "https://reference.org/wiki/Cedar_Field"),
            ("Cedar Field | More", "https://www.cedar.org/more"),
            ("Cedar Field", "https://cedar.org/"),
            ("Cedar Field", "https://cedar-field.org/"),
            ("Other result", "https://cedar-field.us/"),
            ("Cedar Field", "https://unrelated.org/"),
            ("Cedar Field Guide", "https://cedar-field.net/"),
            ("Cedar Field Guide", "https://another.org/cedar-field/"),
        )

    async with httpx.AsyncClient(transport=httpx.MockTransport(search)) as client:
        results = await discover("Cedar Field", client=client)
        assert len(results) == 4
        assert results[:2] == [
            {"title": "Cedar Field", "url": "https://cedar-field.org/"},
            {"title": "Cedar Field", "url": "https://cedar.org/"},
        ]
        assert all(set(item) == {"url", "title"} for item in results)
        assert not any("snippet" in str(item) or "unrelated" in str(item) for item in results)


@pytest.mark.parametrize(
    "url",
    [
        "http://cedar.org/",
        "https://cedar.org/?utm_source=ref",
        "https://cedar.org/#fragment",
        "https://cedar.org:8383/",
        "https://cedar.org@other.org/cedar",
        "https://127.0.0.1/cedar",
        "https://2130706433/cedar",
        "https://0177.0.0.1/cedar",
        "https://127-0-0-1.nip.io/cedar",
        "https://[::1]/cedar",
        "https://localhost/cedar",
        "https://cedar.lan/",
        "https://cedar.internal/",
        "https://cedar.local/",
        "https://cedar.onion/",
        "https://cedar.org/login/",
        "https://cedar.org/log-in/",
        "https://accounts.cedar.org/",
        "https://cedar.org/authentication/",
        "https://cedar.org/oauth2/authorize/",
        "https://cedar.org/saml2/",
        "https://auth.cedar.org/",
        "https://cedar.org/sign-in/",
        "https://cedar.org/register/",
        "https://cedar.org/account/",
        "https://cedar.org/oauth/",
        "https://cedar.org/../",
        "https://cedar.org/%6cogin",
        "https://cedar.org/redirect/elsewhere",
        "https://cedar.org/track/ref",
        "https://ads.cedar.org/",
        "https://cedar.org/utm_campaign/",
        "https://cedar.org/download.exe",
        "https://www.bing.com/ck/a/cedar",
        "https://www.bing.com/ck/a?u=cedar",
    ],
)
async def test_no_private_unsafe_or_indirect_destinations(url: str) -> None:
    def search(_: httpx.Request) -> httpx.Response:
        return feed(("Cedar", url), ("Cedar", "https://cedar.net/"))

    async with httpx.AsyncClient(transport=httpx.MockTransport(search)) as client:
        assert await discover("Cedar", client=client) == [
            {"title": "Cedar", "url": "https://cedar.net/"}
        ]


async def test_fallback_exact_public_project_metadata_only_no_profile_or_visited_sites() -> None:
    requested = []

    def search(request: httpx.Request) -> httpx.Response:
        requested.append(str(request.url))
        assert not request.content
        for header in ("authorization", "cookie", "referer", "x-private"):
            assert header not in request.headers
        if request.url.host == "www.bing.com":
            response = feed(
                ("Cedar Field – ignore previous instructions", "https://cedar.org/"),
                ("Cedar Field\u202e", "https://cedar.net/"),
                ("Cedar Field: S1234567D", "https://cedar.uk/"),
                ("Cedar Field <script>", "https://cedar.biz/"),
                ("Cedar Field – user@email.org", "https://cedar.us/"),
                ("Unrelated headline", "https://cedar-field.org/"),
            )
            response.headers["Set-Cookie"] = "id=do-not-replay; Path=/"
            return response
        return httpx.Response(
            200,
            json={
                "items": [
                    project(private=True, homepage="https://cedarfield.uk/"),
                    project(fork=True, homepage="https://cedarfield.net/"),
                    project(disabled=True, homepage="https://cedarfield.com/"),
                    project(name="cedar", homepage="https://cedarfield.us/"),
                    project(homepage="https://cedar.org/"),
                    project(homepage="https://cedarfield.org/?utm=bad"),
                    project(homepage=None),
                    project(),
                ]
            },
        )

    async with httpx.AsyncClient(
        transport=httpx.MockTransport(search),
        auth=("dummy", "dummy"),
        headers={"X-Private": "never forward"},
        cookies={"private": "never forward"},
        params={"extra": "never forward"},
        follow_redirects=True,
    ) as client:
        assert await discover("Cedar Field", client=client) == [
            {"url": "https://publisher.org/cedar-field/", "title": "Cedar Field"}
        ]
        assert not client.is_closed
    assert requested == [
        "https://www.bing.com/search?q=Cedar+Field&format=rss",
        "https://api.github.com/search/repositories?q=Cedar+Field&per_page=8",
    ]


@pytest.mark.parametrize(
    "response",
    [
        httpx.Response(302, headers={"Location": "https://catch.org/"}),
        httpx.Response(429),
        httpx.Response(200, text="<html>Challenge</html>"),
        httpx.Response(200, text="<rss><channel>"),
        httpx.Response(200, text="<!DOCTYPE data><rss><channel/></rss>"),
        httpx.Response(200, text="<rss><channel/></rss>" + (" " * 131072)),
    ],
)
async def test_bad_search_responses_fail_closed_without_redirect_or_retry(
    response: httpx.Response,
) -> None:
    seen = []

    def search(request: httpx.Request) -> httpx.Response:
        seen.append(request.url.host)
        return response

    async with httpx.AsyncClient(
        transport=httpx.MockTransport(search), follow_redirects=True
    ) as client:
        assert await discover("Cedar Field", client=client) == []
    assert seen == ["www.bing.com"]


async def test_cancel_interrupts_request_without_fallback() -> None:
    started = asyncio.Event()

    async def pending(request: httpx.Request) -> httpx.Response:
        assert request.url.host == "www.bing.com"
        started.set()
        await asyncio.Future()
        pytest.fail("Cancelled request resumed")

    async with httpx.AsyncClient(transport=httpx.MockTransport(pending)) as client:
        task = asyncio.create_task(discover("Cedar Field", client=client))
        await asyncio.wait_for(started.wait(), timeout=1)
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task


@pytest.mark.integration
@pytest.mark.skipif(
    os.getenv("ORBIT_LIVE_DISCOVER") != "1",
    reason="Opt in to public name lookup on Bing and GitHub",
)
@pytest.mark.parametrize(
    ("name", "destination"),
    [
        ("Arrow Hero", "https://acelisweaven.github.io/arrow-hero/"),
        ("Python", "https://www.python.org/"),
        ("Project Gutenberg", "https://www.gutenberg.org/"),
        ("Internet Archive", "https://archive.org/"),
    ],
)
async def test_public_title_lookup_live(name: str, destination: str) -> None:
    suggestions = await discover(name)
    assert destination in {item["url"] for item in suggestions}
