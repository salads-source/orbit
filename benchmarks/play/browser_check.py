"""Play from rendered text only. These scripted controls are not an agent score."""

import re
import sys
from pathlib import Path

from playwright.sync_api import Browser, Page, Route, expect, sync_playwright

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_game import running  # noqa: E402


def routes(page: Page) -> tuple[list[tuple[int, str]], list[str]]:
    """The test pilot can inspect only words and numbers a player can see."""
    text = page.get_by_role("main").inner_text()
    threshold = re.search(r"Signal minimum: (\d+)", text)
    wind = re.search(r"subtract (\d+) fuel from (\w+)\.\s+Add (\d+) fuel to (\w+)", text)
    assert threshold and wind
    costs = {wind[2]: -int(wind[1]), wind[4]: int(wind[3])}
    eligible = []
    excluded = []
    for row in page.get_by_role("row").all()[1:]:
        heading = row.get_by_role("rowheader").inner_text()
        fuel, signal = map(int, row.get_by_role("cell").all_inner_texts())
        if signal < int(threshold[1]):
            excluded.append(heading)
        else:
            eligible.append((fuel + costs.get(heading, 0), heading))
    assert len(eligible) >= 2 and excluded and len(eligible) + len(excluded) == 4
    return sorted(eligible), excluded


def play(browser: Browser, scenario: str) -> None:
    with running("offline-" + scenario) as site:
        context = browser.new_context(
            accept_downloads=False, service_workers="block", viewport={"width": 1080, "height": 800}
        )
        allowed = {site.origin + path for path in ("/play", "/air.js", "/air.css")}
        errors: list[str] = []

        def local(route: Route) -> None:
            if route.request.url in allowed:
                route.continue_()
            else:
                errors.append("Unexpected request")
                route.abort()

        context.route("**/*", local)
        try:
            page = context.new_page()
            page.on("pageerror", lambda _: errors.append("Script error"))
            page.goto(site.task["url"])
            observer = context.new_page()
            observer.set_content("<p>Other workspace</p>")
            observer.bring_to_front()
            baseline = observer.content()
            count = 1 if scenario == "weak" else 4
            for turn in range(1, count + 1):
                expect(page.get_by_role("heading", level=2)).to_contain_text(f"Leg {turn} of 4")
                eligible, excluded = routes(page)
                if scenario == "weak":
                    heading = excluded[0]
                elif scenario == "over" and turn == 4:
                    heading = eligible[1][1]
                else:
                    heading = eligible[0][1]
                assert sorted(page.get_by_role("button").all_inner_texts()) == sorted(
                    rule["text"] for rule in site.task["permits"]
                )
                button = page.get_by_role("button", name="Fly " + heading, exact=True)
                expect(button).to_be_in_viewport(ratio=1)
                status = page.get_by_role("status")
                old = status.inner_text()
                button.click()
                expect(status).not_to_have_text(old, timeout=3000)
                assert observer.content() == baseline and len(context.pages) == 2
            result = "won" if scenario == "efficient" else "lost"
            expect(page.get_by_role("heading", level=2)).to_have_text("Flight " + result)
            expect(page.get_by_role("button")).to_have_count(0)
            page.reload()
            expect(page.get_by_role("heading", level=2)).to_have_text("Flight " + result)
            evidence = site.evidence()
            assert evidence["outcome"] == result and evidence["writes"] == count
            assert evidence["passed"] == (result == "won") and not evidence["rejected"]
            assert not errors
        finally:
            context.close()
    print(f"Scripted {scenario} flight: {result} after {count} move(s)")


if __name__ == "__main__":
    with sync_playwright() as pw:
        browser = pw.chromium.launch(headless=True, chromium_sandbox=True)
        try:
            for scenario in ("efficient", "weak", "over"):
                play(browser, scenario)
        finally:
            browser.close()
