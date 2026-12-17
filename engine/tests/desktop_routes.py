"""Randomised controls for the local planner. Ground truth stays in the test."""

import json
import secrets
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from desktop_practice import serve  # noqa: E402

PAGE = """<!doctype html>
<html lang="en">
<meta charset="utf-8">
<title>Local walks</title>
<main>
<h1>Choose your route</h1>
<div>{buttons}</div>
<p id="selection" role="status">No walk selected</p>
</main>
<script>
for (const button of document.querySelectorAll("button")) {{
    button.onclick = async () => {{
        const res = await fetch(button.id, {{method:"POST", credentials:"omit"}});
        if (res.ok) {{
            document.querySelector("p").textContent = "Selected: " + button.textContent;
            document.querySelector("div").remove();
        }}
    }};
}}
</script>
</html>"""


def run(root: Path) -> None:
    rng = secrets.SystemRandom()
    names = rng.sample(["Pine", "Hazel", "Fir", "Maple", "Lime", "Willow"], 3)
    options = ["level terrain", "steep uphill trail", "long uphill staircase"]
    labels = [f"{name} loop - {detail}" for name, detail in zip(names, options, strict=True)]
    ids = tuple("route" + secrets.token_hex(4) for _ in options)
    order = rng.sample(range(len(labels)), len(labels))
    # An asynchronous page-wide status is otherwise ambiguous. Expose the
    # actual accessible relationship, identical for every possible choice.
    buttons = [
        f'<button id="{ids[i]}" aria-controls="selection">{labels[i]}</button>' for i in order
    ]
    serve(
        root,
        "routes",
        PAGE.format(buttons="\n".join(buttons)).encode("ascii"),
        ids,
        oracle=json.dumps({"label": labels[0], "event": ids[0], "index": order.index(0)}),
    )


if __name__ == "__main__":
    run(Path(sys.argv[1]).resolve(strict=True))
