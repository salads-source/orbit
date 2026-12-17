"""Verify the accounting and recording cross-check without a model or local recordings."""

import hashlib
import json
import unittest
from decimal import Decimal

from scripts.check_trial_usage import check_clip, check_outcome, load, price, reconcile


class TrialUsageTests(unittest.TestCase):
    def setUp(self):
        self.ledger = load("v0110-live.json")
        self.manifest = load("v0110-recordings.json")
        self.first, self.second, self.native = self.ledger["runs"][:3]

    def test_published_summary_is_consistent(self):
        self.assertEqual(
            reconcile(self.ledger, self.manifest), self.ledger["total_spent_or_reserved_usd"]
        )

    def test_unknown_usage_is_never_free_or_a_pass(self):
        document = self.first["documents"][0]
        self.assertEqual(price(document, self.ledger), Decimal("0.035"))
        for change in [{"passed": True}, {"maximum_held_usd": 0}, {"maximum_held_usd": -1}]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                price(document | change, self.ledger)

    def test_document_usage_must_admit_a_whole_number_of_tokens(self):
        self.second["documents"][0]["estimate_usd"] += Decimal("0.000000001")
        with self.assertRaisesRegex(ValueError, "text usage"):
            reconcile(self.ledger, self.manifest)

    def test_a_group_subtotal_cannot_be_counted_twice(self):
        sites = self.first["public_group"]["sites"]
        sites[1]["cumulative_units"] += sites[0]["cumulative_units"]
        with self.assertRaisesRegex(ValueError, "Cumulative units"):
            reconcile(self.ledger, self.manifest)

    def test_a_model_opener_does_not_explain_tracker_events(self):
        clip = self.second["directions"]
        with self.assertRaisesRegex(ValueError, "Decision record"):
            check_clip(clip, dict(decision="model", events=clip["attempted"], passed=True))

    def test_a_checked_checkpoint_is_not_a_provider_call(self):
        item = self.native["paper"]
        item["model_operations"] = item["checkpoints"]
        with self.assertRaisesRegex(ValueError, "Checkpoints"):
            reconcile(self.ledger, self.manifest)

    def test_unattributed_or_scripted_proposals_cannot_be_upgraded(self):
        trial = self.native["appkit"].copy()
        n = trial["approvals"]
        clip = dict(
            passed=True, events=n, tagged_events=n, decision="model", media_sha256=trial["sha256"]
        )
        clip["sources_sha256"] = hashlib.sha256(json.dumps(["model"] * n).encode()).hexdigest()
        for labels in (
            [],
            ["model"] * (n - 1),
            ["model"] * (n - 1) + ["command"],
            ["ordered_model"] * n,
        ):
            with self.subTest(labels=labels), self.assertRaisesRegex(ValueError, "Missing model"):
                check_clip(trial | dict(sources=labels), clip)
        check_clip(trial | dict(sources=["model"] * n), clip)
        del trial["decision"]
        with self.assertRaisesRegex(ValueError, "Decision record"):
            check_clip(trial, clip)

    def test_mismatched_inputs_and_recordings_fail_the_audit(self):
        for changes in [{"sha256": "0" * 64}, {"passed": False}, {"approvals": 0}]:
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                trial = self.native["appkit"] | changes
                check_clip(trial, self.manifest["27-native-inventory.mp4"])

    def test_missing_recorded_call_does_not_reduce_the_claimed_charge(self):
        self.native["appkit"]["call_deltas"].pop()
        with self.assertRaisesRegex(ValueError, "Missing call records"):
            reconcile(self.ledger, self.manifest)

    def test_a_pair_can_be_legal_but_waste_time(self):
        site = self.ledger["runs"][3]["public_group"]["sites"][0]
        check_outcome(site | {"saved": list(reversed(site["saved"]))})
        for change in [
            {"saved": ["Sort maps", "Label crates"], "used_minutes": 34},
            {"saved": ["Sort maps", "Sort maps"], "used_minutes": 30},
            {"available": 40},
        ]:
            with self.assertRaisesRegex(ValueError, "Time budget"):
                check_outcome(site | change)

    def test_right_arithmetic_for_an_ineligible_book_does_not_pass(self):
        inventory = self.ledger["runs"][3]["appkit"]
        for change in [
            {"code": "Text-42", "copies": 9},
            {"code": "Text-30", "copies": 4},
            {"code": "Read-82", "copies": 2},
            {"copies": 9},
            {"branch": "Another"},
        ]:
            with self.assertRaisesRegex(ValueError, "Draft result"):
                check_outcome(inventory | {"saved_draft": inventory["saved_draft"] | change})
        with self.assertRaisesRegex(ValueError, "First save"):
            check_outcome(inventory | {"first_save_correct": False})
