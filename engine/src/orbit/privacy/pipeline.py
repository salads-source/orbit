"""One filter per task. Validate every frame locally, before model access."""

from __future__ import annotations

import hashlib
import json
import re
import threading
from collections.abc import Iterable
from typing import Any, get_args
from urllib.parse import unquote, urlsplit

from orbit.contracts import ControlState, RawView, Verb
from orbit.observation.layout import table_positions

from .calendar import printed_days
from .flow import _TOKEN, FlowPolicy, Label, infer
from .image import render, valid_region
from .masking import correlate, safe_identity, safe_role
from .policy import Policy, PrivacyBlocked, origin_of
from .text import REPLACEMENT, TextFilter, normalise


def _packed(data: object) -> bytes:
    return json.dumps(data, separators=(",", ":"), ensure_ascii=False, allow_nan=False).encode()


class SanitizedObservation(dict[str, Any]):
    """A JSON-compatible preview tied to its task and most recent privacy pass.

    Integrity checks prevent accidental mutation or reuse of an earlier
    preview as model input. In-process Python code remains a trusted boundary.
    """

    def __init__(self, payload: dict[str, Any], owner: PrivacyFilter) -> None:
        super().__init__(payload)
        self._owner = owner
        self._revision = owner.revision
        self._digest = hashlib.sha256(_packed(payload)).digest()

    def __deepcopy__(self, memo: dict[int, Any]) -> dict[str, Any]:
        return dict(json.loads(_packed(self)))

    def assert_current(self) -> None:
        """Fast recheck immediately before transport, including after an async preflight."""
        if self._owner.revision != self._revision:
            raise PrivacyBlocked("Stale privacy preview")

    def outbound(self, goal: str, history: list[str]) -> tuple[str, dict[str, Any], list[str]]:
        with self._owner.lock:
            self.assert_current()
            snapshot = json.loads(_packed(self))
            verbs = snapshot.pop("available_actions", None)
            if hashlib.sha256(_packed(snapshot)).digest() != self._digest:
                raise PrivacyBlocked("The preview changed after filtering")
            if verbs is not None:
                if (
                    not isinstance(verbs, list)
                    or len(verbs) > len(get_args(Verb))
                    or any(v not in get_args(Verb) for v in verbs)
                ):
                    raise PrivacyBlocked("Invalid action capabilities")
                snapshot["available_actions"] = verbs
            return (
                self._owner.redact(goal),
                snapshot,
                [self._owner.redact(line)[:512] for line in history[-16:]],
            )


