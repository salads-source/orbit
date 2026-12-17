"""Accessible site presentation. No goal, future screen or scoring data here."""

from html import escape

from workflows import Screen


def content(screen: Screen, handles: tuple[str, ...]) -> str:
    parts = [f"<h1>{escape(screen.heading)}</h1>"]
    parts.extend(f"<p>{escape(note)}</p>" for note in screen.notes)
    if screen.columns:
        headers = "".join(f'<th scope="col">{escape(c)}</th>' for c in screen.columns)
        parts.append(f"<table><thead><tr>{headers}</tr></thead><tbody>")
        for name, *cells in screen.rows:
            fields = "".join(f"<td>{escape(c)}</td>" for c in cells)
            parts.append(f'<tr><th scope="row">{escape(name)}</th>{fields}</tr>')
        parts.append("</tbody></table>")
    if screen.field:
        label = escape(screen.field)
        parts.append(
            f'<label for="tag">{label}</label>'
            f'<input id="tag" type="text" aria-label="{label}" maxlength="24" '
            'autocomplete="off" spellcheck="false">'
        )
    if screen.controls:
        parts.append('<div class="choices">')
        for key, control in zip(handles, screen.controls, strict=True):
            parts.append(
                f'<button type="button" value="{escape(key)}">{escape(control.label)}</button>'
            )
        parts.append("</div>")
    return "".join(parts)


def document(panel: str, status: str) -> bytes:
    return f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Community studio</title>
<link rel="icon" href="data:,">
<link rel="stylesheet" href="/studio.css">
<script defer src="/studio.js"></script>
</head>
<body>
<main>
<header>Community studio</header>
<p role="status" id="status" aria-live="polite">{escape(status)}</p>
<section id="panel">{panel}</section>
<p id="problem" role="alert" hidden>Update unavailable. Refresh before trying another change.</p>
</main>
</body>
</html>""".encode()
