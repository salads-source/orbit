"""Exercise native click receipts through a synthetic AX endpoint and the real journal."""

import pytest
from test_automatic_start import settled
from test_native_ready import APP, Window

from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.configuration.run import Run
from orbit.execution.native import Native
from orbit.ipc.control import Fault, Packet
from orbit.scheduler.pool import Pool

PRIVATE = "The linked control did not confirm this click. PRIVATE-RECEIPT"


@pytest.mark.parametrize(
    ("receipt", "detail", "changed", "metric", "reason"),
    [
        (
            "INCONCLUSIVE",
            "No linked control could confirm this click.",
            True,
            "native_click_unconfirmed",
            "No linked control was available",
        ),
        (
            "INCONCLUSIVE",
            "The linked control did not confirm this click.",
            False,
            "native_click_unconfirmed",
            "The linked control showed no response",
        ),
        ("INCONCLUSIVE", PRIVATE, True, "native_click_unconfirmed", "The app did not confirm"),
        ("VERIFIED", PRIVATE, False, "native_click_unchanged", "The app responded"),
        ("VERIFIED", PRIVATE, True, None, None),
        ("FAILED", PRIVATE, True, None, "Result unconfirmed."),
    ],
)
async def test_click_diagnosis_preserves_verdict_and_single_dispatch(
    pool: Pool, receipt: str, detail: str, changed: bool, metric: str | None, reason: str | None
) -> None:
    class ClickWindow(Window):
        def result(self, rid: str, value: Packet | None) -> None:
            if value and "verified" in value:
                value = {"verified": receipt, "detail": detail}
            super().result(rid, value)

    window = ClickWindow()
    if not changed:
        window.override = window.view().model_dump()
    spec = Run(goal="Click Advance", mode="background", target=APP)
    task = Task(spec, pool.changed)
    task.backend = Native(window, spec, task.id)
    pool.submit(task)
    await settled(task)
    assert task.proposal
    nonce = task.proposal.nonce
    pool.approve(task, nonce, True)
    await settled(task, State.WAITING_FOR_USER if reason else State.COMPLETED)
    if reason:
        assert task.summary.startswith(reason) and task.uncertain and not task.proposal
        with pytest.raises(Fault):
            pool.resume(task)
    if metric:
        assert "Check the app" in task.summary
    counts = {key: n for key, n in task.stats.items() if key.startswith("native_click_")}
    assert counts == ({metric: 1} if metric else {})
    assert window.executed == [("advance", nonce)]
    verdict = "INCONCLUSIVE" if metric else receipt
    assert list(task.history) == [f"click · {verdict}"]
    rows = await pool.runner.db.rows("SELECT * FROM journal ORDER BY seq")
    assert len(rows) == 2 and rows[-1]["recovery"] == "RESULT"
    assert rows[-1]["verification"] == verdict
    assert "PRIVATE-RECEIPT" not in str((task.snapshot(), rows))
