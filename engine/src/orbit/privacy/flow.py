"""Conservative confidentiality labels for Orbit-managed data and transfers."""

from __future__ import annotations

import re
from collections.abc import Iterable
from dataclasses import dataclass, field
from typing import Literal, get_args

import regex  # type: ignore[import-untyped]

from .policy import PrivacyBlocked
from .text import _RULES, REPLACEMENT, normalise

Label = Literal["PUBLIC", "PERSONAL", "FINANCIAL", "CONFIDENTIAL", "CREDENTIAL"]
_KIND: dict[str, Label] = {
    "email": "PERSONAL",
    "government": "PERSONAL",
    "phone": "PERSONAL",
    "card": "FINANCIAL",
    "financial": "FINANCIAL",
    "secret": "CREDENTIAL",
    "password": "CREDENTIAL",
}
_CLASSIFIERS = [
    (_KIND[key], regex.compile(pattern, regex.I | regex.V0)) for key, pattern in _RULES.items()
]
_TOKEN = re.compile(r"<(?:PERSON|EMAIL|ADDRESS|PHONE|VALUE)_[A-Z0-9_]+>", re.IGNORECASE)
_CREDENTIAL = re.compile(
    r"\b(?:password|passphrase|passcode|private[ _-]?key|recovery[ _-]?code|"
    r"secret[ _-]?key|api[ _-]?key|access[ _-]?token|otp|bearer)\b",
    re.I,
)
_CONFIDENTIAL = re.compile(
    r"\b(confidential|internal only|restricted|not for distribution)\b", re.I
)


def restricted_spans(clean: str, allowed: frozenset[Label]) -> list[tuple[int, int]]:
    """Classify a normalised block without losing matches spanning two boxes."""
    if len(clean) > 65536:
        raise PrivacyBlocked("Too much text to classify")
    spans = [m.span() for m in _CREDENTIAL.finditer(clean)]
    if "CONFIDENTIAL" not in allowed:
        spans.extend(m.span() for m in _CONFIDENTIAL.finditer(clean))
    try:
        for label, rule in _CLASSIFIERS:
            if label == "CREDENTIAL" or label not in allowed:
                spans.extend(m.span() for m in rule.finditer(clean, timeout=0.025))
                if len(spans) > 8192:
                    raise PrivacyBlocked("Too many classified fragments")
    except (TimeoutError, RecursionError):
        raise PrivacyBlocked("Could not classify sensitive data") from None
    return spans


def infer(text: str) -> frozenset[Label]:
    """A deterministic floor, never a reason to downgrade declared labels."""
    if len(text) > 65536:
        raise PrivacyBlocked("Too much text to classify")
    clean = normalise(text)
    labels: set[Label] = {"PUBLIC"}
    if _CREDENTIAL.search(clean):
        labels.add("CREDENTIAL")
    if _CONFIDENTIAL.search(clean):
        labels.add("CONFIDENTIAL")
    try:
        for label, rule in _CLASSIFIERS:
            if rule.search(clean, timeout=0.025):
                labels.add(label)
    except (TimeoutError, RecursionError):
        raise PrivacyBlocked("Could not classify sensitive data") from None
    return frozenset(labels)


def _labels(values: Iterable[Label]) -> frozenset[Label]:
    labels = frozenset(values)
    if not labels.issubset(get_args(Label)):
        raise PrivacyBlocked("Unknown confidentiality category")
    return labels | {"PUBLIC"}


@dataclass(frozen=True, slots=True)
class Classified:
    text: str = field(repr=False)
    labels: frozenset[Label] = frozenset({"PUBLIC"})

    def __post_init__(self) -> None:
        object.__setattr__(self, "labels", _labels(self.labels) | infer(self.text))


class FlowPolicy:
    """A task's declared access is also the floor for all its derived output.

    In a general GUI we cannot prove which source influenced a particular
    output. Mark everything with the task's full grants, even after summary.
    """

    def __init__(
        self,
        labels: Iterable[Label] = ("PUBLIC",),
        external_labels: Iterable[Label] = ("PUBLIC",),
    ) -> None:
        self.labels = _labels(labels)
        self.external_labels = _labels(external_labels)
        if not self.external_labels.issubset(self.labels):
            raise PrivacyBlocked("External categories exceed task access")

    def derive(self, text: str, *sources: Classified) -> Classified:
        return Classified(text, self.labels.union(*(source.labels for source in sources)))

    def check_local(self, *sources: Classified) -> None:
        """A disabled automatic filter never grants access to the unmasked category."""
        categories = self.labels.union(*(source.labels for source in sources))
        if "CREDENTIAL" in categories or not categories.issubset(self.labels):
            raise PrivacyBlocked("Local access to these categories is restricted")

    def check_external(self, *sources: Classified) -> None:
        categories = self.labels.union(*(source.labels for source in sources))
        if "CREDENTIAL" in categories or not categories.issubset(self.external_labels):
            raise PrivacyBlocked("External transfer of these categories is restricted")

    def transfer(self, item: Classified, recipient: FlowPolicy, *, approved: bool) -> Classified:
        if approved is not True:
            raise PrivacyBlocked("The transfer needs approval")
        derived = self.derive(item.text, item)
        if (
            not item.text.strip()
            or _TOKEN.search(item.text)
            or REPLACEMENT in item.text.casefold()
            or "CREDENTIAL" in derived.labels
            or not derived.labels.issubset(self.labels & recipient.labels)
        ):
            raise PrivacyBlocked("This selection cannot be shared with the receiving task")
        return recipient.derive(item.text, derived)
