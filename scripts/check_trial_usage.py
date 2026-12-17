"""Reconcile the published Luna trial counts locally. This never contacts a provider."""

from __future__ import annotations

import hashlib
import json
from decimal import ROUND_CEILING, Decimal
from itertools import combinations
from pathlib import Path

RESULTS = Path(__file__).resolve().parents[1] / "benchmarks/results"


def require(ok: bool, reason: str) -> None:
    if not ok:
        raise ValueError(reason)


def load(name: str) -> dict:
    return json.loads((RESULTS / name).read_text(encoding="utf-8"), parse_float=Decimal)


def price(item: dict, ledger: dict) -> Decimal:
    """Mirror the harness' per-task rounding, never round a group a second time."""
    rates = ledger["prices_usd_per_million"]
    unit = ledger["unit_usd"]
    if item["calls"] is None:
        held = item["maximum_held_usd"]
        require(item["passed"] is False and held > 0, "Missing usage requires a reservation")
        return held
    calls = item["calls"]
    require(type(calls) is int and calls > 0, "Missing provider calls")
    if "tokens" in item:
        # These document stages retained a combined count and an unrounded estimate.
        total = item["tokens"]
        amount = item.get("estimate_usd", item.get("estimated_usd"))
        out = (amount * 1_000_000 - rates["input"] * total) / (rates["output"] - rates["input"])
        require(out == int(out) and calls <= out <= total - calls, "Inconsistent text usage")
        return amount
    require(
        all(type(item[k]) is int and item[k] >= calls for k in ("input", "output")), "Bad usage"
    )
    if "call_deltas" in item:
        rows = item["call_deltas"]
        require(len(rows) == calls, "Missing call records")
        for k in ("input", "output"):
            require(all(r[k] > 0 for r in rows) and sum(r[k] for r in rows) == item[k], k)
    exact = sum(item[k] * rates[k] for k in ("input", "output")) / 1_000_000
    units = (exact / unit).to_integral_value(rounding=ROUND_CEILING)
    if "units" in item:
        require(item["units"] == units, "Incorrect rounded units")
    if "estimated_usd" in item:
        require(item["estimated_usd"] == unit * units, "Incorrect reported cost")
    return units * unit


def check_outcome(item: dict) -> None:
    """Recompute a recorded result from the synthetic evidence, outside the agent."""
    if "minutes" in item:
        times = item["minutes"]
        saved = item["saved"]
        totals = [a + b for a, b in combinations(times.values(), 2)]
        optimum = max((n for n in totals if n <= item["available"]), default=None)
        solved = (
            len(saved) == len(set(saved)) == 2
            and all(name in times for name in saved)
            and sum(times[name] for name in saved) == item["used_minutes"] == optimum
        )
        require(solved == item["passed"], "Time budget result differs")
    if "rows_from_recording" in item:
        request, saved = item["request"], item["saved_draft"]
        order = {"largest": max, "smallest": min}[request["shortage"]]
        gaps = {
            row["code"]: row["target"] - row["stock"]
            for row in item["rows_from_recording"]
            if not row["held"] and row["section"] == request["section"]
        }
        solved = (
            saved["code"] in gaps
            and gaps[saved["code"]] == saved["copies"] == order(gaps.values())
            and all(
                request[k] == saved[k] for k in ("branch", "priority", "transport", "destination")
            )
        )
        require(solved == item["final_save_correct"], "Draft result differs")
        if item["saves"] == 1:
            require(solved == item["first_save_correct"], "First save differs")
        require(solved or not item["passed"], "Incorrect final draft reported as success")


