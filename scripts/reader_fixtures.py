"""Generate synthetic reading exercises locally with ReportLab 4.4.10.

The harness can only run paid tests on audited fixture bytes. Render edits
separately and check the new digests and content before updating its allowlist.
"""

from __future__ import annotations

import hashlib
import random
from pathlib import Path

from reportlab.lib.colors import HexColor
from reportlab.pdfgen.canvas import Canvas

ROOT = Path(__file__).resolve().parents[1]
SAMPLES = (
    ("Seabird", "sound equipment", "woodwind quartet", "Amber Studio", "Thursday", 3),
    ("Daylight", "display panels", "textile workshop", "Elm Gallery", "Monday", 2),
    ("Cobalt", "recording kits", "oral history team", "Blue Hall", "Wednesday", 4),
)


def make(path: Path, index: int) -> None:
    name, items, group, place, day, hour = SAMPLES[index]
    randomizer = random.Random(203 + index)
    updates = [
        ("Visitors", "Doors open to the public at noon on Saturday."),
        ("Supplies", "The floor team now stores spare labels at the front desk."),
        ("Delivery", f"Bring the {items} to {place} by {hour} pm on {day}."),
        ("Transport", "The shuttle to the station departs at six on Friday."),
        ("Feedback", "The coordinator collects comments after the event."),
    ]
    randomizer.shuffle(updates)
    document = Canvas(str(path), pagesize=(488, 588), invariant=1, pageCompression=0)
    document.setTitle(f"{name} field notes")
    document.setAuthor("Workshop fixtures")
    document.setSubject("Synthetic operations briefing")

    def text(x: int, y: int, content: str, size: float, font: str, color: str) -> None:
        document.setFillColor(HexColor(color))
        document.setFont(font, size)
        document.drawString(x, y, content)

    def fill(x: int, y: int, w: int, h: int, color: str) -> None:
        document.setFillColor(HexColor(color))
        document.rect(x, y, w, h, fill=1, stroke=0)

    teal, ink, slate = "#00675e", "#183438", "#425d60"
    intro = [
        ("The programme", f"The {group} will join the neighbourhood festival."),
        ("Our site", f"The team meets at {place} before opening."),
        ("Arrival", "Use the side entrance for carts and large equipment."),
        ("Support", "The blue table by the entrance is staffed each morning."),
        ("Preparation", "Check the revised handover on the next page."),
    ]
    closing = [
        ("Count", "Return each numbered kit to its original case."),
        ("Packing", "Keep fragile items in the padded boxes."),
        ("Storage", "Stack the boxes beside the reception desk."),
        ("Sign out", "Return the staff badges and visitor passes."),
        ("Wrap up", "Leave a note about anything that needs repair."),
    ]
    for page, (title, rows) in enumerate(
        (
            ("Before you arrive", intro),
            ("Revised handover", updates),
            ("Closing checklist", closing),
        ),
        start=1,
    ):
        fill(0, 0, 488, 588, "#fcfbf5")
        fill(32, 538, 10, 10, teal)
        text(
            49,
            538,
            f"{name.upper()}   /   FIELD NOTES".replace("/", " · "),
            11,
            "Helvetica-Bold",
            teal,
        )
        text(386, 538, "FIELD OPS", 10, "Helvetica-Bold", slate)
        text(31, 480, title, 31, "Times-Bold", ink)
        fill(32, 459, 424, 1, "#94aca3")
        for position, (heading, copy) in enumerate(rows):
            top = 423 - position * 75
            text(32, top, heading.upper(), 10, "Helvetica-Bold", teal)
            assert document.stringWidth(copy, "Helvetica", 14) < 424
            text(32, top - 24, copy, 14, "Helvetica", ink)
        fill(32, 65, 424, 1, "#94aca3")
        text(32, 36, "Synthetic document for local testing", 11, "Helvetica", slate)
        text(404, 36, f"{page} of 3", 11, "Helvetica-Bold", slate)
        document.showPage()
    document.save()


if __name__ == "__main__":
    directory = ROOT / "tmp" / "pdfs"
    directory.mkdir(parents=True, exist_ok=True)
    for i, (title, *_) in enumerate(SAMPLES):
        file = directory / ("live-source.pdf" if i == 0 else f"{title}.pdf")
        make(file, i)
        print(file.name, hashlib.sha256(file.read_bytes()).hexdigest())
