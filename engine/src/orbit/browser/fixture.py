"""Opt-in local test website with a fresh random path. Never started by Orbit.app."""

from __future__ import annotations

import asyncio
import secrets
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager, suppress

from .isolated import _FILES, _FIXTURES


@asynccontextmanager
async def site() -> AsyncIterator[str]:
    """Serve only the three packaged synthetic fixtures on an ephemeral loopback port."""
    prefix = "/" + secrets.token_hex(16) + "/"
    bodies = {name: await asyncio.to_thread((_FIXTURES / name).read_bytes) for name in _FILES}

    async def serve(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        try:
            async with asyncio.timeout(3):
                line = await reader.readline()
                method, path, _ = line.decode("ascii").strip().split(" ", 2)
                if method != "GET" or not path.startswith(prefix):
                    return
                name = path.removeprefix(prefix) or "index.html"
                if name not in bodies:
                    return
                await reader.readuntil(b"\r\n\r\n")
                body = bodies[name]
                header = (
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nCache-Control: no-store\r\n"
                    f"Content-Type: {_FILES[name]}; charset=utf-8\r\nContent-Length: {len(body)}\r\n"
                    "Referrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\n"
                    "Content-Security-Policy: default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; form-action 'self'\r\n"
                )
                if name == "sample.txt":
                    header += 'Content-Disposition: attachment; filename="sample.txt"\r\n'
                writer.write((header + "\r\n").encode("ascii") + body)
                await writer.drain()
        except (
            ValueError,
            OSError,
            TimeoutError,
            asyncio.IncompleteReadError,
            asyncio.LimitOverrunError,
        ):
            pass
        finally:
            writer.close()
            with suppress(OSError):
                await writer.wait_closed()

    async with await asyncio.start_server(serve, "127.0.0.1", 0, limit=8192) as server:
        yield f"http://127.0.0.1:{server.sockets[0].getsockname()[1]}{prefix}"


async def main() -> None:
    async with site() as url:
        print(
            f"Open this temporary fixture in a test Chrome profile. Press Control-C to stop.\n{url}",
            flush=True,
        )
        await asyncio.Event().wait()


if __name__ == "__main__":
    with suppress(KeyboardInterrupt):
        asyncio.run(main())
