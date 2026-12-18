"""Exercise installation only under TemporaryDirectory, never in the checkout's build."""

import plistlib
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from zipfile import ZipFile, ZipInfo

from scripts import apply_update as apply
from scripts import stage_update as stage


class UpdateTests(unittest.TestCase):
    def setUp(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.build = root / "test-copy"
        self.build.mkdir()
        self.next = root / "pending"
        self.next.mkdir()
        self.rollback = root / "rollback"
        for name in apply.ASSETS:
            (self.build / name).write_text("old " + name)
            (self.next / name).write_text("new " + name)

    def check_old(self) -> None:
        for name in apply.ASSETS:
            self.assertEqual((self.build / name).read_text(), "old " + name)
            self.assertEqual((self.next / name).read_text(), "new " + name)

    def test_process_check_rejects_running_apps_and_lookup_errors(self) -> None:
        for codes in ((0,), (1, 0), (2,), (1, 2)):
            with self.subTest(codes=codes), patch.object(subprocess, "run") as run:
                run.side_effect = [subprocess.CompletedProcess([], c) for c in codes]
                with self.assertRaises(RuntimeError):
                    apply.require_closed()
                self.assertEqual(run.call_count, len(codes))
        with patch.object(subprocess, "run") as run:
            run.return_value = subprocess.CompletedProcess([], 1)
            apply.require_closed()
            self.assertEqual(
                [c.args[0] for c in run.call_args_list],
                [["/usr/bin/pgrep", "-x", product] for product in stage.PRODUCTS],
            )

    def test_blocked_before_opening_or_replacing_any_asset(self) -> None:
        with patch.object(apply, "require_closed", side_effect=RuntimeError("running")):
            with self.assertRaisesRegex(RuntimeError, "running"):
                apply.install(self.build, "1.0.0")
        self.check_old()
        self.assertFalse((self.build / ".applying-update").exists())

    def test_wrong_build_and_downgrade_are_rejected(self) -> None:
        build = int(
            plistlib.loads((apply.ROOT / "desktop/Resources/Info.plist").read_bytes())[
                "CFBundleVersion"
            ]
        )

        def bundle(folder: Path, revision: int) -> Path:
            info = folder / "Contents/Info.plist"
            info.parent.mkdir(exist_ok=True)
            info.write_bytes(plistlib.dumps({"CFBundleVersion": str(revision)}))
            return folder

        with self.assertRaisesRegex(ValueError, "build number"):
            apply.check_revision(bundle(self.build, build), bundle(self.next, build - 1))
        with self.assertRaisesRegex(ValueError, "newer"):
            apply.check_revision(bundle(self.build, build + 1), bundle(self.next, build))
        apply.check_revision(bundle(self.build, build - 1), self.next)

    def test_joint_replacement_checks_both_apps_and_archive(self) -> None:
        def verify() -> None:
            for name in apply.ASSETS:
                self.assertEqual((self.build / name).read_text(), "new " + name)
                self.assertEqual((self.rollback / name).read_text(), "old " + name)

        apply.swap(self.build, self.next, self.rollback, verify)
        verify()

    def test_failed_check_restores_both_apps_and_archive(self) -> None:
        def refuse() -> None:
            raise RuntimeError("signature failure")

        with self.assertRaisesRegex(RuntimeError, "signature failure"):
            apply.swap(self.build, self.next, self.rollback, refuse)
        self.check_old()

    def test_interrupted_mid_swap_restores_all_old_files(self) -> None:
        rename = Path.rename

        def interrupt(item: Path, target: Path) -> Path:
            if item == self.next / "OrbitFixture.app":
                raise KeyboardInterrupt
            return rename(item, target)

        with patch.object(Path, "rename", interrupt), self.assertRaises(KeyboardInterrupt):
            apply.swap(self.build, self.next, self.rollback, self.fail)
        self.check_old()

    def test_no_unrelated_destinations_or_linked_assets(self) -> None:
        with self.assertRaisesRegex(ValueError, "incomplete or has changed"):
            apply.check_existing_archive(self.build, self.next)
        other = self.build / "other"
        other.write_text("keep")
        (self.build / apply.ARCHIVE).unlink()
        (self.build / apply.ARCHIVE).symlink_to(other)
        with self.assertRaisesRegex(ValueError, "linked"):
            apply.swap(self.build, self.next, self.rollback, self.fail)
        self.assertTrue((self.build / apply.ARCHIVE).is_symlink())
        self.assertEqual(other.read_text(), "keep")
        self.assertEqual((self.build / "Orbit.app").read_text(), "old Orbit.app")

    def test_only_a_single_expected_bundle_is_eligible_for_extraction(self) -> None:
        archive = self.next / apply.ARCHIVE
        for extra, kind in (
            ("Orbit.app/Contents/MacOS/Orbit", stat.S_IFREG),
            ("../Orbit.app/extra", stat.S_IFREG),
            ("Orbit.app/../other", stat.S_IFREG),
            ("Orbit.app/Contents/elsewhere", stat.S_IFLNK),
            ("Another.app/item", stat.S_IFREG),
            ("Orbit.app/contents/info.plist", stat.S_IFREG),
        ):
            with self.subTest(extra=extra):
                metadata = {"CFBundleIdentifier": "org.orbit.local", "CFBundleExecutable": "Orbit"}
                with ZipFile(archive, "w") as out:
                    info = ZipInfo("Orbit.app/Contents/Info.plist")
                    info.external_attr = (stat.S_IFREG | 0o644) << 16
                    out.writestr(info, plistlib.dumps(metadata))
                    member = ZipInfo(extra)
                    member.external_attr = (kind | 0o644) << 16
                    out.writestr(member, "test")
                if extra == "Orbit.app/Contents/MacOS/Orbit":
                    apply.check_archive(archive, "Orbit")
                else:
                    with self.assertRaises(ValueError):
                        apply.check_archive(archive, "Orbit")
