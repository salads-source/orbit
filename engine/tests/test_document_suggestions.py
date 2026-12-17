"""Opt-in spoken name alternatives are local metadata, never search hits."""

from __future__ import annotations

import os
from pathlib import Path
from threading import Event
from typing import Any

import pytest
from pydantic import ValidationError

from orbit.ipc.control import Fault
from orbit.privacy import Policy
from orbit.recovery import discovery
from orbit.recovery.discovery import InspectFile, SearchFiles, inspect_file, search_files


def suggest(folder: Path, query: str, **options: Any) -> dict[str, Any]:
    fields: dict[str, Any] = {"extensions": ["pdf"], "suggest_names": True, **options}
    return search_files(SearchFiles(folder=str(folder), query=query, **fields), Event())


def test_ordinary_search_and_normal_matches_take_precedence(tmp_path: Path) -> None:
    (tmp_path / "Festival.pdf").touch()
    fields = {"folder": str(tmp_path), "query": "the festival", "extensions": ["pdf"]}
    ordinary = search_files(SearchFiles.model_validate(fields), Event())
    assert ordinary == {"matches": [], "scanned": 1, "truncated": False}
    assert suggest(tmp_path, "the festival", suggest_names=False) == ordinary
    for invalid in [None, "true", 1]:
        with pytest.raises(ValidationError):
            SearchFiles.model_validate(fields | {"suggest_names": invalid})
    # Even a normal substring result takes precedence over the shorter stem.
    (tmp_path / "Another festival brochure.pdf").touch()
    result = suggest(tmp_path, "the festival")
    assert [m["relative"] for m in result["matches"]] == ["Another festival brochure.pdf"]
    assert "suggestions" not in result


@pytest.mark.parametrize("ext", ["pdf", "png", "jpg", "jpeg", "gif", "tif", "tiff", "txt", "text"])
def test_bound_to_exact_stem_and_requested_extension(tmp_path: Path, ext: str) -> None:
    (tmp_path / f"Harbor_Tour.{ext.upper()}").touch()
    (tmp_path / "Harbor Tour.md").touch()
    for query in ["quick Harbor Tour", "Harbor quick Tour", "harbor   tour  quick"]:
        result = suggest(tmp_path, query, extensions=[ext, ext.upper()])
        assert not result["matches"] and not result["truncated"]
        assert [row["relative"] for row in result["suggestions"]] == [f"Harbor_Tour.{ext.upper()}"]


@pytest.mark.parametrize(
    ("stem", "query"),
    [
        ("Winter Park", "winter"),
        ("Winter Park", "winter two more park"),
        ("Winter Parking", "winter only park"),
        ("Winter Park", "park only winter"),
        ("Winter Park copy", "winter only park"),
        ("Winter.Park", "winter only park"),
        ("WinterPark", "winter only park"),
        ("Delta", "another delta"),
        ("Winter", "winter 2025"),
        ("Winter", "winter second2"),
        ("Winter", "winter copy!"),
        ("Winter", "winter.JPG"),
        ("Winter", "winter sample.pdf"),
        ("Winter", "winter JPEG"),
        ("Winter", "passwords winter"),
        ("One two three four five six seven eight", "a one two three four five six seven eight"),
    ],
)
def test_no_general_fuzzy_or_punctuated_queries(tmp_path: Path, stem: str, query: str) -> None:
    (tmp_path / f"{stem}.pdf").touch()
    assert "suggestions" not in suggest(tmp_path, query)


@pytest.mark.parametrize("extensions", [[], ["md"], ["pdf", "md"], ["jpeg"], ["pdf", "zip"]])
def test_no_changed_or_unbounded_extension_scope(tmp_path: Path, extensions: list[str]) -> None:
    (tmp_path / "Orchid.pdf").touch()
    (tmp_path / "Orchid.md").touch()
    result = suggest(tmp_path, "orchid notes", extensions=extensions)
    assert result["matches"] == [] and "suggestions" not in result


def test_one_omission_only_or_no_alternatives(tmp_path: Path) -> None:
    (tmp_path / "Rivers-Walk.pdf").touch()
    (tmp_path / "Rivers End.pdf").touch()
    result = suggest(tmp_path, "Rivers End Walk")
    assert result == {"matches": [], "truncated": False, "scanned": 2}


