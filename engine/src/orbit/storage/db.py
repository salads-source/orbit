"""One SQLite writer thread. Callers pass values, never raw observations or model output."""

import asyncio
import sqlite3
from collections.abc import Callable, Iterable
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from time import time

from orbit.agent.state import TERMINAL, Lifecycle, State
from orbit.contracts import Verdict
from orbit.recovery import SCHEMA as FILE_SCHEMA

MIGRATIONS = [
    """
CREATE TABLE tasks (
 id TEXT PRIMARY KEY, state TEXT NOT NULL, mode TEXT NOT NULL,
 target TEXT NOT NULL, provider TEXT NOT NULL, created_at REAL NOT NULL,
 updated_at REAL NOT NULL
);
CREATE TABLE journal (
 seq INTEGER PRIMARY KEY AUTOINCREMENT, task_id TEXT NOT NULL, agent_id TEXT NOT NULL,
 action_id TEXT NOT NULL, timestamp REAL NOT NULL, resource TEXT NOT NULL, category TEXT NOT NULL,
 previous_version INTEGER NOT NULL, resulting_version INTEGER NOT NULL,
 verification TEXT NOT NULL, reversal TEXT NOT NULL, recovery TEXT NOT NULL,
 UNIQUE(action_id,recovery)
);
CREATE INDEX journal_task ON journal(task_id,seq);
CREATE TABLE dependencies (
 parent TEXT NOT NULL, child TEXT NOT NULL, PRIMARY KEY(parent,child)
);
CREATE TABLE resource_versions (resource TEXT PRIMARY KEY, version INTEGER NOT NULL);
CREATE TABLE audit_events (
 seq INTEGER PRIMARY KEY, timestamp REAL NOT NULL, sender TEXT NOT NULL,
 recipient TEXT NOT NULL, category TEXT NOT NULL, allowed INTEGER NOT NULL
);
CREATE TABLE settings (key TEXT PRIMARY KEY, value INTEGER NOT NULL);
""",
    """
CREATE TABLE workflows (
 id TEXT PRIMARY KEY, name TEXT NOT NULL, revision INTEGER NOT NULL,
 origin TEXT NOT NULL, recipe TEXT NOT NULL, created_at REAL NOT NULL,
 UNIQUE(name,revision)
);
CREATE TABLE checkpoints (
 id TEXT PRIMARY KEY, task_id TEXT NOT NULL, position INTEGER NOT NULL,
 timestamp REAL NOT NULL
);
""",
    FILE_SCHEMA,
]


class Store:
    def __init__(self, path: Path):
        self.path = path
        self._pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix="orbit-db")

    async def run[T](self, fn: Callable[[sqlite3.Connection], T]) -> T:
        def transaction() -> T:
            with self._db:
                return fn(self._db)

        return await asyncio.get_running_loop().run_in_executor(self._pool, transaction)

    async def open(self) -> None:
        def setup() -> None:
            db = self._db = sqlite3.connect(self.path, timeout=2)
            self.path.chmod(0o600)
            db.row_factory = sqlite3.Row
            db.execute("PRAGMA journal_mode=WAL")
            db.execute("PRAGMA synchronous=FULL")
            db.execute("PRAGMA foreign_keys=ON")
            db.execute("PRAGMA secure_delete=ON")
            current = db.execute("PRAGMA user_version").fetchone()[0]
            if current > len(MIGRATIONS):
                raise RuntimeError("Unsupported data version")
            for version, migration in enumerate(MIGRATIONS[current:], current + 1):
                db.executescript(
                    f"BEGIN IMMEDIATE;\n{migration}\nPRAGMA user_version={version};\nCOMMIT;"
                )
            # Never replay pending input on restart, even when no result was recorded.
            with db:
                db.execute(
                    "UPDATE tasks SET state=?,updated_at=? WHERE state NOT IN (?,?,?)",
                    (State.CANCELLED, time(), *TERMINAL),
                )

        await asyncio.get_running_loop().run_in_executor(self._pool, setup)

    async def close(self) -> None:
        await asyncio.get_running_loop().run_in_executor(self._pool, self._db.close)
        self._pool.shutdown()

    async def record_task(
        self, task: Lifecycle, mode: str, target_class: str, provider: str
    ) -> None:
        row = (task.id, task.state, mode, target_class, provider, task.created_at, task.updated_at)

        def write(db: sqlite3.Connection) -> None:
            db.execute(
                """INSERT INTO tasks VALUES (?,?,?,?,?,?,?)
                       ON CONFLICT(id) DO UPDATE SET state=excluded.state,updated_at=excluded.updated_at
                       WHERE excluded.updated_at>=tasks.updated_at""",
                row,
            )

        await self.run(write)

    async def append(
        self,
        task_id: str,
        action_id: str,
        resource: str,
        category: str,
        before: int,
        after: int,
        verdict: Verdict = "INCONCLUSIVE",
        reversal: str = "UNKNOWN",
        recovery: str = "DISPATCH",
        parents: Iterable[str] = (),
    ) -> None:
        row = (
            task_id,
            task_id,
            action_id,
            time(),
            resource,
            category,
            before,
            after,
            verdict,
            reversal,
            recovery,
        )

        def write(db: sqlite3.Connection) -> None:
            db.execute("INSERT INTO journal VALUES(NULL,?,?,?,?,?,?,?,?,?,?,?)", row)
            db.executemany(
                "INSERT OR IGNORE INTO dependencies VALUES (?,?)", [(p, action_id) for p in parents]
            )
            db.execute(
                """INSERT INTO resource_versions VALUES (?,?)
                       ON CONFLICT(resource) DO UPDATE SET version=max(version,excluded.version)""",
                (resource, after),
            )

        await self.run(write)

    async def rows(self, sql: str, *params: object) -> list[dict]:
        return await self.run(lambda db: [dict(r) for r in db.execute(sql, params)])

    async def settings(self, **changes: int) -> dict[str, int]:
        def apply(db: sqlite3.Connection) -> dict[str, int]:
            db.executemany("INSERT OR REPLACE INTO settings VALUES(?,?)", changes.items())
            return dict(db.execute("SELECT key,value FROM settings"))

        return await self.run(apply)

    async def purge(self, days: int = 0) -> None:
        cutoff = time() - days * 86400

        def delete(db: sqlite3.Connection) -> None:
            db.execute(
                "DELETE FROM tasks WHERE updated_at<=? AND state IN (?,?,?)", (cutoff, *TERMINAL)
            )
            db.execute(
                """DELETE FROM journal WHERE timestamp<=? AND task_id NOT IN (SELECT id FROM tasks)
                   AND task_id NOT IN (SELECT task_id FROM file_changes)""",
                (cutoff,),
            )
            db.execute(
                "DELETE FROM dependencies WHERE child NOT IN (SELECT action_id FROM journal) OR parent NOT IN (SELECT action_id FROM journal)"
            )
            db.execute("DELETE FROM audit_events WHERE timestamp<=?", (cutoff,))
            db.execute(
                "DELETE FROM resource_versions WHERE resource NOT IN (SELECT resource FROM journal)"
            )

        await self.run(delete)

    async def reset(self) -> None:
        def clear(db: sqlite3.Connection) -> None:
            for table in (
                "workflows",
                "checkpoints",
                "dependencies",
                "journal",
                "tasks",
                "resource_versions",
                "audit_events",
                "settings",
            ):
                db.execute(f"DELETE FROM {table}")

        await self.run(clear)
        await self.run(lambda db: db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchall())

    async def clear_workflows(self) -> None:
        await self.run(lambda db: db.execute("DELETE FROM workflows").rowcount)
