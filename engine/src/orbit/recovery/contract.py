"""File RPCs are reserved for the authenticated desktop's explicit controls."""

from __future__ import annotations

import sys
import unicodedata
from pathlib import Path
from typing import Annotated, Literal, Self

from pydantic import ConfigDict, Field, model_validator

from orbit.contracts import Strict

SCHEMA = """
CREATE TABLE file_changes (
 seq INTEGER PRIMARY KEY AUTOINCREMENT,
 action_id TEXT UNIQUE NOT NULL,
 task_id TEXT NOT NULL,
 root TEXT NOT NULL,
 position INTEGER NOT NULL,
 category TEXT NOT NULL,
 manifest_digest TEXT NOT NULL,
 source_key TEXT NOT NULL,
 destination_key TEXT NOT NULL,
 active_id TEXT NOT NULL,
 state TEXT NOT NULL CHECK(state IN ('APPLYING','APPLIED','ABORTED','UNDOING','UNDONE')),
 created_at REAL NOT NULL,
 updated_at REAL NOT NULL,
 UNIQUE(task_id,position)
);
CREATE INDEX file_changes_root ON file_changes(root,task_id,position);
CREATE INDEX file_changes_state ON file_changes(state,updated_at);
"""
TRASH = "Orbit Trash"
MAX_TEXT = 1024 * 1024
MAX_FILE = 16 * MAX_TEXT
MAX_STEPS = 32
UUID = Annotated[
    str,
    Field(pattern=r"^(?:[a-fA-F0-9]{32}|[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12})$"),
]
Operation = Literal["create", "move", "edit", "trash"]


def components(value: str, *, absolute: bool = False, internal: bool = False) -> list[str]:
    if absolute != value.startswith("/") or len(value.encode()) > 2048:
        raise ValueError("Expected an absolute folder or relative file name")
    items = value.split("/")[1 if absolute else 0 :]
    if len(items) > 64 or any(
        part in ("", ".", "..")
        or len(part.encode()) > 255
        or "\\" in part
        or ":" in part
        or any(unicodedata.category(c).startswith("C") for c in part)
        for part in items
    ):
        raise ValueError("Unsupported path components")
    if not internal and not absolute and items[0].casefold() == TRASH.casefold():
        raise ValueError("Orbit Trash is reserved for recovery")
    return items


def absolute_folder(folder: str) -> Path:
    path = folder.rstrip("/") if folder != "/" else folder
    components(path, absolute=True)
    # Darwin supplies these root-owned aliases to system temporary folders.
    if sys.platform == "darwin" and path.startswith(("/tmp/", "/var/")):
        path = "/private" + path
    return Path(path)


class FilesList(Strict):
    model_config = ConfigDict(hide_input_in_errors=True)
    folder: str = Field(min_length=2, max_length=2048, repr=False)

    @model_validator(mode="after")
    def validate_root(self) -> Self:
        absolute_folder(self.folder)
        return self


class FileCheckpoint(FilesList):
    task_id: UUID


class FilePrepare(FileCheckpoint):
    operation: Operation
    source: str | None = Field(None, repr=False)
    destination: str | None = Field(None, repr=False)
    text: str | None = Field(None, max_length=MAX_TEXT, repr=False)

    @model_validator(mode="after")
    def validate_files(self) -> Self:
        if (self.operation != "create") != (self.source is not None):
            raise ValueError("Expected an existing file")
        if (self.operation in ("create", "move")) != (self.destination is not None):
            raise ValueError("Expected an unused destination")
        if (self.operation in ("create", "edit")) != (self.text is not None):
            raise ValueError("Expected new text")
        if self.text is not None and (len(self.text.encode()) > MAX_TEXT or "\x00" in self.text):
            raise ValueError("Provide UTF-8 text up to one MiB")
        for name in [self.source, self.destination]:
            if name is not None:
                components(name)
        if self.source == self.destination:
            raise ValueError("Use different names")
        return self


class FileCommit(Strict):
    nonce: str = Field(pattern=r"^[0-9a-f]{48}$", repr=False)
    allow: bool


class UndoPrepare(FileCheckpoint):
    checkpoint_id: UUID | None = None


METHODS: dict[str, type[Strict]] = {
    "file_prepare": FilePrepare,
    "file_commit": FileCommit,
    "file_checkpoint": FileCheckpoint,
    "files_list": FilesList,
    "undo_prepare": UndoPrepare,
    "undo_commit": FileCommit,
}
