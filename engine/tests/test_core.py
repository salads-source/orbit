import asyncio
import json
import secrets
import tempfile
from pathlib import Path

import pytest
from pydantic import ValidationError

from orbit.agent.state import Lifecycle, State
from orbit.contracts import Action
from orbit.ipc.control import Controller, Fault, check_dir, encode
from orbit.providers import Provider, create_provider
from orbit.storage.db import Store


def test_lifecycle_and_arbitrary_actions():
    t = Lifecycle()
    with pytest.raises(RuntimeError):
        t.move(State.EXECUTING, "skip authorisation")
    t.move(State.QUEUED, "start")
    t.move(State.PAUSED, "interrupt")
    t.move(State.CANCELLED, "stop")
    with pytest.raises(RuntimeError):
        t.move(State.QUEUED, "invalid resurrection")
    for spec in [
        {"action": "shell"},
        {"action": "click", "target": {"type": "point", "x": 1}},
        {"action": "type"},
        {"action": "finish", "command": "anything"},
    ]:
        with pytest.raises(ValidationError):
            Action.model_validate(spec | {"observation_id": "1", "expected_result": "ok"})


async def test_restart_does_not_resume_or_duplicate_actions(tmp_path: Path):
    db = Store(tmp_path / "test.db")
    await db.open()
    assert (await db.rows("PRAGMA journal_mode"))[0]["journal_mode"] == "wal"
    task = Lifecycle()
    task.move(State.QUEUED, "raw-content-must-never-persist")
    await db.record_task(task, "guide", "demo", "mock")
    await db.append(task.id, "act", "fixture", "read", 0, 0)
    await db.close()
    db = Store(tmp_path / "test.db")
    await db.open()
    assert (await db.rows("SELECT state FROM tasks")) == [{"state": "CANCELLED"}]
    assert len(await db.rows("SELECT * FROM journal")) == 1
    await db.purge()
    assert not await db.rows("SELECT * FROM journal")
    await db.close()
    assert b"raw-content-must-never-persist" not in (tmp_path / "test.db").read_bytes()


def test_public_runtime_directory_is_rejected(tmp_path: Path):
    tmp_path.chmod(0o755)
    with pytest.raises(PermissionError):
        check_dir(tmp_path)


async def test_rpc_handshake_stream_and_disconnect():
    async def dispatch(method, params):
        if method != "health":
            raise Fault("Unknown method", -32601)
        return {"ok": True}

    gone = asyncio.Event()
    token = secrets.token_hex(32)
    with tempfile.TemporaryDirectory(dir="/tmp") as directory:
        path = Path(directory) / "control"
        async with Controller(path, token, dispatch, lambda: {"test": True}, gone.set) as ipc:
            for valid in (False, True):
                r, w = await asyncio.open_unix_connection(path)
                w.write(
                    encode(
                        {
                            "id": 1,
                            "method": "hello",
                            "params": {"token": token if valid else "1" * 64, "version": 1},
                        }
                    )
                )
                if not valid:
                    assert await r.readline() == b""
                    w.close()
                    continue
                assert json.loads(await r.readline())["result"] == {"version": 1}
                w.write(encode({"id": 2, "method": "health", "params": {}}))
                assert json.loads(await r.readline())["result"]["ok"]
                w.write(encode({"id": 3, "method": "exec", "params": {"secret": "example"}}))
                error = await r.readline()
                assert b"example" not in error and b"-32601" in error
                ipc.changed()
                assert json.loads(await r.readline())["params"]["snapshot"] == {"test": True}
                w.close()
                await asyncio.wait_for(gone.wait(), 1)
        assert not path.exists()


async def test_mock_actions_are_typed_and_local():
    mock = create_provider(Provider())
    action = await mock.plan("Read", {"observation_id": "id", "elements": []}, [])
    assert action.action == "read" and action.observation_id == "id"
    assert mock.metrics["llm_calls"] == 0
    await mock.close()
