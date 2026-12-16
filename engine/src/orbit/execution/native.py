"""Reverse RPC adapter. The app owns all AX handles, permissions and event taps."""

from orbit.configuration.run import Run
from orbit.contracts import Action, Element, RawView, Receipt, Strict
from orbit.ipc.control import Session


class OCR(Strict):
    ocr_complete: bool
    ocr: list[Element]


class Native:
    def __init__(self, session: Session, spec: Run, task_id: str):
        self.session, self.target, self.id = session, spec.target, task_id
        self.mode = spec.mode
        self.share = spec.policy.share_image
        self.capabilities = frozenset(
            {"read", "extract", "wait", "highlight", "click", "type", "select", "scroll"}
        )
        if spec.mode in {"dry_run", "companion"}:
            self.capabilities |= frozenset(
                {"open_application", "focus_window", "double_click", "press", "drag"}
            )

    async def observe(self) -> RawView:
        data = await self.session.call_native(
            self.id, self.target, "observe", mode=self.mode, share_image=self.share
        )
        return RawView.model_validate(data)

    async def execute(self, action: Action, generation: int, fingerprint: str) -> Receipt:
        result = await self.session.call_native(
            self.id,
            self.target,
            "execute",
            mode=self.mode,
            action=action.model_dump(exclude_none=True),
            generation=generation,
            fingerprint=fingerprint,
        )
        return Receipt.model_validate(result)

    async def close(self) -> None:
        if self.session.alive:
            await self.session.call_native(self.id, self.target, "close", mode=self.mode)


async def recognize(session: Session, task_id: str, raw: RawView) -> RawView:
    result = OCR.model_validate(
        await session.call_native(
            task_id, raw.target, "ocr", image=raw.image, width=raw.width, height=raw.height
        )
    )
    return raw.model_copy(update={"ocr_complete": result.ocr_complete, "ocr": result.ocr})
