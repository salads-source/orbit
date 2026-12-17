"""Generated control references must pass the same privacy checks as all identifiers."""

import json
import re

import pytest
from playwright.async_api import Route, async_playwright

from orbit.browser.isolated import _PAGE_FUNCTION
from orbit.contracts import RawView
from orbit.privacy import Policy, PrivacyFilter

pytestmark = pytest.mark.integration


async def test_credit_card_like_hash_no_longer_hides_button() -> None:
    # This exact control and origin generated e_0792588782078177733b1715ea3fb8bd.
    # Intercept the request so this test never opens a real service on the port.
    origin = "http://127.0.0.1:61042"
    old = "e_0792588782078177733b1715ea3fb8bd"
    marker = "4111111111111111"

    async def local(route: Route) -> None:
        await route.fulfill(
            content_type="text/html",
            body=(
                "<section><button id=start>Start practice</button>"
                f"<p>{marker}</p><button id=x>Other</button></section>"
            ),
        )

    async with async_playwright() as browser_api:
        browser = await browser_api.chromium.launch()
        try:
            page = await browser.new_page()
            await page.route("**/*", local)
            await page.goto(origin + "/")
            ids = []
            for _ in range(2):
                result = await page.evaluate("(" + _PAGE_FUNCTION + ")", {"origin": origin})
                assert result.pop("framed") is False
                raw = RawView.model_validate(
                    dict(result, generation=1, target="web", source="browser", origin=origin)
                )
                preview = PrivacyFilter(Policy()).sanitize(raw, "test")
                assert marker not in json.dumps(preview)
                row = next(c for c in preview["elements"] if c["text"] == "Start practice")
                ids.append(row["id"])
                assert re.fullmatch(r"e_[0-9a-f]{32}", ids[-1])
                assert ids[-1] != old
                # An untrusted identifier with that pattern is still blocked.
                modified = raw.model_copy(deep=True)
                index = next(i for i, x in enumerate(modified.elements) if x.id == row["id"])
                modified.elements[index] = modified.elements[index].model_copy(update={"id": old})
                protected = PrivacyFilter(Policy()).sanitize(modified, "test")
                assert "Start practice" not in json.dumps(protected)
                assert old not in json.dumps(protected)
                await page.reload()
            assert ids[0] == ids[1]
        finally:
            await browser.close()
