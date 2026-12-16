"""Preserve a Mac file's quarantine flag across staging and local updates."""

from __future__ import annotations

import ctypes
import errno
import os
import subprocess
from pathlib import Path

# The macOS build of Python lacks os.getxattr. Running a separate xattr
# process for every file in CPython would dominate application packaging.
_get = ctypes.CDLL(None, use_errno=True).getxattr
_get.restype = ctypes.c_ssize_t
_get.argtypes = [
    ctypes.c_char_p,
    ctypes.c_char_p,
    ctypes.c_void_p,
    ctypes.c_size_t,
    ctypes.c_uint32,
    ctypes.c_int,
]
_ATTRIBUTE = b"com.apple.quarantine"


def preserve_quarantine(source: Path, destination: Path) -> None:
    size = _get(os.fsencode(source), _ATTRIBUTE, None, 0, 0, 1)
    if size < 0:
        code = ctypes.get_errno()
        if code in (getattr(errno, "ENOATTR", 93), errno.ENOTSUP):
            return
        raise OSError(code, os.strerror(code), str(source))
    data = subprocess.check_output(("/usr/bin/xattr", "-px", _ATTRIBUTE, source))
    stamp = "".join(data.decode("ascii").split())
    subprocess.run(
        ("/usr/bin/xattr", "-wx", _ATTRIBUTE, stamp, destination), check=True
    )
