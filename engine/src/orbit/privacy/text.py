"""Bounded, local rules for all text entering planning or history."""

from __future__ import annotations

import hashlib
import os
import re
import unicodedata
from collections.abc import Iterable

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


def normalise(text: str) -> str:
    """Strip invisible format controls and fold full-width digits before scanning."""
    if text.isascii():
        return text.translate(_CONTROLS)
    return "".join(
        c
        for c in unicodedata.normalize("NFKC", text)
        if c in "\n\t" or unicodedata.category(c) not in {"Cc", "Cf", "Cs"}
    )


class TextFilter:
    def __init__(self, policy: Policy) -> None:
        active = {"secret", "password", *policy.categories}
        # Compile separately so the regex engine can skip an entire category
        # when mandatory characters (such as @) are absent in a long string.
        rules = [_URLS, *(rule for name, rule in _RULES.items() if name in active)]
        self._rules = [regex.compile(p, regex.I | regex.V0) for p in rules]
        self._rules.extend(regex.compile(p, regex.I | regex.V1) for p in policy.patterns)
        self._key = os.urandom(32)
        self._protected: set[bytes] = set()
        self._prefixes: set[int] = set()
        self._value_parts: set[int] = set()
        self._value_words: set[bytes] = set()

    def _digest(self, word: str) -> bytes:
        return hashlib.blake2b(word.casefold().encode(), digest_size=16, key=self._key).digest()

    def protect(self, strings: Iterable[str]) -> None:
        """Remember only keyed task-local digests, never a raw hidden text cache.

        E.g. when a masked UI element also appears in the document title, an
        OCR result or subsequent user prompt, its words remain private.
        """
        for text in strings:
            for word in _WORD.findall(normalise(text)):
                self._protected.add(self._digest(word))
                # Match a hidden identifier even when a different renderer appends or
                # prepends text without a word boundary. Prefer withholding a collision.
                if len(word) >= 8:
                    self._prefixes.add(hash(word.casefold()[:8]))
                if len(self._protected) > 65536:
                    raise PrivacyBlocked("The private word budget was exceeded")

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

    def redact(self, text: str, *, remembered: bool = True) -> str:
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
        if remembered and (self._protected or self._value_words):
            for match in _WORD.finditer(cleaned):
                key = self._digest(match[0])
                if key in self._protected or key in self._value_words:
                    spans.append(match.span())
                elif self._prefixes and len(match[0]) >= 8:
                    word = match[0].casefold()
                    if any(hash(word[i : i + 8]) in self._prefixes for i in range(len(word) - 7)):
                        spans.append(match.span())
        if remembered and self._value_parts:
            folded = cleaned.casefold()
            for i in range(len(folded) - 3):
                if hash(folded[i : i + 4]) in self._value_parts:
                    if len(folded) != len(cleaned):
                        return REPLACEMENT
                    spans.append((i, i + 4))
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
