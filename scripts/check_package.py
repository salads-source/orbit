"""Run a copied, sealed local release from a temporary directory with spaces."""

import argparse
import asyncio
import hashlib
import json
import mmap
import os
import plistlib
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "build/Orbit.app"
ARCHIVE = ROOT / "build/Orbit-macOS-arm64.zip"


async def browser_check(root: Path, runtime: Path, python: Path) -> None:
    """Reuse test clients only. All deployed components come from the relocated release."""
    sys.path[:0] = [str(ROOT / "engine/tests"), str(ROOT / "engine/src")]
    from chrome_toolbar import press_toolbar
    from orbit.browser import BrowserHub
    from test_browser_extension import chrome
    from test_chrome_answers import check_first_turn_answer
    from test_chrome_current import check_current_tab
    from test_chrome_delayed import check_delayed_messages
    from test_chrome_new_tab import check_new_tab
    from test_chrome_openai_search import check_openai_search
    from test_process import child

    async with asyncio.timeout(55), child(engine=runtime / "engine", python=python) as client:
        async with chrome(
            BrowserHub(),
            client.path.with_name("browser.sock"),
            root / "Empty Chrome Profile",
            runtime=runtime,
            python=python,
        ) as browser:
            site = await browser.selected()
            await press_toolbar(browser)
            other = await browser.window()
            await other.bring_to_front()
            await other.locator("#search").fill("OTHER-WINDOW")
            targets = await client.wait_for_bindings()
            if len(targets) != 1 or targets[0]["tab_id"] != site["tabId"]:
                raise RuntimeError("Unexpected release browser binding")
            task = await client.call(
                "start",
                mode="background",
                target="chrome:" + targets[0]["id"],
                goal="Click Mark as read",
                verify_text="Message read",
            )
            reviewed = False
            async with asyncio.timeout(14):
                while True:
                    state = (await client.call("snapshot"))["tasks"][0]
                    if state["id"] != task["id"] or "OTHER-WINDOW" in str(state):
                        raise RuntimeError("The release task changed assignment")
                    if state["state"] == "COMPLETED":
                        break
                    if state["state"] == "WAITING_FOR_USER":
                        grant = state.get("confirmation")
                        if (
                            reviewed
                            or not grant
                            or grant["verb"] != "click"
                            or "Mark as read" not in grant["description"]
                            or site["origin"] not in grant["description"]
                        ):
                            raise RuntimeError("Unexpected release action")
                        await client.call(
                            "approve", id=task["id"], nonce=grant["nonce"], allow=True
                        )
                        reviewed = True
                    if state["state"] in {"CANCELLED", "FAILED", "PAUSED"}:
                        raise RuntimeError("Release browser action interrupted")
                    await asyncio.sleep(0.04)
            if (
                not reviewed
                or await browser.page.locator("#message").inner_text() != "Message read"
                or await other.locator("#message").inner_text() == "Message read"
                or await other.locator("#search").input_value() != "OTHER-WINDOW"
                or await other.evaluate("document.activeElement.id") != "search"
            ):
                raise RuntimeError("Release could not verify the assigned window")
    print("Relocated engine, exported MV3, native bridge and background window check passed")
    for mode in ("background", "guide"):
        await check_first_turn_answer(root, mode, runtime, python, second_window=True)
        print(f"Packaged {mode} answer passed with one loopback Responses stream and no input")
    await check_openai_search(root, runtime, python)
    print("Packaged search passed using loopback OpenAI replies and two approved inputs")
    await check_delayed_messages(root, runtime, python)
    print("Packaged background search and delayed inbox passed with one click per button")
    await check_current_tab(root, runtime, python)
    await check_new_tab(root, runtime, python)
    print("Background Chrome opening through an explicit command passed.")
    print("Packaged command bar tab selection passed without manual assignment")


