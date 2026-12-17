"""Build the offline recordings index from approved trial summaries and dispatch times.

Run from the repository root. Existing entries are retained, so adding a new video
requires only its MP4 basename and the corresponding test-only take directory.

  python3 scripts/trial_gallery.py --add 12-example.mp4=/private/path/to/take

Use --local DIR --public DIR --speech DIR to seed the original eleven clips.
"""

import argparse
import json
import math
import re
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
OUTPUT = HERE.parent / "recordings"
START = '<script type="application/json" id="trials">'
PUBLIC = {
    "01-gutenberg-search.mp4": "search",
    "02-todo.mp4": "todo",
    "03-selenium-form.mp4": "form",
    "04-travel-catalogue.mp4": "catalogue",
    "11-shelf-unconfirmed.mp4": "shelf",
}
LOCAL = {
    "06-flight-game.mp4": "play",
    "07-archive.mp4": "shelves",
    "08-proof.mp4": "proofs",
    "09-workshops.mp4": "workshops",
    "10-rehearsal.mp4": "rehearsals",
}
VOICE = "05-2048-voice.mp4"


def take(path: Path) -> dict:
    """Embed only display fields for these public and synthetic tests. Never copy raw paths."""
    info = json.loads((path / "take.json").read_text(encoding="utf-8"))
    with (path / "frames.jsonl").open(encoding="utf-8") as stream:
        start = json.loads(next(stream))["time"]
    duration = info["ended"] - start
    if not 0 <= duration < 86400 or type(info["passed"]) is not bool:
        raise ValueError("Invalid take metadata")
    trial = {key: info[key] for key in ("title", "site", "goal", "model", "passed")}
    trial["voice"] = (path / "speech.jsonl").is_file()
    trial["fixture"] = info["site"] == "Local fixture"
    # The renderer emits one frame every 1/12 second and holds the verdict for 21 frames.
    trial["duration"] = (math.ceil(min(duration, 180) * 12) + 21) / 12
    steps = []
    for line in (path / "events.jsonl").read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        event = json.loads(line)
        seconds = event["time"] - start
        if not 0 <= seconds <= duration:
            raise ValueError("Event outside the recording")
        action = {key: event[key] for key in ("verb", "label")}
        if event["verb"] in {"type", "press", "select"}:
            action["value"] = event.get("value")
        action["at"] = seconds
        steps.append(action)
    trial["steps"] = sorted(steps, key=lambda step: step["at"])
    return trial


def main() -> None:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--local", type=Path)
    parser.add_argument("--public", type=Path)
    parser.add_argument("--speech", type=Path)
    parser.add_argument("--add", metavar="FILENAME.mp4=TAKE_DIR", action="append", default=[])
    parser.add_argument(
        "--output", type=Path, default=OUTPUT, help="Directory containing MP4 files"
    )
    args = parser.parse_args()
    page = args.output / "index.html"
    catalogue = {}
    if page.is_symlink():
        parser.error("Refusing to read a linked index")
    # A generated index is self-contained and can be restyled without the original captures.
    if page.is_file():
        source = page.read_text(encoding="utf-8")
        if START not in source:
            parser.error("Refusing to replace an unrelated index")
        catalogue = json.loads(source.split(START, 1)[1].split("</script>", 1)[0])
    for base, mapping in ((args.local, LOCAL), (args.public, PUBLIC)):
        if base:
            catalogue.update({name: take(base / key) for name, key in mapping.items()})
    if args.speech:
        catalogue[VOICE] = take(args.speech)
    for entry in args.add:
        name, separator, folder = entry.partition("=")
        if not separator or not folder:
            parser.error("Expected --add FILENAME.mp4=TAKE_DIR")
        catalogue[name] = take(Path(folder))
    if not catalogue:
        parser.error("No take summaries were provided")
    for name in catalogue:
        target = args.output / name
        if (
            not re.fullmatch(r"[A-Za-z0-9_-]+\.mp4", name)
            or target.is_symlink()
            or not target.is_file()
        ):
            parser.error("Each recording must be a local MP4 basename in the output folder")
    payload = json.dumps(catalogue, ensure_ascii=False, sort_keys=True, allow_nan=False)
    template = (HERE / "trial_gallery.html").read_text(encoding="utf-8")
    html = template.replace("{{TRIALS}}", payload.replace("<", r"\u003c"))
    # Keep any previous index intact until this one is complete.
    with tempfile.NamedTemporaryFile(dir=page.parent, delete=False) as staging:
        temp = Path(staging.name)
        staging.write(html.encode())
    temp.replace(page)
    print(f"Indexed {len(catalogue)} recordings in {page}")


if __name__ == "__main__":
    main()
