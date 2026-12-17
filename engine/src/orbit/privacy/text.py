"""Bounded, local rules for all text entering planning or history."""

from __future__ import annotations

import hashlib
import os
import re
import unicodedata
from bisect import bisect_left, bisect_right
from collections.abc import Callable, Iterable, Iterator
from itertools import accumulate

import regex  # type: ignore[import-untyped]

from .policy import Policy, PrivacyBlocked

_RULES = {
    "email": r"(?<![\w.!#$%&'*+/=?^_`{|}~-])[\w.!#$%&'*+/=?^_`{|}~-]+@[\w.-]+\.[\p{L}]{2,}",
    "phone": r"(?<!\w)\+?(?:\(\d{1,4}\)|\d)[\d\s.()-]{5,24}\d(?!\w)",
    "government": r"(?<!\w)(?:[STFGM][ -]?\d{7}[ -]?[A-Z]|\d{3}-\d{2}-\d{4})(?!\w)",
    "card": r"(?<!\d)(?:\d[ -]?){12,18}\d(?!\d)",
    "financial": (
        r"(?:\b(?:SGD|USD|GBP|JPY|EUR|AUD|CAD|HKD|INR)\s*|[\$£€¥₹])\s*[-+]?\d[\d,.' ]*"
        r"|\b(?:balance|bank\s*account|iban|routing\s*number|account\s*(?:no|number))\b"
        r"\s*[:#=.-]?\s*[^\r\n]+"
        r"|\b[A-Z]{2}\d\d(?:\s?[A-Z0-9]){11,30}\b"
    ),
    # Passwords and credentials are never opt-out, even in semantic-only mode.
    "password": (
        r"\b(?:password|passphrase|passwd|pwd|pin|passcode|one[- ]time (?:code|password)|otp)"
        r"\b\s*(?:[:=]|is\b)?\s*[^\r\n]+"
    ),
    "secret": (
        r"\b(?:bearer\s+|(?:api[ _-]?key|secret|session[ _-]?id|(?:access[ _-]?)?token|"
        r"authorization|client[ _-]?secret|cookie)\s*[\"']?\s*[:=]\s*)[^\r\n]+"
        r"|\b(?:sk-|rk-|gh[pousr]_|github_pat_|xox[baprs]-|AIza|AKIA|ASIA)[\w-]{8,}"
        r"|\beyJ[\w-]{5,}\.[\w-]+\.[\w-]+"
        r"|-----BEGIN [^-\r\n]*PRIVATE KEY-----[\s\S]*"
    ),
}
_URLS = r"\b(?:https?|ftp|file|data|mailto|javascript):[^\s<>]+"
_WORD = re.compile(r"[\w-]+")
REPLACEMENT = "[redacted]"
_CONTROLS = dict.fromkeys([i for i in range(32) if i not in {9, 10}] + [127])


def _boundary_free(pattern: str) -> str:
    """Relax only the built-in detectors' word and digit boundaries.

    Every match in a substring must also be a candidate in the full block.
    This is a negative prefilter only. Never rewrite user-defined patterns.
    """
    if pattern == _RULES["email"]:
        # Avoid quadratic work on a long local part without its lookbehind.
        return "@"
    for assertion in (r"\b", r"(?<!\w)", r"(?!\w)", r"(?<!\d)", r"(?!\d)"):
        pattern = pattern.replace(assertion, "")
    return pattern


# Include even disabled categories. The caller's access grants can still
# require those detectors, and a false positive here only costs more work.
_PROBES = tuple(
    (regex.compile(p, regex.I | regex.V0), regex.compile(_boundary_free(p), regex.I | regex.V0))
    for p in (_URLS, *_RULES.values())
)


def normalise(text: str) -> str:
    """Strip invisible format controls and fold full-width digits before scanning."""
    if text.isascii():
        return text.translate(_CONTROLS)
    return "".join(
        c
        for c in unicodedata.normalize("NFKC", text)
        if c in "\n\t" or unicodedata.category(c) not in {"Cc", "Cf", "Cs"}
    )


