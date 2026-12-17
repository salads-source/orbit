"""Decide locally whether a filtered native view contains anything to plan against."""

import asyncio
import base64
import io

from PIL import Image

from orbit.execution.verification import readable
from orbit.observation.buffer import Frame

# A visible AX control may have only an icon, or an empty editable value.
# A blank container, window or static text label is not a control.
_CLICKABLE = frozenset(
    """AXButton AXCheckBox AXColorWell AXComboBox AXDisclosureTriangle AXImage AXIncrementor
    AXLink AXMenuBarItem AXMenuButton AXMenuItem AXPopUpButton AXRadioButton AXSlider
    AXSortButton button checkbox combobox image img link menuitem option radio slider
    switch tab""".split()
)
_EDITABLE = frozenset(
    {
        "AXComboBox",
        "AXTextField",
        "AXTextArea",
        "input",
        "textbox",
        "textarea",
        "searchbox",
        "combobox",
    }
)


def _masked_image_visible(encoded: str) -> bool:
    # Only the already sanitised, bounded RGB preview is examined. Multiple
    # masks can cover the entire window even when no single rectangle does.
    with Image.open(io.BytesIO(base64.b64decode(encoded, validate=True)), formats=["PNG"]) as im:
        return im.getbbox() is not None


async def native_evidence(frame: Frame) -> bool:
    view = frame.view
    verbs = set(view["available_actions"])
    if readable(frame):
        return True
    roles = {row["role"] for row in view["elements"]}
    if (
        (verbs & {"click", "double_click", "highlight"} and roles & _CLICKABLE)
        or ("type" in verbs and roles & _EDITABLE)
        or ("scroll" in verbs and roles & {"AXScrollArea", "AXScrollBar", "scrollbar"})
    ):
        return True
    if not (image := view.get("image")):
        return False
    return not view.get("masked_regions") or await asyncio.to_thread(_masked_image_visible, image)
