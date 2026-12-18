"""Staging never installs bundles. These tests use only synthetic archives."""

import plistlib
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from zipfile import ZipFile

from scripts import stage_update as stage


class StagingTests(unittest.TestCase):
    def setUp(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.build = root / "build"
        self.source = root / "checked"
        self.source.mkdir()
        self.version = "9.8.7"
        self.updates = self.build / "updates"
        self.ready = self.updates / self.version
        for name in stage.PRODUCTS:
            app = self.build / f"{name}.app"
            app.mkdir(parents=True)
            (app / "live").write_text("already running")
        self.bundle("first")

    def bundle(self, marker: str) -> None:
        for name, identifier in stage.PRODUCTS.items():
            path = self.source / f"{name}-macOS-arm64.zip"
            data = {
                "CFBundleIdentifier": identifier,
                "CFBundleShortVersionString": self.version,
                "test": marker,
            }
            with ZipFile(path, "w") as package:
                package.writestr(f"{name}.app/Contents/Info.plist", plistlib.dumps(data))
            path.with_suffix(".zip.sha256").write_text(stage.checksum(path))

    def stage(self) -> Path:
        return stage.publish(self.build, self.version, self.source)

    def test_replace_archives_without_replacing_applications(self) -> None:
        self.assertEqual(self.stage(), self.ready)
        self.bundle("second")
        self.stage()
        for name in stage.PRODUCTS:
            self.assertEqual((self.build / f"{name}.app/live").read_text(), "already running")
        for path in self.source.iterdir():
            self.assertEqual(path.read_bytes(), (self.ready / path.name).read_bytes())
        self.assertEqual(list(self.updates.iterdir()), [self.ready])

    def test_compare_bundle_contents_even_for_same_size_and_name(self) -> None:
        original = self.build / "Orbit.app"
        other = self.build / "OrbitFixture.app"
        stage.verify_copy(original, other)
        (other / "live").write_text("another release")
        with self.assertRaisesRegex(RuntimeError, "do not match"):
            stage.verify_copy(original, other)

    def test_changed_executability_unexpected_files_and_links_fail(self) -> None:
        original = self.build / "Orbit.app"
        other = self.build / "OrbitFixture.app"
        (other / "live").chmod(0o700)
        with self.assertRaises(RuntimeError):
            stage.verify_copy(original, other)
        (other / "live").chmod(0o600)
        (other / "extra").write_text("stale")
        with self.assertRaises(RuntimeError):
            stage.verify_copy(original, other)
        (other / "extra").unlink()
        (other / "live").unlink()
        (other / "live").symlink_to(original / "live")
        with self.assertRaisesRegex(RuntimeError, "Unexpected object"):
            stage.verify_copy(original, other)

    def test_unrelated_files_are_preserved(self) -> None:
        extra = self.stage() / "notes"
        extra.write_text("do not replace")
        with self.assertRaises(ValueError):
            self.stage()
        self.assertEqual(extra.read_text(), "do not replace")

    def test_reject_mismatched_or_edited_archives(self) -> None:
        for version in ["../9.8.7", "9.8.6", "..", "9.8.7/"]:
            with self.assertRaises(ValueError):
                stage.publish(self.build, version, self.source)
        self.assertFalse(self.updates.exists())
        checksum = self.stage() / "Orbit-macOS-arm64.zip.sha256"
        checksum.write_text("edited")
        with self.assertRaises(ValueError):
            self.stage()
        self.assertEqual(checksum.read_text(), "edited")

    def test_reject_linked_directories_and_archives(self) -> None:
        self.updates.symlink_to(self.source, target_is_directory=True)
        with self.assertRaises(ValueError):
            self.stage()
        self.updates.unlink()
        asset = self.stage() / "Orbit-macOS-arm64.zip"
        asset.unlink()
        asset.symlink_to(self.source / asset.name)
        with self.assertRaises(ValueError):
            self.stage()
        self.assertTrue(asset.is_symlink())

    def test_failed_swap_restores_last_checked_pair(self) -> None:
        output = self.stage()
        before = {p.name: p.read_bytes() for p in output.iterdir()}
        self.bundle("second")
        rename = Path.rename

        def fail_pending(path: Path, target: Path) -> Path:
            if path.parent.name.startswith("stage-"):
                raise OSError("simulated failure")
            return rename(path, target)

        with patch.object(Path, "rename", fail_pending), self.assertRaises(OSError):
            self.stage()
        self.assertEqual(before, {p.name: p.read_bytes() for p in output.iterdir()})
        self.assertEqual(list(self.updates.iterdir()), [output])
