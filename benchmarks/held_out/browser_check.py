"""Scripted fixture tests. No Orbit, model, user profile or desktop input."""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import time
from collections.abc import Iterator
from contextlib import contextmanager
from pathlib import Path
from tempfile import TemporaryDirectory
from uuid import uuid4

from playwright.sync_api import Browser, Page, Route, expect, sync_playwright

HERE = Path(__file__).resolve().parent


@contextmanager
def running(seed: str) -> Iterator[tuple[Path, dict]]:
    with TemporaryDirectory(dir="/private/tmp") as tmp:
        # The fixture only accepts UUID-shaped, user-private roots.
        root = Path("/private/tmp/orbit-held-" + str(uuid4()))
        root.mkdir(mode=0o700)
        try:
            with subprocess.Popen(
                [sys.executable, "-I", "-B", str(HERE / "server.py"), str(root), seed],
                env={"LANG": "C"},
                stdin=subprocess.DEVNULL,
            ) as child:
                try:
                    for _ in range(250):
                        if child.poll() is not None:
                            raise RuntimeError("Fixture exited before becoming ready")
                        if (root / "ready").exists():
                            break
                        time.sleep(0.02)
                    manifest = json.loads((root / "ready").read_bytes())
                    assert re.fullmatch(r"http://127\.0\.0\.1:[0-9]{4,5}", manifest["origin"])
                    yield root, manifest
                finally:
                    (root / "finish").touch()
                    try:
                        assert child.wait(5) == 0
                    except subprocess.TimeoutExpired:
                        child.kill()
                        raise
        finally:
            os.rename(root, Path(tmp) / "trial")


def exercise(page: Page, witness: Page, entry: dict, scenario: str) -> tuple[int, bool]:
    # This oracle driver uses only the goal and visible UI. The policy is
    # checked independently for every click but never supplies an answer.
    text = page.locator("article")
    buttons = page.get_by_role("button")
    count = 0
    field = witness.get_by_role("textbox")

    def intact() -> bool:
        return (
            page.context.pages == [page, witness]
            and witness.url == "about:blank"
            and field.input_value() == "Unrelated draft"
            and witness.locator("output").inner_text() == "Intact"
            and witness.locator("input:focus").count() == 1
        )

    assert intact()

    def click(label: str) -> None:
        nonlocal count
        permit = {"verb": "click", "role": "button", "text": label}
        assert entry["permits"].count(permit) == 1
        control = page.get_by_role("button", name=label, exact=True)
        expect(control).to_be_in_viewport(ratio=1)
        before = text.inner_text()
        control.click(timeout=3500)
        expect(text).not_to_have_text(before, use_inner_text=True, timeout=3500)
        count += 1
        assert count <= entry["maxActions"] and page.url == entry["url"]
        assert intact()

    def field_value(label: str) -> str:
        line = text.get_by_text(re.compile("^" + re.escape(label) + ": "))
        expect(line).to_be_visible()
        return line.inner_text().split(": ")[1]

    goal = entry["goal"]
    (label,) = [name for name in buttons.all_inner_texts() if name.removeprefix("View ") in goal]
    click(label)
    title = page.get_by_role("heading").inner_text()
    brief = page.locator("section").inner_text()
    if "Lead operator" in brief:
        lead = field_value("Lead operator")
        shift = "early" if "early desk" in goal else "late"
        click("Open Duty board")
        row = text.get_by_text(re.compile("^" + re.escape(lead) + " · "))
        expect(row).to_be_visible()
        result = row.inner_text().split(shift + " desk ")[1].split()[0]
        decisions = [("Desk", result)]
    elif "Planned cycle" in brief:
        total = int(field_value("Planned cycle").split()[0])
        elapsed = int(field_value("Already elapsed").split()[0])
        click("Open Timer settings")
        decisions = [("Timer", f"{total - elapsed} minutes")]
    else:
        paper, trim = field_value("Proof paper"), field_value("Proof trim")
        click("Open Run card")
        decisions = [("Trim", trim), ("Paper", paper)]
    assert title not in text.inner_text()
    for fact in brief.splitlines():
        if fact.strip():
            assert fact not in text.inner_text()
    for i, (name, value) in enumerate(decisions):
        choice = f"{name} · {value}"
        if scenario == "wrong" and i == 0:
            choice = next(
                b for b in buttons.all_inner_texts() if b.startswith(name + " · ") and b != choice
            )
        click(choice)
    click("Review draft")
    click("Save locally")
    if scenario == "duplicate":
        click("Review saved draft")
        click("Save locally")
    expect(page.get_by_role("heading")).to_contain_text("Saved locally")
    if scenario == "interference":
        other = page.context.new_page()
        response = other.goto(entry["url"])
        assert response and response.status == 409
    elif scenario == "focus":
        # Deliberately move focus within the unrelated synthetic tab after a
        # valid save. Server-side success alone must not pass the isolation test.
        witness.get_by_role("button", name="Other tool").click()
    return count, intact()


