"""Screen-free processing of an instruction or an editable draft on this Mac."""

from __future__ import annotations

from typing import Any

from pydantic import Field

from orbit.contracts import Strict
from orbit.ipc.control import Fault
from orbit.privacy import Policy, PrivacyBlocked, PrivacyFilter
from orbit.privacy.flow import infer
from orbit.privacy.text import normalise


class LocalText(Strict):
    text: str = Field(min_length=1, max_length=4096, repr=False)
    policy: Policy = Field(repr=False)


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
