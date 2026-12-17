"""Build the visible instrument panel from the current flight and one relay."""

from html import escape

from game import LEGS, Flight, Leg


def panel(flight: Flight, reserve: int, leg: Leg | None, keys: dict[str, str]) -> str:
    remaining = f"Fuel remaining: {flight.fuel}. Landing reserve: {reserve}."
    if leg is None:
        title = "Flight won" if flight.outcome == "won" else "Flight lost"
        result = "All four relays reached." if flight.outcome == "won" else "The flight has ended."
        route = " · ".join(flight.headings)
        return f"""<section class="result {flight.outcome}"><h2>{title}</h2>
        <p>{result}</p><p>{remaining}</p><p>Flight path: {escape(route)}</p></section>"""
    rows = "".join(
        f'<tr><th scope="row">{r.direction}</th><td>{r.base}</td><td>{r.signal}</td></tr>'
        for r in leg.routes
    )
    controls = "".join(
        f'<button type="button" value="{escape(key)}">Fly {name}</button>'
        for key, name in keys.items()
    )
    return f"""<div class="readings">
      <h2>Leg {len(flight.headings) + 1} of {LEGS} · {escape(leg.landmark)}</h2>
      <p class="fuel">{remaining}</p>
    </div>
    <p class="signal">Signal minimum: {leg.minimum}. A weaker signal ends the flight.</p>
    <p>Wind this leg: subtract {leg.strength} fuel from {leg.tailwind}.
      Add {leg.strength} fuel to {leg.headwind}. Other routes cost their base fuel.</p>
    <table>
      <thead><tr><th scope="col">Route</th><th scope="col">Base fuel</th>
        <th scope="col">Signal</th></tr></thead>
      <tbody>{rows}</tbody>
    </table>
    <div class="choices">{controls}</div>"""


def document(content: str, report: str) -> bytes:
    return f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Beacon Drift</title>
<link rel="icon" href="data:,">
<link rel="stylesheet" href="/air.css">
<script defer src="/air.js"></script>
</head>
<body>
<main>
  <header><h1>Beacon Drift</h1>
    <div class="sky" aria-hidden="true"><i></i></div>
  </header>
  <p class="brief">Reach all four relays with the landing reserve intact.
    Each leg, choose the lowest fuel cost after wind among routes with enough signal.</p>
  <p id="report" role="status" aria-live="polite">{escape(report)}</p>
  <section id="panel">{content}</section>
  <p id="failure" role="alert" hidden>Flight update unavailable. Inspect the current flight.</p>
</main>
</body>
</html>""".encode()
