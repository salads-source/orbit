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
    "email": r"[\w.!#$%&'*+/=?^_`{|}~-]+@[\w.-]+\.[\p{L}]{2,}",
    "phone": r"(?<!\w)\+?(?:\(\d{1,4}\)|\d)[\d\s.()-]{5,24}\d(?!\w)",
    "government": r"(?<!\w)(?:[STFGM][ -]?\d{7}[ -]?[A-Z]|\d{3}-\d{2}-\d{4})(?!\w)",
    "card": r"(?<!\d)(?:\d[ -]?){12,18}\d(?!\d)",
    "financial": (
        r"(?:\b(?:SGD|USD|GBP|JPY|EUR|AUD|CAD|HKD|INR)\s*|[\$£€¥₹])\s*[-+]?\d[\d,.' ]*"
        r"|\b(?:balance|bank\s*account|iban|routing\s*number|account\s*(?:no|number))\b"
        r"\s*[:#=.-]?\s*[^\r\n]{1,64}"
        r"|\b[A-Z]{2}\d\d(?:\s?[A-Z0-9]){11,30}\b"
    ),
    # Passwords and credentials are never opt-out, even in semantic-only mode.
    "password": (
        r"\b(?:password|passphrase|passwd|pwd|pin|passcode|one[- ]time (?:code|password)|otp)"
        r"\b\s*(?:[:=]|is\b)?\s*[^\r\n]{1,256}"
    ),
    "secret": (
        r"\b(?:bearer\s+|(?:api[ _-]?key|secret|session[ _-]?id|(?:access[ _-]?)?token|"
        r"authorization|client[ _-]?secret|cookie)\s*[\"']?\s*[:=]\s*)[^\r\n]{1,512}"
        r"|\b(?:sk-|rk-|gh[pousr]_|github_pat_|xox[baprs]-|AIza|AKIA|ASIA)[\w-]{8,}"
        r"|\beyJ[\w-]{5,}\.[\w-]+\.[\w-]+"
        r"|-----BEGIN [^-\r\n]*PRIVATE KEY-----[\s\S]*"
    ),
}
_URLS = r"\b(?:https?|ftp|file|data|mailto|javascript):[^\s<>]+"
_WORD = re.compile(r"[\w-]+")
REPLACEMENT = "[redacted]"


def normalise(text: str) -> str:
    """Strip invisible format controls and fold full-width digits before scanning."""
    return "".join(
        c
        for c in unicodedata.normalize("NFKC", text)
        if c in "\n\t" or unicodedata.category(c) not in {"Cc", "Cf", "Cs"}
    )


class TextFilter:
    def __init__(self, policy: Policy) -> None:
        active = {"secret", "password", *policy.categories}
        self._builtins = regex.compile(
            "|".join([_URLS, *(rule for name, rule in _RULES.items() if name in active)]),
            regex.I | regex.V1,
        )
        self._custom = [regex.compile(p, regex.I | regex.V1) for p in policy.patterns]
        self._key = os.urandom(32)
        self._protected: set[bytes] = set()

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
                if len(self._protected) > 65536:
                    raise PrivacyBlocked("The private word budget was exceeded")

    def redact(self, text: str) -> str:
        if len(text) > 65536:
            raise PrivacyBlocked("Text exceeds the privacy scan limit")
        cleaned = normalise(text)
        spans: list[tuple[int, int]] = []
        try:
            for rule in [self._builtins, *self._custom]:
                for start, end in (m.span() for m in rule.finditer(cleaned, timeout=0.025)):
                    if end <= start:
                        raise PrivacyBlocked("Privacy pattern matched an empty range")
                    spans.append((start, end))
                    if len(spans) > 8192:
                        raise PrivacyBlocked("Too many privacy matches")
        except (TimeoutError, RecursionError):
            raise PrivacyBlocked("Privacy pattern exceeded its time budget") from None
        if self._protected:
            spans.extend(
                m.span() for m in _WORD.finditer(cleaned) if self._digest(m[0]) in self._protected
            )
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
