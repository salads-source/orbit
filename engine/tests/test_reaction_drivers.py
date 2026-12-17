"""Validate the measurement code independently of recorded app outcomes."""

from pathlib import Path

import pytest
from PIL import Image, ImageDraw
from reaction_trial import cue_from_view
from rhythm_trial import shapes


@pytest.mark.parametrize("word", ["left", "right", "up", "down"])
def test_only_one_current_visible_cue(word: str) -> None:
    cue = {"text": f"Move {word}", "bounds": {"x": 5}}
    turn = {"text": "Round 8 of 10", "bounds": {"x": 8}}
    assert cue_from_view([turn, cue]) == (8, word)
    assert cue_from_view([turn, cue, cue]) is None
    assert cue_from_view([turn, turn, cue]) is None
    assert cue_from_view([turn, {**cue, "bounds": None}]) is None
    assert cue_from_view([turn, {**cue, "text": f"Move {word} then up"}]) is None
    assert cue_from_view([{**turn, "text": "Round 11 of 10"}, cue]) is None


def test_visible_shape_matches_each_orientation_without_colour_labels(tmp_path: Path) -> None:
    canvas = Image.new("RGB", (1080, 800))
    painter = ImageDraw.Draw(canvas)
    # Four identical-colour V strokes, rotated into each cardinal direction.
    for i in range(4):
        points = [(-10, -17), (10, 0), (-10, 17)]
        for _ in range(i):
            points = [(-y, x) for x, y in points]
        painter.line([(420 + 80 * i + x, 260 + y) for x, y in points], fill=(0, 220, 110), width=10)
    painter.rectangle((450, 350, 490, 390), fill=(160, 160, 160))
    sample = tmp_path / "frame.jpg"
    canvas.save(sample, quality=92)
    assert [word for _, _, word in sorted(shapes(sample))] == ["right", "down", "left", "up"]
    Image.new("RGB", (128, 128)).save(sample)
    with pytest.raises(ValueError, match="Viewport"):
        shapes(sample)
