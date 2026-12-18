"""Check the offline index's evidence handling without videos or browser access."""

import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from scripts import trial_gallery as gallery
from scripts.check_gallery import collection_folder, fingerprint, verify_recordings


class TrialEvidence(unittest.TestCase):
    def test_gallery_uses_only_a_direct_unlinked_collection(self):
        with patch("scripts.check_gallery.ROOT", self.root):
            self.assertEqual(collection_folder(None), self.root)
            folder = self.root / "native-0.1.12"
            folder.mkdir()
            self.assertEqual(collection_folder(folder.name), folder)
            (self.root / "other").symlink_to(folder, target_is_directory=True)
            for name in ["", ".", "..", "/other", "../other", "other", "a/b", ".hidden"]:
                with self.subTest(name=name), self.assertRaises(ValueError):
                    collection_folder(name)
            (folder / "index.html").symlink_to(self.root / "index.html")
            with self.assertRaises(ValueError):
                collection_folder(folder.name)

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.info = {
            "site": "Local fixture",
            "title": "Synthetic test",
            "model": "Local",
            "goal": "Observe",
            "ended": 20,
            "passed": False,
        }
        self.note = {
            "kind": "script",
            "decision": "A test picked the input.",
            "limits": "No changes allowed.",
            "result": "No evidence of success.",
        }
        (self.root / "frames.jsonl").write_text('{"time": 19}\n')
        (self.root / "events.jsonl").write_text("")

    def take(self, **changes):
        (self.root / "take.json").write_text(json.dumps(self.info | changes))
        return gallery.take(self.root)

    def test_note_is_display_only(self):
        extra = {"passed": True, "private_path": "ignored"}
        trial = self.take(evidence=self.note | extra)
        self.assertIs(trial["passed"], False)
        self.assertEqual(trial["steps"], [])
        self.assertEqual(trial["evidence"], self.note)

    def test_report_binds_video_bytes_verdict_limits_and_individual_sources(self):
        name = "brief.mp4"
        clip = self.root / name
        clip.write_bytes(b"synthetic video")
        trial = self.take(evidence=self.note)
        trial["steps"] = [{"at": 0.2, "verb": "click", "source": "mock"}]
        reviewed = {name: fingerprint(self.root, name, trial)}
        self.assertNotIn(self.note["decision"], json.dumps(reviewed))
        self.assertEqual(reviewed[name]["tagged_events"], 1)
        self.assertEqual(len(reviewed[name]["sources_sha256"]), 64)
        verify_recordings(self.root, {name: dict(reversed(list(trial.items())))}, reviewed)
        for edit in [
            {"passed": True},
            {"evidence": self.note | {"limits": "Any control"}},
            {"steps": [trial["steps"][0] | {"source": "model"}]},
            {"steps": [trial["steps"][0] | {"at": 0.5}]},
        ]:
            with self.assertRaises(ValueError):
                verify_recordings(self.root, {name: trial | edit}, reviewed)
        clip.write_bytes(b"another video")
        with self.assertRaises(ValueError):
            verify_recordings(self.root, {name: trial}, reviewed)

    def test_unreviewed_missing_and_linked_media_are_rejected(self):
        trial = self.take()
        for catalogue, manifest in [({}, {}), ({"new.mp4": trial}, {}), ({}, {"old.mp4": {}})]:
            with self.assertRaises(ValueError):
                verify_recordings(self.root, catalogue, manifest)
        (self.root / "linked.mp4").symlink_to(self.root / "frames.jsonl")
        for path in ["linked.mp4", "missing.mp4", "../other.mp4"]:
            with self.assertRaises(ValueError):
                fingerprint(self.root, path, trial)

    def test_legacy_runs_do_not_guess_from_model_or_filename(self):
        take = self.take(model="GPT-6 Luna", autonomousDirections=True)
        self.assertNotIn("evidence", take)
        self.assertIsNone(gallery.reviewed("25-solo-direction.mp4", take))

    def test_reused_filenames_cannot_inherit_reviewed_results(self):
        take = self.take()
        note = (gallery.summary_id(take), *self.note.values())
        with patch.dict(gallery.NOTES, {"attempt.mp4": note}):
            self.assertEqual(gallery.reviewed("attempt.mp4", take), self.note)
            for changed in ({"passed": True}, {"goal": "Edit"}, {"steps": [{"at": 0.5}]}):
                self.assertIsNone(gallery.reviewed("attempt.mp4", take | changed))

    def test_malformed_notes_rejected(self):
        for change in ({"kind": "maybe"}, {"result": " "}, {"limits": 5}, {"decision": None}):
            with self.assertRaises(ValueError):
                self.take(evidence=self.note | change)
        with self.assertRaises(ValueError):
            self.take(passed="false")

    def test_command_session_checkpoints_are_distinct_from_input(self):
        self.assertFalse(self.take()["commandSession"])
        self.assertTrue(self.take(native=True, commandSession=True)["commandSession"])
        with self.assertRaises(ValueError):
            self.take(commandSession=True)

    def test_per_action_source_is_explicit_not_inferred_from_trial_model(self):
        def read(source):
            event = {"verb": "click", "label": "Next", "time": 19.4, "source": source}
            (self.root / "events.jsonl").write_text(json.dumps(event) + "\n")
            return self.take(model="Luna")["steps"][0]

        self.assertNotIn("source", read(None))
        for choice in gallery.SOURCES:
            self.assertEqual(read(choice)["source"], choice)
        with self.assertRaises(ValueError):
            read("title from page")

    def test_reviewed_clips(self):
        self.assertTrue({f"{i:02}" for i in range(1, 26)} <= {key[:2] for key in gallery.NOTES})
        for _, kind, decision, limits, result in gallery.NOTES.values():
            self.assertIn(kind, gallery.KINDS)
            self.assertTrue(decision and limits and result)

    def test_controlled_model_proposals_are_distinct_from_outcome_tests(self):
        audited = {int(name[:2]): note[1] for name, note in gallery.NOTES.items()}
        self.assertEqual({i for i, kind in audited.items() if kind == "model"}, set(range(6, 11)))
        self.assertEqual(
            {i for i, kind in audited.items() if kind == "restricted"},
            {1, 2, 3, 4, 11, 12, 13, 17, 18, 19, 21, 22, 23, 24},
        )
