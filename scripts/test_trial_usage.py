"""Verify the accounting and recording cross-check without a model or local recordings."""

import hashlib
import json
import unittest
from decimal import Decimal

from scripts.check_trial_usage import (
    check_clip,
    check_outcome,
    load,
    price,
    reconcile,
    reconcile_native,
)


class NativeTrialUsageTests(unittest.TestCase):
    def setUp(self):
        self.prior = reconcile(load("v0110-live.json"), load("v0110-recordings.json"))
        self.ledger = load("v0112-native.json")
        self.run = self.ledger["runs"][0]

    def test_inactive_appkit_rounding_carries_previous_reservations_once(self):
        self.assertEqual(self.prior, Decimal("0.935771375"))
        self.assertEqual(self.run["estimated_usd"], Decimal("0.000414"))
        self.assertEqual(self.run["units"], 1656)
        self.assertEqual(self.prior + self.run["estimated_usd"], Decimal("0.936185375"))
        self.assertEqual(
            reconcile_native(self.ledger, self.prior), self.ledger["total_spent_or_reserved_usd"]
        )
        # The first call already rounded up by half a unit.
        self.assertEqual([row["units_delta"] for row in self.run["call_deltas"]], [532, 533, 591])
        self.run["call_deltas"][-1]["units_delta"] += 1
        with self.assertRaisesRegex(ValueError, "cumulative units"):
            reconcile_native(self.ledger, self.prior)

    def test_changing_call_deltas_without_changing_totals_still_fails(self):
        first, second, _ = self.run["call_deltas"]
        # One output token costs the same as four inputs.
        first["input"] += 4
        first["output"] -= 1
        second["input"] -= 4
        second["output"] += 1
        with self.assertRaisesRegex(ValueError, "telemetry"):
            reconcile_native(self.ledger, self.prior)

    def test_changed_telemetry_cannot_hide_an_unresolved_charge(self):
        lines = self.run["telemetry"]
        lines[-1] = lines[-1].replace("unresolved=false", "unresolved=true")
        with self.assertRaisesRegex(ValueError, "checksum"):
            reconcile_native(self.ledger, self.prior)
        self.run["telemetry_sha256"] = hashlib.sha256(
            ("\n".join(lines) + "\n").encode()
        ).hexdigest()
        with self.assertRaisesRegex(ValueError, "telemetry"):
            reconcile_native(self.ledger, self.prior)

    def test_followup_trial_adds_only_its_own_cost(self):
        # A distinct synthetic second report exercises the repeated-run format.
        extra = self.run | {"id": 2}
        lines = [line.replace("conflicts=0", "conflicts=1") for line in extra["telemetry"]]
        extra["telemetry"] = lines
        extra["telemetry_sha256"] = hashlib.sha256(("\n".join(lines) + "\n").encode()).hexdigest()
        expected = self.prior + 2 * self.run["estimated_usd"]
        two = self.ledger | {"runs": [self.run, extra], "total_spent_or_reserved_usd": expected}
        self.assertEqual(reconcile_native(two, self.prior), expected)

    def test_approvals_do_not_establish_recording_or_system_input(self):
        for change in [
            {"system_accessibility": True},
            {"system_input": True},
            {"screenshots_transmitted": 1},
            {"allowed_proposal_sources": ["command"]},
        ]:
            with self.subTest(change=change), self.assertRaisesRegex(ValueError, "scope"):
                ledger = self.ledger | {"scope": self.ledger["scope"] | change}
                reconcile_native(ledger, self.prior)
        for change in [
            {"clip": 31},
            {"verified_inputs": ["click", "type"]},
            {"approvals": 1},
            {"inactive": False},
            {"live": False},
        ]:
            with self.subTest(change=change), self.assertRaisesRegex(ValueError, "evidence"):
                reconcile_native(self.ledger | {"runs": [self.run | change]}, self.prior)

    def test_mismatched_carry_forward_limits_and_duplicate_reports_are_rejected(self):
        duplicate = self.run | {"id": 2}
        for change in [
            {"prior_spent_or_reserved_usd": self.prior - Decimal("0.035")},
            {"total_spent_or_reserved_usd": self.prior},
            {"prices_usd_per_million": {"input": 0, "output": 0}},
            {"limits": self.ledger["limits"] | {"in_flight_reserve_units": 0}},
            {"runs": []},
            {"runs": [self.run, duplicate]},
        ]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                reconcile_native(self.ledger | change, self.prior)
        near_cap = Decimal("0.999")
        with self.assertRaisesRegex(ValueError, "Insufficient budget"):
            reconcile_native(self.ledger | {"prior_spent_or_reserved_usd": near_cap}, near_cap)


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
