"""Acceptance H. All visible file mutations are confined to fixture folders."""

from __future__ import annotations

import asyncio
import json
from collections.abc import AsyncIterator
from dataclasses import dataclass
from pathlib import Path
from typing import Any
from uuid import uuid4

import pytest
from pydantic import ValidationError

from orbit.concurrency.resources import Coordinator
from orbit.ipc.control import Fault
from orbit.recovery import METHODS, FileManager
from orbit.storage.db import Store


@dataclass
class Desk:
    store: Store
    manager: FileManager
    root: Path
    task: str

    async def request(self, method: str, **args: Any) -> dict[str, Any]:
        if method not in ("file_commit", "undo_commit"):
            args.setdefault("folder", str(self.root))
            if method != "files_list":
                args.setdefault("task_id", self.task)
        return await self.manager.dispatch(method, METHODS[method].model_validate(args))

    async def review(self, verb: str, **args: Any) -> str:
        result = await self.request(verb + "_prepare", **args)
        assert result["description"]
        return str(result["nonce"])

    async def commit(self, verb: str, nonce: str, allow: bool = True) -> str:
        result = await self.request(verb + "_commit", nonce=nonce, allow=allow)
        return str(result["task_id"])

    async def apply(self, operation: str, **args: Any) -> str:
        nonce = await self.review("file", operation=operation, **args)
        return await self.commit("file", nonce)

    async def undo(self, **args: Any) -> str:
        return await self.commit("undo", await self.review("undo", **args))

    async def tasks(self) -> list[dict[str, Any]]:
        return (await self.request("files_list"))["tasks"]

    async def restart(self) -> None:
        await self.store.close()
        self.store = Store(self.store.path)
        await self.store.open()
        self.manager = FileManager(self.store, Coordinator())


@pytest.fixture
async def desk(tmp_path: Path) -> AsyncIterator[Desk]:
    db = Store(tmp_path / "db.sqlite")
    await db.open()
    root = tmp_path / "Local work"
    root.mkdir()
    (root / "Archive").mkdir()
    (root / "report.txt").write_text("synthetic original report")
    d = Desk(db, FileManager(db, Coordinator()), root, str(uuid4()))
    try:
        yield d
    finally:
        d.manager.interrupt()
        await d.store.close()


def tree(root: Path) -> dict[str, bytes | None]:
    return {
        str(path.relative_to(root)): path.read_bytes() if path.is_file() else None
        for path in root.rglob("*")
    }


async def test_task_undo_restores_original_after_restart(desk: Desk) -> None:
    initial = tree(desk.root)
    assert await desk.apply("create", destination="scratch.md", text="draft") == desk.task
    await desk.apply("move", source="report.txt", destination="Archive/renamed.txt")
    await desk.apply("edit", source="Archive/renamed.txt", text="new private content")
    await desk.apply("move", source="Archive/renamed.txt", destination="Archive/final.txt")
    await desk.apply("trash", source="Archive/final.txt")
    await desk.restart()
    tasks = await desk.tasks()
    assert tasks[0]["count"] == 5 and tasks[0]["reversible"]
    assert await desk.undo() == desk.task
    assert tree(desk.root) == initial
    assert await desk.tasks() == []
    log = await desk.store.rows("SELECT * FROM journal ORDER BY seq")
    assert len(log) == 20
    assert [e["recovery"] for e in log[-2:]] == ["DISPATCH", "UNDONE"]
    assert all(e["verification"] == "VERIFIED" for e in log[1::2])
    assert all(e["resulting_version"] > e["previous_version"] for e in log[1::2])
    assert "Archive" not in json.dumps(log) and "private content" not in json.dumps(log)
    assert len(await desk.store.rows("SELECT * FROM dependencies")) >= 8


