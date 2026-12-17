"""Dedicated test child for one clean single-player tab. No key choices."""

import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "engine/src"), str(ROOT / "engine/tests")]

from record_live_directions import Watch  # noqa: E402

from orbit.agent import service  # noqa: E402
from orbit.main import main  # noqa: E402

if __name__ == "__main__":
    root = Path.cwd().parent
    folder = root / "film/directions"
    metadata = root.stat()
    if (
        root.parent != Path("/private/tmp")
        or not root.name.startswith("orbit-x-")
        or metadata.st_uid != os.getuid()
        or metadata.st_mode & 0o077
        or not folder.is_dir()
        or folder.resolve() != folder
    ):
        raise SystemExit(2)
    Watch.capture_base = folder
    service.PlaywrightBackend = Watch  # type: ignore[misc]
    main()
