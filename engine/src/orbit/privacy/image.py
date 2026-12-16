"""Opaque replacement in viewport coordinates, with no PNG metadata pass-through."""

from __future__ import annotations

import base64
import io
import math

from PIL import Image, ImageDraw

from orbit.contracts import RawView, Rect

from .policy import PrivacyBlocked

MAX_PIXELS = 12_000_000
MAX_BYTES = 150_000


def valid_region(box: Rect | None) -> bool:
    return bool(box and box.width > 0 and box.height > 0)


def intersects(box: Rect, mask: Rect) -> bool:
    return (
        box.x < mask.x + mask.width
        and mask.x < box.x + box.width
        and box.y < mask.y + mask.height
        and mask.y < box.y + box.height
    )


def paint(image: Image.Image, view: RawView, regions: list[Rect]) -> None:
    """Round outward. The right and bottom edges in Pillow are inclusive."""
    draw = ImageDraw.Draw(image)
    sx, sy = image.width / view.width, image.height / view.height
    for rect in regions:
        x1, y1 = max(0, math.floor(rect.x * sx)), max(0, math.floor(rect.y * sy))
        x2 = min(image.width, math.ceil((rect.x + rect.width) * sx))
        y2 = min(image.height, math.ceil((rect.y + rect.height) * sy))
        if x1 < x2 and y1 < y2:
            draw.rectangle((x1, y1, x2 - 1, y2 - 1), fill=(0, 0, 0))


def render(view: RawView, regions: list[Rect]) -> tuple[str, float] | None:
    if not view.image or not view.ocr_complete:
        return None
    try:
        with Image.open(
            io.BytesIO(base64.b64decode(view.image, validate=True)), formats=["PNG"]
        ) as src:
            if (
                src.width * src.height > MAX_PIXELS
                or getattr(src, "is_animated", False)
                or abs(src.width - view.width * view.scale) > 2
                or abs(src.height - view.height * view.scale) > 2
            ):
                raise PrivacyBlocked("Image and viewport coordinates cannot be aligned")
            # Composite onto a new, opaque bitmap. Transparent RGB channels,
            # text chunks, palettes and EXIF must never leave this process.
            bitmap = Image.new("RGB", src.size)
            pixels = src.convert("RGBA")
            bitmap.paste(pixels, mask=pixels.getchannel("A"))
            pixels.close()
    except (ValueError, SyntaxError, OverflowError, OSError, Image.DecompressionBombError):
        raise PrivacyBlocked("Unreadable screen image") from None

    # Paint before filtering to prevent interpolation into adjacent pixels,
    # and again after scaling so every masked output pixel stays fully black.
    paint(bitmap, view, regions)
    bitmap.thumbnail((1600, 1200), Image.Resampling.LANCZOS)
    while True:
        paint(bitmap, view, regions)
        encoded = io.BytesIO()
        bitmap.save(encoded, "PNG", compress_level=3)
        if encoded.tell() <= MAX_BYTES:
            return base64.b64encode(encoded.getvalue()).decode("ascii"), bitmap.width / view.width
        if max(bitmap.size) < 600:
            return None
        bitmap.thumbnail(
            (int(bitmap.width * 0.75), int(bitmap.height * 0.75)), Image.Resampling.LANCZOS
        )
