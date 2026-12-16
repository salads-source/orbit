"""Generate the versioned browser bridge JSON schemas."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "engine" / "src"))
from orbit.browser.wire import INBOUND, OUTBOUND  # noqa: E402

if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[2] / "shared" / "schemas"
    for name, adapter in (("browser-in-v1", INBOUND), ("browser-out-v1", OUTBOUND)):
        path = root / (name + ".schema.json")
        content = json.dumps(adapter.json_schema(), sort_keys=True, indent=2) + "\n"
        if args.check:
            if not path.exists() or path.read_text() != content:
                raise SystemExit(f"Stale schema {name}. Run make schemas.")
        else:
            path.write_text(content)
