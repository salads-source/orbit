"""One local viewer, no task history, provider, or tool dispatch."""

from __future__ import annotations

import asyncio
import re
from uuid import uuid4

from pydantic import Field

from orbit.browser.wire import UUID
from orbit.contracts import RawView, Strict
from orbit.ipc.control import Fault, Packet
from orbit.privacy import Label, Policy, PrivacyBlocked, PrivacyFilter


class WindowSample(Strict):
    session_id: UUID
    raw: RawView = Field(repr=False)
    policy: Policy = Field(repr=False)
    labels: list[Label] = Field(min_length=1, max_length=5)


class EndWindow(Strict):
    session_id: UUID


class WindowViewer:
    """Retain only a filter for the current window. Never queue a backlog of raw frames."""

    def __init__(self) -> None:
        self._binding: tuple[str, str, Policy, tuple[Label, ...]] | None = None
        self._privacy: PrivacyFilter | None = None
        self._pending = False
        self._expiry: asyncio.TimerHandle | None = None

    def clear(self, session_id: str | None = None) -> None:
        if session_id and self._binding and session_id != self._binding[0]:
            return
        if self._expiry:
            self._expiry.cancel()
            self._expiry = None
        self._binding = self._privacy = None

    async def preview(self, sample: WindowSample) -> Packet:
        raw, policy = sample.raw, sample.policy
        if (
            raw.source != "accessibility"
            or raw.origin
            or not re.fullmatch("native:[A-Za-z0-9._-]+", raw.target)
            or policy.allowed_targets != [raw.target]
            or raw.target in policy.excluded_targets
            or policy.allowed_origins
            or (raw.image is not None and not policy.share_image)
        ):
            raise Fault("Window is outside the local preview grant.")
        if self._pending:
            raise Fault("A window sample is already in progress.")
        binding = (sample.session_id, raw.target, policy, tuple(sample.labels))
        if self._binding and self._binding[0] == sample.session_id and self._binding != binding:
            raise Fault("Reopen the preview for this window or privacy policy.")
        self._pending = True
        try:
            if self._binding != binding:
                self.clear()
                self._privacy = PrivacyFilter(policy, allowed_labels=sample.labels)
                self._binding = binding
            privacy = self._privacy
            assert privacy
            if self._expiry:
                self._expiry.cancel()
            self._expiry = asyncio.get_running_loop().call_later(30, self.clear)
            filtered = await asyncio.to_thread(privacy.sanitize, raw, uuid4().hex)
            if self._privacy is not privacy:
                raise Fault("The window preview has ended.")
            return dict(filtered)
        except (ValueError, PrivacyBlocked):
            raise Fault("Window hidden because its privacy checks failed.") from None
        finally:
            self._pending = False
