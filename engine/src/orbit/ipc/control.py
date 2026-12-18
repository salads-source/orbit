"""Authenticated local control stream. Never echo invalid inputs or transport secrets."""

from __future__ import annotations

import asyncio
import contextlib
import ctypes
import hmac
import json
import os
import socket
import stat
import struct
import sys
from collections.abc import Awaitable, Callable
from pathlib import Path
from typing import Any, Literal, Self
from uuid import uuid4

from pydantic import Field, ValidationError

from orbit.contracts import Strict, TargetLost

LIMIT = 4 * 1024 * 1024
Packet = dict[str, Any]
Handler = Callable[[str, Packet], Awaitable[Packet]]


class Request(Strict):
    jsonrpc: Literal["2.0"]
    id: int = Field(ge=0, le=2**53 - 1)
    method: str = Field(pattern=r"^[a-z][a-z_.]{0,48}$")
    params: Packet


class Hello(Strict):
    version: Literal[1]
    token: str = Field(pattern="^[0-9a-f]{64}$")


class Fault(Exception):
    """Only use with hard-coded, public messages."""

    def __init__(self, message: str, code: int = -32000):
        self.message, self.code = message, code


def check_dir(path: Path) -> None:
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise PermissionError("Orbit needs a private directory owned by this user")


