"""Task-local progress despite controls being recreated between interactions.

Never retain a label, an input value, a DOM handle or a document. Reconstruct
only references to text which is still visible or part of the current goal.
This informs planning and stops cycles. It never authorizes a dispatch.
"""

from __future__ import annotations

import re
from collections import Counter, deque
from dataclasses import dataclass
from typing import Any

from orbit.contracts import Action
from orbit.observation.buffer import Frame

PREFIX = "Verified actions on this document: "
_WORDS = re.compile(r"\w+")
_EVENTS = {"type", "select", "click", "double_click", "press", "drag"}
_AMBIGUOUS = re.compile(
    r"\b(?:every(?:thing)?|all|any|except|avoid|instead|not|exclude|without|never|than|another|other|don['’]t)\b",
    re.IGNORECASE,
)


def _key(e: dict[str, Any]) -> int:
    return hash((e["role"], " ".join(e["text"].casefold().split())))


def _binding(goal: str, frame: Frame) -> int:
    return hash((goal, frame.generation, frame.view.get("origin"), frame.view.get("source")))


@dataclass(frozen=True, slots=True)
class _Replacement:
    """A reversible-looking pair is not a request to toggle the setting twice.

    A current selection may have no button until the very next render. Derive
    two keys from the user's explicit source and destination, and require the
    same visible status with just that substitution before vetoing a reversal.
    This is never a signal to click, to finish or to grant permission.
    """

    original_option: int
    updated_status: int

    @classmethod
    def observe(
        cls,
        goal: str,
        items: list[dict[str, Any]],
        clicked: dict[str, Any],
        value: tuple[str, ...],
    ) -> _Replacement | None:
        if len(value) != 1 or len(goal) > 256 or not re.fullmatch(r"[\w \t-]+[.!]?", goal):
            return None
        tokens = _WORDS.findall(goal.casefold())
        if (
            tokens.count("from") != 1
            or tokens.count("to") != 1
            or set(tokens)
            & {"and", "then", "back", "also", "again", "both", "if", "unless", "before", "after"}
        ):
            return None
        at, to = tokens.index("from") + 1, tokens.index("to") + 1
        if max(at, to) >= len(tokens):
            return None
        old, new = tokens[at], tokens[to]
        if old == new or tokens.count(old) != 1 or tokens.count(new) != 1 or new != value[0]:
            return None
        label = clicked["text"].casefold().split()
        if label[1] != new:
            return None
        label[1] = old
        prior = _key({"role": clicked["role"], "text": " ".join(label)})
        pattern = re.compile(r"\b" + re.escape(old) + r"\b")
        statuses = []
        for item in items:
            if item["role"] not in {"status", "output"} or len(item["text"]) > 128:
                continue
            result, count = pattern.subn(new, item["text"].casefold())
            if count == 1 and _WORDS.findall(result).count(new) == 1:
                statuses.append(_key({"role": item["role"], "text": result}))
        if len(statuses) != 1 or any(_key(item) == statuses[0] for item in items):
            return None
        return cls(prior, statuses[0])


