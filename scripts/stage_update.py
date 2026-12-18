"""Build verified local release archives without replacing a running Mac app."""

import hashlib
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[1]
if not __package__:
    sys.path.insert(0, str(ROOT))

from desktop.scripts.assemble import signed_bundle  # noqa: E402
from scripts.check_package import check_release, verify_copy  # noqa: E402

PRODUCTS = {"Orbit": "org.orbit.local", "OrbitFixture": "org.orbit.fixture"}


def checksum(archive: Path) -> str:
    with archive.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    return f"{digest}  {archive.name}\n"


def verify_pair(folder: Path, version: str) -> None:
    """Refuse to overwrite a partial, edited or unrelated set of downloads."""
    expected = {f"{name}-macOS-arm64.zip{ext}" for name in PRODUCTS for ext in ("", ".sha256")}
    if folder.is_symlink() or not folder.is_dir() or {p.name for p in folder.iterdir()} != expected:
        raise ValueError("Unexpected contents in the versioned update folder.")
    for path in folder.iterdir():
        if path.is_symlink() or not path.is_file():
            raise ValueError("Expected regular files in the update folder.")
    for product, identifier in PRODUCTS.items():
        archive = folder / f"{product}-macOS-arm64.zip"
        if archive.with_suffix(".zip.sha256").read_text() != checksum(archive):
            raise ValueError(f"{product} archive checksum mismatch.")
        with ZipFile(archive) as package:
            info = plistlib.loads(package.read(f"{product}.app/Contents/Info.plist"))
        if info.get("CFBundleIdentifier") != identifier or (
            product == "Orbit" and info.get("CFBundleShortVersionString") != version
        ):
            raise ValueError(f"Unexpected {product} identity or version.")


def publish(build: Path, version: str, checked: Path) -> Path:
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("Expected a release version.")
    verify_pair(checked, version)
    parent = build / "updates"
    output = parent / version
    backup = parent / f".{version}.previous"
    if any(p.is_symlink() for p in (build, parent, output, backup)) or backup.exists():
        raise ValueError("Unexpected link or previous staged backup. Check build/updates.")
    parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    # Copy across volumes first. Only the final swap touches a previous update.
    with tempfile.TemporaryDirectory(prefix="stage-", dir=parent) as work:
        pending = Path(work) / version
        shutil.copytree(checked, pending)
        verify_pair(pending, version)
        replacing = output.exists()
        if replacing:
            verify_pair(output, version)
            output.rename(backup)
        try:
            pending.rename(output)
        except BaseException:
            if replacing:
                backup.rename(output)
            raise
        if replacing:
            for asset in checked.iterdir():
                (backup / asset.name).unlink()
            backup.rmdir()
    return output


def archive(app: Path, folder: Path) -> Path:
    target = folder / f"{app.stem}-macOS-arm64.zip"
    subprocess.run(["/usr/bin/ditto", "-c", "-k", "--keepParent", app, target], check=True)
    subprocess.run(["/usr/bin/unzip", "-tq", target], check=True)
    target.with_suffix(".zip.sha256").write_text(checksum(target))
    return target


def main() -> None:
    compiled = ROOT / "desktop/.build"
    with tempfile.TemporaryDirectory(prefix="orbit-stage-", dir="/private/tmp") as work:
        root = Path(work)
        assets = root / "archives"
        assets.mkdir(mode=0o700)
        with signed_bundle("OrbitFixture", compiled / "fixture/OrbitFixture", False) as app:
            fixture = archive(app, assets)
            subprocess.run(["/usr/bin/ditto", "-x", "-k", fixture, root], check=True)
            sample = root / "OrbitFixture.app"
            verify_copy(app, sample)
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", sample], check=True)
        subprocess.run(
            [sample / "Contents/MacOS/OrbitFixture", "--self-test"], check=True, timeout=20
        )
        with signed_bundle("Orbit", compiled / "release/Orbit", True) as app:
            info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
            check_release(app, archive(app, assets))
        output = publish(ROOT / "build", info["CFBundleShortVersionString"], assets)
        print(f"Verified update archives are in {output}. Installed apps were left untouched.")


if __name__ == "__main__":
    main()