def test_selectable_duplicates_bounded_and_sorted(tmp_path: Path) -> None:
    for i in [3, 1, 2, 4]:
        child = tmp_path / str(i)
        child.mkdir()
        candidate = child / "Orchid.pdf"
        candidate.touch()
        os.utime(candidate, (1000 + i, 1000 + i))
        result = suggest(tmp_path, "local orchid", order="recent")
        if i == 2:
            assert [row["relative"] for row in result["suggestions"]] == [
                "3/Orchid.pdf",
                "2/Orchid.pdf",
                "1/Orchid.pdf",
            ]
        if i == 4:
            assert result == {"matches": [], "truncated": False, "scanned": 8}


def test_one_pass_metadata_only_and_ordinary_stamp_recheck(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    child = tmp_path / "Selected"
    child.mkdir()
    path = child / "Étoile.pdf"
    path.write_bytes(b"synthetic")
    real_open, real_scan = os.open, os.scandir
    visited: set[int] = set()

    def directory_only(name: str, flags: int, *args: Any, **kwargs: Any) -> int:
        assert flags & os.O_DIRECTORY
        return real_open(name, flags, *args, **kwargs)

    def single_scan(fd: int) -> Any:
        inode = os.fstat(fd).st_ino
        assert inode not in visited
        visited.add(inode)
        return real_scan(fd)

    with monkeypatch.context() as patch:
        patch.setattr(discovery.os, "open", directory_only)
        patch.setattr(discovery.os, "scandir", single_scan)
        result = suggest(tmp_path, "other E\u0301TOILE")
    assert len(visited) == result["scanned"] == 2
    (item,) = result["suggestions"]
    assert suggest(tmp_path, "étoile")["matches"] == [item]
    assert set(item) == {"relative", "modified", "size", "stamp"}
    selection = InspectFile(folder=str(tmp_path), relative=item["relative"], stamp=item["stamp"])
    assert inspect_file(selection, Event())["excerpt"] == ""
    for altered in [
        selection.model_copy(update={"stamp": "0" * 64}),
        selection.model_copy(update={"policy": Policy(patterns=["hidden"])}),
    ]:
        with pytest.raises(Fault):
            inspect_file(altered, Event())
    path.write_bytes(b"changed by a human")
    with pytest.raises(Fault):
        inspect_file(selection, Event())


def test_unsafe_entries_and_policy_are_never_suggested(tmp_path: Path) -> None:
    for entry in [".private", "Package.app", "Orbit Trash", "Credentials", "Caches"]:
        directory = tmp_path / entry
        directory.mkdir()
        (directory / "Drawing.pdf").touch()
    (tmp_path / ".Drawing.pdf").touch()
    source = tmp_path / "source.bin"
    source.touch()
    os.link(source, tmp_path / "Drawing.pdf")
    (tmp_path / "Drawing.png").symlink_to(source)
    executable = tmp_path / "Drawing.gif"
    executable.touch(mode=0o700)
    os.mkfifo(tmp_path / "Drawing.txt")
    result = suggest(tmp_path, "drawing here", extensions=["pdf", "png", "gif", "txt"])
    assert not result["truncated"] and not result["matches"] and "suggestions" not in result
    with pytest.raises(Fault):
        suggest(tmp_path, "drawing here", policy=Policy(excluded_targets=["files"]))


def test_cancellation_and_partial_scans_never_surface_alternatives(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    for ext in ["pdf", "jpg"]:
        (tmp_path / f"Glacier.{ext}").touch()
    request = SearchFiles(
        folder=str(tmp_path), query="glacier view", suggest_names=True, extensions=["pdf", "jpg"]
    )
    with monkeypatch.context() as patch:
        patch.setattr(discovery, "MAX_ENTRIES", 1)
        assert search_files(request, Event()) == {"scanned": 1, "truncated": True, "matches": []}
    stop = Event()
    original = discovery._stamp

    def interrupt(*args: Any) -> str:
        stop.set()
        return original(*args)

    monkeypatch.setattr(discovery, "_stamp", interrupt)
    with pytest.raises(Fault, match="interrupted"):
        search_files(request, stop)
