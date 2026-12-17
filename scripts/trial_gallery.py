"""Build the offline recordings index from approved trial summaries and dispatch times.

Run from the repository root. Existing entries are retained, so adding a new video
requires only its MP4 basename and the corresponding test-only take directory.

  python3 scripts/trial_gallery.py --add 26-example.mp4=/private/path/to/take
  python3 scripts/trial_gallery.py --evidence 26-example.mp4=/private/path/to/note.json

Use --local DIR --public DIR --speech DIR to seed the original eleven clips.
Optional evidence in take.json or a separate note uses kind, decision, limits and
result. The recorded test verdict always comes from take.json.
"""

import argparse
import hashlib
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
KINDS = {
    "model",
    "restricted",
    "mixed",
    "hybrid",
    "tracking",
    "speech",
    "script",
    "local",
    "manual",
}
SOURCES = {
    "model",
    "ordered_model",
    "apple",
    "mock",
    "command",
    "cues",
    "startup",
    "verifier",
    "workflow",
    "other",
}

# These notes describe particular recordings, not every run of each exercise.
# Match both the filename and a short digest of the published summary and events
# so a rerun under the same name can't inherit an earlier model choice or result.
ROOMS = "The test calculated the two lowest numbers and approved only those entries in order."
MYSTERY = "The test allowed only the expected category and title, then asked for the stock count."
SHELF = "The test allowed two specific links and one field edit. It blocked search submission."
NOTES = {
    "01-gutenberg-search.mp4": (
        "4c55534380bb",
        "restricted",
        "Luna located the search controls and read the first result.",
        "The test supplied the title, approved only the exact search and asked for the author.",
        "The results opened for “Treasure Island”. Luna identified Robert Louis Stevenson.",
    ),
    "02-todo.mp4": (
        "e2bb3c700eb3",
        "restricted",
        "Luna found the input and proposed each entry and Enter key.",
        "The test supplied both task names and approved only those four actions in order.",
        "Both tasks appeared in the requested order and stayed active.",
    ),
    "03-selenium-form.mp4": (
        "65cb1e3b2b47",
        "restricted",
        "Luna chose the matching controls and the order of edits.",
        "The test allowed only the specified text and menu option. It blocked submission.",
        "The form showed “Atlas 589” and “Two” and stayed open.",
    ),
    "04-travel-catalogue.mp4": (
        "ee9662d460a6",
        "restricted",
        "Luna matched the requested category and book to the links on each page.",
        "The test named both destinations and approved only those links in order.",
        "The Travel category led to the product page for “See America”.",
    ),
    "05-2048-voice.mp4": (
        "9db67daf49a6",
        "speech",
        "A test script chose each legal move. Whisper transcribed the generated speech locally.",
        "The script cycled through directions, skipping moves that left the board unchanged. "
        "Orbit sent matching keys. No microphone or strategy model was involved.",
        "A separate check confirmed the tile movement and new tile after each of 12 moves.",
    ),
    "06-flight-game.mp4": (
        "f5839c354f81",
        "model",
        "Luna chose a route on each of four turns using wind, signal and fuel readings.",
        "The test allowed every route, including losing choices. The local server scored the flight.",
        "The flight completed all four legs and met the landing fuel requirement.",
    ),
    "07-archive.mp4": (
        "2eb82e31d3b7",
        "model",
        "Luna read the return slip and chose the archive section and rack.",
        "The test allowed all archive buttons, including incorrect choices. It fixed the tag text.",
        "The archive stored “Awake” in Interviews on the Teal rack with the tag “Murmur”.",
    ),
    "08-proof.mp4": (
        "7fe7b994a7b6",
        "model",
        "Luna inspected the print, chose paper and read the saved collection.",
        "The test allowed every proof button and asked a follow-up about the collection.",
        "The server confirmed the Harrier proof on Canvas paper and the correct collection answer.",
    ),
    "09-workshops.mp4": (
        "919997aa0a9a",
        "model",
        "Luna compared times and locations and picked two workshops.",
        "The test allowed all schedule buttons. The server checked the entire saved shortlist.",
        "The shortlist gained Textiles and Basketry and kept the earlier choices.",
    ),
    "10-rehearsal.mp4": (
        "affcd556df6e",
        "model",
        "Luna compared the cast size with studio capacity and availability.",
        "The test allowed all rehearsal controls. The server checked the resulting schedule.",
        "Peregrine moved to Copper, the smallest free studio that fit the cast.",
    ),
    "11-shelf-unconfirmed.mp4": (
        "c569a32fc6e2",
        "restricted",
        "Luna selected the two category links named in the task.",
        SHELF,
        "Orbit attempted the Adventure click but could not verify the navigation. It stopped before typing. "
        "Clip 13 shows a separate successful run.",
    ),
    "12-documentation.mp4": (
        "b5262547db0f",
        "restricted",
        "Luna matched the chapter links and read the language menu.",
        "The test allowed the two named links in order and asked which language was selected.",
        "The first chapter opened. Luna identified English as the selected language.",
    ),
    "13-shelf-verified.mp4": (
        "fb47dfd23cb9",
        "restricted",
        "Luna chose the requested links and search field, then read the selected sort order.",
        SHELF + " It then asked for the sort order.",
        "This rerun reached Adventure, left “Treasure Island” in the field and confirmed Popularity.",
    ),
    "14-private-reaction.mp4": (
        "833434c3f201",
        "speech",
        "Two test scripts read the cues. This seat used generated speech and local Whisper. "
        "The other sent directions directly.",
        "A private server timed both browsers. No human opponent, microphone or planner took part.",
        "Both seats matched all ten cues. Direct input won 10–0. Median response times were "
        "46 ms direct and 951 ms spoken, including playback.",
    ),
    "15-arrow-hero.mp4": (
        "49b3fa699f5d",
        "script",
        "A test script started with Right, then read coloured arrow shapes in page images to pick keys.",
        "The script used a detector built for this game. Orbit sent and checked the keys. "
        "The test disabled site recording and blocked uploads.",
        "Ten verified key presses produced a visible score of 51. A direction can score repeatedly.",
    ),
    "16-live-directions.mp4": (
        "0c155644356a",
        "tracking",
        "The offline mock always starts with Right. Orbit’s local tracker chose the next 13 keys.",
        "The test looked up the name and required a unique match to the approved URL. "
        "It disabled site recording, blocked uploads and made no model calls.",
        "Orbit verified 14 key presses. The final visible score was 92.",
    ),
    "17-visit-order.mp4": (
        "6bf23fe5c4db",
        "restricted",
        "Luna selected two rooms from three labels already listed in ascending order.",
        ROOMS,
        "Rooms 122 and 847 appeared in order as active tasks.",
    ),
    "18-font-change.mp4": (
        "3e3d0f6295f8",
        "restricted",
        "Luna proposed the checkbox click. Orbit detected a change before it could act.",
        "The test approved that first proposal. A separate check reproduced a late font change "
        "that moved the controls.",
        "Orbit paused before sending any input. The form task remained incomplete. "
        "Clip 23 shows a separate run.",
    ),
    "19-book-clue.mp4": (
        "0fdbdbfa75d9",
        "restricted",
        "Luna proposed the matching title from the first row after receiving a repeated-word clue.",
        MYSTERY,
        "The details page showed “In a Dark, Dark Wood”. Luna reported 18 copies available.",
    ),
    "20-first-start.mp4": (
        "5fc4ae7ebc8f",
        "hybrid",
        "Orbit asked Luna for the opening direction once. The local tracker never took over.",
        "The test fixed the public URL, clicked the recording opt-out, scrolled to the game and blocked gameplay uploads. "
        "A later check found the visible start prompt missing from the text view.",
        "Play never started. Orbit sent no keys and verified no score. Clip 25 shows a new run.",
    ),
    "21-native-pickup.mp4": (
        "55ae53fd400e",
        "restricted",
        "Luna proposed the correct time at Park from five slots.",
        "The test required one exact code, then Show times, then a slot. A wrong slot was allowed. "
        "It used offscreen AppKit controls directly, without cross-app Accessibility.",
        "The fixture confirmed the code and the 13:00 slot at Park. No real booking was made.",
    ),
    "22-ordered-tasks.mp4": (
        "ef2956b8d8d3",
        "restricted",
        "Luna proposed the two lowest of three shuffled room numbers in ascending order.",
        ROOMS,
        "Rooms 730 and 797 appeared in order as active tasks.",
    ),
    "23-dynamic-form.mp4": (
        "982b9f1e8f9e",
        "restricted",
        "Luna proposed each form edit and read the new button label.",
        "The test required the checkbox, Enable and the specified text in order. "
        "It then asked which label replaced Enable.",
        "The box stayed checked, the enabled field held “Beacon 695” and Luna answered “Disable”.",
    ),
    "24-book-and-stock.mp4": (
        "562b63237569",
        "restricted",
        "Luna repeated the title search from clip 19 on a fresh page.",
        MYSTERY,
        "The same book opened. Luna again reported 18 copies available.",
    ),
    "25-solo-direction.mp4": (
        "028728120256",
        "hybrid",
        "Orbit detected a start prompt. Luna chose Up from four permitted keys. Local tracking chose the next nine.",
        "The test fixed the URL, disabled site recording, scrolled the game into view and blocked uploads. "
        "Only the opening key used a planner call.",
        "Orbit verified ten key presses. The final score was 66. Individual hits were not graded.",
    ),
}