def crossing_words(lines: list[str]) -> Iterator[tuple[int, int, str]]:
    """Every word formed by joining contiguous fragments, with inclusive indices.

    A word spanning several boundaries can reappear without neighbouring rows.
    Enumerate slices at those boundaries only, never join across punctuation
    or internal whitespace. Input is normalised per fragment and work-bounded
    by the caller. No raw candidate is retained after this observation.
    """
    joined = "".join(lines)
    if normalise(joined) != joined:
        # Composing a character across a boundary invalidates offsets. The
        # complete block is withheld. For remembering already-hidden runs,
        # preserve every resulting word, not just the decomposed spelling.
        for lo in range(len(lines) - 1):
            for hi in range(lo + 1, len(lines)):
                for word in _WORD.findall(normalise("".join(lines[lo : hi + 1]))):
                    yield lo, hi, word
        return
    ends = list(accumulate(map(len, lines)))
    for match in _WORD.finditer(joined):
        first = bisect_right(ends, match.start())
        last = bisect_left(ends, match.end())
        for lo in range(first, last):
            if not lines[lo]:
                continue
            start = match.start() if lo == first else ends[lo - 1]
            for hi in range(lo + 1, last + 1):
                end = match.end() if hi == last else ends[hi]
                if lines[hi] and end > start:
                    yield lo, hi, joined[start:end]


