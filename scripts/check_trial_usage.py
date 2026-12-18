"""Reconcile the published Luna trial counts locally. This never contacts a provider."""

from __future__ import annotations

import hashlib
import json
import re
from collections import deque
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
        if amount is None:
            raise ValueError("Missing document estimate")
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
        require(
            bool(tasks) and sum(t["passed"] for t in tasks) == run["cases_passed"], "Run verdicts"
        )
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


def check_report(line: str, prefix: str, **expected: object) -> None:
    """Compare aggregate fields from the retained harness output, rejecting duplicate keys."""
    tag, *fields = line.split()
    values = dict(field.split("=", 1) for field in fields)
    # These optional counters are outside billing but must never contain application text.
    if expected.get("stage") == "snapshot":
        for key in (
            "conflicts",
            "privacy_redactions",
            "unverified_completions",
            "clarifications",
            "negative_feedback",
            "extra_writes_blocked",
        ):
            counter = values.get(key, "")
            require(counter == "na" or counter.isdecimal(), "Invalid native counter")
            expected[key] = counter
    require(
        tag == prefix
        and len(values) == len(fields)
        and values == {key: str(value) for key, value in expected.items()},
        "Native telemetry differs",
    )


def check_snapshot(
    line: str, tag: str, n: int, review: bool, inputs: int, outputs: int, units: int
) -> None:
    check_report(
        line,
        tag,
        stage="snapshot",
        state="WAITING_FOR_USER" if review else "COMPLETED",
        outcome="review" if review else "done",
        history=n - 1,
        preview="true",
        units=f"{units}/{units}",
        llm_calls=n,
        combined_model_calls=n,
        steps_used=n,
        input_tokens=inputs,
        output_tokens=outputs,
        combined_tokens=inputs + outputs,
        missing_usage=0,
        incomplete_usage=0,
        retries=0,
        screenshots_transmitted=0,
    )