async def test_undo_preflights_entire_chain_and_checks_again_after_confirmation(desk: Desk) -> None:
    await desk.apply("edit", source="report.txt", text="planned version")
    await desk.apply("create", destination="second.txt", text="second")
    approval = await desk.review("undo")
    (desk.root / "report.txt").write_text("human version")
    with pytest.raises(Fault):
        await desk.commit("undo", approval)
    with pytest.raises(Fault):
        await desk.review("undo")
    assert (desk.root / "report.txt").read_text() == "human version"
    assert (desk.root / "second.txt").read_text() == "second"
    assert not (await desk.tasks())[0]["reversible"]


async def test_explicit_checkpoint(desk: Desk) -> None:
    await desk.apply("edit", source="report.txt", text="version 1")
    marker = await desk.request("file_checkpoint")
    await desk.apply("edit", source="report.txt", text="version 2")
    await desk.apply("edit", source="report.txt", text="version 3")
    assert (await desk.tasks())[0]["checkpoints"] == [
        {"id": marker["checkpoint_id"], "position": 1}
    ]
    await desk.undo(**marker)
    assert (desk.root / "report.txt").read_text() == "version 1"
    await desk.undo()
    assert (desk.root / "report.txt").read_text() == "synthetic original report"


async def test_no_overwrite_replay_or_unreviewed_mutation(desk: Desk) -> None:
    review = await desk.review("file", operation="create", destination="scratch.txt", text="orb")
    assert not (desk.root / "scratch.txt").exists()
    (desk.root / "scratch.txt").write_text("intervening user")
    with pytest.raises(Fault):
        await desk.commit("file", review)
    with pytest.raises(Fault):
        await desk.commit("file", review)
    assert (desk.root / "scratch.txt").read_text() == "intervening user"
    with pytest.raises(Fault):
        await desk.review("file", operation="move", source="report.txt", destination="scratch.txt")
    approval = await desk.review("file", operation="trash", source="report.txt")
    await desk.commit("file", approval, False)
    approval = await desk.review("file", operation="trash", source="report.txt")
    desk.manager.interrupt()
    with pytest.raises(Fault):
        await desk.commit("file", approval)
    assert (desk.root / "report.txt").read_text() == "synthetic original report"


@pytest.mark.parametrize(
    "path",
    [
        "",
        "/etc/test",
        "..",
        "../outside",
        "f/../outside",
        "./relative",
        "a//b",
        "a/",
        "null\x00",
        "two\nlines",
        "a\\b",
        "\u202espoof",
        "Orbit Trash/a",
    ],
)
async def test_malformed_or_outside_paths(desk: Desk, path: str) -> None:
    with pytest.raises(ValidationError):
        await desk.review("file", operation="create", destination=path, text="test")


async def test_symlinks_hard_links_and_swapped_parent_rejected(desk: Desk) -> None:
    outside = desk.root.parent / "outside"
    outside.mkdir()
    (outside / "priv.txt").write_text("unchanged")
    (desk.root / "link").symlink_to(outside)
    (desk.root / "alias.txt").symlink_to(outside / "priv.txt")
    (desk.root / "two.txt").hardlink_to(outside / "priv.txt")
    for path in ["link/priv.txt", "alias.txt", "two.txt"]:
        with pytest.raises(Fault):
            await desk.review("file", operation="edit", source=path, text="denied")
    with pytest.raises(Fault):
        await desk.request("files_list", folder=str(desk.root / "link"))
    review = await desk.review(
        "file", operation="move", source="report.txt", destination="Archive/item"
    )
    (desk.root / "Archive").rename(desk.root / "old")
    (desk.root / "Archive").symlink_to(outside)
    with pytest.raises(Fault):
        await desk.commit("file", review)
    assert tree(outside) == {"priv.txt": b"unchanged"}


async def test_concurrent_approvals_reject_stale_write(desk: Desk) -> None:
    first = await desk.review("file", operation="edit", source="report.txt", text="agent A")
    second = await desk.review(
        "file", operation="edit", source="report.txt", text="agent B", task_id=str(uuid4())
    )
    result = await asyncio.gather(
        desk.commit("file", first), desk.commit("file", second), return_exceptions=True
    )
    assert sum(isinstance(r, Fault) for r in result) == 1
    assert (desk.root / "report.txt").read_text() in ("agent A", "agent B")
    assert len(await desk.tasks()) == 1