def check_clip(item: dict, media: dict) -> None:
    check_outcome(item)
    require(item["passed"] is media["passed"], "Verdict changed")
    # A free-form description or the presence of a model name is insufficient.
    kind = item.get("decision")
    if item.get("controller") == "constrained model proposals":
        kind = "restricted"
    if "sha256" in item:
        require(item["sha256"] == media["media_sha256"], "Recording mismatch")
    if "attempted" in item:
        kind, events = "hybrid", item["attempted"]
        require(item["verified_keys"] <= events and item["calls"] == 1, "Invalid opening decision")
    elif "checkpoints" in item:
        kind, events = "mixed", len(item["checkpoints"])
        require(
            len(item["model_operations"]) == item["calls"]
            and set(item["model_operations"]) <= set(item["checkpoints"]),
            "Checkpoints are distinct from model decisions",
        )
    elif "presses" in item:
        events = item["presses"] + item["entries"]
        require(events == item["approvals"], "Mismatch between inputs and approvals")
        if "call_deltas" in item:
            verbs = [r["verb"] for r in item["call_deltas"]]
            require(
                verbs.count("type") == item["entries"] and verbs.count("click") == item["presses"],
                "Per-call inputs differ",
            )
    else:
        events = item.get("attempts", len(item["verified_inputs"]))
        require(events >= len(item["verified_inputs"]), "More verified inputs than attempts")
        if "call_deltas" in item and item["passed"]:
            actions = [row["verb"] for row in item["call_deltas"] if row["verb"]]
            require(actions == item["verified_inputs"], "Per-call proposals differ from inputs")
    require(
        kind in {"hybrid", "mixed", "restricted", "model"}
        and media["events"] == events
        and media["decision"] == kind,
        "Decision record differs",
    )
    if "sources" in item or media["tagged_events"]:
        sources = item.get("sources", [])
        require(
            len(sources) == media["tagged_events"] == events
            and all(source in ("model", "ordered_model") for source in sources)
            and hashlib.sha256(json.dumps(sources).encode()).hexdigest()
            == media.get("sources_sha256"),
            "Missing model source",
        )


def reconcile(ledger: dict, manifest: dict) -> Decimal:
    clips = {}
    for name, entry in manifest.items():
        number = int(name.split("-")[0])
        require(number not in clips, "Duplicate recording number")
        clips[number] = entry
    unit = ledger["unit_usd"]
    total = ledger["prior_spent_or_reserved_usd"]
    require(total >= 0 and unit > 0, "Invalid billing basis")
    for index, run in enumerate(ledger["runs"], 1):
        require(index == run["id"], "Missing or reordered run")
        tasks = [run[k] for k in ("appkit", "directions", "paper") if k in run]
        tasks.extend(run.get("documents", []))
        if "public_group" in run:
            group = run["public_group"]
            sites = group["sites"]
            require(sum(s["calls"] for s in sites) == group["calls"], "Group calls differ")
            require(
                group["passed"] == f"{sum(s['passed'] for s in sites)}/{len(sites)}",
                "Public results differ",
            )
            cost = Decimal(0)
            for site in sites:
                cost += price(site, ledger)
                require(cost == site["cumulative_units"] * unit, "Cumulative units differ")
            require(cost == group["estimate_usd"], "Public cost differs")
            tasks.extend(sites)
        require(tasks and sum(t["passed"] for t in tasks) == run["cases_passed"], "Run verdicts")
        require(sum(t["calls"] or 0 for t in tasks) == run["calls_recorded"], "Run calls")
        amount = sum(price(t, ledger) for t in tasks)
        require(amount == run["spent_or_reserved_usd"], "Run amount differs")
        for task in tasks:
            if task.get("clip") is not None:
                number = task["clip"]
                require(number in clips, "Missing or reused clip")
                check_clip(task, clips.pop(number))
        total += amount
    require(total == ledger["total_spent_or_reserved_usd"], "Cumulative total differs")
    return total


if __name__ == "__main__":
    ledger = load("v0110-live.json")
    total = reconcile(ledger, load("v0110-recordings.json"))
    for run in ledger["runs"]:
        print(
            f"Run {run['id']} · {run['cases_passed']} cases passed · "
            f"{run['calls_recorded']} reported calls · US${run['spent_or_reserved_usd']:.9f}"
        )
    print(f"Estimate including earlier trials and reservations US${total:.9f}")
    print(
        "Checked local records only. Provider invoices and model decisions require separate evidence."
    )
