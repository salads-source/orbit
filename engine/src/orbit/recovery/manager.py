"""Two-phase, task-scoped local file operations. Models never call this interface."""

from __future__ import annotations

import asyncio
import hashlib
import secrets
from collections.abc import Callable
from contextlib import suppress
from dataclasses import dataclass
from functools import partial
from pathlib import Path
from threading import Event
from time import monotonic
from typing import TYPE_CHECKING, Any
from uuid import uuid4

from orbit.concurrency.resources import Coordinator
from orbit.contracts import Stale, Strict
from orbit.ipc.control import Fault

from .changes import Entry, Intent, Workspace, read_entry, workspace
from .cleanup import expire
from .contract import METHODS as CHANGE_METHODS
from .contract import (
    FileCheckpoint,
    FileCommit,
    FilePrepare,
    FilesList,
    UndoPrepare,
    absolute_folder,
)
from .discovery import InspectFile, SearchFiles, folder_for, inspect_file, search_files
from .filesystem import changed, check, root_key
from .ledger import Ledger, Row, resource_keys

if TYPE_CHECKING:
    from orbit.storage.db import Store

APPROVAL_SECONDS = 90
_STORAGE = "files:recovery"
type Packet = dict[str, Any]
METHODS: dict[str, type[Strict]] = {
    **CHANGE_METHODS,
    "search_files": SearchFiles,
    "inspect_file": InspectFile,
}


@dataclass(frozen=True, slots=True)
class Review:
    request: FilePrepare | UndoPrepare
    root: str
    versions: dict[str, int]
    expires: float
    intent: Intent | None
    entries: tuple[str, ...]


def _load(w: Workspace, row: Row) -> Entry:
    entry = read_entry(w.store, row["action_id"], row["manifest_digest"])
    if entry.intent.root != row["root"] or entry.intent.task_id != row["task_id"]:
        raise changed()
    return entry


def _check_chain(w: Workspace, rows: list[Row]) -> list[Entry]:
    entries = [_load(w, row) for row in rows]
    w.preflight(entries)
    return entries


def _identify(w: Workspace, row: Row) -> bool | None:
    """Compare known states, never perform an unconfirmed filesystem change on restart."""
    try:
        entry = _load(w, row)
        for after in (True, False):
            with suppress(Fault, OSError):
                w.verify(entry, after)
                return after
    except (Fault, OSError, ValueError):
        pass
    return None


