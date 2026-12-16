"""Durable per-operation manifests. Only digests and opaque identifiers enter SQLite."""

from __future__ import annotations

import hashlib
import os
import unicodedata
from collections.abc import Iterator
from contextlib import contextmanager, suppress
from dataclasses import dataclass
from pathlib import Path
from threading import Event

from orbit.contracts import Strict
from orbit.ipc.control import Fault

from .contract import MAX_FILE, MAX_TEXT, TRASH, FilePrepare, Operation, absolute_folder, components
from .filesystem import (
    Stamp,
    atomic,
    changed,
    check,
    descend,
    directory,
    identity,
    inspect,
    private,
    vault,
    write_new,
)


def _normal(name: str) -> str:
    return unicodedata.normalize("NFC", name).casefold()


def _inside_vault(path: Path, db: Path) -> bool:
    selected = tuple(_normal(p) for p in absolute_folder(str(path)).parts)
    protected = tuple(_normal(p) for p in absolute_folder(str(db.parent / "file-recovery")).parts)
    return selected[: len(protected)] == protected


class Intent(Strict):
    id: str
    task_id: str
    root: str
    operation: Operation
    source: str | None
    destination: str
    source_parent: str | None
    destination_parent: str | None
    before: Stamp | None

    @property
    def staged(self) -> str:
        return self.id + ".data"

    @property
    def label(self) -> str:
        if self.operation == "create":
            return f"Create {self.destination}"
        if self.operation == "edit":
            return f"Replace {self.source} with private UTF-8 text"
        return f"Move {self.source} → {self.destination}"


class Entry(Strict):
    intent: Intent
    parent: str
    after: Stamp

    @property
    def digest(self) -> str:
        return hashlib.sha256(self.model_dump_json().encode()).hexdigest()

    def paths(self, after: bool) -> dict[str, tuple[str, Stamp | None]]:
        item = self.intent
        files = {item.destination: (self.parent, self.after if after else None)}
        if item.source and item.source_parent:
            if item.operation == "edit":
                files[item.source] = (item.source_parent, self.after if after else item.before)
            else:
                files[item.source] = (item.source_parent, None if after else item.before)
        return files

    def backup(self, after: bool) -> Stamp | None:
        if self.intent.operation in ("create", "edit"):
            return self.intent.before if after else self.after
        return None


