"""Use only disposable files. No Finder, model, account or personal folders."""

from __future__ import annotations

import asyncio
import json
import os
import stat
import sys
import tempfile
import unicodedata
from pathlib import Path
from threading import Event
from typing import Any

import pytest
from pydantic import ValidationError
from test_files_service import local
from test_process import child

from orbit.contracts import Rect
from orbit.ipc.control import Fault, encode
from orbit.privacy import Policy
from orbit.recovery import discovery, manager
from orbit.recovery.discovery import InspectFile, SearchFiles, inspect_file, search_files


@pytest.fixture
def root(tmp_path: Path) -> Path:
    folder = tmp_path / "Selected"
    folder.mkdir()
    return folder


def search(root: Path, **filters: Any) -> dict[str, Any]:
    return search_files(SearchFiles(folder=str(root), **filters), Event())


def request(root: Path, *, policy: Policy | None = None, excerpt: bool = True) -> InspectFile:
    policy = policy or Policy()
    (row,) = search(root, policy=policy)["matches"]
    return InspectFile(
        folder=str(root),
        relative=row["relative"],
        stamp=row["stamp"],
        policy=policy,
        excerpt=excerpt,
    )


def test_plain_words_and_extension_match_basename_only(root: Path) -> None:
    child = root / "London"
    child.mkdir()
    (child / "memo.txt").write_text("London Paris")
    (child / "Re\u0301sume\u0301 London.TXT").write_text("Data")
    (child / "Résumé london.pdf").write_bytes(b"%PDF-")
    result = search(root, query="LONDON résumé", extensions=["Txt", "txt", "Md"])
    (match,) = result["matches"]
    assert unicodedata.normalize("NFC", match["relative"]) == "London/Résumé London.TXT"
    assert set(match) == {"relative", "modified", "size", "stamp"}
    assert match["size"] == 4 and match["modified"] > 0
    assert result["scanned"] == 4 and not result["truncated"]
    assert search(root, query="PARIS")["matches"] == []
    assert len(search(root, query="London")["matches"]) == 2


@pytest.mark.parametrize("order", ["recent", "oldest", "name"])
def test_sorted_bounded_results(root: Path, order: str) -> None:
    names = [f"Entry {i:02}.md" for i in range(41)]
    for i, name in enumerate(reversed(names)):
        path = root / name
        path.touch()
        os.utime(path, (1_600_000_000 + i, 1_600_000_000 + i))
    result = search(root, order=order)
    if order == "oldest":
        names.reverse()
    assert [row["relative"] for row in result["matches"]] == names[:32]
    assert result["scanned"] == 41 and result["truncated"]


