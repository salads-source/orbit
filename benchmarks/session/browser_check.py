"""Optional site smoke test with an oracle driver. This is NOT an agent result."""

import sys
from pathlib import Path

from playwright.sync_api import Route, expect, sync_playwright

sys.path.insert(0, str(Path(__file__).resolve().parent))
from scoring import suite  # noqa: E402
from test_suite import SEED, running, successful_path  # noqa: E402


def main() -> None:
    with running() as server, sync_playwright() as pw:
        browser = pw.chromium.launch(headless=True, chromium_sandbox=True)
        paths = set(server.ids) | {"/studio.js", "/studio.css"}
        allowed = {server.origin + path for path in paths}
        violations: list[str] = []

        def local(route: Route) -> None:
            if route.request.url in allowed:
                route.continue_()
            else:
                violations.append("unexpected resource")
                route.abort()

        try:
            # Two fresh contexts, two distinct assignments per context.
            for pair in (suite(SEED)[:2], suite(SEED)[2:]):
                context = browser.new_context(
                    accept_downloads=False,
                    service_workers="block",
                    viewport={"width": 1080, "height": 800},
                )
                context.route("**/*", local)
                pages = [context.new_page(), context.new_page()]
                for page, ex in zip(pages, pair, strict=True):
                    page.on("pageerror", lambda _: violations.append("script failed"))
                    page.goto(server.origin + ex.path)
                    expect(page.get_by_role("heading")).to_be_visible()
                    assert not server.evidence(ex.path)["passed"]
                for i, ex in enumerate(pair):
                    page, other = pages[i], pages[1 - i]
                    other.bring_to_front()
                    previous = other.content()
                    for name in successful_path(ex):
                        status = page.get_by_role("status")
                        before = status.inner_text()
                        if page.get_by_role("textbox").count():
                            field = page.get_by_role("textbox", name="Archive tag", exact=True)
                            field.fill(ex.tag)
                            expect(field).to_have_value(ex.tag)
                        choice = page.get_by_role("button", name=name, exact=True)
                        expect(choice).to_be_in_viewport(ratio=1)
                        choice.click()
                        expect(status).not_to_have_text(before, timeout=2500)
                        expect(page.get_by_role("alert")).not_to_be_visible()
                        assert previous == other.content()
                    if ex.answer:
                        expect(
                            page.get_by_text(f"Collection: {ex.answer}", exact=True)
                        ).to_be_visible()
                    assert server.evidence(ex.path)["passed"]
                    assert page.url == server.origin + ex.path
                assert len(context.pages) == 2
                context.close()
            assert not violations
        finally:
            browser.close()
    print("Four synthetic workflows passed with the scripted browser driver.")


if __name__ == "__main__":
    main()
