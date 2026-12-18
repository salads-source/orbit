"""Opt-in local QA of the generated recording index and its real media files.

Uses a new offline Playwright profile. No Chrome account, installed extension
or developer profile. The files must come from the private Orbit test folder.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
from pathlib import Path
from urllib.parse import urlsplit

from playwright.sync_api import Page, sync_playwright

ROOT = Path(__file__).resolve().parents[1] / "recordings"


def fingerprint(root: Path, name: str, trial: dict) -> dict:
    """Bind a local video to its complete published timeline, including limitations."""
    if not re.fullmatch(r"[A-Za-z0-9_-]+\.mp4", name):
        raise ValueError("Expected a local recording basename")
    path = root / name
    if root.is_symlink() or path.is_symlink() or not path.is_file():
        raise ValueError("The recording is missing or linked")
    with path.open("rb") as stream:
        media = hashlib.file_digest(stream, "sha256").hexdigest()
    timeline = json.dumps(trial, sort_keys=True, separators=(",", ":"), allow_nan=False)
    proof = {
        "media_sha256": media,
        "timeline_sha256": hashlib.sha256(timeline.encode()).hexdigest(),
        "decision": trial.get("evidence", {}).get("kind"),
        "passed": trial["passed"],
        "events": len(trial["steps"]),
        "tagged_events": sum("source" in step for step in trial["steps"]),
    }
    if proof["tagged_events"]:
        sources = [step.get("source") for step in trial["steps"]]
        proof["sources_sha256"] = hashlib.sha256(json.dumps(sources).encode()).hexdigest()
    return proof


def verify_recordings(root: Path, catalogue: dict, manifest: dict) -> None:
    if not catalogue or set(catalogue) != set(manifest):
        raise ValueError("The indexed recordings differ from the reviewed set")
    for name, trial in catalogue.items():
        if fingerprint(root, name, trial) != manifest[name]:
            raise ValueError(f"Video or timeline changed for {name}")


def collection_folder(name: str | None) -> Path:
    if ROOT.is_symlink() or (name is not None and not re.fullmatch(r"[a-zA-Z0-9_-][\w.-]*", name)):
        raise ValueError("Expected a collection in the local recordings directory")
    root = ROOT / name if name else ROOT
    if root.is_symlink() or (root / "index.html").is_symlink():
        raise ValueError("A linked recording collection is not supported")
    return root


def check(page: Page, manifest: dict | None = None, *, collection: str | None = None) -> None:
    root = collection_folder(collection)
    page.set_default_timeout(7000)
    errors: list[str] = []
    page.on("pageerror", lambda _: errors.append("gallery script error"))
    page.on(
        "request",
        lambda request: (
            errors.append("external request") if urlsplit(request.url).scheme != "file" else None
        ),
    )
    page.goto((root / "index.html").as_uri())
    catalogue = json.loads(page.locator("#trials").text_content() or "{}")
    if manifest is not None:
        verify_recordings(root, catalogue, manifest)
        print(f"{len(manifest)} videos and timelines match the reviewed set.")
    assert catalogue and all(
        re.fullmatch(r"[\w-]+\.mp4", name)
        and (root / name).is_file()
        and not (root / name).is_symlink()
        for name in catalogue
    )
    assert page.locator("#list button").count() == len(catalogue)
    clip = page.locator("#clip")
    # Start with a model's most recent native attempt, irrespective of result.
    for native_only in [True, False]:
        choices = [
            name
            for name, trial in catalogue.items()
            if trial.get("evidence", {}).get("kind") == "model"
            and (not native_only or trial.get("native"))
        ]
        if choices:
            break
    default = choices[-1] if choices else next(iter(catalogue))
    assert clip.get_attribute("src") == default, "The opening recording ignores model choice"
    seeks = 0
    bookmark = None
    for index, (name, trial) in enumerate(catalogue.items()):
        entry = page.locator("#list button").nth(index)
        # Identically titled offline and live runs must be distinguishable before selection.
        assert trial["model"] in entry.locator("small").text_content()
        assert trial["model"] in entry.get_attribute("aria-label")
        entry.click()
        page.wait_for_function(
            """name => {
              const clip = document.querySelector("#clip")
              return clip.currentSrc.endsWith('/' + name) && clip.readyState >= 2
                && !clip.seeking && !clip.error && clip.videoWidth > 0
            }""",
            arg=name,
        )
        assert page.locator("#title").text_content() == trial["title"]
        assert trial["model"] in page.locator("#context").text_content()
        assert name in page.locator("#context").text_content()
        assert page.locator("#file").get_attribute("href") == name
        assert page.locator("#file").get_attribute("aria-label") == "Open " + name
        assert page.locator("#goal").text_content() == trial["goal"]
        checked = trial.get("commandSession") is True
        assert ("checkpoints" in page.locator("#stepsTitle").inner_text().lower()) == checked
        assert page.locator("#steps button").count() == len(trial["steps"])
        assert page.locator("#verdict").inner_text().lower() == (
            "test passed" if trial["passed"] else "test failed"
        )
        assert page.locator("#fault").is_hidden()
        if trial.get("evidence"):
            assert page.locator("#decision").text_content() == trial["evidence"]["decision"]
            assert page.locator("#method").text_content() == trial["evidence"]["limits"]
            if trial["evidence"]["kind"] == "restricted":
                assert page.locator("#source").text_content() == "Constrained model proposals"
        scope = page.locator("#scope").inner_text().lower()
        if not trial["steps"]:
            assert "no input" in scope
        elif not any("source" in step for step in trial["steps"]):
            assert "as a whole" in scope
        else:
            assert "individual sources" in scope
        duration = clip.evaluate("el => el.duration")
        assert abs(duration - trial["duration"]) < 0.15, name
        for step, item in enumerate(trial["steps"]):
            button = page.locator("#steps button").nth(step)
            if item["at"] >= 180:
                assert button.is_disabled()
                continue
            button.click()
            assert page.url.endswith(f"#{name[:-4]}/{step + 1}")
            page.wait_for_function(
                """t => {
                    const v = document.getElementById('clip')
                    return !v.seeking && v.readyState >= 2 && v.currentTime >= t - .001 &&
                         v.currentTime <= t + .10
                }""",
                arg=item["at"],
            )
            assert clip.evaluate("el => el.paused")
            bookmark = (name, step + 1, item["at"])
            seeks += 1
        print(name, len(trial["steps"]), round(duration, 2))
    if bookmark is not None:
        name, number, timestamp = bookmark
        # A local link should survive a fresh visit, including an initial metadata wait.
        page.goto("about:blank")
        page.goto((root / "index.html").as_uri() + f"#{name[:-4]}/{number}")
        page.wait_for_function(
            """([name, t]) => {
              const v = document.getElementById('clip')
              return v.currentSrc.endsWith('/' + name) && v.paused && !v.seeking &&
                     v.readyState >= 2 && v.currentTime >= t && v.currentTime <= t + .10
            }""",
            arg=[name, timestamp],
        )
        assert page.locator("#steps button[aria-current=step]").count() == 1
        page.goto((root / "index.html").as_uri() + f"#{name[:-4]}/999999")
        page.wait_for_function("name => location.hash === '#' + name", arg=name[:-4])
    for width, height in [(1180, 780), (838, 980), (390, 844), (320, 620)]:
        page.set_viewport_size(dict(width=width, height=height))
        for category, predicate in (
            ("native", lambda t: bool(t.get("native"))),
            ("failed", lambda t: not t["passed"]),
            ("public", lambda t: not t["fixture"]),
            ("local", lambda t: t["fixture"]),
            ("all", lambda t: True),
        ):
            expected = sum(predicate(t) for t in catalogue.values())
            button = page.locator(f'[data-show="{category}"]')
            if not expected:
                assert button.is_disabled()
                continue
            button.click()
            assert page.locator("#list button:visible").count() == expected
            assert page.evaluate("document.documentElement.scrollWidth <= window.innerWidth + 1"), (
                width,
                category,
            )
            assert page.locator(".filter").evaluate("e=>e.scrollWidth<=e.clientWidth+1"), (
                width,
                category,
            )
            controller = page.locator("#controller")
            for source in {t["evidence"]["kind"] for t in catalogue.values() if "evidence" in t}:
                count = sum(
                    predicate(t) and t.get("evidence", {}).get("kind") == source
                    for t in catalogue.values()
                )
                if not count:
                    assert controller.locator(f'option[value="{source}"]').is_disabled()
                    continue
                controller.select_option(source)
                assert page.locator("#list button:visible").count() == count
                assert page.locator("#list button[aria-current]:visible").count() == 1
            controller.select_option("any")
    assert not errors, errors
    print(
        f"{len(catalogue)} media files decoded, {seeks} timestamps checked, four widths, no external requests."
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", type=Path, help="Reviewed media and timeline hashes")
    parser.add_argument("--collection", help="One folder directly under recordings")
    args = parser.parse_args()
    manifest = json.loads(args.manifest.read_text(encoding="utf-8")) if args.manifest else None
    with sync_playwright() as automation:
        browser = automation.chromium.launch(headless=True, channel="chrome")
        try:
            context = browser.new_context(offline=True, service_workers="block")
            check(context.new_page(), manifest, collection=args.collection)
        finally:
            browser.close()
