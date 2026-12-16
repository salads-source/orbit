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
    invalid_actions: list[dict[str, object]] = [
        {"action": "shell"},
        {"action": "click", "target": {"type": "point", "x": 1}},
        {"action": "type"},
        {"action": "finish", "command": "anything"},
    ]
    for spec in invalid_actions:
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


async def test_idle_control_socket_releases_last_decoded_native_reply():
    import weakref

    class ObservedController(Controller):
        last_native = None

        async def respond(self, session, req):
            self.last_native = weakref.ref(req)
            await super().respond(session, req)

    async def dispatch(method, params):
        return {}

    token = secrets.token_hex(32)
    with tempfile.TemporaryDirectory(dir="/tmp") as directory:
        path = Path(directory) / "control"
        async with ObservedController(path, token, dispatch, dict, lambda: None) as controller:
            reader, writer = await asyncio.open_unix_connection(path)
            writer.write(
                encode({"id": 1, "method": "hello", "params": {"token": token, "version": 1}})
            )
            await reader.readline()
            writer.write(
                encode(
                    {
                        "id": 2,
                        "method": "native.result",
                        "params": {"result": {"image": "X" * 200_000}},
                    }
                )
            )
            assert json.loads(await reader.readline())["id"] == 2
            await asyncio.sleep(0)
            assert controller.last_native is not None and controller.last_native() is None
            writer.close()
            await writer.wait_closed()
