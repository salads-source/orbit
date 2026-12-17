"""Screen-free processing of an instruction or an editable draft on this Mac."""

from __future__ import annotations

import re
from collections.abc import Iterator
from itertools import batched, chain, product
from time import monotonic
from typing import Any

from pydantic import Field

from orbit.contracts import Strict
from orbit.ipc.control import Fault
from orbit.privacy import Label, Policy, PrivacyBlocked, PrivacyFilter
from orbit.privacy.flow import _CONFIDENTIAL, _CREDENTIAL, infer
from orbit.privacy.text import TextFilter, _boundary_free, normalise

_PUBLIC: frozenset[Label] = frozenset({"PUBLIC"})
_LABEL_PROBES = tuple(
    (rule, re.compile(_boundary_free(rule.pattern), rule.flags))
    for rule in (_CREDENTIAL, _CONFIDENTIAL)
)


class LocalText(Strict):
    text: str = Field(min_length=1, max_length=4096, repr=False)
    policy: Policy = Field(repr=False)
    document: bool = False


def _mixed_wraps(lines: tuple[str, ...]) -> Iterator[str]:
    # A short label can have both kinds of break: "inter" / "nal" / "only".
    # Explore all such readings of small runs, never 2 ** page_line_count.
    for size in range(3, min(len(lines), 5) + 1):
        for joints in product(("", " "), repeat=size - 1):
            if not any(joints) or all(joints):
                continue  # The uniform readings are already checked at every length.
            for start in range(len(lines) - size + 1):
                yield lines[start] + "".join(
                    joint + lines[start + offset] for offset, joint in enumerate(joints, 1)
                )


def check_document_text(text: str, policy: Policy, *, allowed: frozenset[Label] = _PUBLIC) -> None:
    """Veto a restricted reading of a selectable excerpt. Never rewrite its payload.

    Soft wraps may mean a space, a split word, or a printed hyphen. Joining an
    entire page alone can hide a match by destroying the surrounding boundaries.
    Also examine contiguous line windows, including anchored custom rules.
    """
    raw = text.splitlines()
    lines = tuple(line.strip() for line in raw if line.strip())
    if not lines or len(lines) > 96 or len(text) > 4096:
        raise PrivacyBlocked("Document exceeds the local text review limit")
    deadline = monotonic() + 1.5
    remaining = 24_000_000
    permitted = allowed - {"CREDENTIAL"}
    scanner = TextFilter(policy)

    def check(reading: str) -> None:
        if monotonic() > deadline:
            raise PrivacyBlocked("Document exceeds the local text review limit")
        clean, matches = scanner.match_spans(reading, remembered=False)
        if matches or clean != reading or not infer(clean).issubset(permitted):
            raise PrivacyBlocked("Document contains restricted text")

    check(text)
    folded = tuple(" ".join(line.split()) for line in lines)
    variants = [(lines, ""), (lines, " ")]
    if policy.patterns:
        # Preserve embedded line breaks and significant indentation for
        # anchored patterns, as well as checking all the trimmed readings.
        variants.append((tuple(line for line in raw if line.strip()), "\n"))
    mixed = [folded]
    if folded != lines:
        variants.extend([(folded, ""), (folded, " ")])
        if policy.patterns:
            mixed.append(lines)
    for parts in tuple(mixed):
        if not any(line.endswith(("-", "\u2010")) for line in parts[:-1]):
            continue
        # Restore the words first. A custom phrase can require a boundary
        # just outside a restored word and another soft wrap within it.
        fragments: list[str] = []
        merged: list[str] = []
        for i, line in enumerate(parts):
            continuing = i < len(parts) - 1 and line.endswith(("-", "\u2010"))
            fragments.append(line[:-1] if continuing else line)
            if i and parts[i - 1] != fragments[i - 1]:
                merged[-1] += fragments[-1]
            else:
                merged.append(fragments[-1])
        variants.extend([(tuple(fragments), ""), (tuple(merged), " ")])
        mixed.append(tuple(merged))
    for parts, separator in variants:
        whole = separator.join(parts)
        if whole != text:
            check(whole)
        # A literal space already restores built-in word boundaries, but
        # user patterns may require the beginning or end of a particular line.
        if separator and not policy.patterns:
            continue
        labels = tuple(rule for rule, hint in _LABEL_PROBES if hint.search(whole))
        probe = scanner.window_probe(whole, labels)
        if probe is None:
            continue
        for start in range(len(parts)):
            for end in range(start + 1, len(parts) + 1):
                if start == 0 and end == len(parts):
                    continue
                window = separator.join(parts[start:end])
                remaining -= len(window)
                if remaining < 0 or monotonic() > deadline:
                    raise PrivacyBlocked("Document exceeds the local text review limit")
                if probe(window):
                    check(window)
    # Batch only the negative prefilter. Each candidate still faces the
    # original rules and its own boundaries, never a synthetic neighbour.
    for batch in batched(chain.from_iterable(map(_mixed_wraps, mixed)), 16):
        whole = "\n".join(batch)
        labels = tuple(rule for rule, hint in _LABEL_PROBES if hint.search(whole))
        probe = scanner.window_probe(whole, labels)
        remaining -= len(whole)
        if remaining < 0 or monotonic() > deadline:
            raise PrivacyBlocked("Document exceeds the local text review limit")
        if probe:
            for candidate in batch:
                if normalise(candidate) != candidate or probe(candidate):
                    check(candidate)


def check_local_text(request: LocalText) -> dict[str, Any]:
    """Use only on text supplied directly by the user or already filtered locally."""
    p = request.policy
    if (
        p.allowed_targets != ["local-text"]
        or "local-text" in p.excluded_targets
        or p.allowed_origins
        or p.allowed_sources
        or p.share_image
        or p.masks
        or p.hidden_ids
        or p.mask_width
    ):
        raise Fault("Local writing requires an independent text-only scope.")
    try:
        if request.document:
            check_document_text(request.text, p)
            return {"text": request.text, "labels": ["PUBLIC"]}
        labels = set(infer(request.text))
        if "CREDENTIAL" in labels:
            raise Fault("Remove authentication details before using the local planner.")
        safe = PrivacyFilter(p).redact(request.text)
        if safe != normalise(request.text) and labels == {"PUBLIC"}:
            labels.add("CONFIDENTIAL")
        if not safe.strip() or len(safe) > 4096:
            raise Fault("Use a shorter non-empty instruction.")
        return {"text": safe, "labels": sorted(labels)}
    except (ValueError, PrivacyBlocked):
        raise Fault("Unable to filter this text safely.") from None
