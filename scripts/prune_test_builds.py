"""Remove only SwiftPM products of extra Orbit test builds, preserving the primary build."""

import argparse
import fcntl
import json
import os
import shutil
import stat
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SWIFT_OUTPUTS = {
    "CompilationCache.noindex",
    "Intermediates.noindex",
    "ModuleCache.noindex",
    "PCH",
    "Products",
    "SDKExplicitPrecompiledModules",
    "SDKStatCaches.noindex",
    "v5",
}


def eligible(path: Path) -> bool:
    """Reject linked parents, mismatched projects and unrecognised layouts."""
    if (
        path.parent.parent != ROOT / "desktop" / ".build"
        or path.is_symlink()
        or not path.is_dir()
        or path.resolve() != path
    ):
        return False
    scratch = path.parent
    link = scratch / "debug"
    manifest = scratch / "manifest.pif"
    info = manifest.lstat()
    if (
        path.name != "out"
        or scratch.name == ".build"
        or any(p.stat().st_uid != os.getuid() for p in (path, scratch))
        or not link.is_symlink()
        or os.readlink(link) != "out/Products/Debug"
        or not stat.S_ISREG(info.st_mode)
        or info.st_uid != os.getuid()
        or info.st_size > 8 * 1024 * 1024
        or not (path / "Intermediates.noindex").is_dir()
        or not (path / "Products").is_dir()
        or any(
            p.name not in SWIFT_OUTPUTS or p.is_symlink() or not p.is_dir() for p in path.iterdir()
        )
    ):
        return False
    try:
        workspace = json.loads(manifest.read_bytes())[0]
        project = workspace["contents"]
        return (
            workspace["type"] == "workspace"
            and project["name"] == "Orbit"
            and project["path"] == str(ROOT / "desktop")
        )
    except (ValueError, TypeError, KeyError, IndexError, RecursionError):
        return False


def prune(*, apply: bool, only: frozenset[str] | None = None) -> None:
    if apply and not shutil.rmtree.avoids_symlink_attacks:
        raise SystemExit("A platform with file descriptor based directory removal is required.")
    base = ROOT / "desktop" / ".build"
    for path in sorted(base.glob("*/out")):
        # Compare basenames before accessing manifests. Never interpolate a
        # user string into a deletion path, wildcard or symlink target.
        if only is not None and path.parent.name not in only:
            continue
        try:
            if not eligible(path):
                continue
            lock = path.parent / ".lock"
            info = lock.lstat()
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_size > 16:
                continue
            with os.fdopen(os.open(lock, os.O_RDONLY | os.O_NOFOLLOW), "rb") as handle:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                # SwiftPM can leave the last build's PID in the lock after exit.
                pid = handle.read(17).strip()
                if pid:
                    if not pid.isdigit() or not 1 <= int(pid) < 2**31:
                        continue
                    try:
                        os.kill(int(pid), 0)
                    except ProcessLookupError:
                        pass
                    else:
                        continue
                if not eligible(path):
                    continue
                print("Pruning" if apply else "Would prune", path.relative_to(ROOT))
                if apply:
                    shutil.rmtree(path)
        except OSError:
            continue


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apply", action="store_true", help="Remove after tests have exited")
    parser.add_argument(
        "--only",
        nargs="+",
        metavar="NAME",
        help="Limit to named, idle test builds under desktop/.build",
    )
    args = parser.parse_args()
    prune(apply=args.apply, only=frozenset(args.only) if args.only is not None else None)


if __name__ == "__main__":
    main()
