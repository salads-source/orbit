"""Reject a different move, an unchanged board and animations as evidence."""

import pytest
from voice_direction_trial import check_spawn, expected, read_grid


@pytest.mark.parametrize(
    ("direction", "row", "predicted"),
    [
        ("left", (0, 2, 2, 4), (4, 4, 0, 0)),
        ("right", (2, 2, 2, 2), (0, 0, 4, 4)),
        ("right", (4, 4, 4, 0), (0, 0, 4, 8)),
        ("left", (4, 4, 4, 0), (8, 4, 0, 0)),
        ("right", (4, 2, 2, 4), (0, 4, 4, 4)),
    ],
)
def test_swipes(direction: str, row: tuple[int, ...], predicted: tuple[int, ...]) -> None:
    assert expected(row + (0,) * 12, direction) == predicted + (0,) * 12


@pytest.mark.parametrize(("direction", "index"), [("up", 1), ("down", 13)])
def test_vertical(direction: str, index: int) -> None:
    sample = [0] * 16
    sample[9] = sample[5] = 4
    wanted = [0] * 16
    wanted[index] = 8
    assert expected(tuple(sample), direction) == tuple(wanted)


def test_strict_spawn() -> None:
    shift = (4,) + (0,) * 15
    assert not check_spawn(shift, shift)
    assert not check_spawn(shift, (2, 2) + (0,) * 14)
    assert not check_spawn(shift, (4, 2, 4) + (0,) * 13)
    assert not check_spawn(shift, (4, 8) + (0,) * 14)
    assert check_spawn(shift, (4, 2) + (0,) * 14)
    assert check_spawn(shift, (4, 4) + (0,) * 14)


def test_grid_refuses_unstable_or_partial_layout() -> None:
    sample = [
        {"text": value, "bounds": {"width": 107, "x": x, "y": 179}}
        for x, value in [(305, "4"), (305, "2"), (426, "2")]
    ]
    assert read_grid(sample) == (4, 2) + (0,) * 14
    with pytest.raises(ValueError):
        read_grid(sample[:2])
    with pytest.raises(ValueError):
        read_grid([*sample, {"text": "4", "bounds": {"width": 80, "x": 540, "y": 184}}])
