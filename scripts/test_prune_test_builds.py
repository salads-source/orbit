"""Exercise the deletion gate only inside a temporary replica of desktop/.build."""

import fcntl
import io
import json
import os
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

from scripts import prune_test_builds as cleaner


class PruneChecks(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.base = self.root / "desktop" / ".build"
        self.enterContext(patch.object(cleaner, "ROOT", self.root))
        self.enterContext(redirect_stdout(io.StringIO()))

    def build(self, name: str) -> Path:
        folder = self.base / name
        out = folder / "out"
        (out / "Products" / "Debug").mkdir(parents=True)
        (out / "Intermediates.noindex").mkdir()
        (folder / "debug").symlink_to("out/Products/Debug")
        (folder / ".lock").touch()
        project = {"path": str(self.root / "desktop"), "name": "Orbit"}
        (folder / "manifest.pif").write_text(
            json.dumps([{"type": "workspace", "contents": project}])
        )
        return out

    def test_preview_then_prune_preserves_main_build(self) -> None:
        keep = self.build("")
        scratch = self.build("voice")
        cleaner.prune(apply=False)
        self.assertTrue(scratch.exists())
        cleaner.prune(apply=True)
        self.assertFalse(scratch.exists())
        self.assertTrue(keep.exists())
        self.assertTrue((scratch.parent / "manifest.pif").exists())

    def test_mismatched_corrupt_or_extra_files(self) -> None:
        foreign, invalid, extra = map(self.build, ("foreign", "invalid", "extra"))
        pif = foreign.parent / "manifest.pif"
        pif.write_text(pif.read_text().replace("desktop", "another"))
        (invalid.parent / "manifest.pif").write_text("[")
        (extra / "keep.txt").touch()
        cleaner.prune(apply=True)
        for folder in (foreign, invalid, extra):
            self.assertTrue(folder.exists())

    def test_symlinks(self) -> None:
        outside = self.root / "outside"
        out = self.build("linked")
        out.rename(outside)
        out.symlink_to(outside)
        other = self.build("nested")
        (other / "PCH").symlink_to(outside)
        cleaner.prune(apply=True)
        self.assertTrue(out.is_symlink())
        self.assertTrue(other.exists())
        self.assertTrue(outside.exists())

    def test_exact_subset_does_not_touch_other_or_unrecognized_builds(self) -> None:
        done, keep, foreign = map(self.build, ("done", "keep", "foreign"))
        (foreign / "note").touch()
        names = frozenset({"done", "foreign", "*", "../keep", str(keep)})
        cleaner.prune(apply=False, only=names)
        self.assertTrue(done.exists())
        cleaner.prune(apply=True, only=frozenset())
        self.assertTrue(done.exists())
        cleaner.prune(apply=True, only=names)
        self.assertFalse(done.exists())
        self.assertTrue(keep.exists())
        self.assertTrue(foreign.exists())

    def test_busy_build(self) -> None:
        active, locked = self.build("active"), self.build("locked")
        (active.parent / ".lock").write_text(str(os.getpid()))
        with (locked.parent / ".lock").open("rb") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX)
            cleaner.prune(apply=True)
            cleaner.prune(apply=True, only=frozenset({"active", "locked"}))
        self.assertTrue(active.exists())
        self.assertTrue(locked.exists())
