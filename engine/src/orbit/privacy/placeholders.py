"""Single-use, memory-only placeholders for one approved field on one task."""

from __future__ import annotations

import asyncio
import secrets
import string
from collections.abc import Callable
from dataclasses import dataclass
from time import monotonic
from typing import Literal, get_args

from pydantic import SecretStr

from orbit.contracts import Action

from .flow import _TOKEN, infer
from .pipeline import PrivacyFilter
from .policy import PrivacyBlocked
from .text import normalise

PlaceholderKind = Literal["EMAIL", "PERSON", "PHONE", "ADDRESS", "VALUE"]


@dataclass(frozen=True, slots=True, repr=False)
class _Grant:
    value: SecretStr
    target: str
    origin: str
    element_id: str
    expires: float


class PlaceholderVault:
    """The UI controls issuance, and the runtime revalidates identity before resolve."""

    def __init__(
        self, task_id: str, privacy_filter: PrivacyFilter, *, clock: Callable[[], float] = monotonic
    ) -> None:
        self._task_id = task_id
        self._filter = privacy_filter
        self._clock = clock
        self._grants: dict[str, _Grant] = {}
        self._timers: dict[str, asyncio.TimerHandle] = {}

    @staticmethod
    def contains(text: str) -> bool:
        return bool(_TOKEN.search(normalise(text)))

    def _discard(self, token: str) -> None:
        self._grants.pop(token, None)
        self._filter.forget_token(token)
        handle = self._timers.pop(token, None)
        if handle:
            handle.cancel()

    def _expire(self) -> None:
        now = self._clock()
        for key in [k for k, v in self._grants.items() if v.expires <= now]:
            self._discard(key)

    def issue(
        self,
        value: str,
        *,
        kind: PlaceholderKind = "VALUE",
        target: str,
        origin: str,
        element_id: str,
        ttl_seconds: int = 300,
    ) -> str:
        self._expire()
        if (
            kind not in get_args(PlaceholderKind)
            or type(ttl_seconds) is not int
            or not 0 < ttl_seconds <= 3600
            or len(self._grants) >= 32
            or not value.strip()
            or len(value) > 4096
            or not target
            or not element_id
            or any(c in value for c in "\n\r\t")
            or normalise(value) != value
            or self.contains(value)
            or "CREDENTIAL" in infer(value)
            or not any(c.isalnum() for c in value)
        ):
            raise PrivacyBlocked("This value is ineligible for a placeholder")
        nonce = "".join(secrets.choice(string.ascii_uppercase) for _ in range(20))
        token = f"<{kind}_{nonce}>"
        self._filter.protect_value(value, token)
        self._grants[token] = _Grant(
            SecretStr(value), target, origin, element_id, self._clock() + ttl_seconds
        )
        try:
            loop = asyncio.get_running_loop()
        except RuntimeError:
            # Synchronous library callers still validate the monotonic deadline
            # every time they interact with the vault.
            return token
        self._timers[token] = loop.call_later(ttl_seconds, self._discard, token)
        return token

    def resolve(
        self, action: Action, *, task_id: str, target: str, origin: str, confirmed: bool
    ) -> str:
        self._expire()
        token = action.value or ""
        grant = self._grants.get(token)
        if (
            not grant
            or confirmed is not True
            or task_id != self._task_id
            or grant.target != target
            or grant.origin != origin
            or action.action != "type"
            or action.target is None
            or action.target.type != "element"
            or action.target.id != grant.element_id
        ):
            raise PrivacyBlocked("Placeholder is expired, unapproved or bound to another field")
        self._discard(token)
        return grant.value.get_secret_value()

    def clear(self) -> None:
        for token in list(self._grants):
            self._discard(token)
