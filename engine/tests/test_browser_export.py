"""Exercise bundled installation only in a synthetic, temporary application and profile."""

import hashlib
import json
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

from orbit.browser.wire import NATIVE_HOST

ROOT = Path(__file__).resolve().parents[2]
JS = [
    "background/service.js",
    "debugger/current.js",
    "debugger/functions.js",
    "debugger/session.js",
    "messaging/native.js",
    "messaging/protocol.js",
    "popup/popup.js",
]


@pytest.fixture
def package(tmp_path: Path) -> Path:
    app = tmp_path / "Orbit test.app"
    dist = app / "extension" / "dist"
    script = app / "bridge" / "native_messaging" / "register.py"
    script.parent.mkdir(parents=True)
    shutil.copyfile(ROOT / "bridge/native_messaging/register.py", script)
    (app / "engine").symlink_to(ROOT / "engine", target_is_directory=True)
    dist.mkdir(parents=True)
    shutil.copyfile(ROOT / "extension/manifest.json", dist / "manifest.json")
    for name in [*JS, "popup.css", "popup.html", "unrelated.txt"]:
        (dist / name).parent.mkdir(exist_ok=True)
        (dist / name).write_text(name)
    return app


def register(package: Path, export: Path, *, success: bool = True) -> Path:
    profile = package.parent / "Temporary profile"
    result = subprocess.run(
        [
            sys.executable,
            "-I",
            "-B",
            str(package / "bridge/native_messaging/register.py"),
            "--socket",
            str(profile / "socket"),
            "--user-data-dir",
            str(profile),
            "--export-extension",
            str(export),
        ],
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert (result.returncode == 0) is success, result.stderr
    return profile / "NativeMessagingHosts" / NATIVE_HOST


def test_export_then_update_known_resources_only(package: Path) -> None:
    exported = package.parent / "Orbit Extension"
    launcher = register(package, exported)
    assert launcher.exists() and " -I -B " in launcher.read_text()
    assert not (exported / "unrelated.txt").exists()
    assert exported.stat().st_mode & 0o777 == 0o700
    for name in JS:
        assert (exported / name).read_text() == name
    before = exported.stat().st_ino
    register(package, exported)
    assert exported.stat().st_ino == before
    (package / "extension/dist/popup.html").write_text("new popup")
    register(package, exported)
    assert (exported / "popup.html").read_text() == "new popup"
    assert not list(package.parent.glob(".orbit-export-*"))


def test_upgrade_intact_legacy_extension_preserves_identity(package: Path) -> None:
    export = package.parent / "Orbit Extension"
    register(package, export)
    manifest = export / "manifest.json"
    old = json.loads(manifest.read_text())
    old["version"] = "0.1.1"
    manifest.write_text(json.dumps(old))
    (export / "debugger/current.js").unlink()
    receipt = export / "orbit-export.json"
    record = json.loads(receipt.read_text())
    del record["sha256"]["debugger/current.js"]
    record["sha256"]["manifest.json"] = hashlib.sha256(manifest.read_bytes()).hexdigest()
    receipt.write_text(json.dumps(record, sort_keys=True))
    register(package, export)
    updated = json.loads(manifest.read_text())
    assert updated["key"] == old["key"] and updated["version"] != old["version"]
    assert (export / "debugger/current.js").exists()
    assert not list(package.parent.glob(".orbit-export-*"))


def test_modified_or_extra_export_files_block_replacement(package: Path) -> None:
    exported = package.parent / "Orbit Extension"
    launcher = register(package, exported)
    before = launcher.stat().st_ino
    (exported / "example.txt").write_text("Keep this")
    register(package, exported, success=False)
    assert (exported / "example.txt").read_text() == "Keep this"
    (exported / "example.txt").unlink()
    (exported / "popup.css").write_text("local customisation")
    register(package, exported, success=False)
    assert (exported / "popup.css").read_text() == "local customisation"
    assert launcher.stat().st_ino == before


def test_unrelated_symlink_or_signed_destination_refused(package: Path) -> None:
    unrelated = package.parent / "unrelated"
    unrelated.mkdir(mode=0o700)
    (unrelated / "document").write_text("preserve")
    link = package.parent / "link"
    link.symlink_to(unrelated, target_is_directory=True)
    for export in [unrelated, link, link / "child", package / "extension/unpacked"]:
        assert not register(package, export, success=False).exists()
    assert list(unrelated.iterdir()) == [unrelated / "document"]
    assert not (package / "extension/unpacked").exists()


def test_unexpected_bundled_key_refused_before_export(package: Path) -> None:
    (package / "extension/dist/manifest.json").write_text(json.dumps({"key": "ZmFrZQ=="}))
    export = package.parent / "extension"
    assert not register(package, export, success=False).exists()
    assert not export.exists()
