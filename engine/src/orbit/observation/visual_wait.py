"""A short, task-local wait. Similarity can wake a planner, never authorize a write."""

from __future__ import annotations

import base64
import io
from time import monotonic
from typing import TYPE_CHECKING

from PIL import Image, ImageChops

from orbit.execution.permission import Denied
from orbit.execution.provenance import ProposedBy
from orbit.observation.buffer import Frame
from orbit.privacy import PrivacyBlocked, SanitizedObservation

if TYPE_CHECKING:
    from orbit.agent.task import Task


# Leave room for the last capture. The deadline includes scheduling and OCR.
DELAYS = (0.20, 0.32, 0.50, 0.75, 1.0, 1.3, 1.5, 1.7, 1.9)
WINDOW = 10.0


def _thumbnail(encoded: str) -> Image.Image:
    # Only the already masked, opaque PNG produced by PrivacyFilter is eligible.
    try:
        with Image.open(
            io.BytesIO(base64.b64decode(encoded, validate=True)), formats=["PNG"]
        ) as im:
            if im.mode != "RGB" or im.width > 1600 or im.height > 1200:
                raise PrivacyBlocked("Unexpected preview format")
            im.thumbnail((256, 192), Image.Resampling.BOX)
            return im.copy()
    except (OSError, ValueError, Image.DecompressionBombError) as exc:
        raise PrivacyBlocked("Unreadable preview") from exc


def changed(before: Frame, after: Frame) -> bool:
    """Ignore masked changes, renderer handles, isolated pixels and small color noise."""
    old, new = before.view, after.view
    if [(e["role"], e["text"]) for e in old["elements"]] != [
        (e["role"], e["text"]) for e in new["elements"]
    ]:
        return True
    if old["image"] == new["image"]:
        return False
    with _thumbnail(old["image"]) as prior, _thumbnail(new["image"]) as latest:
        if prior.size != latest.size:
            return True
        # RGB maximum also catches changes between colors of equal luminance.
        r, g, b = ImageChops.difference(prior, latest).split()
        bins = ImageChops.lighter(ImageChops.lighter(r, g), b).histogram()
        return sum(bins[20:]) >= max(8, prior.width * prior.height // 2048)


def _owners(t: Task) -> tuple[object, ...]:
    return (t.backend, t.planner, t.decider, t.spec, t.grant, t.flow, t.filter.scope_token)


class VisualWait:
    """Retain one filtered baseline and the identities that authorized it, never raw pixels."""

    def __init__(
        self,
        task: Task,
        frame: Frame,
        action_id: str,
        proposed_by: ProposedBy = ProposedBy.OTHER,
        reviewed: bool = False,
    ):
        self.started = monotonic()
        self.deadline = min(self.started + WINDOW, task.grant.expires)
        self.action_id = action_id
        self.proposed_by = proposed_by
        self.reviewed = reviewed
        self.baseline = frame
        self.samples = 0
        self.resource = task.resource
        self._owners = _owners(task)
        self._goal = task.goal
        self.check(task, frame)

    def check(self, task: Task, frame: Frame | None = None) -> None:
        task.grant.check()
        if (
            task.uncertain
            or task.in_flight
            or task.closed
            or task.goal != self._goal
            or task.resource != self.resource
            or not task.spec.policy.share_image
            or not all(a is b for a, b in zip(self._owners, _owners(task), strict=True))
        ):
            raise Denied("The wait was interrupted. Review the assigned task.")
        if frame is not None:
            view = frame.view
            if (
                not isinstance(view, SanitizedObservation)
                or not view.get("image")
                or "wait" not in view["available_actions"]
            ):
                raise PrivacyBlocked("The filtered image is unavailable.")
            view.assert_current()
            if (
                frame.generation != self.baseline.generation
                or frame.version != self.baseline.version
                or view["source"] != self.baseline.view["source"]
                or view["origin"] != self.baseline.view["origin"]
            ):
                raise Denied("The assigned view changed while waiting. Review before resuming.")

    def delay(self) -> float:
        if self.samples >= len(DELAYS):
            return 0
        return max(0.0, min(DELAYS[self.samples], self.deadline - monotonic()))
