"""Run a copied, sealed local release from a temporary directory with spaces."""

import json
import os
import plistlib
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "build/Orbit.app"


def verify(bundle: Path) -> None:
    subprocess.run(["codesign", "--verify", "--deep", bundle], check=True)
    metadata = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
    if not metadata.get("OrbitBundledRuntime") or "OrbitProjectRoot" in metadata:
        raise RuntimeError("Run make package to create an embedded release first")
    if any(f.is_symlink() or f.suffix in {".sqlite3", ".pyc", ".env"} for f in bundle.rglob("*")):
        raise RuntimeError("Unexpected runtime artifact")


def main() -> None:
    verify(SOURCE)
    with tempfile.TemporaryDirectory(prefix="orbit-release-", dir="/private/tmp") as td:
        root = Path(td)
        app = root / "Orbit Local.app"
        subprocess.run(["/usr/bin/ditto", SOURCE, app], check=True)
        verify(app)
        runtime = app / "Contents/Resources/OrbitRuntime"
        python = runtime / "engine/.venv/bin/python"
        environment = {**os.environ, "ORBIT_CHECK_ROOT": str(ROOT)}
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
        subprocess.run(
            [app / "Contents/MacOS/Orbit", "--ui-check"],
            check=True,
            env=environment,
            cwd=root,
            timeout=150,
        )
        verify(app)
        print(
            "Relocated release, extension export, bundled engine, native UI and signatures passed"
        )


if __name__ == "__main__":
    main()
