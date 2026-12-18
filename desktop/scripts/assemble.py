"""Assemble a local ad-hoc bundle outside synced folders, then verify the installed copy."""

from __future__ import annotations

import os
import plistlib
import subprocess
import sys
import tempfile
from collections.abc import Iterator
from contextlib import contextmanager
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
if not __package__:
    sys.path.insert(0, str(ROOT))
from scripts.metadata_macos import preserve_quarantine  # noqa: E402

DESKTOP = ROOT / "desktop"
BUILD = ROOT / "build"
FIXTURE = ROOT / "fixtures" / "desktop"


def run(*args: str | Path) -> None:
    subprocess.run(args, check=True)


def copy(source: Path, destination: Path) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    # ditto carries security metadata through the staging boundary.
    run("/usr/bin/ditto", source, destination)


def sign(path: Path) -> None:
    run("/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", path)


def prepare_replacement(target: Path, pending: Path, identifier: str) -> None:
    """Apply the same identity and quarantine checks to direct and staged builds."""
    if target.is_symlink():
        raise RuntimeError("Refusing to replace a linked bundle.")
    if not target.exists():
        return
    if (target / "Contents").is_symlink() or (target / "Contents/Info.plist").is_symlink():
        raise RuntimeError("Refusing to use linked bundle metadata.")
    existing = plistlib.loads((target / "Contents/Info.plist").read_bytes())
    if existing.get("CFBundleIdentifier") != identifier:
        raise RuntimeError("Refusing to replace an unrelated app.")
    for file in (target, *target.rglob("*")):
        if file.is_symlink() or not (file.is_file() or file.is_dir()):
            raise RuntimeError("Refusing to replace an unexpected filesystem object.")
        replacement = pending / file.relative_to(target)
        if replacement.exists():
            preserve_quarantine(file, replacement)


def install(signed: Path, identifier: str) -> None:
    if BUILD.is_symlink():
        raise RuntimeError("A linked build directory is not supported.")
    BUILD.mkdir(exist_ok=True)
    target = BUILD / signed.name
    with tempfile.TemporaryDirectory(prefix="orbit-install-", dir=BUILD) as work:
        pending = Path(work) / signed.name
        backup = Path(work) / "previous"
        copy(signed, pending)
        prepare_replacement(target, pending, identifier)
        if target.exists():
            target.rename(backup)
        try:
            pending.rename(target)
            # File Provider can add FinderInfo after install. Verify signatures without
            # requiring a pristine distribution volume. The staged copy passed strict checks.
            run("/usr/bin/codesign", "--verify", "--deep", target)
        except BaseException:
            if target.exists():
                target.rename(pending)
            if backup.exists():
                backup.rename(target)
            raise
    print(target)


@contextmanager
def signed_bundle(product: str, binary: Path, bundled: bool) -> Iterator[Path]:
    """Yield a private signed copy for packaging or tests. Never install it here."""
    if product not in {"Orbit", "OrbitFixture"}:
        raise ValueError("Unknown local bundle")
    info = (DESKTOP / "Resources" if product == "Orbit" else FIXTURE) / "Info.plist"
    metadata = plistlib.loads(info.read_bytes())
    with tempfile.TemporaryDirectory(prefix="orbit-sign-", dir="/private/tmp") as work:
        bundle = Path(work) / (product + ".app")
        contents = bundle / "Contents"
        copy(binary, contents / "MacOS" / product)
        if product == "Orbit":
            if bundled:
                # Keep debug maps in .build. Linker object records embed absolute checkout paths.
                run("/usr/bin/strip", "-S", contents / "MacOS" / product)
                metadata["OrbitBundledRuntime"] = True
                run(
                    ROOT / "engine/.venv/bin/python",
                    "-I",
                    "-B",
                    ROOT / "scripts/pack_runtime.py",
                    contents / "Resources/OrbitRuntime",
                )
            else:
                metadata["OrbitProjectRoot"] = str(ROOT)
            copy(DESKTOP / ".build/Orbit.icns", contents / "Resources/Orbit.icns")
            helper = BUILD / "whisper/whisper-cli"
            if helper.is_file() and os.access(helper, os.X_OK):
                copy(
                    BUILD / "whisper/THIRD_PARTY_NOTICES.txt",
                    contents / "Resources/Whisper-Notices.txt",
                )
                copy(helper, contents / "Helpers/whisper-cli")
                sign(contents / "Helpers/whisper-cli")
        (contents / "Info.plist").write_bytes(plistlib.dumps(metadata))
        sign(bundle)
        run("/usr/bin/codesign", "--verify", "--deep", "--strict", bundle)
        yield bundle


def assemble(product: str, binary: Path, bundled: bool, *, check: str | None = None) -> None:
    if check is not None and (product != "Orbit" or check not in {"ui-check", "fixture-check"}):
        raise ValueError("Unknown test mode")
    with signed_bundle(product, binary, bundled) as bundle:
        contents = bundle / "Contents"
        if check:
            # A smoke test must not swap out the running app, change its Keychain
            # identity, or leave another Orbit in Launch Services.
            result = subprocess.run(
                [contents / "MacOS/Orbit", "--" + check, "-ApplePersistenceIgnoreState", "YES"],
                timeout=150,
                env={**os.environ, "ORBIT_CHECK_ROOT": str(ROOT)},
            )
            if result.returncode:
                # Preserve the standard skip code for an absent OS grant.
                raise SystemExit(result.returncode)
        else:
            info = plistlib.loads((contents / "Info.plist").read_bytes())
            install(bundle, info["CFBundleIdentifier"])


if __name__ == "__main__":
    arguments = sys.argv[3:]
    if arguments not in ([], ["debug"], ["release"], ["ui-check"], ["fixture-check"]):
        raise ValueError("Unknown build mode")
    assemble(
        sys.argv[1],
        Path(sys.argv[2]).resolve(),
        arguments == ["release"],
        check=arguments[0] if arguments in (["ui-check"], ["fixture-check"]) else None,
    )