async def test_task_dependencies_do_not_block_unrelated_files(desk: Desk) -> None:
    second, third = str(uuid4()), str(uuid4())
    await desk.apply("create", destination="work", text="initial")
    await desk.apply("edit", source="work", text="changed", task_id=second)
    await desk.apply("create", destination="other", text="", task_id=third)
    first = next(t for t in await desk.tasks() if t["id"] == desk.task)
    assert first["blocked_by"] == [second] and not first["reversible"]
    with pytest.raises(Fault):
        await desk.undo()
    await desk.undo(task_id=second)
    await desk.undo()
    assert (desk.root / "other").read_text() == ""


async def test_retention_never_erases_orbit_trash_or_other_documents(desk: Desk) -> None:
    await desk.apply("edit", source="report.txt", text="revision")
    await desk.apply("trash", source="report.txt")
    await desk.manager.purge(30)
    assert (await desk.tasks())[0]["count"] == 2
    initial = tree(desk.root)
    await desk.manager.reset()
    assert tree(desk.root) == initial
    assert any("Orbit Trash/" in key and content == b"revision" for key, content in initial.items())
    assert not await desk.tasks()
    assert tree(desk.store.path.parent / "file-recovery") == {}


async def test_selective_invalidation_after_correction(desk: Desk) -> None:
    await desk.apply("create", destination="A.txt", text="first")
    dependent = await desk.review(
        "file", operation="edit", source="A.txt", text="second", task_id=str(uuid4())
    )
    independent = await desk.review(
        "file", operation="create", destination="B.txt", text="unrelated", task_id=str(uuid4())
    )
    await desk.undo()
    with pytest.raises(Fault):
        await desk.commit("file", dependent)
    await desk.commit("file", independent)
    assert not (desk.root / "A.txt").exists()
    assert (desk.root / "B.txt").read_text() == "unrelated"


async def test_picker_cannot_retarget_private_snapshot_or_database_via_ancestor(desk: Desk) -> None:
    await desk.apply("edit", source="report.txt", text="replacement")
    parent = desk.store.path.parent
    private = parent / "file-recovery"
    backup = next(private.glob("*.data"))
    for folder, source in [
        (private, backup.name),
        (parent, "file-recovery/" + backup.name),
        (parent, "FILE-RECOVERY/" + backup.name),
        (parent, desk.store.path.name),
        (parent, desk.store.path.name.upper()),
    ]:
        with pytest.raises(Fault):
            await desk.review(
                "file", folder=str(folder), task_id=str(uuid4()), operation="trash", source=source
            )
    assert backup.read_text() == "synthetic original report"
    assert await desk.undo() == desk.task


async def test_root_swapped_with_new_directory_after_review(desk: Desk) -> None:
    token = await desk.review("file", operation="create", destination="work.txt", text="contents")
    former = desk.root.parent / "former"
    desk.root.rename(former)
    desk.root.mkdir()
    with pytest.raises(Fault):
        await desk.commit("file", token)
    assert not (former / "work.txt").exists()
    assert not (desk.root / "work.txt").exists()


async def test_rollback_never_replaces_new_human_destination(desk: Desk) -> None:
    await desk.apply("move", source="report.txt", destination="Archive/report.txt")
    token = await desk.review("undo")
    (desk.root / "report.txt").write_text("a different file")
    with pytest.raises(Fault):
        await desk.commit("undo", token)
    assert (desk.root / "report.txt").read_text() == "a different file"
    assert (desk.root / "Archive/report.txt").read_text() == "synthetic original report"