class PrivacyFilter:
    def __init__(self, policy: Policy, *, allowed_labels: Iterable[Label] | None = None) -> None:
        self._policy = policy.model_copy(deep=True)
        self.allowed_labels = (
            FlowPolicy(allowed_labels).labels if allowed_labels is not None else None
        )
        self._text = TextFilter(self._policy)
        self._binding: tuple[str, str, str] | None = None
        self._hidden_roles: dict[str, str] = {}
        self._tokens: set[str] = set()
        self._token_lock = threading.Lock()
        self.lock = threading.RLock()
        # Separate consent boundaries from frame revisions. A new frame
        # invalidates an action every time, even if the policy is unchanged.
        self.scope_token = object()
        self.revision = 0
        self.metrics: dict[str, int | float] = {
            "privacy_redactions": 0,
            "privacy_blocked": 0,
            "images_withheld": 0,
        }

    def reconfigure(self, policy: Policy) -> PrivacyFilter:
        with self.lock:
            self.scope_token = object()
            self.revision += 1
            updated = PrivacyFilter(policy, allowed_labels=self.allowed_labels)
            previous = self._policy
            keep = (
                set(previous.hidden_ids).issubset(policy.hidden_ids)
                and set(previous.masks).issubset(policy.masks)
                and set(previous.categories).issubset(policy.categories)
                and set(previous.patterns).issubset(policy.patterns)
            )
            updated._text.retain_values_from(self._text, retain_masks=keep)
            updated._binding = self._binding
            updated._hidden_roles = {
                identifier: role
                for identifier, role in self._hidden_roles.items()
                if identifier in policy.hidden_ids
            }
            updated.metrics = self.metrics.copy()
            return updated

    def protect_value(self, value: str, token: str) -> None:
        with self.lock:
            self.scope_token = object()
            self.revision += 1
            self._text.protect_value(value)
            with self._token_lock:
                self._tokens.add(token)

    def forget_token(self, token: str) -> None:
        # Expiry can run on the asyncio loop while a frame is being scanned.
        # Retire the handle immediately without waiting for the frame lock.
        with self._token_lock:
            self._tokens.discard(token)

    def redact(self, text: str) -> str:
        with self.lock:
            with self._token_lock:
                tokens = self._tokens.copy()
            if tokens and "<" in text:
                # Preserve precisely the authorisations the user issued. A
                # guessed token is never accepted as a new grant.
                pieces: list[str] = []
                start = 0
                for match in _TOKEN.finditer(text):
                    if match[0] in tokens:
                        pieces.extend((self._text.redact(text[start : match.start()]), match[0]))
                        start = match.end()
                pieces.append(self._text.redact(text[start:]))
                result = "".join(pieces)
            else:
                result = self._text.redact(text)
            if text != result:
                self.metrics["privacy_redactions"] += 1
            return result

    def permits_value(self, verb: str, value: str) -> bool:
        """Verify content only. Origin and destination grants are separate checks."""
        if "[redacted]" in value.casefold():
            return False
        if verb == "navigate":
            if not origin_of(value) or any(c in value for c in "?#\\"):
                return False
            try:
                decoded = unquote(urlsplit(value).path, errors="strict")
            except (ValueError, UnicodeError):
                return False
            return "%" not in decoded and self.redact(decoded) == decoded
        return self.redact(value) == value

    def sanitize(
        self, raw: RawView, observation_id: str, *, allow_points: bool = False
    ) -> SanitizedObservation:
        with self.lock:
            # Even a failed observation invalidates a previous plan.
            self.revision += 1
            try:
                return self._filter(raw, observation_id, allow_points=allow_points)
            except PrivacyBlocked:
                self.metrics["privacy_blocked"] += 1
                raise

    def _filter(
        self, raw: RawView, observation_id: str, *, allow_points: bool
    ) -> SanitizedObservation:
        policy = self._policy
        policy.check_scope(raw)
        if not re.fullmatch(r"[\w.:-]{1,512}", observation_id):
            raise PrivacyBlocked("Invalid observation identifier")
        origin = origin_of(raw.origin)
        binding = (raw.source, raw.target, origin)
        if self._binding is None:
            self._binding = binding
        elif self._binding != binding:
            raise PrivacyBlocked("Observation binding changed")
        if not re.fullmatch(r"[a-zA-Z0-9 _.-]{1,64}", raw.source):
            raise PrivacyBlocked("Invalid observation source")

        index = {e.id: e for e in raw.elements}
        private = policy.regions(raw)
        for identifier in policy.hidden_ids:
            if identifier.startswith("volatile_") or raw.source == "display":
                raise PrivacyBlocked("Use a region mask for transient display text")
            item = index.get(identifier)
            if not item or not item.bounds or not valid_region(item.bounds):
                raise PrivacyBlocked("A hidden element could not be located")
            if self._hidden_roles.setdefault(identifier, item.role) != item.role:
                raise PrivacyBlocked("A hidden element changed identity")
            private.append(item.bounds)

        original = raw
        raw, dates = printed_days(original, policy, origin, self._text)
        masked = correlate(
            raw, private, self._text, allowed_labels=self.allowed_labels, policy=policy
        )
        # An alias or overlap can be discovered later in the same frame.
        # Recheck the original spelling before exposing a projected date.
        if dates and (
            dates & masked.hidden
            or any(self._text.remembered_spans(original.elements[i].text) for i in dates)
        ):
            raw = original
            masked = correlate(
                raw, private, self._text, allowed_labels=self.allowed_labels, policy=policy
            )
        self.metrics["privacy_redactions"] += len(masked.hidden)
        visible: list[dict[str, Any]] = []
        used = 0
        for i, item in enumerate(raw.elements):
            if i in masked.hidden or not safe_identity(item.id, self._text):
                continue
            element: dict[str, Any] = {
                "id": item.id,
                "role": safe_role(item.role),
                "text": normalise(item.text)[:2048],
            }
            if item.bounds:
                element["bounds"] = item.bounds.model_dump()
            # Only the window's surviving, recognised AX controls can carry
            # state. Never infer flags from labels, OCR or web-supplied data.
            if (
                raw.target.startswith("native:")
                and raw.source in {"native", "accessibility"}
                and not item.sensitive
                and element["role"].startswith("AX")
                and element["role"] not in {"AXWindow", "AXApplication", "AXStaticText"}
            ):
                for key in ControlState.model_fields:
                    flag = getattr(item, key)
                    if type(flag) is bool:
                        element[key] = flag
            used += len(_packed(element))
            if used > 48000:
                break
            visible.append(element)
        if origin:
            host = urlsplit(origin).hostname or ""
            authority = origin.split("://", 1)[1]
            # Compare hidden aliases on labels before the final DNS suffix. Otherwise an
            # unrelated masked email ending in ".com" would suppress every .com destination.
            site = host.rsplit(".", 1)[0]
            if host not in {"127.0.0.1", "::1"} and (
                self._text.redact(authority, remembered=False) != authority
                or self._text.redact(site) != site
            ):
                origin = ""
        categories = ["ui_text"] if visible else []
        data: dict[str, Any] = {
            "observation_id": observation_id,
            "source": self._text.redact(raw.source),
            "origin": origin,
            "generation": raw.generation,
            "width": raw.width,
            "height": raw.height,
            "scale": raw.scale,
            "elements": visible,
            "masked_regions": [r.model_dump() for r in masked.regions],
            "shared_categories": categories,
            "policy_version": 1,
        }
        if raw.source in {"chrome", "playwright", "browser"} and len(visible) == len(raw.elements):
            if table := table_positions(visible, redacted=REPLACEMENT):
                data["visible_table_positions"] = table
        rendered = render(raw, masked.regions) if policy.share_image and masked.image_safe else None
        labels: set[Label] = {"PUBLIC"}
        # A display can expose the same row as both a semantic element and a Vision
        # line. Classify only material present in this preview, even in text-only mode.
        seen = {element["text"] for element in visible}
        for value in seen:
            labels.update(infer(value))
        if rendered:
            for i, line in enumerate(raw.ocr, start=len(raw.elements)):
                if i not in masked.hidden and line.text not in seen:
                    labels.update(infer(line.text))
            data["image"], data["scale"] = rendered
            categories.append("screen_image")
            # Seeing an image and being allowed to point into it are separate
            # grants. Seal this with the image so prompt text cannot opt in.
            if (
                allow_points
                and raw.target.startswith("native:")
                and data["source"] in {"native", "accessibility"}
                and data["source"] == raw.source
            ):
                data["allow_points"] = True
        elif policy.share_image:
            self.metrics["images_withheld"] += 1
        data["labels"] = sorted(labels)
        return SanitizedObservation(data, self)