@dataclass(frozen=True, slots=True)
class _Choices:
    """A repeated control family, bound by role, shared prefix and suffix.

    Only remember a set after a verified click on an exact user-named
    value. A disappearing option is common when an item moves between lists.
    Neither the former controls nor the user's words survive in this record.
    """

    prefix: int
    suffix: tuple[int, ...]
    named: frozenset[int]
    others: frozenset[int]
    replacement: _Replacement | None

    @staticmethod
    def parts(item: dict[str, Any]) -> tuple[int, tuple[str, ...]] | None:
        if item["role"] not in {"button", "radio", "checkbox", "AXButton"}:
            return None
        words = item["text"].casefold().split()
        if not 2 <= len(words) <= 10 or not all(w.isalnum() for w in words):
            return None
        return hash((item["role"], words[0])), tuple(words[1:])

    @staticmethod
    def requested(
        goal: str, group: list[tuple[tuple[str, ...], int]], trim: int
    ) -> frozenset[int] | None:
        # Match entire phrases, excluding only the shared suffix. A number
        # such as 3 cannot match 33. Ambiguity disables the veto.
        found = set()
        for phrase in re.split(r"[.!?;\n]", goal.casefold()):
            request = " " + " ".join(_WORDS.findall(phrase)) + " "
            for words, key in group:
                if " " + " ".join(words[: len(words) - trim]) + " " in request:
                    if _AMBIGUOUS.search(phrase):
                        return None
                    found.add(key)
        return frozenset(found)

    @classmethod
    def detect(
        cls, goal: str, items: list[dict[str, Any]], clicked: dict[str, Any]
    ) -> _Choices | None:
        selected = cls.parts(clicked)
        if not selected:
            return None
        prefix, sample = selected
        group = [
            (part[1], _key(item))
            for item in items
            if (part := cls.parts(item)) and part[0] == prefix
        ]
        if not 2 <= len(group) <= 64 or len(set(group)) != len(group):
            return None
        trim = 0
        while all(
            len(words) > trim + 1 and words[-1 - trim] == sample[-1 - trim] for words, _ in group
        ):
            trim += 1
        named = cls.requested(goal, group, trim)
        if not named or _key(clicked) not in named:
            return None
        return cls(
            prefix,
            tuple(map(hash, sample[len(sample) - trim :])),
            named,
            frozenset(key for _, key in group) - named,
            _Replacement.observe(goal, items, clicked, sample[: len(sample) - trim]),
        )

    def reversal(self, items: list[dict[str, Any]]) -> int | None:
        change = self.replacement
        if not change:
            return None
        keys = [_key(item) for item in items]
        if keys.count(change.updated_status) == keys.count(
            change.original_option
        ) == 1 and self.others.intersection(keys):
            return keys.index(change.original_option) + 1
        return None

    def exclude(self, goal: str, items: list[dict[str, Any]]) -> set[int]:
        members = {
            i: (part[1], _key(item))
            for i, item in enumerate(items, 1)
            if (part := self.parts(item))
            and part[0] == self.prefix
            and len(part[1]) > len(self.suffix)
            and tuple(map(hash, part[1][len(part[1]) - len(self.suffix) :])) == self.suffix
        }
        keys = {key for _, key in members.values()}
        # Do not project a family onto a new screen with a similar verb.
        if not (keys & self.others) or len(keys) != len(members) or len(members) > 64:
            return set()
        # A verified change can reveal another choice named by the user.
        # Recheck the current labels before omitting anything. Neither an
        # index nor an old DOM handle establishes what a control now means.
        named = self.requested(goal, list(members.values()), len(self.suffix))
        if named is None:
            return set()
        return {i for i, (_, key) in members.items() if key not in self.named and key not in named}


@dataclass(frozen=True, slots=True)
class _FieldMatch:
    """Link a verified choice to an earlier labelled value, without storing it.

    A later page can replace both the choices and the label with a single
    receipt. Only point to a value that is still visible in that receipt.
    This is string equality, never an endorsement of a page's instructions.
    """

    size: int
    digest: int

    @classmethod
    def observe(
        cls, goal: str, items: list[dict[str, Any]], clicked: dict[str, Any]
    ) -> _FieldMatch | None:
        part = _Choices.parts(clicked)
        if not part:
            return None
        prefix, words = part
        if len(words) > 6 or not any(w.isalpha() and len(w) >= 3 for w in words):
            return None
        family = [p[1] for e in items if (p := _Choices.parts(e)) and p[0] == prefix]
        if not 2 <= len(family) <= 32 or len(set(family)) != len(family):
            return None
        relevant = {w for w in _WORDS.findall(goal.casefold()) if len(w) >= 4}
        fields = []
        for element in items:
            if element["role"] not in {"text", "label", "status", "output", "paragraph"}:
                continue
            text = element["text"]
            if len(text) > 200 or text.count(":") != 1:
                continue
            label, value = text.casefold().split(":")
            if tuple(value.split()) in family:
                fields.append((label, tuple(value.split())))
        if len(fields) != 1 or fields[0][1] != words:
            return None
        if not relevant.intersection(_WORDS.findall(fields[0][0])):
            return None
        return cls(len(words), hash(words))

    def position(self, items: list[dict[str, Any]]) -> int | None:
        found = []
        for index, item in enumerate(items, 1):
            if item["role"] not in {"status", "output"} or len(item["text"]) > 200:
                continue
            words = tuple(_WORDS.findall(item["text"].casefold()))
            for offset in range(len(words) - self.size + 1):
                if hash(words[offset : offset + self.size]) == self.digest:
                    found.append(index)
        return found[0] if len(found) == 1 else None


@dataclass(frozen=True, slots=True)
class _Change:
    verb: str
    identity: int
    label: int
    spans: tuple[tuple[int, int], ...]
    before: int
    choices: _Choices | None
    field: _FieldMatch | None


