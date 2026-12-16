from pathlib import Path

import pytest_asyncio

from orbit.agent.loop import Runner
from orbit.concurrency.resources import Coordinator
from orbit.scheduler.pool import Pool
from orbit.storage.db import Store


@pytest_asyncio.fixture
async def pool(tmp_path: Path):
    db = Store(tmp_path / "store.db")
    await db.open()
    p = Pool(Runner(db, Coordinator()), lambda: None, lambda _: None)
    try:
        yield p
    finally:
        await p.close()
        await db.close()
