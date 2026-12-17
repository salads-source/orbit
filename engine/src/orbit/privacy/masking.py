"""Correlate OCR, controls and visual geometry before selecting any output."""

from __future__ import annotations

import re
from bisect import bisect_right
from dataclasses import dataclass
from itertools import groupby
from time import monotonic

from orbit.contracts import Element, RawView, Rect

from .flow import _CONFIDENTIAL, _CREDENTIAL, Label, infer, restricted_spans
from .image import intersects, valid_region
from .policy import Policy, PrivacyBlocked
from .text import TextFilter, _boundary_free, crossing_words, normalise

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


_LABEL_PROBES = tuple(
    (rule, re.compile(_boundary_free(rule.pattern), rule.flags))
    for rule in (_CREDENTIAL, _CONFIDENTIAL)
)
_WINDOW_BUDGET = 1_500_000


def _document_groups(items: list[Element]) -> list[list[int]]:
    groups: dict[str, list[int]] = {}
    total = 0
    for i, item in enumerate(items):
        if item.id.startswith("volatile_pre_"):
            total += 1
            group, _, ordinal = item.id.rpartition("_")
            indices = groups.setdefault(group, [])
            if total > 160 or ordinal != str(len(indices)) or (indices and indices[-1] != i - 1):
                raise PrivacyBlocked("Inconsistent text fragments")
            indices.append(i)
    return [group for group in groups.values() if len(group) >= 2]


def _work(lines: list[str]) -> int:
    """Upper bound on characters in all contiguous substrings of a block."""
    return sum(len(line) * (i + 1) * (len(lines) - i) for i, line in enumerate(lines))


def _protect_joins(
    items: list[Element],
    groups: list[list[int]],
    hidden: set[int],
    text: TextFilter,
    deadline: float,
) -> None:
    """Index only directly hidden runs, before applying any remembered matches."""
    remaining = _WINDOW_BUDGET
    for indices in groups:
        for private, run in groupby(indices, key=hidden.__contains__):
            if not private:
                continue
            lines = [normalise(items[i].text) for i in run]
            if len(lines) < 2:
                continue
            joined = "".join(lines)
            if len(joined) > 65536 or (normalise(joined) != joined and _work(lines) > remaining):
                raise PrivacyBlocked("Too many private fragments to match safely")
            for _, _, word in crossing_words(lines):
                remaining -= len(word)
                if remaining < 0:
                    raise PrivacyBlocked("Too many private fragments to match safely")
                if monotonic() > deadline:
                    raise PrivacyBlocked("Privacy matching exceeded its time budget")
                # A speculative join gets an exact keyed digest only. Extending
                # its prefix would suppress unrelated rows following a secret.
                text.protect_word(word)


def _document_matches(
    items: list[Element],
    groups: list[list[int]],
    text: TextFilter,
    *,
    remembered: bool,
    deadline: float,
    allowed_labels: frozenset[Label] | None = None,
) -> set[int]:
    """Splitting preformatted text for geometry must not split a secret.

    Check each block with line breaks, collapsed spaces and no separator.
    Return whole fragment indices. No unfiltered value leaves this scope.
    """
    hidden: set[int] = set()
    if remembered and not text.has_memory:
        return hidden
    remaining = _WINDOW_BUDGET
    for indices in groups:
        n = len(indices)
        lines = [normalise(items[i].text) for i in indices]
        # Joining the entire document can erase the word boundaries around a
        # credential split in the middle. Also inspect every continuous span
        # with both outside boundaries restored. Bound work *before* expanding
        # any spans. Oversized blocks stay private, including their echoes.
        required = _work(lines)
        if n > 64 or required > remaining:
            hidden.update(indices)
            continue
        remaining -= required
        whole = "".join(lines)
        if len(whole) > 65536 or normalise(whole) != whole:
            hidden.update(indices)
            continue
        offsets = [(0, n, "\n"), (0, n, " "), (0, n, "")]
        probe = None
        if remembered:
            # Prefix and value-part matches need just the full joins. Only
            # exact word digests can gain a match by trimming an outer row.
            for lo, hi, word in crossing_words(lines):
                if text.remembers_word(word):
                    hidden.update(indices[lo : hi + 1])
        elif n > 2:
            labels = tuple(
                rule
                for rule, hint in _LABEL_PROBES
                if allowed_labels is not None and hint.search(whole)
            )
            probe = text.window_probe(whole, labels)
            if probe is not None:
                offsets.extend(
                    (i, j, "") for i in range(n - 1) for j in range(i + 2, n + 1) if i or j < n
                )
        for lo, hi, separator in offsets:
            if monotonic() > deadline:
                raise PrivacyBlocked("Privacy matching exceeded its time budget")
            joined = separator.join(lines[lo:hi])
            if hi - lo < n and probe is not None and not probe(joined):
                continue
            if remembered:
                clean = normalise(joined)
                matches = text.remembered_spans(clean, joined_boxes=not separator)
            else:
                clean, matches = text.match_spans(joined, remembered=False)
                if allowed_labels is not None:
                    matches.extend(restricted_spans(clean, allowed_labels))
            if clean != joined:
                # Normalisation across a boundary invalidates the offsets.
                hidden.update(indices)
                break
            if not matches:
                continue
            ends: list[int] = []
            cursor = 0
            for line in lines[lo:hi]:
                cursor += len(line)
                ends.append(cursor)
                cursor += len(separator)
            for start, end in matches:
                first = lo + bisect_right(ends, start)
                last = lo + bisect_right(ends, end - 1)
                hidden.update(indices[first : last + 1])
    return hidden