async def test_files_are_bounded_regular_and_text_edits_are_utf8(desk: Desk) -> None:
    from orbit.recovery.contract import MAX_FILE, MAX_TEXT

    with pytest.raises(ValidationError):
        await desk.review(
            "file", operation="create", destination="over", text="🟦" * (MAX_TEXT // 4 + 1)
        )
    (desk.root / "binary").write_bytes(b"\xff\x00")
    with pytest.raises(Fault):
        await desk.review("file", operation="edit", source="binary", text="test")
    with (desk.root / "big").open("wb") as handle:
        handle.truncate(MAX_FILE + 1)
    for item in ("big", "Archive"):
        with pytest.raises(Fault):
            await desk.review("file", operation="trash", source=item)


async def test_snapshot_digest_detects_replacement_even_after_approval(desk: Desk) -> None:
    await desk.apply("edit", source="report.txt", text="replacement")
    token = await desk.review("undo")
    changed = next((desk.store.path.parent / "file-recovery").glob("*.data"))
    changed.write_text("tampered")
    with pytest.raises(Fault):
        await desk.commit("undo", token)
    assert (desk.root / "report.txt").read_text() == "replacement"
    assert changed.read_text() == "tampered"


async def test_redaction_private_metadata_expiry_and_one_shot_approval(
    desk: Desk, monkeypatch: pytest.MonkeyPatch
) -> None:
    from orbit.recovery import manager

    name = "S1234567D-private-name"
    text = "local@example.invalid"
    token = await desk.review("file", operation="create", destination=name, text=text)
    current = manager.monotonic()
    with monkeypatch.context() as patch:
        patch.setattr(manager, "monotonic", lambda: current + 1000)
        with pytest.raises(Fault):
            await desk.commit("file", token)
    assert not (desk.root / name).exists()
    token = await desk.review("file", operation="create", destination=name, text=text)
    with pytest.raises(Fault):
        await desk.commit("undo", token)
    with pytest.raises(Fault):
        await desk.commit("file", token)
    await desk.apply("create", destination=name, text=text)
    await desk.apply("edit", source=name, text="second")
    records = await desk.store.rows("SELECT * FROM file_changes") + await desk.store.rows(
        "SELECT * FROM journal"
    )
    for private in [name, text, str(desk.root), token]:
        assert private not in json.dumps(records)
    directory = desk.store.path.parent / "file-recovery"
    assert directory.stat().st_mode & 0o077 == 0
    assert all(file.stat().st_mode & 0o077 == 0 for file in directory.iterdir())


async def test_nonempty_user_trash_preserved(desk: Desk) -> None:
    container = desk.root / "Orbit Trash"
    container.mkdir(mode=0o700)
    (container / "user.txt").write_text("unrelated")
    original = tree(desk.root)
    await desk.apply("trash", source="report.txt")
    await desk.undo()
    assert tree(desk.root) == original


@pytest.mark.parametrize("cancel", [False, True])
async def test_stop_or_cancel_while_worker_is_about_to_mutate(
    desk: Desk, monkeypatch: pytest.MonkeyPatch, cancel: bool
) -> None:
    from threading import Event

    from orbit.recovery.changes import Workspace

    before = Event()
    release = Event()
    original = Workspace.apply

    def pause(self, entry, undo, stop):
        before.set()
        assert release.wait(5)
        return original(self, entry, undo, stop)

    monkeypatch.setattr(Workspace, "apply", pause)
    nonce = await desk.review(
        "file", operation="edit", source="report.txt", text="should not apply"
    )
    running = asyncio.create_task(desk.commit("file", nonce))
    assert await asyncio.to_thread(before.wait, 5)
    if cancel:
        running.cancel()
        await asyncio.sleep(0)
    else:
        desk.manager.interrupt()
    release.set()
    with pytest.raises(asyncio.CancelledError if cancel else Fault):
        await running
    assert (desk.root / "report.txt").read_text() == "synthetic original report"
    assert not await desk.tasks()
    await desk.manager.reset()
    assert tree(desk.store.path.parent / "file-recovery") == {}
