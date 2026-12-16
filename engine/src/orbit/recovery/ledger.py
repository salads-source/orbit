"""Commit the journal intent before a filesystem operation, then append its verified result."""

from __future__ import annotations

import hashlib
import sqlite3
import unicodedata
from time import time
from typing import TYPE_CHECKING, Any
from uuid import uuid4

from orbit.ipc.control import Fault

from .changes import Entry, Intent
from .contract import MAX_STEPS
from .filesystem import changed

if TYPE_CHECKING:
    from orbit.storage.db import Store

type Row = dict[str, Any]


def _key(root: str, path: str | None) -> str:
    if not path:
        return ""
    path = unicodedata.normalize("NFC", path).casefold()
    return hashlib.sha256(f"{root}/{path}".encode()).hexdigest()


def resource_keys(item: Intent) -> set[str]:
    return {"file-task:" + item.task_id} | {
        "file:" + _key(item.root, name) for name in (item.source, item.destination) if name
    }


def _record(db: sqlite3.Connection, row: Row, state: str, landed: bool | None) -> None:
    resource = "file:" + row["destination_key"]
    previous = db.execute(
        "SELECT version FROM resource_versions WHERE resource=?", (resource,)
    ).fetchone()
    before = int(previous[0]) if previous else 0
    after = before + int(bool(landed))
    verdict = "INCONCLUSIVE" if landed is None else ("VERIFIED" if landed else "FAILED")
    prefix = "undo." if row["active_id"] != row["action_id"] else "file."
    db.execute(
        """INSERT INTO journal VALUES (NULL,?,?,?,?,?,?,?,?,?,?,?)""",
        (
            row["task_id"],
            row["task_id"],
            row["active_id"],
            time(),
            resource,
            prefix + row["category"],
            before,
            after,
            verdict,
            "REVERSIBLE" if prefix == "file." else "UNKNOWN",
            state,
        ),
    )
    if landed:
        for key in {row["source_key"], row["destination_key"]} - {""}:
            db.execute(
                """INSERT INTO resource_versions VALUES(?,1)
                        ON CONFLICT(resource) DO UPDATE SET version=version+1""",
                ("file:" + key,),
            )


def _plans(db: sqlite3.Connection, root: str, task_id: str) -> int:
    old = db.execute(
        "SELECT root,position FROM file_changes WHERE task_id=? ORDER BY position DESC LIMIT 1",
        (task_id,),
    ).fetchone()
    if old and old["root"] != root:
        raise Fault("Use the original folder for this file task.")
    if old and old["position"] >= MAX_STEPS:
        raise Fault("Start a new task after 32 file operations.")
    if db.execute("SELECT 1 FROM tasks WHERE id=?", (task_id,)).fetchone():
        raise Fault("Choose a separate task ID for files.")
    return 1 + (old["position"] if old else 0)


