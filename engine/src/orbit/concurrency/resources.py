"""Cooperative read/write reservations. Human or uninstrumented writes still require UI checks."""

import asyncio
from collections import defaultdict
from collections.abc import AsyncIterator, Iterable
from contextlib import asynccontextmanager

from orbit.contracts import Stale


class Coordinator:
    def __init__(self) -> None:
        self.versions: dict[str, int] = defaultdict(int)
        self._changed = asyncio.Condition()
        self._readers: dict[str, int] = defaultdict(int)
        self._writers: set[str] = set()
        self._queued: dict[str, int] = defaultdict(int)

    def bump(self, key: str) -> int:
        self.versions[key] += 1
        return self.versions[key]

    @asynccontextmanager
    async def reserve(
        self,
        keys: Iterable[str],
        *,
        write: bool,
        expected: dict[str, int] | None = None,
        wait_seconds: float = 2,
    ) -> AsyncIterator[None]:
        ordered = sorted(set(keys))
        if not ordered:
            raise ValueError("A reservation needs a resource")

        def free() -> bool:
            return all(
                k not in self._writers and (not self._readers[k] if write else not self._queued[k])
                for k in ordered
            )

        async with asyncio.timeout(wait_seconds):
            async with self._changed:
                for k in ordered:
                    self._queued[k] += int(write)
                try:
                    await self._changed.wait_for(free)
                    if expected and any(self.versions[k] != value for k, value in expected.items()):
                        raise Stale("Resource changed")
                    if write:
                        self._writers.update(ordered)
                    else:
                        for k in ordered:
                            self._readers[k] += 1
                finally:
                    for k in ordered:
                        self._queued[k] -= int(write)
                    self._changed.notify_all()
        try:
            yield
        finally:
            async with self._changed:
                if write:
                    self._writers.difference_update(ordered)
                else:
                    for k in ordered:
                        self._readers[k] -= 1
                self._changed.notify_all()