def same_user(sock: Any) -> bool:
    if sys.platform == "darwin":
        uid, gid = ctypes.c_uint(), ctypes.c_uint()
        result = ctypes.CDLL(None).getpeereid(sock.fileno(), ctypes.byref(uid), ctypes.byref(gid))
        return result == 0 and uid.value == os.getuid()
    if hasattr(socket, "SO_PEERCRED"):
        return (
            struct.unpack("3i", sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[1]
            == os.getuid()
        )
    return False


def encode(message: Packet) -> bytes:
    return (
        json.dumps(
            {"jsonrpc": "2.0", **message},
            separators=(",", ":"),
            ensure_ascii=False,
            allow_nan=False,
        ).encode()
        + b"\n"
    )


class Session:
    def __init__(self, writer: asyncio.StreamWriter):
        self.writer = writer
        self.pending: dict[str, tuple[str, asyncio.Future[Packet]]] = {}
        self.alive = True
        self.changed = asyncio.Event()

    def send(self, body: Packet) -> None:
        if not self.alive or self.writer.is_closing():
            raise ConnectionError
        line = encode(body)
        if len(line) > LIMIT or self.writer.transport.get_write_buffer_size() > LIMIT * 2:
            self.close()
            raise ConnectionError
        self.writer.write(line)

    async def call_native(self, task_id: str, target: str, operation: str, **kwargs: Any) -> Packet:
        if not self.alive or len(self.pending) >= 24:
            raise TargetLost("Desktop disconnected or busy")
        rid = uuid4().hex
        future: asyncio.Future[Packet] = asyncio.get_running_loop().create_future()
        self.pending[rid] = (task_id, future)
        try:
            self.send(
                {
                    "method": "native.request",
                    "params": {
                        "request_id": rid,
                        "task_id": task_id,
                        "target": target,
                        "operation": operation,
                        **kwargs,
                    },
                }
            )
            async with asyncio.timeout(45 if operation == "infer" else 12):
                return await future
        finally:
            self.pending.pop(rid, None)

    def result(self, rid: str, value: Packet | None) -> None:
        entry = self.pending.pop(rid, None)
        if entry and not entry[1].done():
            if value is None:
                entry[1].set_exception(TargetLost("Desktop action unavailable"))
            else:
                entry[1].set_result(value)

    def interrupt(self, task_id: str, *, will_resume: bool = False) -> None:
        for rid, (tid, _) in list(self.pending.items()):
            if tid == task_id:
                self.result(rid, None)
        if self.alive:
            with contextlib.suppress(ConnectionError):
                params: Packet = {"task_id": task_id}
                if will_resume:
                    params["will_resume"] = True
                self.send({"method": "native.cancel", "params": params})

    def close(self) -> None:
        self.alive = False
        for rid in list(self.pending):
            self.result(rid, None)
        self.writer.close()


class Controller:
    def __init__(
        self,
        path: Path,
        token: str,
        handler: Handler,
        snapshot: Callable[[], Packet],
        disconnected: Callable[[], None],
    ):
        self.path = path
        self._token = token
        self.handler = handler
        self.snapshot = snapshot
        self.disconnected = disconnected
        self.current: Session | None = None
        self._clients: set[asyncio.Task[Any]] = set()

    async def __aenter__(self) -> Self:
        check_dir(self.path.parent)
        self._server = await asyncio.start_unix_server(self.accept, path=self.path, limit=LIMIT)
        self.path.chmod(0o600)
        return self

    async def __aexit__(self, *args: Any) -> None:
        self._server.close()
        if self.current:
            self.current.close()
        for task in self._clients:
            task.cancel()
        await asyncio.gather(*self._clients, return_exceptions=True)
        await self._server.wait_closed()
        self.path.unlink(missing_ok=True)

    def changed(self) -> None:
        if self.current:
            self.current.changed.set()

    async def events(self, session: Session) -> None:
        try:
            while session.alive:
                await session.changed.wait()
                # Coalesce rapid state updates. Replies and emergency stops never wait here.
                await asyncio.sleep(0.04)
                session.changed.clear()
                session.send({"method": "event", "params": {"snapshot": self.snapshot()}})
                async with asyncio.timeout(5):
                    await session.writer.drain()
        except (TimeoutError, ConnectionError):
            session.close()

    async def respond(self, session: Session, req: Request) -> None:
        try:
            result = await self.handler(req.method, req.params)
            answer: Packet = {"id": req.id, "result": result}
        except (ValidationError, ValueError):
            answer = {
                "id": req.id,
                "error": {"code": -32602, "message": "Invalid request parameters"},
            }
        except Fault as e:
            answer = {"id": req.id, "error": {"code": e.code, "message": e.message}}
        except Exception:
            answer = {"id": req.id, "error": {"code": -32603, "message": "Local operation failed"}}
        try:
            session.send(answer)
            async with asyncio.timeout(5):
                await session.writer.drain()
        except (TimeoutError, OSError):
            session.close()

    async def accept(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        task = asyncio.current_task()
        assert task
        self._clients.add(task)
        session = Session(writer)
        pump = None
        pending: set[asyncio.Task[None]] = set()
        try:
            if (
                self.current
                or not same_user(writer.get_extra_info("socket"))
                or len(self._clients) > 8
            ):
                return
            async with asyncio.timeout(4):
                first = Request.model_validate_json(await reader.readline())
            if first.method != "hello" or self.current:
                return
            hello = Hello.model_validate(first.params)
            if not hmac.compare_digest(self._token, hello.token):
                return
            self.current = session
            session.send({"id": first.id, "result": {"version": 1}})
            pump = asyncio.create_task(self.events(session))
            last = first.id
            while session.alive:
                # Do not hold the previous native frame, file edit or credential
                # for the duration of an otherwise idle control connection.
                req = None
                line = await reader.readline()
                if not line:
                    break
                try:
                    req = Request.model_validate_json(line)
                except ValidationError:
                    session.send(
                        {"id": None, "error": {"code": -32600, "message": "Invalid request"}}
                    )
                    continue
                finally:
                    del line
                if req.id <= last:
                    session.send(
                        {"id": req.id, "error": {"code": -32600, "message": "Repeated request ID"}}
                    )
                    continue
                last = req.id
                # A host reply can take seconds. Keep reading emergency control
                # messages and reverse native replies while waiting on those calls.
                if req.method in {
                    "learn",
                    "current_tab",
                    "file_prepare",
                    "file_checkpoint",
                    "file_commit",
                    "undo_prepare",
                    "undo_commit",
                    "files_list",
                    "search_files",
                    "inspect_file",
                    "check_local_text",
                    "preview_window",
                    "find_site",
                    "find_recordings",
                    "suggest_goal",
                    "clear_history",
                    "reset_data",
                }:
                    # Keep one slot for cleanup so a full set of model and
                    # file requests cannot prevent a reset from cancelling them.
                    limit = 5 if req.method in {"clear_history", "reset_data"} else 4
                    if len(pending) >= limit:
                        session.send(
                            {
                                "id": req.id,
                                "error": {"code": -32000, "message": "Too many pending requests"},
                            }
                        )
                        continue
                    job = asyncio.create_task(self.respond(session, req))
                    pending.add(job)
                    job.add_done_callback(pending.discard)
                    if req.method in {
                        "current_tab",
                        "search_files",
                        "find_site",
                        "find_recordings",
                        "preview_window",
                        "inspect_file",
                        "suggest_goal",
                    }:
                        # Register cancellation before accepting a coalesced
                        # pause or stop. No browser or file I/O is awaited.
                        await asyncio.sleep(0)
                else:
                    await self.respond(session, req)
        except (ValueError, ConnectionError, TimeoutError):
            pass
        finally:
            if self.current is session:
                self.current = None
                self.disconnected()
            if pump:
                pump.cancel()
            for job in pending:
                job.cancel()
            if pending:
                await asyncio.gather(*pending, return_exceptions=True)
            session.close()
            with contextlib.suppress(OSError):
                await writer.wait_closed()
            self._clients.discard(task)