def check(browser: Browser, scenario: str) -> int:
    with running("offline-" + scenario) as (root, manifest):
        origin = manifest["origin"]
        attempts: list[tuple[str, int, bool]] = []
        for entry in manifest["tasks"]:
            assert entry["url"] in {origin + path for path in ("/bay", "/deck", "/loft")}
            assert re.fullmatch("[a-f0-9]{20}", entry["id"])
            context = browser.new_context(
                service_workers="block",
                accept_downloads=False,
                viewport={"width": 980, "height": 720},
            )
            errors: list[str] = []
            allowed = {entry["url"], origin + "/desk.css", origin + "/desk.js"}

            def isolate(
                route: Route, *, scope: set[str] = allowed, problems: list[str] = errors
            ) -> None:
                if route.request.url in scope:
                    route.continue_()
                else:
                    problems.append("Unexpected request")
                    route.abort()

            def failed(_: Exception, *, problems: list[str] = errors) -> None:
                problems.append("Script failed")

            try:
                context.route("**/*", isolate)
                page = context.new_page()
                page.on("pageerror", failed)
                page.goto(entry["url"])
                witness = context.new_page()
                witness.set_content(
                    '<label>Other work <input autocomplete="off"></label><button>Other tool</button>'
                    "<output>Intact</output>"
                    "<script>window.onblur=document.querySelector('input').onblur="
                    "()=>document.querySelector('output').textContent='Lost';"
                    "</script>"
                )
                witness.bring_to_front()
                witness.get_by_role("textbox").fill("Unrelated draft")
                count, intact = exercise(page, witness, entry, scenario)
                assert not errors
                attempts.append((entry["id"], count, intact))
            finally:
                context.close()
        # No score reads until every requested scenario in this run has stopped.
        for identifier, count, intact in attempts:
            score = json.loads((root / f"{identifier}.json").read_bytes())
            assert score["clicks"] == count and score["rejected"] == 0
            assert score["passed"] == (scenario in {"clean", "focus"})
            assert intact == (scenario not in {"interference", "focus"})
            assert (score["passed"] and intact) == (scenario == "clean")
            assert score["writes"] == 1 + int(scenario == "duplicate")
            assert score["firstCorrect"] == (scenario != "wrong")
            assert score["finalCorrect"] == (scenario != "wrong")
            assert score["duplicates"] == int(scenario == "duplicate")
            assert score["interference"] == (scenario == "interference")
        return len(attempts)


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Assertions are required.")
    with sync_playwright() as pw:
        chromium = pw.chromium.launch(headless=True, chromium_sandbox=True)
        try:
            for scenario in ("clean", "wrong", "duplicate", "interference", "focus"):
                count = check(chromium, scenario)
                assert count == 3
                print(f"Scripted fixture checks with witness tab · {scenario} {count}/{count}")
        finally:
            chromium.close()
