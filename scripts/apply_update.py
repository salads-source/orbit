"""Install a locally staged, closed release in place. Never quit or open an app."""

from __future__ import annotations

import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from collections.abc import Callable
from pathlib import Path
from zipfile import BadZipFile, ZipFile

ROOT = Path(__file__).resolve().parents[1]
if not __package__:
    sys.path.insert(0, str(ROOT))

from desktop.scripts.assemble import copy, prepare_replacement  # noqa: E402
from scripts.check_package import verify, verify_copy  # noqa: E402
from scripts.metadata_macos import preserve_quarantine  # noqa: E402
from scripts.stage_update import PRODUCTS, checksum, verify_pair  # noqa: E402

ARCHIVE = "Orbit-macOS-arm64.zip"
ASSETS = (*(p + ".app" for p in PRODUCTS), ARCHIVE, ARCHIVE + ".sha256")


def require_closed() -> None:
    # Only query the two exact local executable names. This also catches a
    # just-launched process that hasn't registered its application yet.
    for name in PRODUCTS:
        result = subprocess.run(["/usr/bin/pgrep", "-x", name], stdout=subprocess.DEVNULL)
        if result.returncode == 0:
            raise RuntimeError(f"{name} is running. Quit both apps before installing an update.")
        if result.returncode != 1:
            raise RuntimeError("Could not check whether the apps are closed.")


def check_archive(path: Path, name: str) -> None:
    """Only accept a single bundle, including ditto's AppleDouble metadata."""
    with ZipFile(path) as archive:
        members = archive.infolist()
        if len(members) > 20_000 or sum(i.file_size for i in members) > 1_000_000_000:
            raise ValueError("Unexpected release archive size.")
        seen: set[str] = set()
        for item in members:
            parts = item.filename.removesuffix("/").split("/")
            kind = stat.S_IFMT(item.external_attr >> 16)
            if (
                parts[0] != name + ".app"
                or any(part in ("", ".", "..") or "\\" in part for part in parts)
                or item.filename.casefold() in seen
                or kind not in (stat.S_IFREG, stat.S_IFDIR)
                or item.is_dir() != (kind == stat.S_IFDIR)
            ):
                raise ValueError("Unexpected path or file type in the release archive.")
            seen.add(item.filename.casefold())
        info = plistlib.loads(archive.read(f"{name}.app/Contents/Info.plist"))
        if (
            info.get("CFBundleIdentifier") != PRODUCTS[name]
            or info.get("CFBundleExecutable") != name
        ):
            raise ValueError("Unexpected app in release archive.")


def check_existing_archive(build: Path, pending: Path) -> None:
    archive = build / ARCHIVE
    digest = build / (ARCHIVE + ".sha256")
    if archive.is_symlink() or digest.is_symlink():
        raise ValueError("Cannot replace a linked archive.")
    if archive.exists() or digest.exists():
        if not archive.is_file() or not digest.is_file() or digest.read_text() != checksum(archive):
            raise ValueError("The existing release archive is incomplete or has changed.")
        check_archive(archive, "Orbit")
        for item in (archive, digest):
            preserve_quarantine(item, pending / item.name)


def swap(build: Path, pending: Path, previous: Path, check: Callable[[], None]) -> None:
    """The old assets stay on the same filesystem until *both* signatures pass."""
    previous.mkdir()
    saved: list[str] = []
    installed: list[str] = []
    try:
        for name in ASSETS:
            target = build / name
            if target.is_symlink():
                raise ValueError("Refusing to replace a linked update destination.")
            if target.exists():
                target.rename(previous / name)
                saved.append(name)
            (pending / name).rename(target)
            installed.append(name)
        check()
    except BaseException:
        for name in reversed(installed):
            (build / name).rename(pending / name)
        for name in reversed(saved):
            (previous / name).rename(build / name)
        raise


def check_apps(folder: Path, *, strict: bool) -> None:
    verify(folder / "Orbit.app", from_archive=strict)
    options = ["--strict"] if strict else []
    subprocess.run(
        ["/usr/bin/codesign", "--verify", "--deep", *options, folder / "OrbitFixture.app"],
        check=True,
    )


def check_revision(installed: Path, candidate: Path) -> None:
    def revision(path: Path) -> int:
        return int(plistlib.loads(path.read_bytes())["CFBundleVersion"])

    expected = revision(ROOT / "desktop/Resources/Info.plist")
    if revision(candidate / "Contents/Info.plist") != expected:
        raise ValueError(
            "The staged build number differs from this checkout. Run make stage-update."
        )
    if installed.exists() and revision(installed / "Contents/Info.plist") > expected:
        raise ValueError("Refusing to replace a newer installed build.")


def install(build: Path, version: str) -> None:
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("Expected a local release version.")
    source = build / "updates" / version
    if any(p.is_symlink() for p in (build, source.parent, source)):
        raise ValueError("Linked update directories are not supported.")
    require_closed()
    verify_pair(source, version)
    work = build / ".applying-update"
    work.mkdir(mode=0o700)  # A concurrent or interrupted installation needs attention.
    pending, previous = work / "pending", work / "previous"
    try:
        with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="orbit-check-update-") as td:
            root = Path(td)
            snapshot = root / "snapshot"
            copy(source, snapshot)
            verify_pair(snapshot, version)
            for name in PRODUCTS:
                archive = snapshot / f"{name}-macOS-arm64.zip"
                check_archive(archive, name)
                subprocess.run(["/usr/bin/ditto", "-x", "-k", archive, root], check=True)
            check_apps(root, strict=True)
            for name, identifier in PRODUCTS.items():
                bundle = name + ".app"
                candidate = pending / bundle
                copy(root / bundle, candidate)
                verify_copy(root / bundle, candidate)
                prepare_replacement(build / bundle, candidate, identifier)
            check_revision(build / "Orbit.app", pending / "Orbit.app")
            for asset in (ARCHIVE, ARCHIVE + ".sha256"):
                copy(snapshot / asset, pending / asset)
            check_existing_archive(build, pending)
            if (pending / (ARCHIVE + ".sha256")).read_text() != checksum(pending / ARCHIVE):
                raise ValueError("Copied archive does not match the staged release.")
            require_closed()
            swap(build, pending, previous, lambda: check_apps(build, strict=False))
    except BaseException:
        # If rollback itself failed, keep both sets for manual recovery.
        if previous.exists() and any(previous.iterdir()):
            print("Update interrupted. Previous files remain in", previous, file=sys.stderr)
        else:
            shutil.rmtree(work)
        raise
    shutil.rmtree(work)


if __name__ == "__main__":
    if len(sys.argv) != 1:
        raise SystemExit("Use make apply-update from your local checkout.")
    metadata = plistlib.loads((ROOT / "desktop/Resources/Info.plist").read_bytes())
    version = metadata["CFBundleShortVersionString"]
    try:
        install(ROOT / "build", version)
    except (
        BadZipFile,
        KeyError,
        ValueError,
        RuntimeError,
        OSError,
        subprocess.CalledProcessError,
    ) as exc:
        raise SystemExit(f"Update stopped. {exc}") from None
    print(f"Installed Orbit {version} and Orbit Fixture in build/.")
