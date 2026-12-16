"""Exercise file grants through the desktop contract and isolated engine process."""

from __future__ import annotations

from contextlib import asynccontextmanager
from pathlib import Path
from uuid import uuid4

import pytest
from test_process import child

from orbit.agent.service import Service
from orbit.ipc.control import Fault
from orbit.storage.db import Store


@asynccontextmanager
async def local(path: Path):
    service = Service(path / "control.sock", "", Store(path / "data.sqlite"))
    await service.db.open()
    try:
        yield service
    finally:
        await service.close()


@pytest.mark.integration
async def test_file_group_in_real_child(tmp_path):
    profile = {"folder": str(tmp_path), "task_id": uuid4().hex}
    private = "offline-recovery-802735"
    async with child() as client:

        async def apply(operation, **fields):
            offer = await client.call("file_prepare", **profile, operation=operation, **fields)
            assert private not in offer["description"]
            assert await client.call("file_commit", nonce=offer["nonce"], allow=True) == {
                "task_id": profile["task_id"]
            }

        await apply("create", destination="first.txt", text=private)
        checkpoint = await client.call("file_checkpoint", **profile)
        await apply("edit", source="first.txt", text="Updated")
        await apply("move", source="first.txt", destination="renamed.txt")
        assert (tmp_path / "renamed.txt").read_text() == "Updated"
        [group] = (await client.call("files_list", folder=str(tmp_path)))["tasks"]
        assert group["count"] == 3 and group["reversible"] and group["blocked_by"] == []
        assert group["checkpoints"] == [{"id": checkpoint["checkpoint_id"], "position": 1}]
        offer = await client.call("undo_prepare", **profile, **checkpoint)
        await client.call("undo_commit", nonce=offer["nonce"], allow=True)
        assert (tmp_path / "first.txt").read_text() == private
        assert not (tmp_path / "renamed.txt").exists()
        journal = (await client.call("journal"))["entries"]
        assert "first.txt" not in str(journal) and private not in str(journal)
        assert len(journal) == 10 and journal[0]["verification"] == "VERIFIED"
        offer = await client.call("undo_prepare", **profile)
        await client.call("undo_commit", nonce=offer["nonce"], allow=True)
        assert not list(tmp_path.iterdir())
        await client.call("clear_history")
        assert (await client.call("journal"))["entries"] == []


@pytest.mark.parametrize(
    "command", ["stop", "shutdown", "pause_all", "reset_data", "clear_history", "disconnect"]
)
async def test_supervisor_interrupt_discards_file_review(tmp_path, command):
    async with local(tmp_path) as service:
        p = {
            "folder": str(tmp_path),
            "task_id": uuid4().hex,
            "operation": "create",
            "text": "never",
            "destination": "blocked.txt",
        }
        offer = await service.dispatch("file_prepare", p)
        if command == "disconnect":
            service.disconnected()
        else:
            await service.dispatch(command, {})
        approval = {"nonce": offer["nonce"], "allow": True}
        with pytest.raises(Fault):
            await service.dispatch("file_commit", approval)
        await service.dispatch("reset_stop", {})
        with pytest.raises(Fault):
            await service.dispatch("file_commit", approval)
        assert not (tmp_path / "blocked.txt").exists()


@pytest.mark.parametrize("command", ["clear_history", "reset_data"])
async def test_history_purge_keeps_live_files_and_drops_recovery(tmp_path, command):
    case = tmp_path / "case"
    case.mkdir()
    target = case / "name.txt"
    target.write_text("original")
    profile = {"folder": str(case), "task_id": uuid4().hex}
    async with local(tmp_path) as service:
        for body in ["first", "second"]:
            offer = await service.dispatch(
                "file_prepare", {**profile, "operation": "edit", "source": "name.txt", "text": body}
            )
            await service.dispatch("file_commit", {"nonce": offer["nonce"], "allow": True})
    async with local(tmp_path) as service:
        stale = await service.dispatch("undo_prepare", profile)
        target.write_text("user edit")
        with pytest.raises(Fault):
            await service.dispatch("undo_commit", {"nonce": stale["nonce"], "allow": True})
        assert target.read_text() == "user edit"
        assert list((tmp_path / "file-recovery").glob("*.data"))
        await service.dispatch(command, {})
        assert target.read_text() == "user edit"
        assert not list((tmp_path / "file-recovery").iterdir())
        for table in (
            "journal",
            "file_changes",
            "dependencies",
            "checkpoints",
            "resource_versions",
        ):
            assert not await service.db.rows("SELECT * FROM " + table)