def test_search_and_reveal_do_not_open_files(root: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    (root / "sample.pdf").write_bytes(b"%PDF-synthetic")
    opened: list[str] = []
    original = os.open

    def trace(name: str, flags: int, *args: Any, **kwargs: Any) -> int:
        if not flags & os.O_DIRECTORY:
            opened.append(name)
        return original(name, flags, *args, **kwargs)

    with monkeypatch.context() as m:
        m.setattr(discovery.os, "open", trace)
        reveal = request(root, excerpt=False)
        result = inspect_file(reveal, Event())
        with pytest.raises(Fault):
            inspect_file(reveal.model_copy(update={"excerpt": True}), Event())
    assert not opened
    assert result == {"excerpt": "", "truncated": False, "labels": []}


@pytest.mark.parametrize(
    "invalid",
    [
        {"query": "other/file"},
        {"query": "*.txt"},
        {"query": ".."},
        {"query": "?"},
        {"query": "a\nb"},
        {"query": "a[b]"},
        {"query": "folder\\test"},
        {"extensions": [".txt"]},
        {"extensions": ["*"]},
        {"order": "unknown"},
        {"query": "valid", "provider": "fake"},
    ],
)
def test_invalid_queries_do_not_enter_scanner(root: Path, invalid: dict[str, Any]) -> None:
    with pytest.raises(ValidationError):
        SearchFiles(folder=str(root), **invalid)
    with pytest.raises(ValidationError):
        InspectFile(folder=str(root), relative="../outside", stamp="0" * 64)


@pytest.mark.parametrize(
    "policy",
    [
        Policy(allowed_targets=["demo"]),
        Policy(excluded_targets=["files"]),
        Policy(allowed_sources=["accessibility"]),
        Policy(allowed_origins=["https://example.invalid"]),
        Policy(hidden_ids=["control"]),
        Policy(masks=[Rect(x=1, y=1, width=10, height=10)]),
        Policy(share_image=True),
    ],
)
def test_restricted_scopes_cannot_search_or_inspect(root: Path, policy: Policy) -> None:
    (root / "sample.txt").touch()
    selected = request(root)
    with pytest.raises(Fault):
        search(root, policy=policy)
    with pytest.raises(Fault):
        inspect_file(selected.model_copy(update={"policy": policy}), Event())


def test_excluded_entries_and_linked_roots(root: Path) -> None:
    outside = root.parent / "Elsewhere"
    outside.mkdir()
    item = outside / "sample.txt"
    item.write_text("OUTSIDE")
    (root / "linked").symlink_to(outside)
    (root / "reference.txt").symlink_to(item)
    os.link(item, root / "another.txt")
    os.mkfifo(root / "pipe.txt")
    for name in ("Program.app", "Project.bundle", "Catalog.custom", ".cache", "Orbit Trash"):
        (root / name).mkdir()
        (root / name / "internal.txt").touch()
    for name in (
        ".dotfile",
        "id_rsa",
        "vault.pem.txt",
        "history.keychain-db",
        "unsafe.command",
        "tokens.txt",
        "cookies.tsv",
        "Login Data.txt",
    ):
        (root / name).touch()
    script = root / "looks regular.txt"
    script.write_text("#!/bin/sh")
    script.chmod(0o755)
    (root / "Visible.txt").touch()
    assert [row["relative"] for row in search(root)["matches"]] == ["Visible.txt"]
    for name in ("linked", "Program.app", "Project.bundle", ".cache", "Orbit Trash"):
        with pytest.raises(Fault):
            search(root / name)


def test_explicit_selection_cannot_reenter_a_skipped_subtree(root: Path) -> None:
    for ancestor in (
        ".hidden",
        "Example.app",
        "Project.custom",
        "Caches",
        "Cache",
        "Code Cache",
        "GPUCache",
        "CacheStorage",
        "__pycache__",
        "node_modules",
        "Keychains",
        "Cookies",
    ):
        chosen = root / "Library" / ancestor / "Visible"
        chosen.mkdir(parents=True)
        (chosen / "internal.txt").touch()
        with pytest.raises(Fault):
            search(chosen)
    assert search(root)["matches"] == []


@pytest.mark.skipif(sys.platform != "darwin", reason="Darwin temporary path alias")
def test_ordinary_private_tmp_folder_and_tmp_alias_are_allowed() -> None:
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="orbit-find-") as tmp:
        path = Path(tmp) / "Private notes"
        path.mkdir()
        (path / "Cache estimates.txt").write_text("Ordinary")
        direct = request(path)
        via_alias = request(Path("/tmp") / path.parent.name / path.name)
        assert direct.stamp == via_alias.stamp
        assert inspect_file(via_alias, Event())["excerpt"] == "Ordinary"


def test_stamps_are_selection_and_policy_bound(root: Path) -> None:
    first = root / "first.txt"
    first.write_text("First")
    selected = request(root, policy=Policy(patterns=["First"]))
    assert len(selected.stamp) == 64 and "first.txt" not in repr(selected)
    (root / "second.txt").write_text("Other")
    assert inspect_file(selected, Event())["excerpt"] == "[redacted]"
    for edit in ({"relative": "second.txt"}, {"stamp": "0" * 64}, {"policy": Policy()}):
        with pytest.raises(Fault):
            inspect_file(selected.model_copy(update=edit), Event())
    initial = first.stat()
    first.write_text("Other")
    os.utime(first, ns=(initial.st_atime_ns, initial.st_mtime_ns))
    for excerpt in (True, False):
        with pytest.raises(Fault):
            inspect_file(selected.model_copy(update={"excerpt": excerpt}), Event())


