from orbit.contracts import Element, RawView, Rect
from orbit.observation.buffer import Buffer
from orbit.privacy import Policy, PrivacyFilter


def test_dedupe_backpressure_and_bounded_delta_history():
    view = RawView(
        target="demo",
        source="playwright",
        width=500,
        height=300,
        generation=3,
        fingerprint="dom",
        elements=[
            Element(
                id="field", role="textbox", text="Hi", bounds=Rect(x=20, y=20, width=100, height=30)
            )
        ],
    )
    buffer = Buffer()
    redact = PrivacyFilter(Policy())
    for i in range(20):
        frame = buffer.append(view, redact.sanitize(view, f"obs{i}"), 0)
    assert len(buffer.recent) == 1 and not frame.changed_regions
    assert buffer.duplicates == 19 and buffer.next_delay == 2
    for i in range(10):
        moved = view.model_copy(
            update={"elements": [view.elements[0].model_copy(update={"text": str(i)})]}
        )
        frame = buffer.append(moved, redact.sanitize(moved, f"update{i}"), 1)
    assert len(buffer.recent) == 6 and buffer.next_delay == 0.25
    assert frame.changed_regions == ({"x": 20, "y": 20, "width": 100, "height": 30},)
    original = frame.signature
    frame = buffer.append(moved, {**frame.view, "image": "different"}, 1)
    assert original != frame.signature and frame.changed_regions[0]["width"] == 500
