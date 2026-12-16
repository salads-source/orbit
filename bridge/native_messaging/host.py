"""Chrome stdio framing only. No HTTP listener, shell command or arbitrary RPC path."""

from __future__ import annotations

import os
import socket
import stat
import struct
import sys
import threading
from contextlib import suppress
from pathlib import Path

# Launched with -I. Import only the engine distributed with this host.
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "engine" / "src"))

from orbit.browser.wire import (
    EXTENSION_ORIGIN,
    INBOUND,
    MAX_TO_EXTENSION,
    MAX_TO_HOST,
    OUTBOUND,
    Auth,
    Hello,
    host_token,
)
from orbit.ipc.control import same_user

LENGTH = struct.Struct("=I")


def read_exactly(size: int) -> bytes:
    data = bytearray()
    while len(data) < size:
        chunk = os.read(0, min(65536, size - len(data)))
        if not chunk:
            raise EOFError
        data.extend(chunk)
    return bytes(data)


def forward_chrome(sock: socket.socket) -> None:
    first = True
    try:
        while True:
            (size,) = LENGTH.unpack(read_exactly(LENGTH.size))
            if not 0 < size <= MAX_TO_HOST:
                return
            packet = INBOUND.validate_json(read_exactly(size))
            if isinstance(packet, Hello) != first:
                return
            first = False
            sock.sendall(packet.model_dump_json(exclude_none=True).encode() + b"\n")
    except (OSError, ValueError, EOFError):
        pass
    finally:
        with suppress(OSError):
            sock.shutdown(socket.SHUT_RDWR)


def connect(path: Path) -> None:
    for item, checker in (
        (path.parent, stat.S_ISDIR),
        (path, stat.S_ISSOCK),
        (host_token(path), stat.S_ISREG),
    ):
        info = item.lstat()
        if (
            not checker(info.st_mode)
            or info.st_uid != os.getuid()
            or info.st_mode & 0o077
        ):
            raise PermissionError("Unsafe Orbit socket path")
    auth = Auth(
        version=1, type="authenticate", token=host_token(path).read_text("ascii")
    )
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.connect(str(path))
        if not same_user(sock):
            return
        sock.sendall(auth.model_dump_json().encode() + b"\n")
        threading.Thread(target=forward_chrome, args=(sock,), daemon=True).start()
        with sock.makefile("rb") as stream:
            while raw := stream.readline(MAX_TO_EXTENSION + 1):
                if len(raw) > MAX_TO_EXTENSION or not raw.endswith(b"\n"):
                    return
                data = (
                    OUTBOUND.validate_json(raw)
                    .model_dump_json(exclude_none=True)
                    .encode()
                )
                if len(data) > MAX_TO_EXTENSION:
                    return
                output = memoryview(LENGTH.pack(len(data)) + data)
                while output:
                    n = os.write(1, output)
                    if not n:
                        return
                    output = output[n:]


def main() -> int:
    if len(sys.argv) != 3 or sys.argv[1] != EXTENSION_ORIGIN:
        return 64
    try:
        connect(Path(sys.argv[2]))
    except (OSError, ValueError):
        # Chrome can expose stderr to developer diagnostics. Never log payloads.
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