class TextFilter:
    def __init__(self, policy: Policy) -> None:
        active = {"secret", "password", *policy.categories}
        # Compile separately so the regex engine can skip an entire category
        # when mandatory characters (such as @) are absent in a long string.
        rules = [_URLS, *(rule for name, rule in _RULES.items() if name in active)]
        self._rules = [regex.compile(p, regex.I | regex.V0) for p in rules]
        self._custom_patterns = tuple(regex.compile(p, regex.I | regex.V1) for p in policy.patterns)
        self._rules.extend(self._custom_patterns)
        self._key = os.urandom(32)
        self._protected: set[bytes] = set()
        self._prefixes: dict[int, int] = {}
        self._value_parts: set[int] = set()
        self._value_words: set[bytes] = set()

    def _digest(self, word: str) -> bytes:
        return hashlib.blake2b(word.casefold().encode(), digest_size=16, key=self._key).digest()

    def window_probe(
        self, joined: str, label_rules: tuple[re.Pattern[str], ...]
    ) -> Callable[[str], bool] | None:
        """Select possible rules for shorter, boundary-restored windows.

        Full joins are always scanned normally. For each shorter window,
        check only rules still possible anywhere in this block. A hit sends
        the original window through the complete, unchanged policy checks.
        """
        try:
            candidates = [rule for rule, probe in _PROBES if probe.search(joined, timeout=0.025)]
        except (TimeoutError, RecursionError):
            raise PrivacyBlocked("Privacy pattern exceeded its time budget") from None
        # User patterns can depend on the exact window boundaries (e.g. ^…$).
        # Always search the original pattern on every window. A hit is checked
        # again by the full policy, including zero-width and match-count guards.
        candidates.extend(self._custom_patterns)
        if not candidates and not label_rules:
            return None

        def check(window: str) -> bool:
            try:
                return any(rule.search(window) for rule in label_rules) or any(
                    rule.search(window, timeout=0.025) for rule in candidates
                )
            except (TimeoutError, RecursionError):
                raise PrivacyBlocked("Privacy pattern exceeded its time budget") from None

        return check

    def protect_word(self, word: str) -> None:
        self._protected.add(self._digest(word))
        if len(self._protected) > 65536:
            raise PrivacyBlocked("The private word budget was exceeded")

    def remembers_word(self, word: str) -> bool:
        key = self._digest(word)
        return key in self._protected or key in self._value_words

    @property
    def has_memory(self) -> bool:
        return bool(self._protected or self._value_words or self._value_parts)

    def protect(self, strings: Iterable[str]) -> None:
        """Remember only keyed task-local digests, never a raw hidden text cache.

        E.g. when a masked UI element also appears in the document title, an
        OCR result or subsequent user prompt, its words remain private.
        """
        for text in strings:
            for word in _WORD.findall(normalise(text)):
                self.protect_word(word)
                # Match a hidden identifier even when a different renderer appends or
                # prepends text without a word boundary. Prefer withholding a collision.
                if len(word) >= 8:
                    folded = word.casefold()
                    prefix = hash(folded[:8])
                    self._prefixes[prefix] = max(len(folded), self._prefixes.get(prefix, 0))

    def retain_values_from(self, other: TextFilter, *, retain_masks: bool) -> None:
        """A policy change may remove a manual mask, never reveal a local value."""
        self._key = other._key
        self._value_parts = other._value_parts.copy()
        self._value_words = other._value_words.copy()
        if retain_masks:
            self._protected = other._protected.copy()
            self._prefixes = other._prefixes.copy()

    def protect_value(self, value: str) -> None:
        # A resolved field can later be rendered under a prefix, truncated by
        # an ellipsis or echoed in several OCR lines. Store only process-keyed
        # hashes, never another copy of the local substitution secret.
        folded = normalise(value).casefold()
        self._value_words.update(self._digest(w) for w in _WORD.findall(folded))
        self._value_parts.update(hash(folded[i : i + 4]) for i in range(len(folded) - 3))
        if len(self._value_parts) > 65536 or len(self._value_words) > 65536:
            raise PrivacyBlocked("Too many sensitive values for one task")

    def match_spans(
        self, text: str, *, remembered: bool = True, joined_boxes: bool = False
    ) -> tuple[str, list[tuple[int, int]]]:
        """Return offsets in the normalised string for local geometry matching."""
        if len(text) > 65536:
            raise PrivacyBlocked("Text exceeds the privacy scan limit")
        cleaned = normalise(text)
        spans: list[tuple[int, int]] = []
        try:
            for rule in self._rules:
                for start, end in (m.span() for m in rule.finditer(cleaned, timeout=0.025)):
                    if end <= start:
                        raise PrivacyBlocked("Privacy pattern matched an empty range")
                    spans.append((start, end))
                    if len(spans) > 8192:
                        raise PrivacyBlocked("Too many privacy matches")
        except (TimeoutError, RecursionError):
            raise PrivacyBlocked("Privacy pattern exceeded its time budget") from None
        if remembered:
            spans.extend(self.remembered_spans(cleaned, joined_boxes=joined_boxes))
        return cleaned, spans

    def remembered_spans(
        self, cleaned: str, *, joined_boxes: bool = False
    ) -> list[tuple[int, int]]:
        """Match isolated local digests without re-running every detector."""
        spans: list[tuple[int, int]] = []
        if self._protected or self._value_words:
            for match in _WORD.finditer(cleaned):
                if self.remembers_word(match[0]):
                    spans.append(match.span())
                elif self._prefixes and len(match[0]) >= 8:
                    word = match[0].casefold()
                    for i in range(len(word) - 7):
                        size = self._prefixes.get(hash(word[i : i + 8]))
                        if size is None:
                            continue
                        if not joined_boxes or len(word) != len(match[0]):
                            spans.append(match.span())
                            break
                        # Removing a line break can make a private identifier
                        # and an unrelated row look like one word. Mask every
                        # box touched by the longest possible matching value.
                        # Ordinary text still redacts the entire word.
                        start = match.start() + i
                        spans.append((start, min(start + size, match.end())))
        if self._value_parts:
            folded = cleaned.casefold()
            for i in range(len(folded) - 3):
                if hash(folded[i : i + 4]) in self._value_parts:
                    if len(folded) != len(cleaned):
                        return [(0, len(cleaned))]
                    spans.append((i, i + 4))
        return spans

    def redact(self, text: str, *, remembered: bool = True) -> str:
        cleaned, spans = self.match_spans(text, remembered=remembered)
        if not spans:
            return cleaned
        # Merge overlapping matches on the original. Sequential substitutions
        # could obscure part of a later custom pattern while leaking the rest.
        output: list[str] = []
        offset = 0
        for start, end in sorted(spans):
            if start >= offset:
                output.extend((cleaned[offset:start], REPLACEMENT))
            offset = max(offset, end)
        output.append(cleaned[offset:])
        return "".join(output)