class FileManager:
    def __init__(self, db: Store, resources: Coordinator):
        self.db = db
        self.ledger = Ledger(db)
        self.resources = resources
        self._pending: dict[str, Review] = {}
        self._timers: dict[str, asyncio.TimerHandle] = {}
        self._active: set[Event] = set()

    def interrupt(self) -> None:
        for stop in self._active:
            stop.set()
        self._pending.clear()
        for timer in self._timers.values():
            timer.cancel()
        self._timers.clear()

    def _forget(self, nonce: str) -> Review | None:
        timer = self._timers.pop(nonce, None)
        if timer:
            timer.cancel()
        return self._pending.pop(nonce, None)

    def _offer(self, review: Review, description: str, stop: Event) -> Packet:
        check(stop)
        if len(self._pending) >= 8:
            raise Fault("Finish an existing file review first.")
        nonce = secrets.token_hex(24)
        self._pending[nonce] = review
        self._timers[nonce] = asyncio.get_running_loop().call_later(
            APPROVAL_SECONDS, self._forget, nonce
        )
        return {"nonce": nonce, "description": description}

    async def _disk[T](self, path: Path, root: str, fn: Callable[[Workspace], T]) -> T:
        def perform() -> T:
            with workspace(path, self.db.path, root) as folder:
                return fn(folder)

        return await asyncio.to_thread(perform)

    def _invalidate(self, row: Row) -> None:
        keys = {"file-task:" + row["task_id"]}
        for key in {row["source_key"], row["destination_key"]} - {""}:
            keys.add("file:" + key)
        for key in keys:
            self.resources.bump(key)
        # An approved correction invalidates only reviews that depend on the
        # changed files or the same task history. Other queued grants survive.
        for nonce, pending in list(self._pending.items()):
            if not keys.isdisjoint(pending.versions):
                self._forget(nonce)

    async def _reconcile(self, path: Path, root: str) -> set[str]:
        blocked = set()
        for row in await self.ledger.pending(root):
            after = await self._disk(path, root, partial(_identify, row=row))
            if after is None:
                blocked.add(row["task_id"])
            else:
                await self.ledger.resolve(row, after, restart=True)
                self._invalidate(row)
        return blocked

    async def _undo(self, path: Path, root: str, request: UndoPrepare) -> list[Entry]:
        if await self.ledger.dependents(root, request.task_id):
            raise Fault("Another task depends on these files. Undo the dependent task first.")
        rows = await self.ledger.active(root, request.task_id, request.checkpoint_id)
        return await self._disk(path, root, lambda w: _check_chain(w, rows))

    async def _list(self, path: Path, root: str, blocked: set[str], stop: Event) -> Packet:
        tasks = await self.ledger.tasks(root)
        for task in tasks:
            check(stop)
            task_id = task["id"]
            task["checkpoints"] = await self.ledger.checkpoints(task_id)
            task["blocked_by"] = await self.ledger.dependents(root, task_id)
            task["reversible"] = False
            if task_id not in blocked and not task["blocked_by"]:
                try:
                    rows = await self.ledger.active(root, task_id)
                    await self._disk(path, root, partial(_check_chain, rows=rows))
                    task["reversible"] = True
                except (Fault, OSError, ValueError):
                    pass
        return {"tasks": tasks}

    async def _prepare(self, request: FilesList, stop: Event) -> Packet:
        path = absolute_folder(request.folder)
        root = await asyncio.to_thread(root_key, path)
        key = "folder:" + root
        async with self.resources.reserve([key, _STORAGE], write=True):
            check(stop)
            blocked = await self._reconcile(path, root)
            if not isinstance(request, FileCheckpoint):
                return await self._list(path, root, blocked, stop)
            if blocked:
                raise Fault(
                    "A previous operation has an uncertain result. Inspect the folder and recovery records."
                )
            intent = None
            entries: tuple[str, ...] = ()
            if isinstance(request, FilePrepare):
                await self.ledger.check_task(root, request.task_id)
                intent = await self._disk(path, root, lambda w: w.plan(request, uuid4().hex))
                keys = resource_keys(intent)
                description = f"{intent.label}\nFolder: {path}"
                if request.text is not None:
                    body = request.text.encode()
                    summary = hashlib.sha256(body).hexdigest()[:16]
                    description += (
                        f"\nNew private text file · {len(body):,} UTF-8 bytes · SHA-256 {summary}…"
                    )
                    if request.operation == "edit":
                        description += "\nOrbit keeps the previous file in private recovery storage. The new file has fresh metadata."
                if request.operation == "trash":
                    description += (
                        "\nOrbit Trash stays inside this folder. Clearing history never empties it."
                    )
            elif isinstance(request, UndoPrepare):
                chain = await self._undo(path, root, request)
                entries = tuple(e.digest for e in chain)
                keys = {key for e in chain for key in resource_keys(e.intent)}
                lines = []
                for entry in chain:
                    item = entry.intent
                    if item.operation == "create":
                        lines.append(f"Remove created file {item.destination}")
                    elif item.operation == "edit":
                        lines.append(f"Restore previous version of {item.destination}")
                    else:
                        lines.append(f"Move {item.destination} → {item.source}")
                description = f"Undo {len(lines)} change(s) in {path}\n" + "\n".join(lines)
            else:
                check(stop)
                return {"checkpoint_id": await self.ledger.checkpoint(root, request.task_id)}
            review = Review(
                request,
                root,
                {k: self.resources.versions[k] for k in keys},
                monotonic() + APPROVAL_SECONDS,
                intent,
                entries,
            )
            return self._offer(review, description, stop)

    async def _apply(self, path: Path, entry: Entry, undo: bool, stop: Event) -> None:
        item = entry.intent
        row = await self.ledger.begin(entry, undo)
        try:
            await self._disk(path, item.root, lambda w: w.apply(entry, undo, stop))
        except (OSError, Fault, ValueError):
            result = await self._disk(path, item.root, lambda w: _identify(w, row))
            if result is not None:
                await self.ledger.resolve(row, result)
            raise Fault(
                "File operation interrupted. Inspect the folder and refresh before continuing."
            ) from None
        finally:
            self._invalidate(row)
        await self.ledger.resolve(row, not undo)
        if undo and item.operation == "trash":
            with suppress(OSError, Fault):
                await self._disk(path, item.root, lambda w: w.remove_empty_trash(entry))

    async def _commit(self, method: str, params: FileCommit, stop: Event) -> Packet:
        review = self._forget(params.nonce)
        undo = method == "undo_commit"
        if not review or review.expires <= monotonic() or undo != (review.intent is None):
            raise Fault("File review expired. Preview the operation again.")
        request = review.request
        if params.allow:
            path = absolute_folder(request.folder)
            key = "folder:" + review.root
            async with self.resources.reserve(
                [key, _STORAGE, *review.versions], write=True, expected=review.versions
            ):
                check(stop)
                if review.expires <= monotonic():
                    raise Fault("Approval expired. Review the operation again.")
                if await self._reconcile(path, review.root) or any(
                    self.resources.versions[k] != v for k, v in review.versions.items()
                ):
                    raise changed()
                if isinstance(request, FilePrepare):
                    intent = review.intent
                    assert intent
                    await self.ledger.check_task(review.root, request.task_id)
                    item = await self._disk(
                        path, review.root, lambda w: w.stage(request, intent, stop)
                    )
                    await self._apply(path, item, False, stop)
                else:
                    chain = await self._undo(path, review.root, request)
                    if tuple(e.digest for e in chain) != review.entries:
                        raise changed()
                    for entry in chain:
                        check(stop)
                        await self._apply(path, entry, True, stop)
        return {"task_id": request.task_id}

    async def _discover(self, request: SearchFiles | InspectFile, stop: Event) -> Packet:
        path = folder_for(request)
        root = await asyncio.to_thread(root_key, path)
        async with self.resources.reserve(["folder:" + root], write=False):
            check(stop)
            if isinstance(request, SearchFiles):
                result = await asyncio.to_thread(search_files, request, stop)
            else:
                result = await asyncio.to_thread(inspect_file, request, stop)
            check(stop)
            if root != await asyncio.to_thread(root_key, path):
                raise changed()
            check(stop)
            return result

    async def dispatch(self, method: str, params: Strict) -> Packet:
        if method not in METHODS or type(params) is not METHODS[method]:
            raise Fault("Unsupported file request.")
        stop = Event()
        self._active.add(stop)
        if isinstance(params, FileCommit):
            job = asyncio.create_task(self._commit(method, params, stop))
        elif isinstance(params, SearchFiles | InspectFile):
            job = asyncio.create_task(self._discover(params, stop))
        else:
            assert isinstance(params, FilesList)
            job = asyncio.create_task(self._prepare(params, stop))
        try:
            # Cancellation cannot release reservations while an OS rename is in flight.
            return await asyncio.shield(job)
        except asyncio.CancelledError:
            stop.set()
            with suppress(Exception):
                await asyncio.shield(job)
            raise
        except (OSError, TimeoutError, ValueError, Stale):
            raise Fault(
                "The selected folder or file changed, is unavailable or is unsupported. Review it again."
            ) from None
        finally:
            self._active.discard(stop)

    async def purge(self, days: int = 0) -> None:
        async with self.resources.reserve([_STORAGE], write=True):
            rows = await self.ledger.expired(days)
            known = {
                row["action_id"] for row in await self.db.rows("SELECT action_id FROM file_changes")
            }
            task = asyncio.create_task(
                asyncio.to_thread(expire, self.db.path.parent / "file-recovery", rows, known, days)
            )
            try:
                await asyncio.shield(task)
            except asyncio.CancelledError:
                with suppress(Exception):
                    await asyncio.shield(task)
                raise
            await self.ledger.forget({row["task_id"] for row in rows})

    async def reset(self) -> None:
        self.interrupt()
        await self.purge()
        if await self.db.rows("SELECT 1 FROM file_changes LIMIT 1"):
            raise Fault("Resolve interrupted file operations before clearing recovery data.")
