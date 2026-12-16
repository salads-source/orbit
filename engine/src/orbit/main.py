"""The engine has one supervising desktop. EOF on its input pipe ends the child."""

import argparse
import asyncio
import fcntl
import os
import re
import signal
import sys
from pathlib import Path

from orbit.agent.service import Service
from orbit.ipc.control import check_dir
from orbit.storage.db import Store


async def serve(path: Path, data: Path, token: str) -> None:
    loop = asyncio.get_running_loop()
    check_dir(data)
    check_dir(path.parent)
    # Do not replace another live supervisor's control or bridge socket.
    with (path.parent / "instance.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        service = Service(path, token, Store(data / "orbit.sqlite3"))

        def stop() -> None:
            service.disconnected()
            service.shutdown.set()

        for sig in (signal.SIGTERM, signal.SIGINT):
            loop.add_signal_handler(sig, stop)
        loop.add_reader(sys.stdin.fileno(), stop)
        try:
            await service.open()
            async with service.control:
                await service.shutdown.wait()
        finally:
            loop.remove_reader(sys.stdin.fileno())
            await service.close()


def main() -> None:
    os.umask(0o077)
    parser = argparse.ArgumentParser(description="Orbit private engine")
    parser.add_argument("--socket", type=Path, required=True)
    parser.add_argument("--data", type=Path, required=True)
    args = parser.parse_args()
    token = sys.stdin.readline(66).strip()
    if not re.fullmatch(r"[a-f0-9]{64}", token):
        parser.error("Expected the desktop supervisor handshake on standard input")
    asyncio.run(serve(args.socket, args.data, token))


if __name__ == "__main__":
    main()
