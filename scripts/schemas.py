"""Publish JSON Schema from the same validators that handle IPC."""

import argparse
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "engine/src"))

from orbit.contracts import Action, RawView, Receipt  # noqa: E402
from orbit.ipc.control import Hello, Request  # noqa: E402
from orbit.ipc.methods import METHODS  # noqa: E402
from orbit.providers.apple import LocalInferenceFailure, LocalInput, LocalReply  # noqa: E402


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    models = {
        m.__name__: m
        for m in [
            Action,
            RawView,
            Receipt,
            Request,
            Hello,
            LocalInput,
            LocalReply,
            LocalInferenceFailure,
            *METHODS.values(),
        ]
    }
    data = {name + ".schema.json": cls.model_json_schema() for name, cls in models.items()}
    data["methods.json"] = {k: v.__name__ + ".schema.json" for k, v in METHODS.items()} | {
        "hello": "Hello.schema.json"
    }
    directory = ROOT / "shared/schemas/v1"
    directory.mkdir(exist_ok=True)
    for name, value in data.items():
        file = directory / name
        body = json.dumps(value, indent=2, sort_keys=True) + "\n"
        if args.check:
            if not file.exists() or file.read_text() != body:
                raise SystemExit(f"Stale schema {name}. Run make schemas.")
        else:
            file.write_text(body)


if __name__ == "__main__":
    main()
