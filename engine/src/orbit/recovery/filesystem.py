"""Descriptor-relative filesystem primitives. Never follow a link or replace a destination."""

from __future__ import annotations

import ctypes
import hashlib
import os
import stat
import sys
from collections.abc import Iterator
from contextlib import contextmanager, suppress
from pathlib import Path
from threading import Event

from orbit.contracts import Strict
from orbit.ipc.control import Fault

from .contract import MAX_FILE, absolute_folder, components

_DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
_FILE = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC


class Stamp(Strict):
    device: int
    inode: int
    size: int
    modified: int
    mode: int
    digest: str


def changed() -> Fault:
    return Fault("A file, folder or snapshot changed. Review the folder before trying again.")


def check(stop: Event) -> None:
    if stop.is_set():
        raise Fault("Operation interrupted. Check the folder and refresh recovery history.")


def identity(fd: int) -> str:
    info = os.fstat(fd)
    return hashlib.sha256(f"{info.st_dev}/{info.st_ino}".encode()).hexdigest()


def private(fd: int) -> None:
    info = os.fstat(fd)
    if info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise Fault("The recovery directory must belong to you and be private.")


def ensure_owned(fd: int) -> None:
    if os.fstat(fd).st_uid != os.getuid():
        raise Fault("Choose a folder you own.")


@contextmanager
def directory(path: Path) -> Iterator[int]:
    fd = os.open("/", _DIRECTORY)
    try:
        for part in components(str(absolute_folder(str(path))), absolute=True):
            child = os.open(part, _DIRECTORY, dir_fd=fd)
            os.close(fd)
            fd = child
        ensure_owned(fd)
        yield fd
    finally:
        os.close(fd)


@contextmanager
def descend(root: int, parts: list[str]) -> Iterator[int]:
    fd = os.dup(root)
    try:
        for part in parts:
            child = os.open(part, _DIRECTORY, dir_fd=fd)
            os.close(fd)
            fd = child
            ensure_owned(fd)
            if os.fstat(fd).st_dev != os.fstat(root).st_dev:
                raise Fault("Select a folder on one volume.")
        yield fd
    finally:
        os.close(fd)


@contextmanager
def vault(path: Path) -> Iterator[int]:
    with directory(path.parent) as parent:
        with suppress(FileExistsError):
            os.mkdir(path.name, 0o700, dir_fd=parent)
        with descend(parent, [path.name]) as fd:
            private(fd)
            yield fd


def root_key(path: Path) -> str:
    with directory(path) as fd:
        return identity(fd)


def _file_info(info: os.stat_result, limit: int) -> None:
    if (
        not stat.S_ISREG(info.st_mode)
        or info.st_nlink != 1
        or info.st_uid != os.getuid()
        or info.st_mode & (stat.S_ISUID | stat.S_ISGID)
    ):
        raise Fault("Only regular files owned by you are supported. Links are refused.")
    if info.st_size > limit:
        raise Fault(f"This operation supports files up to {limit // 1024} KiB.")


def inspect(
    fd: int, name: str, *, limit: int = MAX_FILE, data: bool = False
) -> tuple[Stamp | None, bytes]:
    try:
        info = os.stat(name, dir_fd=fd, follow_symlinks=False)
    except FileNotFoundError:
        return None, b""
    _file_info(info, limit)
    handle = os.open(name, _FILE, dir_fd=fd)
    try:
        opened = os.fstat(handle)
        _file_info(opened, limit)
        if not os.path.samestat(info, opened):
            raise changed()
        digest = hashlib.sha256()
        count = 0
        content = bytearray()
        while chunk := os.read(handle, 65536):
            count += len(chunk)
            if count > limit:
                raise changed()
            digest.update(chunk)
            if data:
                content.extend(chunk)
        finished = os.fstat(handle)
        current = os.stat(name, dir_fd=fd, follow_symlinks=False)
        _file_info(current, limit)
        if (
            count != opened.st_size
            or not os.path.samestat(finished, current)
            or opened.st_ctime_ns != finished.st_ctime_ns
            or current.st_mtime_ns != opened.st_mtime_ns
        ):
            raise changed()
        return Stamp(
            device=opened.st_dev,
            inode=opened.st_ino,
            size=count,
            modified=opened.st_mtime_ns,
            mode=stat.S_IMODE(opened.st_mode),
            digest=digest.hexdigest(),
        ), bytes(content)
    finally:
        os.close(handle)


def write_new(fd: int, name: str, content: bytes) -> Stamp:
    handle = os.open(
        name, os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_WRONLY | os.O_CLOEXEC, 0o600, dir_fd=fd
    )
    try:
        view = memoryview(content)
        while view:
            length = os.write(handle, view)
            if length <= 0:
                raise changed()
            view = view[length:]
        os.fsync(handle)
        opened = os.fstat(handle)
    finally:
        os.close(handle)
    result, _ = inspect(fd, name)
    if (
        not result
        or result.inode != opened.st_ino
        or result.digest != hashlib.sha256(content).hexdigest()
    ):
        raise changed()
    return result


def atomic(source: int, name: str, destination: int, final: str, *, exchange: bool = False) -> None:
    """No check-then-overwrite fallback. Even intervening writers keep their data."""
    libc = ctypes.CDLL(None, use_errno=True)
    if sys.platform == "darwin":
        # Darwin sys/stdio.h, RENAME_SWAP and RENAME_EXCL.
        call = getattr(libc, "renameatx_np", None)
        flag = 2 if exchange else 4
    elif sys.platform.startswith("linux"):
        call = getattr(libc, "renameat2", None)
        flag = 2 if exchange else 1
    else:
        call = None
    if call is None:
        raise Fault("This filesystem has no safe atomic rename mechanism.")
    call.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    call.restype = ctypes.c_int
    if call(source, os.fsencode(name), destination, os.fsencode(final), flag) != 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err))
    os.fsync(source)
    if source != destination:
        os.fsync(destination)
