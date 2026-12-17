"""Document-only grading and recording must not follow a same-site replacement."""

import asyncio
import json
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager, suppress
from pathlib import Path

import pytest
from record_interactions import TrialPage, take_directory

from orbit.contracts import TargetLost


def ticket(tmp: Path, url: str, scope: str) -> Path:
    film = tmp.resolve() / "film"
    take = film / "test"
    take.mkdir(parents=True)
    (film / "current.json").write_text(json.dumps({"url": url, "name": "test", "scope": scope}))
    return film


@pytest.mark.parametrize("scope", ["", "Document", "wildcard"])
def test_unknown_scope_is_not_a_website_grant(tmp_path: Path, scope: str) -> None:
    url = "http://127.0.0.1:50001/proofs"
    with pytest.raises(ValueError, match="scope"):
        take_directory(ticket(tmp_path, url, scope), url)


@asynccontextmanager
async def recording(tmp: Path, scope: str, redirect: bool) -> AsyncIterator[TrialPage]:
    async def handle(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        try:
            async with asyncio.timeout(4):
                data = await reader.readuntil(b"\r\n\r\n")
                first = data.startswith(b"GET /proofs ")
                status = b"200 OK"
                if first and redirect:
                    status = b"302 Found\r\nLocation: /shelves"
                html = b'<!doctype html><link rel="icon" href="data:,"><button>New file</button>'
                writer.write(
                    b"HTTP/1.1 "
                    + status
                    + b"\r\nContent-Type: text/html\r\nConnection: close\r\n\r\n"
                    + html
                )
                await writer.drain()
        except (ConnectionError, TimeoutError, asyncio.IncompleteReadError):
            pass
        finally:
            writer.close()
            with suppress(ConnectionError):
                await writer.wait_closed()

    async with await asyncio.start_server(handle, "127.0.0.1", 0) as server:
        url = f"http://127.0.0.1:{server.sockets[0].getsockname()[1]}/proofs"
        page = TrialPage("web", url, True)
        page.capture_base = ticket(tmp, url, scope)
        try:
            yield page
        finally:
            await page.close()


@pytest.mark.integration
async def test_redirect_never_supplies_first_view_or_image(tmp_path: Path) -> None:
    async with recording(tmp_path, "document", True) as page:
        with pytest.raises(TargetLost):
            await page.observe()
        assert page._lost
    assert not list((tmp_path / "film/test").iterdir())


@pytest.mark.integration
async def test_ordinary_site_grant_still_handles_same_origin_navigation(tmp_path: Path) -> None:
    async with recording(tmp_path, "site", True) as page:
        await page.observe()
        assert page._page and page._page.url.endswith("/shelves")
        assert page.take and (page.take / "frames.jsonl").is_file()


@pytest.mark.integration
@pytest.mark.parametrize("change", ["reload", "hash", "path"])
async def test_mid_task_change_retires_document(tmp_path: Path, change: str) -> None:
    async with recording(tmp_path, "document", False) as page:
        await page.observe()
        await page.observe()
        assert page._page and page.pinned_document and page.take
        if change == "reload":
            await page._page.reload()
        else:
            dest = "#anchor" if change == "hash" else "/shelves"
            await page._page.evaluate("(dest) => history.replaceState({}, '', dest)", dest)
        with pytest.raises(TargetLost):
            await page.observe()
        assert page._lost
        assert not (page.take / "events.jsonl").exists()
