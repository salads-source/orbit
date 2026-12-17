"""A different offscreen departure board for each on-device planning test."""

import json
import secrets
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from desktop_practice import serve  # noqa: E402

PAGE = """<!doctype html>
<html lang="en">
<meta charset="utf-8">
<title>Valley Line</title>
<style>
body {{ min-height: 350vh; }}
h2 {{ position: absolute; margin: 0; font-size: 3vh; }}
</style>
<h1>Valley Line departures</h1>
<p>More departures below</p>
{board}
<script>
const row = document.getElementById("departure");
const visible = () => {{
  const box = row.getBoundingClientRect();
  return box.top >= 0 && box.bottom <= innerHeight;
}};
const record = event => fetch(event, {{method:"POST", credentials:"omit"}});
record(!scrollY && row.getBoundingClientRect().top > innerHeight ? "initial" : "visible");
window.addEventListener("scroll", () => record(visible() ? "visible" : "farther"));
</script>
</html>"""


def run(root: Path) -> None:
    rng = secrets.SystemRandom()
    stations = [
        "Pine Ridge",
        "Elm Park",
        "Sunset Bay",
        "Cedar Falls",
        "West Lake",
        "Fox Hill",
        "Maple Grove",
        "River Bend",
    ]
    rng.shuffle(stations)
    platforms = [
        f"{letter}{rng.randint(10, 99)}" for letter in rng.sample("ABCDEFGH", len(stations))
    ]
    # Pre-render ordinary offscreen rows. A viewport scroll reveals new text
    # without races between a network response and the planner's next sample.
    selection = rng.randrange(2, len(stations))
    depth = selection // 2
    rows = []
    for index, station in enumerate(stations):
        target = ' id="departure"' if index == selection else ""
        top = (46 if index % 2 == 0 else 76) + 65 * (index // 2)
        rows.append(f'<h2{target} style="top:{top}vh">{station} - Platform {platforms[index]}</h2>')
    serve(
        root,
        "browsing",
        PAGE.format(board="\n".join(rows)).encode("ascii"),
        ("initial", "farther", "visible"),
        oracle=json.dumps(
            {
                "station": stations[selection],
                "platform": platforms[selection],
                "others": [p for p in platforms if p != platforms[selection]],
                "depth": depth,
            }
        ),
    )


if __name__ == "__main__":
    run(Path(sys.argv[1]).resolve(strict=True))