def test_component_swap_blocks_a_previous_selection(root: Path) -> None:
    box = root / "Box"
    box.mkdir()
    (box / "note.txt").write_text("Inside")
    selected = request(root)
    moved = root.parent / "Moved"
    box.rename(moved)
    box.symlink_to(moved)
    with pytest.raises(Fault) as caught:
        inspect_file(selected, Event())
    assert "note" not in caught.value.message and str(root) not in caught.value.message


def test_moved_subtree_discards_inflight_search(
    root: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    folder = root / "Folder"
    folder.mkdir()
    (folder / "local.txt").touch()
    stamp = discovery._stamp

    def move_after_match(*args: Any) -> str:
        result = stamp(*args)
        folder.rename(root.parent / "Moved")
        folder.mkdir()
        return result

    monkeypatch.setattr(discovery, "_stamp", move_after_match)
    with pytest.raises(Fault, match="changed"):
        search(root)


def test_inflight_replacement_drops_the_excerpt(
    root: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    path = root / "item.md"
    path.write_text("Before")
    selected = request(root)
    read = discovery._read

    def racing(*args: Any) -> str:
        result = read(*args)
        path.rename(root / "old.md")
        path.write_text("After")
        return result

    monkeypatch.setattr(discovery, "_read", racing)
    with pytest.raises(Fault):
        inspect_file(selected, Event())


def test_text_is_sanitised_as_one_document_before_truncation(root: Path) -> None:
    path = root / "Example.txt"
    path.write_text(
        "Visible é\nalice@example.invalid\nS1234567D\n4111 1111 1111 1111\n"
        "https://example.invalid/?hidden\nLOCAL-MARKER\n",
        encoding="utf-8-sig",
    )
    policy = Policy(allowed_targets=["files"], allowed_sources=["files"], patterns=["LOCAL-MARKER"])
    output = inspect_file(request(root, policy=policy), Event())
    assert not output["truncated"]
    assert {"PERSONAL", "FINANCIAL"} <= set(output["labels"])
    assert output["excerpt"].startswith("Visible é\n")
    for denied in ("alice", "1234567", "4111", "example.invalid", "hidden", "LOCAL"):
        assert denied not in output["excerpt"]
    path.write_text("x" * 4091 + " LOCAL-MARKER " + "x" * 220)
    clipped = inspect_file(request(root, policy=policy), Event())
    assert clipped["truncated"] and clipped["excerpt"] == "x" * 4091 + " "


@pytest.mark.parametrize(
    "data",
    [
        b"binary\0body",
        b"\xff\x80",
        b"x" * 16385,
        b"-----BEGIN PRIVATE KEY-----\nprivate",
        b"api_key = synthetic-example",
        b"password: synthetic-example",
        b"-----BEGIN PUBLIC KEY-----\nsynthetic",
        b"ssh-ed25519 AAAAAAAAAAAAAAAAAAAAAAAA",
    ],
)
def test_unsafe_content_has_no_preview(root: Path, data: bytes) -> None:
    (root / "example.txt").write_bytes(data)
    with pytest.raises(Fault) as caught:
        inspect_file(request(root), Event())
    assert "example" not in caught.value.message


def test_cancellation_depth_and_entry_bounds(root: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    (root / "note.txt").write_text("Summary")
    selected = request(root)
    stop = Event()
    stop.set()
    with pytest.raises(Fault):
        search_files(SearchFiles(folder=str(root)), stop)
    with pytest.raises(Fault):
        inspect_file(selected, stop)
    level = root
    for _ in range(discovery.MAX_DEPTH + 1):
        level = level / "next"
        level.mkdir()
        (level / "item.txt").touch()
    result = search(root)
    assert result["truncated"] and len(result["matches"]) == discovery.MAX_DEPTH + 1
    monkeypatch.setattr(discovery, "MAX_ENTRIES", 2)
    result = search(root)
    assert result["truncated"] and result["scanned"] == 2
    monkeypatch.setattr(discovery, "MAX_SECONDS", 0)
    result = search(root)
    assert result["truncated"] and result["scanned"] == 0


def test_interruption_drops_partial_results_and_content(
    root: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    (root / "note.txt").write_bytes(b"x" * discovery.MAX_READ)
    selected = request(root)
    stop = Event()
    original = discovery._stamp

    def cancel_at_result(*args: Any) -> str:
        stamp = original(*args)
        stop.set()
        return stamp

    with monkeypatch.context() as m:
        m.setattr(discovery, "_stamp", cancel_at_result)
        with pytest.raises(Fault, match="interrupted"):
            search_files(SearchFiles(folder=str(root)), stop)
    original_read = os.read
    sizes: list[int] = []
    stop.clear()

    def cancel_at_read(fd: int, size: int) -> bytes:
        sizes.append(size)
        chunk = original_read(fd, min(size, 100))
        stop.set()
        return chunk

    with monkeypatch.context() as m:
        m.setattr(discovery.os, "read", cancel_at_read)
        with pytest.raises(Fault, match="interrupted"):
            inspect_file(selected, stop)
    assert sizes == [discovery.MAX_READ]
    assert len(inspect_file(selected, Event())["excerpt"]) == 4096


def test_symlink_swapped_in_after_stat_cannot_be_opened(
    root: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    path = root / "sample.txt"
    path.write_text("Allowed")
    outside = root.parent / "separate.txt"
    outside.write_text("UNRELATED")
    selected = request(root)
    original = os.open
    swapped = False

    def replace(name: str, flags: int, *args: Any, **kwargs: Any) -> int:
        nonlocal swapped
        if name == path.name and not flags & os.O_DIRECTORY:
            assert flags & os.O_NOFOLLOW
            path.rename(root / "original.txt")
            path.symlink_to(outside)
            swapped = True
        return original(name, flags, *args, **kwargs)

    with monkeypatch.context() as m:
        m.setattr(discovery.os, "open", replace)
        with pytest.raises(Fault) as caught:
            inspect_file(selected, Event())
    assert swapped and "UNRELATED" not in caught.value.message


def test_metadata_gate_rejects_nonowners_and_mount_crossings(root: Path) -> None:
    path = root / "sample.txt"
    path.touch()
    info = path.stat()
    assert not discovery._eligible(info, info.st_dev + 1, folder=False)
    other = list(info)
    other[stat.ST_UID] = os.getuid() + 1
    assert not discovery._eligible(os.stat_result(other), info.st_dev, folder=False)
    if hasattr(info, "st_flags"):
        hidden = os.stat_result(tuple(info), {"st_flags": 0x8000})
        assert not discovery._eligible(hidden, info.st_dev, folder=False)


@pytest.mark.parametrize("method", ["search_files", "inspect_file"])
@pytest.mark.parametrize("interrupt", ["pause_all", "stop", "disconnect", "cancel"])
async def test_pending_discovery_stops_without_journalling(
    tmp_path: Path, root: Path, method: str, interrupt: str, monkeypatch: pytest.MonkeyPatch
) -> None:
    (root / "sample.txt").write_text("SYNTHETIC-LOCAL")
    params = {"folder": str(root)} if method == "search_files" else request(root).model_dump()
    started = asyncio.Event()
    loop = asyncio.get_running_loop()
    interrupted = Event()
    worker = getattr(manager, method)

    def gated(req: SearchFiles | InspectFile, stop: Event) -> dict[str, Any]:
        loop.call_soon_threadsafe(started.set)
        if stop.wait(timeout=3):
            interrupted.set()
        return worker(req, stop)

    async with local(tmp_path) as service, asyncio.timeout(5):
        with monkeypatch.context() as m:
            m.setattr(manager, method, gated)
            task = asyncio.create_task(service.dispatch(method, params))
            await started.wait()
            if interrupt == "cancel":
                task.cancel()
                with pytest.raises(asyncio.CancelledError):
                    await task
            else:
                if interrupt == "disconnect":
                    service.disconnected()
                else:
                    await service.dispatch(interrupt, {})
                with pytest.raises(Fault, match="interrupted"):
                    await task
        assert interrupted.is_set()
        if interrupt in {"stop", "disconnect"}:
            with pytest.raises(Fault, match="Emergency stop"):
                await service.dispatch(method, params)
            await service.dispatch("reset_stop", {})
        assert await service.dispatch(method, params)
        assert (await service.dispatch("journal", {}))["entries"] == []
        for table in ("tasks", "file_changes", "audit_events", "resource_versions"):
            assert not await service.db.rows("SELECT * FROM " + table)


async def test_interrupt_during_final_root_check_discards_results(
    tmp_path: Path, root: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    (root / "sample.txt").write_text("Local")
    params = request(root).model_dump()
    original = manager.root_key
    started = asyncio.Event()
    release = Event()
    loop = asyncio.get_running_loop()
    calls = 0

    def final_check(path: Path) -> str:
        nonlocal calls
        calls += 1
        if calls == 2:
            loop.call_soon_threadsafe(started.set)
            assert release.wait(timeout=3)
        return original(path)

    monkeypatch.setattr(manager, "root_key", final_check)
    async with local(tmp_path) as service, asyncio.timeout(5):
        task = asyncio.create_task(service.dispatch("inspect_file", params))
        await started.wait()
        try:
            await service.dispatch("stop", {})
        finally:
            release.set()
        with pytest.raises(Fault, match="interrupted"):
            await task


@pytest.mark.integration
async def test_discovery_in_real_child_is_local_interruptible_and_unjournalled(root: Path) -> None:
    name = "Local-only note.txt"
    marker = "synthetic@example.invalid"
    (root / name).write_text("First line\n" + marker)
    query = {"folder": str(root), "query": "note", "extensions": ["TXT"]}
    async with child() as client:
        result = await client.call("search_files", **query)
        (row,) = result["matches"]
        assert row["relative"] == name and marker not in str(result)
        selection = {"folder": str(root), "relative": name, "stamp": row["stamp"]}
        # Reading an unchanged file under the same policy in another engine
        # process still requires a fresh selection.
        with pytest.raises(Fault):
            inspect_file(InspectFile.model_validate(selection), Event())
        assert await client.call("inspect_file", **selection) == {
            "excerpt": "",
            "labels": [],
            "truncated": False,
        }
        preview = await client.call("inspect_file", **selection, excerpt=True)
        assert preview["excerpt"] == "First line\n[redacted]" and "PERSONAL" in preview["labels"]

        # One write delivers both commands before the child gets a chance to
        # finish its worker. The controller must keep reading emergency input.
        for method, params, command in [
            ("search_files", query, "pause_all"),
            ("inspect_file", {**selection, "excerpt": True}, "stop"),
        ]:
            pending, interrupt = client.seq + 1, client.seq + 2
            client.seq = interrupt
            client.w.write(
                encode({"id": pending, "method": method, "params": params})
                + encode({"id": interrupt, "method": command, "params": {}})
            )
            replies: dict[int, dict[str, Any]] = {}
            async with asyncio.timeout(5):
                while len(replies) != 2:
                    packet = json.loads(await client.r.readline())
                    assert all(
                        s not in str(packet) for s in (name, marker, str(root), "First line")
                    )
                    if packet.get("id") in (pending, interrupt):
                        replies[packet["id"]] = packet
            assert "result" in replies[interrupt]
            assert "interrupted" in replies[pending]["error"]["message"]
            assert "result" not in replies[pending]
        snapshot = await client.call("snapshot")
        assert snapshot["stopped"] and not snapshot["tasks"]
        assert all(s not in str(snapshot) for s in (name, marker, str(root), "First line"))
        assert (await client.call("journal"))["entries"] == []
        await client.call("reset_stop")
        assert (await client.call("search_files", **query)) == result