def summary_id(trial: dict) -> str:
    summary = [trial[key] for key in ("title", "site", "goal", "model", "passed", "steps")]
    return hashlib.sha256(json.dumps(summary, sort_keys=True).encode()).hexdigest()[:12]


def reviewed(name: str, trial: dict) -> dict | None:
    if name not in NOTES:
        return None
    digest, kind, decision, limits, result = NOTES[name]
    if summary_id(trial) != digest:
        return None
    if kind in {"model", "restricted", "hybrid"}:
        limits += " Luna received filtered text only."
    return dict(kind=kind, decision=decision, limits=limits, result=result)


def evidence(note: dict) -> dict:
    keys = ("kind", "decision", "limits", "result")
    if not isinstance(note, dict) or any(
        not isinstance(note.get(key), str) or not note[key].strip() for key in keys
    ):
        raise ValueError("Evidence requires nonempty kind, decision, limits and result strings")
    if note["kind"] not in KINDS:
        raise ValueError("Unknown evidence kind. Choose " + ", ".join(sorted(KINDS)))
    return {key: note[key].strip() for key in keys}


def take(path: Path) -> dict:
    """Embed only display fields for these public and synthetic tests. Never copy raw paths."""
    info = json.loads((path / "take.json").read_text(encoding="utf-8"))
    with (path / "frames.jsonl").open(encoding="utf-8") as stream:
        start = json.loads(next(stream))["time"]
    duration = info["ended"] - start
    if not 0 <= duration < 86400 or type(info["passed"]) is not bool:
        raise ValueError("Invalid take metadata")
    trial = {key: info[key] for key in ("title", "site", "goal", "model", "passed")}
    if "evidence" in info:
        trial["evidence"] = evidence(info["evidence"])
    trial["voice"] = (path / "speech.jsonl").is_file()
    trial["native"] = info.get("native") is True
    trial["commandSession"] = info.get("commandSession") is True
    if trial["commandSession"] and not trial["native"]:
        raise ValueError("Command-session checkpoints require a native recording")
    trial["tracking"] = info.get("autonomousDirections") is True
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
        if event.get("source") is not None:
            if event["source"] not in SOURCES:
                raise ValueError("Unknown recorded decision source")
            action["source"] = event["source"]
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
        "--evidence",
        metavar="FILENAME.mp4=NOTE.json",
        action="append",
        default=[],
        help="Attach a review with kind, decision, limits and result to a recording.",
    )
    parser.add_argument(
        "--output", type=Path, default=OUTPUT, help="Directory containing MP4 files"
    )
    parser.add_argument(
        "--refresh-reviewed",
        action="store_true",
        help="Refresh notes only on audited takes whose summaries and input logs still match",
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
    for name, trial in catalogue.items():
        target = args.output / name
        if (
            not re.fullmatch(r"[A-Za-z0-9_-]+\.mp4", name)
            or target.is_symlink()
            or not target.is_file()
        ):
            parser.error("Each recording must be a local MP4 basename in the output folder")
        if type(trial.get("passed")) is not bool:
            parser.error("Each recording requires a boolean test verdict")
        if args.refresh_reviewed and (note := reviewed(name, trial)):
            trial["evidence"] = note
        elif "evidence" in trial:
            trial["evidence"] = evidence(trial["evidence"])
        elif note := reviewed(name, trial):
            trial["evidence"] = note
    for entry in args.evidence:
        name, separator, path = entry.partition("=")
        if not separator or not path or name not in catalogue:
            parser.error("Expected --evidence FILENAME.mp4=NOTE.json for an indexed recording")
        catalogue[name]["evidence"] = evidence(json.loads(Path(path).read_text(encoding="utf-8")))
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
