"""One filter per task. Validate every frame locally, before model access."""

from __future__ import annotations

import hashlib
import json
import re
import threading
from typing import Any, get_args
from urllib.parse import unquote, urlsplit

from orbit.contracts import Element, RawView, Verb

from .image import intersects, render, valid_region
from .policy import Policy, PrivacyBlocked, origin_of
from .text import TextFilter, normalise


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

    def outbound(self, goal: str, history: list[str]) -> tuple[str, dict[str, Any], list[str]]:
        with self._owner.lock:
            if self._owner.revision != self._revision:
                raise PrivacyBlocked("Stale privacy preview")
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
    def __init__(self, policy: Policy) -> None:
        self._policy = policy.model_copy(deep=True)
        self._text = TextFilter(self._policy)
        self._binding: tuple[str, str, str] | None = None
        self._hidden_roles: dict[str, str] = {}
        self.lock = threading.RLock()
        self.revision = 0
        self.metrics: dict[str, int | float] = {
            "privacy_redactions": 0,
            "privacy_blocked": 0,
            "images_withheld": 0,
        }

    def redact(self, text: str) -> str:
        with self.lock:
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

    def sanitize(self, raw: RawView, observation_id: str) -> SanitizedObservation:
        with self.lock:
            # Even a failed observation invalidates a previous plan.
            self.revision += 1
            try:
                return self._filter(raw, observation_id)
            except PrivacyBlocked:
                self.metrics["privacy_blocked"] += 1
                raise

    def _filter(self, raw: RawView, observation_id: str) -> SanitizedObservation:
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
        private = list(policy.masks)
        for identifier in policy.hidden_ids:
            item = index.get(identifier)
            if not item or not item.bounds or not valid_region(item.bounds):
                raise PrivacyBlocked("A hidden element could not be located")
            if self._hidden_roles.setdefault(identifier, item.role) != item.role:
                raise PrivacyBlocked("A hidden element changed identity")
            private.append(item.bounds)

        combined = [*raw.elements, *raw.ocr]
        if sum(len(e.text) for e in combined) > 2_000_000:
            raise PrivacyBlocked("Too much text for one observation")
        # Unknown geometry must never bypass a manual mask. If an automatic
        # sensitive field has no geometry then sharing pixels is unsafe too.
        allow_image = policy.share_image and raw.ocr_complete and bool(raw.image)
        protected = [
            item
            for item in combined
            if item.sensitive or "password" in item.role.lower() or "secure" in item.role.lower()
        ]
        for item in protected:
            if item.bounds and valid_region(item.bounds):
                private.append(item.bounds)
            else:
                allow_image = False
        regions = list(private)

        def restricted(item: Element) -> bool:
            if item.sensitive or "password" in item.role.lower() or "secure" in item.role.lower():
                return True
            if not private:
                return False
            if not item.bounds or not valid_region(item.bounds):
                return True
            return any(intersects(item.bounds, mask) for mask in private)

        self._text.protect(e.text for e in combined if restricted(e))
        visible: list[dict[str, Any]] = []
        used = 0
        for i, item in enumerate(combined):
            is_ocr = i >= len(raw.elements)
            if restricted(item):
                self.metrics["privacy_redactions"] += 1
                if is_ocr and item.bounds and valid_region(item.bounds):
                    regions.append(item.bounds)
                continue
            text = self.redact(item.text)
            if text != normalise(item.text):
                if item.bounds and valid_region(item.bounds):
                    regions.append(item.bounds)
                else:
                    allow_image = False
            # OCR assists image redaction. Never forward a raw OCR dump or use
            # OCR text to expand what was available through the selected UI.
            if is_ocr or used > 48000:
                continue
            if (
                self.redact(item.role) != item.role
                or self.redact(item.id) != item.id
                or not re.fullmatch(r"[\w.:-]{1,512}", item.id)
            ):
                continue
            element: dict[str, Any] = {"id": item.id, "role": item.role, "text": text[:2048]}
            if item.bounds:
                element["bounds"] = item.bounds.model_dump()
            used += len(_packed(element))
            if used <= 48000:
                visible.append(element)
        if len(regions) > 256:
            raise PrivacyBlocked("Too many regions to verify safely")
        if (
            origin
            and urlsplit(origin).hostname not in {"127.0.0.1", "::1"}
            and self.redact(origin.split("://", 1)[1]) != origin.split("://", 1)[1]
        ):
            origin = ""
        categories = ["ui_text"] if visible else []
        data: dict[str, Any] = {
            "observation_id": observation_id,
            "source": self.redact(raw.source),
            "origin": origin,
            "generation": raw.generation,
            "width": raw.width,
            "height": raw.height,
            "scale": raw.scale,
            "elements": visible,
            "masked_regions": [r.model_dump() for r in regions],
            "shared_categories": categories,
            "policy_version": 1,
        }
        rendered = render(raw, regions) if allow_image else None
        if rendered:
            data["image"], data["scale"] = rendered
            categories.append("screen_image")
        elif policy.share_image:
            self.metrics["images_withheld"] += 1
        return SanitizedObservation(data, self)