def verify(bundle: Path, *, from_archive: bool = False) -> None:
    # File Provider may attach FinderInfo to the local checkout. The clean
    # distribution must still pass strict verification after extraction.
    options = ["--strict"] if from_archive else []
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", *options, bundle], check=True)
    metadata = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
    if not metadata.get("OrbitBundledRuntime") or "OrbitProjectRoot" in metadata:
        raise RuntimeError("Run make package to create an embedded release first")
    checkout = os.fsencode(ROOT)
    for path in bundle.rglob("*"):
        if path.is_symlink() or path.suffix in {".sqlite3", ".pyc", ".env"}:
            raise RuntimeError("Unexpected runtime artifact")
        if path.is_file() and path.stat().st_size:
            with (
                path.open("rb") as file,
                mmap.mmap(file.fileno(), 0, access=mmap.ACCESS_READ) as data,
            ):
                if data.find(checkout) != -1:
                    raise RuntimeError(f"Embedded source directory in {path.relative_to(bundle)}")


def verify_copy(source: Path, extracted: Path) -> None:
    """Two valid ad-hoc signatures alone cannot rule out a stale ZIP."""

    def manifest(bundle: Path) -> dict[Path, tuple[int, bytes]]:
        if bundle.is_symlink() or not bundle.is_dir():
            raise RuntimeError("Expected an application directory")
        files = {}
        for path in bundle.rglob("*"):
            if path.is_symlink() or not (path.is_file() or path.is_dir()):
                raise RuntimeError("Unexpected object in application bundle")
            if path.is_file():
                with path.open("rb") as stream:
                    digest = hashlib.file_digest(stream, "sha256").digest()
                files[path.relative_to(bundle)] = (path.stat().st_mode & 0o111, digest)
        if not files:
            raise RuntimeError("Empty application bundle")
        return files

    sealed = manifest(source)
    if sealed != manifest(extracted):
        raise RuntimeError("The extracted files do not match the selected local build")
    print(f"Matched {len(sealed)} files and executable flags for {source.stem}")


def check_release(
    source: Path, archive: Path | None = None, *, local_planner: bool = False
) -> None:
    """Run the same check on an installed release or an uninstalled test build."""
    verify(source)
    with tempfile.TemporaryDirectory(prefix="orbit-release-", dir="/private/tmp") as td:
        root = Path(td)
        app = root / "Orbit Local.app"
        if archive is not None:
            subprocess.run(["/usr/bin/ditto", "-x", "-k", archive, root], check=True)
            (root / "Orbit.app").rename(app)
        else:
            subprocess.run(["/usr/bin/ditto", source, app], check=True)
        verify(app, from_archive=archive is not None)
        verify_copy(source, app)
        runtime = app / "Contents/Resources/OrbitRuntime"
        python = runtime / "engine/.venv/bin/python"
        environment = {
            key: value
            for key, value in os.environ.items()
            if key
            in {"HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "TMPDIR", "PLAYWRIGHT_BROWSERS_PATH"}
        }
        environment.update(ORBIT_CHECK_ROOT=str(ROOT), PATH="/usr/bin:/bin:/usr/sbin:/sbin")
        command = [
            python,
            "-I",
            "-B",
            runtime / "bridge/native_messaging/register.py",
            "--user-data-dir",
            root / "Temporary Profile",
        ]
        export = root / "Unpacked Extension"
        subprocess.run([*command, "--export-extension", export], check=True, cwd=root)
        host = root / "Temporary Profile/NativeMessagingHosts/org.orbit.tabs"
        if str(python) not in host.read_text() or str(ROOT) in host.read_text():
            raise RuntimeError("Native host still depends on checkout")
        if json.loads((export / "manifest.json").read_text())["manifest_version"] != 3:
            raise RuntimeError("Invalid Chrome export")
        subprocess.run([*command, "--remove"], check=True, cwd=root)
        if host.exists():
            raise RuntimeError("Registration cleanup failed")
        asyncio.run(browser_check(root, runtime, python))
        check = [app / "Contents/MacOS/Orbit", "--ui-check", "-ApplePersistenceIgnoreState", "YES"]
        if local_planner:
            check.append("--check-local-planner")
        subprocess.run(
            check,
            check=True,
            env=environment,
            cwd=root,
            timeout=150,
        )
        verify(app, from_archive=archive is not None)
        print(
            "Relocated release, extension export, bundled engine, native UI and signatures passed"
        )


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--archive", action="store_true")
    parser.add_argument("--local-planner", action="store_true")
    args = parser.parse_args()
    check_release(SOURCE, ARCHIVE if args.archive else None, local_planner=args.local_planner)


if __name__ == "__main__":
    main()
