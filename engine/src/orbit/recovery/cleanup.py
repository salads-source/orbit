"""Retention touches only known, intact, private recovery artifacts."""

from __future__ import annotations

import os
import re
from pathlib import Path
from time import time

from .changes import read_entry
from .filesystem import Stamp, changed, inspect, vault
from .ledger import Row


def expire(path: Path, rows: list[Row], known: set[str], days: int) -> None:
    if not rows and not path.exists():
        return
    cutoff = time() - max(0, days) * 86400
    candidates: dict[str, Stamp] = {}
    with vault(path) as fd:
        for row in rows:
            action = row["action_id"]
            if not re.fullmatch("[0-9a-f]{32}", action):
                raise changed()
            manifest = action + ".json"
            stamp = inspect(fd, manifest)[0]
            saved = inspect(fd, action + ".data")[0]
            if stamp:
                entry = read_entry(fd, action, row["manifest_digest"])
                if saved:
                    if saved != entry.backup(row["state"] == "APPLIED"):
                        raise changed()
                    candidates[entry.intent.staged] = saved
                candidates[manifest] = stamp
            elif saved:
                raise changed()
            pending = inspect(fd, action + ".pending")[0]
            if pending:
                candidates[action + ".pending"] = pending
        for name in os.listdir(fd):
            if not re.fullmatch(r"[0-9a-f]{32}\.pending", name) or name[:32] in known:
                continue
            action = name[:32]
            marker, content = inspect(fd, name, limit=128, data=True)
            if not marker or marker.modified > cutoff * 1_000_000_000:
                continue
            if not re.fullmatch(rb"orbit-input-v1 (?:[0-9a-f]{64}|-)", content):
                raise changed()
            saved = inspect(fd, action + ".data")[0]
            if saved:
                if content != b"orbit-input-v1 " + saved.digest.encode() or saved.mode != 0o600:
                    raise changed()
                candidates[action + ".data"] = saved
            manifest = inspect(fd, action + ".json", limit=65536)[0]
            if manifest:
                read_entry(fd, action, manifest.digest)
                candidates[action + ".json"] = manifest
            candidates[name] = marker
        for name, stamp in candidates.items():
            if inspect(fd, name)[0] != stamp:
                raise changed()
            os.unlink(name, dir_fd=fd)
        os.fsync(fd)