def _root_links(raw: RawView, policy: Policy | None, text: TextFilter) -> set[str]:
    """Return only literals constructible from the already authorised host.

    The words in a printed HTTPS root link can otherwise make an overlapping
    paragraph, then every occurrence of the host, private for the entire task.
    The URL and overlapping rows are still withheld. This is no authority to
    visit a related hostname and no URL parsing, decoding or case folding is
    used to decide whether page-supplied text qualifies.
    """
    if (
        policy is None
        or raw.source != "playwright"
        or raw.target != "web"
        or raw.origin not in policy.allowed_origins
        or not re.fullmatch(r"https://[a-z]+(?:\.[a-z]+){1,4}", raw.origin)
        or raw.image
        or raw.ocr
        or policy.share_image
        or policy.patterns
        or policy.masks
        or policy.hidden_ids
        or any(item.sensitive for item in raw.elements)
    ):
        return set()
    host = raw.origin.removeprefix("https://")
    if text.redact(host) != host or infer(host) != {"PUBLIC"}:
        return set()
    roots = {raw.origin + "/"}
    labels = host.split(".")
    if len(labels) >= 3:
        roots.add("https://www." + ".".join(labels[1:]) + "/")
    return roots


def correlate(
    raw: RawView,
    initial: list[Rect],
    text: TextFilter,
    *,
    allowed_labels: frozenset[Label] | None = None,
    policy: Policy | None = None,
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
    image_safe = bool(raw.image and raw.ocr_complete)
    deadline = monotonic() + 2.0
    groups = _document_groups(raw.elements)
    hidden = _document_matches(
        raw.elements,
        groups,
        text,
        remembered=False,
        deadline=deadline,
        allowed_labels=allowed_labels,
    )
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

    roots = _root_links(raw, policy, text) if not regions else set()
    omitted: set[int] = set()
    for i, item in enumerate(items):
        if i % 32 == 0 and monotonic() > deadline:
            raise PrivacyBlocked("Privacy matching exceeded its time budget")
        if (
            item.role == "link"
            and item.text in roots
            and item.bounds
            and valid_region(item.bounds)
            and not item.id.startswith("volatile_pre_")
            and not text.remembered_spans(item.text)
            and not outside_grant(item.text)
        ):
            omitted.add(i)
            continue
        if (
            i in hidden
            or _sensitive(item)
            or text.redact(item.text, remembered=False) != normalise(item.text)
            or outside_grant(item.text)
        ):
            hidden.add(i)
            cover(item)
    # With any other direct match, retain the full privacy correlation rules.
    if hidden:
        for i in omitted:
            hidden.add(i)
            cover(items[i])
        omitted.clear()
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
    _protect_joins(raw.elements, groups, hidden, text, deadline)
    # A repeated word can hide a second row, but that row's other words
    # must never seed more matches in later observations of the same page.
    for i in (
        _document_matches(raw.elements, groups, text, remembered=True, deadline=deadline) - hidden
    ):
        hidden.add(i)
        cover(items[i])
    for i, item in enumerate(items):
        if i % 32 == 0 and monotonic() > deadline:
            raise PrivacyBlocked("Privacy matching exceeded its time budget")
        if i in hidden:
            continue
        if text.redact(item.text) != normalise(item.text):
            hidden.add(i)
            cover(item)
    # Suppress the entire public link and its geometry, including overlapping
    # rows, without seeding aliases from the surrounding paragraph.
    for i in omitted:
        hidden.add(i)
        cover(items[i])
    hidden.update(i for i, item in enumerate(items) if _overlaps(item, regions))
    return Masked(regions, hidden, image_safe)


def safe_identity(identifier: str, text: TextFilter) -> bool:
    return (
        re.fullmatch(r"[a-zA-Z0-9_.:-]{1,512}", identifier) is not None
        and text.redact(identifier) == identifier
    )
