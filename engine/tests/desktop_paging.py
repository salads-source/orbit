"""A synthetic single-document collection with a changing linked panel."""

import json
import secrets
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from desktop_practice import serve  # noqa: E402

PAGE = """<!doctype html>
<html lang="en"><meta charset="utf-8"><title>Collection</title>
<h1>Collection catalogue</h1>
<section role="region" id="collection"><h2 id="entry"></h2></section>
<button type="button" aria-controls="collection" id="turn">Next page</button>
<script>
const labels = %s;
let page = 0;
const show = () => {
  document.getElementById("entry").textContent = labels[page];
  fetch("page" + page, {method: "POST", credentials: "omit"});
};
show();
document.getElementById("turn").onclick = () => {
  page = (page + 1) %% labels.length;
  show();
};
</script></html>"""


def run(root: Path) -> None:
    rng = secrets.SystemRandom()
    names = ["Green Jasper", "Blue Coral", "Sand Drift", "Rose Garden", "Silver Sky", "Sun Cloud"]
    rng.shuffle(names)
    index = rng.randrange(2, 5)
    serve(
        root,
        "paging",
        (PAGE % json.dumps(names)).encode("ascii"),
        tuple(f"page{n}" for n in range(len(names))),
        oracle=json.dumps({"name": names[index], "depth": index}),
    )


if __name__ == "__main__":
    run(Path(sys.argv[1]).resolve(strict=True))
