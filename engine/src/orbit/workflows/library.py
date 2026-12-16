from __future__ import annotations

import sqlite3
from time import time
from uuid import uuid4

from pydantic import Field

from orbit.agent.state import State
from orbit.configuration.run import Run
from orbit.contracts import Identity, Strict
from orbit.ipc.control import Fault, Packet
from orbit.privacy import Policy, PrivacyFilter
from orbit.scheduler.pool import Pool
from orbit.workflows.recipe import Recipe, Replay


class SaveRecipe(Strict):
    name: str = Field(min_length=1, max_length=64)
    task_id: Identity | None = None
    recording: Recipe | None = None


class PlayRecipe(Strict):
    workflow_id: Identity
    request: Run
    arguments: dict[str, str] = Field(default_factory=dict, max_length=32, repr=False)
    repair: bool = False
    start_at: float | None = Field(None, gt=0)
    when_visible: str | None = Field(None, min_length=1, max_length=160, repr=False)


class Library:
    def __init__(self, pool: Pool):
        self.pool = pool
        self.db = pool.runner.db

    async def list(self) -> Packet:
        rows = await self.db.rows("SELECT * FROM workflows ORDER BY created_at DESC LIMIT 100")
        for row in rows:
            recipe = Recipe.model_validate_json(row.pop("recipe"))
            row.update(parameters=sorted(recipe.inputs), steps=[s.action for s in recipe.steps])
        return {"workflows": rows}

    async def save(self, p: SaveRecipe) -> Packet:
        if bool(p.task_id) == bool(p.recording):
            raise Fault("Select one completed task or reviewed demonstration.")
        recipe = p.recording
        sanitize = PrivacyFilter(Policy())
        if p.task_id:
            t = self.pool.tasks.get(p.task_id)
            if not t or t.state != State.COMPLETED:
                raise Fault("Only a successfully completed browser task can be saved.")
            recipe = t.draft.recipe()
            sanitize = t.filter
        if not recipe:
            raise Fault("This run has no reusable sequence of stable browser controls.")
        name = p.name.strip()
        if not name or sanitize.redact(name) != name or "[" in name or "<" in name:
            raise Fault("Choose a short name without sensitive data.")
        identifier = uuid4().hex
        origin = recipe.origin
        payload = recipe.model_dump_json()

        def write(db: sqlite3.Connection) -> int:
            version = db.execute(
                "SELECT coalesce(max(revision),0)+1 FROM workflows WHERE name=?", (name,)
            ).fetchone()[0]
            db.execute(
                "INSERT INTO workflows VALUES(?,?,?,?,?,?)",
                (identifier, name, version, origin, payload, time()),
            )
            return int(version)

        return {"id": identifier, "revision": await self.db.run(write)}

    async def load(self, p: PlayRecipe) -> Replay:
        if p.request.finish_on_match:
            raise Fault("A saved workflow must complete every step.")
        if p.repair and p.request.mode in {"guide", "dry_run"}:
            raise Fault("Workflow previews never run a recovery instruction.")
        if p.start_at is not None and not 0 < p.start_at - time() < p.request.ttl_seconds:
            raise Fault("Choose a future time before the task grant expires.")
        if p.when_visible is not None and not p.when_visible.strip():
            raise Fault("Enter visible text for the workflow to wait for.")
        if (p.start_at is not None or p.when_visible) and p.request.mode in {"guide", "dry_run"}:
            raise Fault("Preview the workflow immediately or choose a permitted execution mode.")
        records = await self.db.rows("SELECT recipe FROM workflows WHERE id=?", p.workflow_id)
        if not records:
            raise Fault("That workflow was deleted.")
        if p.request.target.startswith(("native:", "display:")):
            raise Fault("Workflows require a browser target.")
        recipe = Recipe.model_validate_json(records[0]["recipe"])
        return Replay(recipe, p.arguments, p.repair, p.start_at, p.when_visible)