def check_native_run(run: dict, ledger: dict) -> Decimal:
    """Check a successful NativeTrial. Its last model turn has no dispatched input."""
    require(
        run["passed"] is True
        and run["live"] is True
        and run["inactive"] is True
        and run["clip"] is None
        and run["approvals"] == 2
        and run["calls"] == 3
        and run["verified_inputs"] == ["type", "click"]
        and [r["verb"] for r in run["call_deltas"]] == [*run["verified_inputs"], None],
        "Native evidence differs",
    )
    amount = price(run, ledger)
    lines = run["telemetry"]
    require(
        len(lines) == run["calls"] + 2
        and hashlib.sha256(("\n".join(lines) + "\n").encode()).hexdigest()
        == run["telemetry_sha256"],
        "Native report checksum differs",
    )
    limits = ledger["limits"]
    inputs = outputs = units = 0
    for n, delta in enumerate(run["call_deltas"], 1):
        review = n < run["calls"]
        require(
            all(type(delta[k]) is int and delta[k] >= 0 for k in ("input", "output", "units_delta"))
            and delta["input"] <= limits["request_bytes"] + limits["input_overhead_tokens"]
            and delta["output"] <= limits["output_tokens_per_call"],
            "Native call exceeds token limits",
        )
        inputs += delta["input"]
        outputs += delta["output"]
        units += delta["units_delta"]
        # GeneralUsage.cost rounds cumulative input up. The final call can
        # advance the bill by less than its independently rounded price.
        require(units == (inputs + 1) // 2 + 2 * outputs, "Native cumulative units differ")
        require(
            inputs + outputs <= limits["max_tokens"]
            and units <= limits["session_units"]
            and (not review or units < limits["session_units"] - limits["in_flight_reserve_units"]),
            "Native budget exceeded",
        )
        check_snapshot(lines[n - 1], "ORBIT_NATIVE", n, review, inputs, outputs, units)
    require(run["units"] == units and run["estimated_usd"] == amount, "Native totals differ")
    check_report(
        lines[-2],
        "ORBIT_NATIVE",
        passed="true",
        live="true",
        inactive="true",
        writes=run["approvals"],
        calls=run["calls"],
        estimated_usd=run["estimated_usd"],
    )
    check_report(
        lines[-1],
        "ORBIT_LUNA",
        known_quarter_micro_usd=units,
        known_calls=run["calls"],
        observed_calls=run["calls"],
        unresolved="false",
    )
    return amount


def check_luna_prices(ledger: dict) -> None:
    require(
        ledger["provider"] == "OpenAI"
        and ledger["planner"] == "gpt-6-luna"
        and ledger["unit_usd"] == Decimal("0.00000025")
        and ledger["prices_usd_per_million"]
        == {"input": Decimal("0.125"), "output": Decimal("0.5")},
        "Native provider or prices differ",
    )


def reconcile_native(ledger: dict, prior: Decimal) -> Decimal:
    """Carry prior spending and reservations forward without counting them twice."""
    require(
        ledger["prior_ledger"] == "v0110-live.json"
        and ledger["prior_spent_or_reserved_usd"] == prior,
        "Native carry-forward differs",
    )
    check_luna_prices(ledger)
    require(ledger["effort"] == "medium", "Native effort differs")
    scope = ledger["scope"]
    require(
        ledger["harness"] == "desktop/Tests/OrbitOpenAICheck/NativeTrial.swift"
        and ledger["adapter"] == "desktop/Tests/InteractionSupport/FixtureChannel.swift"
        and scope["target"] == "native:org.orbit.fixture"
        and scope["mode"] == "background"
        and scope["source"] == "application"
        and scope["transport"] == "private stdin/stdout"
        and scope["input"] == "random synthetic search term"
        and scope["approval"]
        == "harness checks ordered model proposals against term, target and observation"
        and scope["result_check"] == "field and result label match the term after the click"
        and scope["system_accessibility"] is False
        and scope["system_input"] is False
        and scope["screenshots_transmitted"] == 0
        and scope["verified_journal_pairs"] == 2
        and scope["distinct_text_previews"] == 3
        and scope["allowed_proposal_sources"] == ["model", "ordered_model"],
        "Native scope differs",
    )
    require(
        ledger["total_limit_usd"] == 1
        and ledger["limits"]
        == {
            "session_units": 40_000,
            "in_flight_reserve_units": 21_000,
            "request_bytes": 16_384,
            "input_overhead_tokens": 8192,
            "output_tokens_per_call": 4096,
            "max_steps": 6,
            "max_tokens": 32_000,
            "max_retries": 0,
            "ttl_seconds": 120,
        },
        "Native limits differ",
    )
    total = prior
    seen = set()
    require(bool(ledger["runs"]), "Missing native runs")
    for index, run in enumerate(ledger["runs"], 1):
        require(run["id"] == index and run["telemetry_sha256"] not in seen, "Duplicate native run")
        seen.add(run["telemetry_sha256"])
        require(
            total + ledger["limits"]["session_units"] * ledger["unit_usd"]
            <= ledger["total_limit_usd"],
            "Insufficient budget for native session",
        )
        total += check_native_run(run, ledger)
    require(total == ledger["total_spent_or_reserved_usd"], "Native cumulative total differs")
    return total


def workflow_lines(ledger: dict, key: str, count: int) -> deque[str]:
    lines = ledger[key]
    require(
        len(lines) == count
        and hashlib.sha256(("\n".join(lines) + "\n").encode()).hexdigest()
        == ledger[key + "_sha256"],
        f"Workflow {key} report differs",
    )
    return deque(lines)


def check_inventory(ledger: dict, lines: deque[str]) -> Decimal:
    run = ledger["inventory"]
    require(
        run["surface"] == "in-process AppKit controls"
        and run["decision"] == "model"
        and run["passed"] is run["first_save_correct"] is run["final_save_correct"] is True
        and run["calls"] == 8
        and run["approvals"] == 7
        and run["saves"] == 1
        and run["presses"] == 4
        and run["entries"] == 3
        and 0 < run["elapsed_ms"] <= 120_000
        and run["reserve_units"] == 21_000,
        "Inventory evidence differs",
    )
    amount = price(run, ledger)
    inputs = outputs = units = 0
    tag = "ORBIT_APPKIT_FREE"
    remaining = {
        "click": {"branch", "priority", "transport", "save"},
        "type": {"quantity", "code", "destination"},
    }
    for n, row in enumerate(run["call_deltas"], 1):
        review = n <= run["approvals"]
        keys = {"input", "output", "units_delta", "verb"}
        if review:
            keys.update(("control", "value_length"))
        require(
            set(row) == keys
            and all(type(row[k]) is int and row[k] > 0 for k in ("input", "output", "units_delta"))
            and row["input"] <= 16384 + 8192
            and row["output"] <= 4096
            and (units + run["reserve_units"]) * ledger["unit_usd"] < run["limit_usd"],
            "Inventory request limits exceeded",
        )
        inputs += row["input"]
        outputs += row["output"]
        units += row["units_delta"]
        require(
            inputs + outputs <= 48_000 and units == (inputs + 1) // 2 + 2 * outputs,
            "Inventory cumulative units differ",
        )
        # The diagnostic string uses Swift's nearest rounding on a Double.
        # Keep that conversion out of the integer spending guard above.
        displayed = int(((inputs / 2 + 2 * outputs) / 4_000_000) * 4_000_000 + 0.5)
        check_snapshot(lines.popleft(), tag, n, review, inputs, outputs, displayed)
        if not review:
            require(row["verb"] is None, "Unexpected final write")
            continue
        verb, control, length = row["verb"], row["control"], row["value_length"]
        require(
            control in remaining.get(verb, set())
            and (control == "save") == (n == run["approvals"])
            and type(length) is int
            and (length == 0 if verb == "click" else 0 < length <= 32),
            "Inventory proposal differs",
        )
        remaining[verb].remove(control)
        check_report(
            lines.popleft(), tag, proposal=n, verb=verb, control=control, value_length=length
        )
    require(
        units == run["units"] and amount == run["estimated_usd"] <= run["limit_usd"],
        "Inventory cost differs",
    )
    require(lines.popleft() == "ORBIT_APPKIT_FREE_TAKE native-inventory", "Missing inventory take")
    check_report(
        lines.popleft(),
        tag,
        passed="true",
        live="true",
        stage="grade",
        saved="true",
        current="true",
        item="true",
        amount="true",
        delivery="true",
        saves=run["saves"],
        first_save_correct="true",
        final_save_correct="true",
        approvals=run["approvals"],
        presses=run["presses"],
        entries=run["entries"],
        correct="true",
        known_calls=run["calls"],
        known_input=inputs,
        known_output=outputs,
        known_quarter_micro_usd=units,
        estimated_usd=amount,
        elapsed_ms=run["elapsed_ms"],
    )
    return amount


def check_paper(ledger: dict, lines: deque[str]) -> Decimal:
    """Only the two text operations have provider usage. Other stages are local."""
    run = ledger["paper"]
    stages = (
        "open scroll answer passage copy close audio pause resume silence move undo stop".split()
    )
    events = "open scroll read highlight export close play pause resume stop move undo stop".split()
    require(
        run["surface"] == "Orbit PDF reader, muted playback and temporary files"
        and run["decision"] == "mixed"
        and run["passed"] is True
        and run["seconds_with_holds"] > 0
        and run["calls"] == len(run["call_deltas"]) == 2
        and run["checkpoints"]
        == [dict(stage=s, event=e) for s, e in zip(stages, events, strict=True)],
        "Paper evidence differs",
    )
    amount = Decimal(0)
    calls = tokens = 0
    for n, point in enumerate(run["checkpoints"], 1):
        if point["stage"] in ("answer", "passage"):
            row = run["call_deltas"][calls]
            calls += 1
            require(
                set(row) == {"tokens", "estimated_usd", "operation"}
                and type(row["tokens"]) is int
                and row["operation"] == point["stage"]
                and price(row | {"calls": 1}, ledger) <= run["limit_usd"] / run["calls"],
                "Paper call differs",
            )
            tokens += row["tokens"]
            amount += row["estimated_usd"]
            check_report(
                lines.popleft(),
                "ORBIT_PAPER",
                approval=calls,
                operation=point["stage"],
                text_only="true",
            )
            # Match Swift's Double display only. All billing uses Decimal.
            cost = str(float(amount))
            check_report(
                lines.popleft(),
                "ORBIT_PAPER",
                known_calls=calls,
                tokens=tokens,
                cost=cost,
                screenshots=0,
            )
        check_report(lines.popleft(), "ORBIT_PAPER", verified=n, **point)
    require(
        tokens == run["tokens"] and amount == run["estimated_usd"] == price(run, ledger),
        "Paper totals differ",
    )
    check_report(
        lines.popleft(),
        "ORBIT_DAY",
        native_session="true",
        calls=calls,
        tokens=tokens,
        cost=amount.normalize(),
        events=len(stages),
        seconds_with_holds=run["seconds_with_holds"],
    )
    return amount


def check_workflow_recordings(ledger: dict) -> None:
    """Match the render log and hash manifest. No media files are needed for this audit."""
    lines = workflow_lines(ledger, "render", 4)
    clips = ledger["recordings"]
    require(len(clips) == 2, "Missing workflow recordings")
    counts = [
        f"{ledger['inventory']['approvals']} dispatches",
        f"{len(ledger['paper']['checkpoints'])} checkpoints",
    ]
    for clip, name, count in zip(clips, ("inventory", "session"), counts, strict=True):
        require(
            clip["path"] == f"recordings/native-0.1.12/native-{name}.mp4"
            and re.fullmatch("[0-9a-f]{64}", clip["sha256"]) is not None
            and type(clip["frames"]) is int
            and clip["frames"] > 0
            and clip["fps"] == 12
            and lines.popleft() == f"Rendered {clip['frames']} frames at 12 fps. {count}.",
            "Workflow recording metadata differs",
        )
    for clip in clips:
        require(
            lines.popleft() == f"{clip['sha256']}  {clip['path']}",
            "Workflow recording hash differs",
        )


def reconcile_workflows(ledger: dict, prior: Decimal) -> Decimal:
    """One capped invocation, with separate AppKit and document usage accounting."""
    check_luna_prices(ledger)
    inventory, paper = ledger["inventory"], ledger["paper"]
    cap = ledger["shared_limit_usd"]
    require(
        ledger["prior_ledger"] == "v0112-native.json"
        and ledger["prior_spent_or_reserved_usd"] == prior
        and cap == Decimal("0.029")
        and prior + cap <= ledger["total_limit_usd"] == 1
        and inventory["limit_usd"] == Decimal("0.018")
        and paper["limit_usd"] == Decimal("0.01024")
        and inventory["limit_usd"] + paper["limit_usd"] <= cap,
        "Workflow carry-forward or limits differ",
    )
    require(
        ledger["date_local"] == "2026-12-18"
        and ledger["harness"] == "desktop/Tests/OrbitOpenAICheck/EverydayCheck.swift"
        and ledger["scope"]
        == dict(
            input="synthetic text",
            approvals="test harness",
            system_accessibility=False,
            system_input=False,
            screenshots_transmitted=0,
            media="rendered from local fixture captures",
        ),
        "Workflow scope differs",
    )
    lines = workflow_lines(ledger, "telemetry", 40)
    require(
        lines.popleft() == f"Prior estimate incl reservations {prior} cap {cap}",
        "Workflow opening balance differs",
    )
    check_report(
        lines.popleft(), "ORBIT_DAY", stage="credential", native_only="true", before_requests="true"
    )
    check_report(lines.popleft(), "ORBIT_DAY", stage="inventory", cap_milli_usd=18)
    amount = check_inventory(ledger, lines)
    check_report(lines.popleft(), "ORBIT_DAY", stage="reader", cap_milli_usd="10.24")
    amount += check_paper(ledger, lines)
    # The trailing Luna counter covers only inventory. Paper has its own meter.
    check_report(
        lines.popleft(),
        "ORBIT_LUNA",
        known_quarter_micro_usd=inventory["units"],
        known_calls=inventory["calls"],
        observed_calls=inventory["calls"],
        unresolved="false",
    )
    require(
        not lines
        and ledger["total_calls"] == inventory["calls"] + paper["calls"]
        and amount == ledger["estimated_usd"] <= cap
        and prior + amount == ledger["total_spent_or_reserved_usd"],
        "Workflow cumulative totals differ",
    )
    check_workflow_recordings(ledger)
    return prior + amount


if __name__ == "__main__":
    ledger = load("v0110-live.json")
    total = reconcile(ledger, load("v0110-recordings.json"))
    for run in ledger["runs"]:
        print(
            f"Run {run['id']} · {run['cases_passed']} cases passed · "
            f"{run['calls_recorded']} reported calls · US${run['spent_or_reserved_usd']:.9f}"
        )
    native = load("v0112-native.json")
    total = reconcile_native(native, total)
    for run in native["runs"]:
        print(
            f"Inactive AppKit fixture {run['id']} · private pipe · {run['approvals']} verified writes · "
            f"{run['calls']} reported calls · US${run['estimated_usd']:.9f}"
        )
    workflows = load("v0112-workflows.json")
    total = reconcile_workflows(workflows, total)
    print(
        f"AppKit inventory · {workflows['inventory']['calls']} calls · US${workflows['inventory']['estimated_usd']:.9f} + "
        f"reader session · {workflows['paper']['calls']} calls across {len(workflows['paper']['checkpoints'])} checkpoints · "
        f"US${workflows['paper']['estimated_usd']:.9f} = US${workflows['estimated_usd']:.9f} "
        f"of US${workflows['shared_limit_usd']} shared cap across {workflows['total_calls']} calls"
    )
    print(f"Estimate including earlier trials and reservations US${total:.9f}")
    print(
        "Checked local records only. Provider invoices and model decisions require separate evidence."
    )
