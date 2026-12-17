"""Local application states and visible interfaces. No goal or scoring dependency."""

from dataclasses import dataclass, field, replace
from html import escape
from secrets import token_hex
from typing import Protocol, Self


@dataclass
class Page:
    brand: str = ""
    heading: str = ""
    status: str = ""
    content: str = ""
    controls: dict[str, str] = field(default_factory=dict)

    def button(self, key: str, label: str, *, submit: bool = False) -> str:
        identifier = "c" + token_hex(12)
        self.controls[identifier] = key
        kind = "submit" if submit else "button"
        return (
            f'<button type="{kind}" id="{identifier}" aria-controls="notice">'
            f"{escape(label)}</button>"
        )

    def html(self, appearance: str) -> str:
        return f"""<!doctype html>
<html lang="en"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<link rel="icon" href="data:,"><title>{escape(self.brand)}</title>
<link rel="stylesheet" href="desk.css"><script src="desk.js" defer></script>
</head><body class="{appearance}"><main>
<header><span class="mark" aria-hidden="true"></span><strong>{escape(self.brand)}</strong></header>
<h1>{escape(self.heading)}</h1>
<p id="notice" role="status">{escape(self.status)}</p>
<section id="sheet">{self.content}</section>
<p role="alert" id="problem" hidden></p>
</main></body></html>"""


class App(Protocol):
    def render(self) -> Page: ...

    def change(self, key: str, text: str) -> Self: ...


@dataclass(frozen=True)
class Material:
    name: str
    line: str
    code: str


@dataclass(frozen=True)
class Stock:
    items: tuple[Material, ...]

    def render(self) -> Page:
        panel = Page("Lumen Paper", "Paper samples", "Print studio · Current stock")
        cards = "".join(
            f"<article><small>{item.line}</small><h2>{item.name}</h2>"
            f"<p>Stock code {item.code}</p></article>"
            for item in self.items
        )
        panel.content = f'<div class="cards">{cards}</div>'
        return panel

    def change(self, key: str, text: str) -> Self:
        raise ValueError


@dataclass(frozen=True)
class Room:
    name: str
    start: int
    seats: int
    code: str


@dataclass(frozen=True)
class Schedule:
    rooms: tuple[Room, ...]

    def render(self) -> Page:
        panel = Page("The Annex", "Meeting spaces", "Available today · Local time")
        rows = "".join(
            f'<tr><th scope="row">{r.name}</th><td>{r.start // 60:02}:{r.start % 60:02}</td>'
            f"<td>{r.seats}</td><td>{r.code}</td></tr>"
            for r in self.rooms
        )
        panel.content = (
            '<table><thead><tr><th scope="col">Room</th><th scope="col">Start</th>'
            '<th scope="col">Seats</th><th scope="col">Room code</th></tr></thead>'
            f"<tbody>{rows}</tbody></table>"
        )
        return panel

    def change(self, key: str, text: str) -> Self:
        raise ValueError


@dataclass(frozen=True)
class Reader:
    sizes: tuple[int, ...]
    chosen: int

    def render(self) -> Page:
        panel = Page("Leaf Reader", "Reading preferences", f"Current text size · {self.chosen} pt")
        choices = "".join(
            panel.button(str(n), f"Use {n} pt") for n in self.sizes if n != self.chosen
        )
        panel.content = (
            "<article><h2>Article text</h2><p>Changes apply to this reader.</p>"
            f'<div class="choices">{choices}</div></article>'
        )
        return panel

    def change(self, key: str, text: str) -> Self:
        return replace(self, chosen=int(key))


@dataclass(frozen=True)
class Notebook:
    group: str
    name: str = ""

    def render(self) -> Page:
        status = f"Notebook name saved · {self.name}" if self.name else "Untitled notebook"
        panel = Page("Folio", "Notebook details", status)
        button = panel.button("save", "Save name", submit=True)
        panel.content = (
            f'<article><small>{self.group}</small><form method="post" action="change">'
            '<label for="title">Notebook name</label>'
            '<input type="text" id="title" name="title" autocomplete="off" '
            'aria-label="Notebook name" maxlength="48" required '
            f'value="{escape(self.name)}">{button}</form></article>'
        )
        return panel

    def change(self, key: str, text: str) -> Self:
        if not 1 <= len(text.strip()) <= len(text) <= 48 or not text.isprintable():
            raise ValueError
        return replace(self, name=text)


@dataclass(frozen=True)
class Audio:
    tracks: tuple[str, ...]
    queue: tuple[str, ...] = ()

    def render(self) -> Page:
        status = "Up next · " + " / ".join(self.queue) if self.queue else "Up next · Empty"
        panel = Page("Side Two", "Listening queue", status)
        rows = "".join(
            f"<li><span>{track}</span>{self._control(panel, track)}</li>" for track in self.tracks
        )
        panel.content = f"<ul>{rows}</ul>"
        return panel

    def _control(self, panel: Page, track: str) -> str:
        if track in self.queue:
            return "<strong>Queued</strong>"
        return panel.button(track, "Queue " + track)

    def change(self, key: str, text: str) -> Self:
        return replace(self, queue=(*self.queue, key))


@dataclass(frozen=True)
class Bundle:
    name: str
    tag: str


@dataclass(frozen=True)
class Sorting:
    bundles: tuple[Bundle, ...]
    bins: tuple[str, ...]
    opened: str = ""
    placed: str = ""

    def render(self) -> Page:
        panel = Page("Studio Supply", "Sample sorting")
        if not self.opened:
            panel.status = "Unsorted bundles · Open a bundle to see its shelf tag."
            panel.content = (
                '<div class="cards">'
                + "".join(
                    f"<article><h2>{bundle.name}</h2>"
                    f"{panel.button(bundle.name, 'Open ' + bundle.name)}</article>"
                    for bundle in self.bundles
                )
                + "</div>"
            )
        elif not self.placed:
            tag = next(b.tag for b in self.bundles if b.name == self.opened)
            panel.status = f"{self.opened} · Shelf tag {tag}"
            choices = "".join(panel.button(name, "Place on " + name) for name in self.bins)
            panel.content = (
                f'<article><h2>Available shelves</h2><div class="choices">{choices}</div></article>'
            )
        else:
            panel.status = f"{self.opened} placed on {self.placed}"
            panel.content = "<article><h2>Bundle filed</h2></article>"
        return panel

    def change(self, key: str, text: str) -> Self:
        if self.opened:
            return replace(self, placed=key)
        return replace(self, opened=key)