class Ledger:
    def __init__(self, db: Store):
        self.db = db

    async def check_task(self, root: str, task_id: str) -> None:
        await self.db.run(lambda con: _plans(con, root, task_id))

    async def begin(self, entry: Entry, undo: bool) -> Row:
        item = entry.intent

        def write(db: sqlite3.Connection) -> Row:
            now = time()
            if undo:
                active = uuid4().hex
                result = db.execute(
                    """UPDATE file_changes SET active_id=?,state='UNDOING',updated_at=?
                      WHERE action_id=? AND manifest_digest=? AND state='APPLIED'""",
                    (active, now, item.id, entry.digest),
                )
                if result.rowcount != 1:
                    raise changed()
                parents = {item.id}
            else:
                active = item.id
                source = _key(item.root, item.source)
                destination = _key(item.root, item.destination)
                parents = set()
                for key in {source, destination} - {""}:
                    prior = db.execute(
                        """SELECT action_id FROM file_changes WHERE root=? AND state='APPLIED'
                        AND (source_key=? OR destination_key=?) ORDER BY seq DESC LIMIT 1""",
                        (item.root, key, key),
                    ).fetchone()
                    if prior:
                        parents.add(prior[0])
                position = _plans(db, item.root, item.task_id)
                db.execute(
                    """INSERT INTO file_changes (action_id,task_id,root,position,category,manifest_digest,
                  source_key,destination_key,active_id,state,created_at,updated_at)
                  VALUES(?,?,?,?,?,?,?,?,?,'APPLYING',?,?)""",
                    (
                        item.id,
                        item.task_id,
                        item.root,
                        position,
                        item.operation,
                        entry.digest,
                        source,
                        destination,
                        active,
                        now,
                        now,
                    ),
                )
            row = dict(
                db.execute("SELECT * FROM file_changes WHERE action_id=?", (item.id,)).fetchone()
            )
            db.executemany(
                "INSERT INTO dependencies VALUES (?,?)", [(parent, active) for parent in parents]
            )
            _record(db, row, "DISPATCH", None)
            return row

        return await self.db.run(write)

    async def resolve(self, row: Row, after: bool, *, restart: bool = False) -> None:
        undo = row["state"] == "UNDOING"
        landed = after != undo
        state = "APPLIED" if after else ("UNDONE" if undo else "ABORTED")
        outcome = ("UNDONE" if undo else "APPLIED") if landed else "REJECTED"

        def finish(db: sqlite3.Connection) -> None:
            result = db.execute(
                """UPDATE file_changes SET state=?,updated_at=?
                         WHERE action_id=? AND active_id=? AND state=?""",
                (state, time(), row["action_id"], row["active_id"], row["state"]),
            )
            if result.rowcount != 1:
                raise changed()
            _record(db, row, ("RECOVERED_" if restart else "") + outcome, landed)

        await self.db.run(finish)

    async def pending(self, root: str) -> list[Row]:
        return await self.db.rows(
            "SELECT * FROM file_changes WHERE root=? AND state IN ('APPLYING','UNDOING')", root
        )

    async def active(self, root: str, task_id: str, checkpoint: str | None = None) -> list[Row]:
        start = 0
        if checkpoint:
            found = await self.db.rows(
                "SELECT position FROM checkpoints WHERE task_id=? AND id=?", task_id, checkpoint
            )
            if not found:
                raise Fault("This checkpoint does not belong to the selected file task.")
            start = found[0]["position"]
        rows = await self.db.rows(
            """SELECT * FROM file_changes WHERE root=? AND task_id=? AND position>?
            AND state='APPLIED' ORDER BY position DESC""",
            root,
            task_id,
            start,
        )
        if not rows:
            raise Fault("No file changes to undo for this selection.")
        return rows

    async def dependents(self, root: str, task_id: str) -> list[str]:
        rows = await self.db.rows(
            """SELECT DISTINCT downstream.task_id AS id FROM file_changes source
             JOIN dependencies d ON d.parent=source.action_id
             JOIN file_changes downstream ON d.child=downstream.action_id
             WHERE source.root=? AND source.task_id=? AND downstream.task_id<>source.task_id
             AND source.state='APPLIED' AND downstream.state IN ('APPLIED','APPLYING','UNDOING')""",
            root,
            task_id,
        )
        return [r["id"] for r in rows]

    async def checkpoint(self, root: str, task_id: str) -> str:
        def save(db: sqlite3.Connection) -> str:
            row = db.execute(
                """SELECT max(position) FROM file_changes WHERE root=? AND task_id=?
                  AND state='APPLIED'""",
                (root, task_id),
            ).fetchone()
            if not row[0]:
                raise Fault("Apply a file operation before creating a checkpoint.")
            previous = db.execute(
                "SELECT id FROM checkpoints WHERE task_id=? AND position=?", (task_id, row[0])
            ).fetchone()
            if previous:
                return str(previous[0])
            key = uuid4().hex
            db.execute("INSERT INTO checkpoints VALUES(?,?,?,?)", (key, task_id, row[0], time()))
            return key

        return await self.db.run(save)

    async def tasks(self, root: str) -> list[Row]:
        return await self.db.rows(
            """SELECT task_id AS id,count(*) AS count,min(created_at) AS created_at
           FROM file_changes WHERE root=? AND state IN ('APPLIED','APPLYING','UNDOING')
           GROUP BY task_id ORDER BY max(updated_at) DESC LIMIT 100""",
            root,
        )

    async def checkpoints(self, task_id: str) -> list[Row]:
        return await self.db.rows(
            "SELECT id,position FROM checkpoints WHERE task_id=? ORDER BY position", task_id
        )

    async def expired(self, days: int) -> list[Row]:
        return await self.db.rows(
            """SELECT * FROM file_changes WHERE task_id IN (
          SELECT task_id FROM file_changes GROUP BY task_id
          HAVING max(updated_at)<=? AND sum(state IN ('APPLYING','UNDOING'))=0)""",
            time() - max(0, days) * 86400,
        )

    async def forget(self, ids: set[str]) -> None:
        def clear(db: sqlite3.Connection) -> None:
            for task_id in ids:
                db.execute("DELETE FROM checkpoints WHERE task_id=?", (task_id,))
                db.execute("DELETE FROM file_changes WHERE task_id=?", (task_id,))

        await self.db.run(clear)