class Progress:
    """At most eight compact receipts. Python hashes are process-keyed."""

    def __init__(self) -> None:
        self._entries: deque[_Change] = deque(maxlen=8)
        self._binding: int | None = None
        self._last: _Change | None = None

    def clear(self) -> None:
        self._entries.clear()
        self._binding = None
        self._last = None

    @staticmethod
    def _mark(goal: str, frame: Frame, action: Action) -> _Change | None:
        if action.action not in _EVENTS or not action.target or not action.target.id:
            return None
        items = frame.view["elements"]
        item = next((e for e in items if e["id"] == action.target.id), None)
        if not item or not item["text"]:
            return None
        key = _key(item)
        keys = tuple(map(_key, items))
        if keys.count(key) != 1:
            return None
        # Only use literal spans of the user's filtered goal. Keep the number
        # and size of spans bounded, including for pathological long labels.
        vocabulary = {w.casefold() for w in _WORDS.findall(item["text"][:256])}
        spans = tuple(
            m.span()
            for m in _WORDS.finditer(goal)
            if (2 < len(m[0]) <= 32 or m[0].isdecimal()) and m[0].casefold() in vocabulary
        )[:5]
        return _Change(
            action.action,
            hash((action.action, key, action.value)),
            key,
            spans,
            hash(keys),
            _Choices.detect(goal, items, item) if action.action == "click" else None,
            _FieldMatch.observe(goal, items, item) if action.action == "click" else None,
        )

    def record(self, goal: str, frame: Frame, action: Action) -> None:
        binding = _binding(goal, frame)
        if self._binding != binding:
            self.clear()
            self._binding = binding
        self._last = self._mark(goal, frame, action)
        if self._last:
            self._entries.append(self._last)

    def repeats(self, goal: str, frame: Frame, action: Action) -> bool:
        """The same unique control, verb and value may have acquired a new handle.

        This is a veto only. Never use a match here to redirect an action or
        transfer approval to a new handle.
        """
        if self._binding != _binding(goal, frame) or not self._last:
            return False
        candidate = self._mark(goal, frame, action)
        return candidate is not None and candidate.identity == self._last.identity

    def cyclic(self, goal: str, frame: Frame, action: Action) -> bool:
        """Stop a repeated transition after returning to an earlier semantic view.

        An ordinary repeated press on an evolving panel can be legitimate.
        Neither a changing target handle nor a transient render nonce is progress.
        """
        if self._binding != _binding(goal, frame) or len(self._entries) < 2:
            return False
        candidate = self._mark(goal, frame, action)
        return bool(candidate and candidate in list(self._entries)[:-1])

    def describe(
        self, goal: str, frame: Frame, *, advanced_button: str | None = None
    ) -> str | None:
        if not self._entries or self._binding != _binding(goal, frame):
            return None
        keys = [_key(e) for e in frame.view["elements"]]
        counts = Counter(keys)
        parts = []
        for entry in self._entries:
            item = entry.verb
            if counts[entry.label] == 1:
                index = keys.index(entry.label)
                if (
                    entry.verb == "click"
                    and advanced_button
                    and frame.view["elements"][index]["id"] == advanced_button
                ):
                    # A repeat on a new page is a new decision. Exposing the
                    # old row number suppresses this choice in the local model.
                    item += " (page advanced)"
                else:
                    item += f" #{index + 1}"
            if entry.spans:
                item += " (" + " ".join(goal[i:j] for i, j in entry.spans) + ")"
            if entry.field and (number := entry.field.position(frame.view["elements"])):
                item += f" (choice matched earlier field value, now visible in status #{number})"
            parts.append(item)
        return (PREFIX + " → ".join(parts))[:500]

    def other_choices(self, goal: str, frame: Frame) -> list[int]:
        """Only exclude unrelated siblings, never select or confirm one."""
        if self._binding != _binding(goal, frame) or not self._last or not self._last.choices:
            return []
        items = frame.view["elements"]
        excluded = self._last.choices.exclude(goal, items)
        if previous := self._last.choices.reversal(items):
            excluded.add(previous)
        return sorted(excluded)

    def reverses(self, goal: str, frame: Frame, action: Action) -> bool:
        if (
            action.action != "click"
            or not action.target
            or self._binding != _binding(goal, frame)
            or not self._last
            or not self._last.choices
        ):
            return False
        items = frame.view["elements"]
        index = self._last.choices.reversal(items)
        return bool(index and items[index - 1]["id"] == action.target.id)
