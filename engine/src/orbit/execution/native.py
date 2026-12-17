"""Reverse RPC adapter. The app owns all AX handles, permissions and event taps."""

from orbit.configuration.run import Run
from orbit.contracts import Action, Element, RawView, Receipt, Strict, TargetLost
from orbit.ipc.control import Session


class OCR(Strict):
    ocr_complete: bool
    ocr: list[Element]


class Native:
    def __init__(self, session: Session, spec: Run, task_id: str):
        self.session, self.target, self.id = session, spec.target, task_id
        self.mode = spec.mode
        self.share = spec.policy.share_image
        if self.target.startswith("display:"):
            self.capabilities = frozenset({"read", "extract", "wait"})
            return
        self.capabilities = frozenset(
            {"read", "extract", "wait", "highlight", "click", "type", "select", "scroll"}
        )
        if spec.mode == "background":
            # Only the reviewed, stopped application. AppKit must not request activation.
            self.capabilities |= frozenset({"open_application"})
        if spec.mode in {"dry_run", "companion"}:
            self.capabilities |= frozenset({"open_application", "focus_window", "press"})
            if spec.allow_visual_input:
                self.capabilities |= frozenset({"double_click", "drag"})

    async def observe(self) -> RawView:
        data = await self.session.call_native(
            self.id, self.target, "observe", mode=self.mode, share_image=self.share
        )
        raw = RawView.model_validate(data)
        if raw.target != self.target:
            raise TargetLost("Observation target changed")
        if self.target.startswith("display:"):
            check_display(raw)
        elif raw.source == "display":
            raise TargetLost("A display cannot substitute for a window.")
        return raw

    async def execute(self, action: Action, generation: int, fingerprint: str) -> Receipt:
        if action.action != "highlight":
            raise TargetLost("A desktop review is required before native input.")
        return await self._perform(action, generation, fingerprint, None)

    async def execute_reviewed(
        self, action: Action, generation: int, fingerprint: str, nonce: str
    ) -> Receipt:
        if not nonce:
            raise TargetLost("Missing native action review.")
        return await self._perform(action, generation, fingerprint, nonce)

    async def _perform(
        self, action: Action, generation: int, fingerprint: str, nonce: str | None
    ) -> Receipt:
        if self.target.startswith("display:") or action.action not in self.capabilities:
            raise TargetLost("This action is unavailable for the selected scope.")
        result = await self.session.call_native(
            self.id,
            self.target,
            "execute",
            mode=self.mode,
            approval_nonce=nonce,
            action=action.model_dump(exclude_none=True),
            generation=generation,
            fingerprint=fingerprint,
        )
        return Receipt.model_validate(result)

    async def close(self) -> None:
        if self.session.alive:
            await self.session.call_native(self.id, self.target, "close", mode=self.mode)


def check_display(raw: RawView) -> None:
    """A display has no durable control identity. Only located OCR rows are eligible."""
    if raw.source != "display" or raw.origin or not raw.ocr_complete:
        raise TargetLost("Display observation needs complete local OCR.")
    recognised = {(line.text, line.bounds) for line in raw.ocr}
    for line in raw.ocr:
        r = line.bounds
        if (
            not r
            or min(r.x, r.y) < 0
            or min(r.width, r.height) <= 0
            or r.x + r.width > raw.width + 0.001
            or r.y + r.height > raw.height + 0.001
        ):
            raise TargetLost("Display OCR geometry is incomplete.")
    for item in raw.elements:
        r = item.bounds
        if not item.id.startswith("volatile_") or (item.text, r) not in recognised:
            raise TargetLost("Display text or geometry could not be revalidated.")


async def recognize(session: Session, task_id: str, raw: RawView) -> RawView:
    result = OCR.model_validate(
        await session.call_native(
            task_id, raw.target, "ocr", image=raw.image, width=raw.width, height=raw.height
        )
    )
    return raw.model_copy(update={"ocr_complete": result.ocr_complete, "ocr": result.ocr})