@dataclass(frozen=True, slots=True)
class Workspace:
    path: Path
    root: int
    store: int
    db: Path

    @contextmanager
    def parent(self, name: str, expected: str | None = None) -> Iterator[tuple[int, str]]:
        parts = components(name, internal=True)
        if _inside_vault(self.path / name, self.db):
            raise Fault("Recovery snapshots are outside file automation.")
        with descend(self.root, parts[:-1]) as fd:
            if parts[0] == TRASH:
                private(fd)
            folder_id = identity(fd)
            if expected and expected != folder_id:
                raise changed()
            if folder_id == identity(self.store):
                raise Fault("Recovery snapshots are outside file automation.")
            # Also protect the app's own active SQLite files.
            if os.path.samestat(os.fstat(fd), os.stat(self.db.parent)) and (
                _normal(parts[-1]) == _normal(self.db.name)
                or _normal(parts[-1]).startswith(_normal(self.db.name) + "-")
            ):
                raise Fault("Select a file outside Orbit's storage.")
            yield fd, parts[-1]

    def plan(self, request: FilePrepare, action_id: str) -> Intent:
        operation = request.operation
        before = None
        source_parent = None
        if request.source:
            with self.parent(request.source) as (fd, name):
                source_parent = identity(fd)
                editing = operation == "edit"
                before, content = inspect(
                    fd, name, limit=MAX_TEXT if editing else MAX_FILE, data=editing
                )
                if not before:
                    raise Fault("The source file is missing.")
                if editing:
                    try:
                        text = content.decode()
                    except UnicodeDecodeError:
                        raise Fault("Only UTF-8 text can be edited.") from None
                    if "\x00" in text:
                        raise Fault("Binary files cannot be edited.")
                    if text == request.text:
                        raise Fault("The text is already identical.")
        destination: str | None
        if operation == "trash":
            assert request.source
            basename = request.source.rsplit("/", 1)[-1]
            prefix = action_id + "-"
            leaf = basename.encode("utf-8")[: 255 - len(prefix)].decode("utf-8", "ignore")
            destination = TRASH + "/" + prefix + leaf
        else:
            destination = request.destination or request.source
            assert destination
        destination_parent = None
        try:
            with self.parent(destination) as (fd, name):
                destination_parent = identity(fd)
                if operation != "edit" and inspect(fd, name)[0] is not None:
                    raise Fault("The destination already exists. Choose another name.")
        except FileNotFoundError:
            if operation != "trash":
                raise Fault("Choose an existing destination folder.") from None
        return Intent(
            id=action_id,
            task_id=request.task_id,
            root=identity(self.root),
            operation=operation,
            source=request.source,
            destination=destination,
            source_parent=source_parent,
            destination_parent=destination_parent,
            before=before,
        )

    def stage(self, request: FilePrepare, expected: Intent, stop: Event) -> Entry:
        if self.plan(request, expected.id) != expected:
            raise changed()
        check(stop)
        parent = expected.destination_parent
        if not parent:
            if expected.operation != "trash":
                raise changed()
            os.mkdir(TRASH, 0o700, dir_fd=self.root)
            with self.parent(expected.destination) as (fd, _):
                parent = identity(fd)
        # An interrupted pre-journal write can leave private input bytes.
        # Record their digest before staging so retention can identify them.
        marker = (
            hashlib.sha256(request.text.encode()).hexdigest() if request.text is not None else "-"
        )
        write_new(self.store, expected.id + ".pending", ("orbit-input-v1 " + marker).encode())
        os.fsync(self.store)
        if expected.operation in ("create", "edit"):
            assert request.text is not None
            after = write_new(self.store, expected.staged, request.text.encode())
        else:
            assert expected.before
            after = expected.before
        entry = Entry(intent=expected, parent=parent, after=after)
        write_new(self.store, expected.id + ".json", entry.model_dump_json().encode())
        os.fsync(self.store)
        return entry

    def verify(
        self, entry: Entry, after: bool, virtual: dict[str, Stamp | None] | None = None
    ) -> None:
        if entry.intent.root != identity(self.root):
            raise changed()
        for path, (parent, state) in entry.paths(after).items():
            with self.parent(path, parent) as (fd, leaf):
                current = (
                    virtual[path]
                    if virtual is not None and path in virtual
                    else inspect(fd, leaf)[0]
                )
                if current != state:
                    raise changed()
        if inspect(self.store, entry.intent.staged)[0] != entry.backup(after):
            raise changed()

    def preflight(self, entries: list[Entry]) -> None:
        # Simulate the entire reverse sequence before the first visible change.
        current: dict[str, Stamp | None] = {}
        for entry in entries:
            self.verify(entry, True, current)
            current.update({name: v for name, (_, v) in entry.paths(False).items()})

    def apply(self, entry: Entry, undo: bool, stop: Event) -> None:
        item = entry.intent
        self.verify(entry, undo)
        if not undo:
            # The SQL intent now protects this operation through a crash.
            os.unlink(item.id + ".pending", dir_fd=self.store)
            os.fsync(self.store)
        with directory(self.path) as current:
            if identity(current) != item.root:
                raise changed()
        with self.parent(item.destination, entry.parent) as (dest, leaf):
            if item.operation in ("move", "trash"):
                assert item.source
                with self.parent(item.source, item.source_parent) as (source, name):
                    check(stop)
                    if undo:
                        atomic(dest, leaf, source, name)
                    else:
                        atomic(source, name, dest, leaf)
            elif item.operation == "edit":
                check(stop)
                atomic(self.store, item.staged, dest, leaf, exchange=True)
            elif item.operation == "create":
                check(stop)
                if undo:
                    atomic(dest, leaf, self.store, item.staged)
                else:
                    atomic(self.store, item.staged, dest, leaf)
        self.verify(entry, not undo)

    def remove_empty_trash(self, entry: Entry) -> None:
        if entry.intent.operation == "trash" and not entry.intent.destination_parent:
            with suppress(OSError):
                with descend(self.root, [TRASH]) as fd:
                    if identity(fd) == entry.parent and not os.listdir(fd):
                        os.rmdir(TRASH, dir_fd=self.root)
                        os.fsync(self.root)


@contextmanager
def workspace(path: Path, db: Path, root_id: str) -> Iterator[Workspace]:
    if _inside_vault(path, db):
        raise Fault("Recovery snapshots are outside file automation.")
    with directory(path) as root, vault(db.parent / "file-recovery") as store:
        if identity(root) != root_id or identity(root) == identity(store):
            raise changed()
        if os.fstat(root).st_dev != os.fstat(store).st_dev:
            raise Fault("Choose a local folder on the same volume as Orbit data.")
        yield Workspace(path, root, store, db)


def read_entry(fd: int, action_id: str, digest: str) -> Entry:
    if len(action_id) != 32 or not all(c in "0123456789abcdef" for c in action_id):
        raise changed()
    stamp, data = inspect(fd, action_id + ".json", limit=65536, data=True)
    if not stamp or stamp.digest != digest:
        raise changed()
    entry = Entry.model_validate_json(data)
    if entry.intent.id != action_id:
        raise changed()
    return entry
