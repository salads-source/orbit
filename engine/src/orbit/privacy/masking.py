"""Correlate OCR, controls and visual geometry before selecting any output."""

from __future__ import annotations

import re
from dataclasses import dataclass
from time import monotonic

from orbit.contracts import Element, RawView, Rect

from .flow import Label, infer
from .image import intersects, valid_region
from .policy import PrivacyBlocked
from .text import TextFilter, normalise

# An ARIA role can be page-supplied text. Forward only a closed vocabulary,
# independent of privacy words from unrelated controls elsewhere on a page.
_ROLES = frozenset(
    """
    alert alertdialog application article banner blockquote button caption cell checkbox
    code columnheader combobox complementary contentinfo definition dialog directory document
    feed figure form generic grid gridcell group heading image img input label link list
    listbox listitem log main marquee math menu menubar menuitem menuitemcheckbox menuitemradio
    meter navigation none note ocr option paragraph presentation progressbar radio radiogroup
    range region row rowgroup rowheader scrollbar search searchbox separator slider spinbutton
    status switch tab table tablist tabpanel term text textarea textbox time timer toolbar
    tooltip tree treegrid treeitem
    AXApplication AXBrowser AXBusyIndicator AXButton AXCell AXCheckBox AXColorWell AXColumn
    AXComboBox AXDisclosureTriangle AXDocument AXDrawer AXGrid AXGroup AXHeading AXImage
    AXIncrementor AXLayoutArea AXLink AXList AXMenu AXMenuBar AXMenuBarItem AXMenuButton
    AXMenuItem AXOutline AXPopUpButton AXProgressIndicator AXRadioButton AXRadioGroup
    AXRelevanceIndicator AXRow AXScrollArea AXScrollBar AXSheet AXSlider AXSortButton
    AXSplitGroup AXSplitter AXStaticText AXTabGroup AXTable AXTextArea AXTextField AXToolbar
    AXValueIndicator AXWebArea AXWindow
    """.split()
)


def safe_role(role: str) -> str:
    return role if role in _ROLES else "control"


def _sensitive(item: Element) -> bool:
    role = item.role.casefold()
    return item.sensitive or "password" in role or "secure" in role


def _overlaps(item: Element, regions: list[Rect]) -> bool:
    if not regions:
        return False
    if not item.bounds or not valid_region(item.bounds):
        return True
    return any(intersects(item.bounds, mask) for mask in regions)


@dataclass(slots=True)
class Masked:
    regions: list[Rect]
    hidden: set[int]
    image_safe: bool


def correlate(
    raw: RawView,
    initial: list[Rect],
    text: TextFilter,
    *,
    allowed_labels: frozenset[Label] | None = None,
) -> Masked:
    """Block cross-channel echoes even when an OCR detection arrives last.

    Read all direct detections before including any element. Propagate their
    geometry to other channels; an OCR-only match must remove overlapping UI
    text even when that text does not match a regex independently.
    """
    items = [*raw.elements, *raw.ocr]
    if sum(len(e.text) for e in items) > 2_000_000:
        raise PrivacyBlocked("Too much text for one observation")
    if any(
        box and max(abs(box.x), abs(box.y), box.width, box.height) > 1_000_000
        for box in (item.bounds for item in items)
    ):
        raise PrivacyBlocked("Invalid control geometry")
    regions = list(dict.fromkeys(initial))
    if len(regions) > 256:
        raise PrivacyBlocked("Too many regions to verify safely")
    hidden: set[int] = set()
    image_safe = bool(raw.image and raw.ocr_complete)
    deadline = monotonic() + 2.0
    denied: dict[str, bool] = {}

    def outside_grant(value: str) -> bool:
        if allowed_labels is None:
            return False
        if value not in denied:
            # Reuse within this pass only. Display observations can contain the
            # same row twice, once as an element and once as a Vision line.
            labels = infer(value)
            denied[value] = "CREDENTIAL" in labels or not labels.issubset(allowed_labels)
        return denied[value]

    def cover(item: Element) -> None:
        nonlocal image_safe
        if not item.bounds or not valid_region(item.bounds):
            image_safe = False
        elif item.bounds not in regions:
            regions.append(item.bounds)
            if len(regions) > 256:
                raise PrivacyBlocked("Too many regions to verify safely")

    for i, item in enumerate(items):
        if i % 32 == 0 and monotonic() > deadline:
            raise PrivacyBlocked("Privacy matching exceeded its time budget")
        if (
            _sensitive(item)
            or text.redact(item.text, remembered=False) != normalise(item.text)
            or outside_grant(item.text)
        ):
            hidden.add(i)
            cover(item)
    # An explicit mask can cover only part of an OCR line. Hide the entire
    # line and the associated semantic control. Keep container geometry from
    # expanding masks through an entire scroll view.
    for i, item in enumerate(raw.ocr, start=len(raw.elements)):
        if i not in hidden and _overlaps(item, regions):
            hidden.add(i)
            cover(item)
    for i, item in enumerate(items):
        if _overlaps(item, regions):
            hidden.add(i)
    # Remember hidden words before a second pass, so a title that repeats a
    # private field cannot leak it. Exclude duplicate-derived text from this
    # cache to avoid spreading common words through subsequent observations.
    text.protect(items[i].text for i in hidden if items[i].text)
    for i, item in enumerate(items):
        if i % 32 == 0 and monotonic() > deadline:
            raise PrivacyBlocked("Privacy matching exceeded its time budget")
        if i in hidden:
            continue
        if text.redact(item.text) != normalise(item.text):
            hidden.add(i)
            cover(item)
    hidden.update(i for i, item in enumerate(items) if _overlaps(item, regions))
    return Masked(regions, hidden, image_safe)


def safe_identity(identifier: str, text: TextFilter) -> bool:
    return (
        re.fullmatch(r"[a-zA-Z0-9_.:-]{1,512}", identifier) is not None
        and text.redact(identifier) == identifier
    )
