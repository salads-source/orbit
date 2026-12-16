"""Kill a dedicated synthetic worker at four durable-journal boundaries."""

from __future__ import annotations

import asyncio
import sys
from pathlib import Path
from uuid import uuid4

import pytest

from orbit.concurrency.resources import Coordinator
from orbit.ipc.control import Fault
from orbit.recovery import METHODS, FileManager
from orbit.storage.db import Store

SRC = Path(__file__).resolve().parents[1] / "src"

_CHILD = r"""
import asyncio, os, sys
from pathlib import Path
sys.path.insert(0,sys.argv[1])
from orbit.concurrency.resources import Coordinator
from orbit.recovery import FileManager, METHODS
from orbit.recovery.changes import Workspace
from orbit.storage.db import Store

async def child():
    db=Store(Path(sys.argv[2]))
    await db.open()
    m=FileManager(db,Coordinator())
    args={"folder":sys.argv[3],"task_id":sys.argv[4]}
    async def call(method,**kw):
        return await m.dispatch(method,METHODS[method].model_validate(kw))
    reviewed=await call("file_prepare",**args,operation="edit",source="fixture.txt",text="new version")
    mode=sys.argv[5]
    verb="file"
    if mode.startswith("undo"):
        await call("file_commit",nonce=reviewed["nonce"],allow=True)
        reviewed=await call("undo_prepare",**args)
        verb="undo"
    if mode=="pre-journal":
        async def stop_before_intent(*args):
            os._exit(91)
        m.ledger.begin=stop_before_intent
    real=Workspace.apply
    def stop(self,entry,undo,signal):
        if mode.endswith("after"):
            real(self,entry,undo,signal)
        os._exit(91)
    Workspace.apply=stop
    await call(verb+"_commit",nonce=reviewed["nonce"],allow=True)

asyncio.run(child())
"""


async def run_worker(tmp_path: Path, mode: str) -> tuple[Store, FileManager, Path, str]:
    folder = tmp_path / "Documents"
    folder.mkdir()
    (folder / "fixture.txt").write_text("initial")
    path = tmp_path / "db.sqlite"
    task = str(uuid4())
    worker = await asyncio.create_subprocess_exec(
        sys.executable,
        "-I",
        "-c",
        _CHILD,
        str(SRC),
        str(path),
        str(folder),
        task,
        mode,
    )
    assert await asyncio.wait_for(worker.wait(), 10) == 91
    store = Store(path)
    await store.open()
    return store, FileManager(store, Coordinator()), folder, task


@pytest.mark.integration
@pytest.mark.parametrize(
    "mode,expected,remaining",
    [
        ("apply-before", "initial", 0),
        ("apply-after", "new version", 1),
        ("undo-before", "new version", 1),
        ("undo-after", "initial", 0),
    ],
)
async def test_restart_never_repeats_interrupted_operations(
    tmp_path: Path, mode: str, expected: str, remaining: int
) -> None:
    db, manager, folder, task = await run_worker(tmp_path, mode)
    try:
        current = folder / "fixture.txt"
        before = current.stat()
        assert current.read_text() == expected
        listing = METHODS["files_list"].model_validate({"folder": str(folder)})
        tasks = (await manager.dispatch("files_list", listing))["tasks"]
        assert len(tasks) == remaining
        assert current.read_text() == expected and current.stat().st_ino == before.st_ino
        log = await db.rows("SELECT recovery FROM journal WHERE task_id=? ORDER BY seq", task)
        assert log[-1]["recovery"].startswith("RECOVERED_")
        await manager.dispatch("files_list", listing)
        assert len(await db.rows("SELECT * FROM journal WHERE task_id=?", task)) == len(log)
        if remaining:
            request = METHODS["undo_prepare"].model_validate(
                {"folder": str(folder), "task_id": task}
            )
            review = await manager.dispatch("undo_prepare", request)
            final = METHODS["undo_commit"].model_validate({"nonce": review["nonce"], "allow": True})
            await manager.dispatch("undo_commit", final)
            assert current.read_text() == "initial"
    finally:
        await db.close()


@pytest.mark.integration
async def test_ambiguous_crash_preserves_snapshots_and_human_edit(tmp_path: Path) -> None:
    db, manager, folder, task = await run_worker(tmp_path, "apply-after")
    try:
        current = folder / "fixture.txt"
        current.write_text("changed after crash")
        listing = METHODS["files_list"].model_validate({"folder": str(folder)})
        report = await manager.dispatch("files_list", listing)
        assert not report["tasks"][0]["reversible"]
        request = METHODS["undo_prepare"].model_validate({"folder": str(folder), "task_id": task})
        with pytest.raises(Fault):
            await manager.dispatch("undo_prepare", request)
        with pytest.raises(Fault):
            await manager.reset()
        assert current.read_text() == "changed after crash"
        assert any(p.read_text() == "initial" for p in (tmp_path / "file-recovery").glob("*.data"))
    finally:
        await db.close()


@pytest.mark.integration
async def test_pre_journal_crash_only_expires_known_inputs(tmp_path: Path) -> None:
    store, manager, folder, _ = await run_worker(tmp_path, "pre-journal")
    try:
        recovery = tmp_path / "file-recovery"
        assert len(list(recovery.glob("*.pending"))) == 1
        other = recovery / "unrelated"
        other.write_text("never remove unrelated items")
        await manager.reset()
        assert (folder / "fixture.txt").read_text() == "initial"
        assert list(recovery.iterdir()) == [other]
    finally:
        await store.close()
