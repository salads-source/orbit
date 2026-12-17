"""Privacy constraints for separately boxed document fragments."""

import pytest

from orbit.contracts import Element, RawView, Rect
from orbit.privacy import Policy, PrivacyBlocked, PrivacyFilter


def document(*lines: str) -> RawView:
    return RawView(
        target="web",
        generation=1,
        fingerprint="one",
        width=600,
        height=800,
        source="playwright",
        elements=[
            Element(
                id=f"volatile_pre_aabbcc_{i}",
                role="text",
                text=value,
                bounds=Rect(x=10, y=10 + i * 30, width=50, height=20),
            )
            for i, value in enumerate(lines)
        ],
    )


@pytest.mark.parametrize(
    "lines",
    [
        ["identifier@example.", "invalid"],
        ["4111 1111", "1111 1111"],
        ["Password:", "line-secret"],
        ["ALPHA", "BRAVO", "CHARLIE"],
        ["AL", "PHA BRAVO", " CHARLIE"],
    ],
)
def test_fragment_boundaries_do_not_reveal_secrets(lines: list[str]) -> None:
    privacy = PrivacyFilter(Policy(patterns=[r"ALPHA\s*BRAVO\s*CHARLIE"]))
    clean = privacy.sanitize(document("Public row:", *lines), "obs")
    assert [row["text"] for row in clean["elements"]] == ["Public row:"]
    assert privacy.metrics["privacy_redactions"] == len(lines)


def test_unclear_start_of_a_split_address_returns_no_partial_alias() -> None:
    # With no punctuation, the last word on the previous line could be part
    # of a wrapped address. Suppress the ambiguous prefix too.
    clean = PrivacyFilter(Policy()).sanitize(
        document("Public row", "identifier@example.", "invalid"), "obs"
    )
    assert clean["elements"] == []


def test_uncertain_line_order_refuses_the_entire_observation() -> None:
    view = document("a", "b")
    with pytest.raises(PrivacyBlocked):
        PrivacyFilter(Policy()).sanitize(
            view.model_copy(update={"elements": view.elements[::-1]}), "obs"
        )


def test_echoes_do_not_hide_more_rows_each_time_an_unchanged_page_is_read() -> None:
    view = document("masked anchor", "anchor bridge", "bridge answer", "answer next")
    privacy = PrivacyFilter(Policy(patterns=["masked"]))
    for _ in range(6):
        clean = privacy.sanitize(view, "obs")
        assert [row["text"] for row in clean["elements"]] == ["bridge answer", "answer next"]


def test_a_hidden_value_echo_split_across_fragments_is_also_blocked() -> None:
    view = document("protectedname", "protected", "name")
    view.elements[0] = view.elements[0].model_copy(update={"sensitive": True})
    assert not PrivacyFilter(Policy()).sanitize(view, "obs")["elements"]


def test_prefix_match_stops_at_the_box_boundary_only_after_the_entire_value() -> None:
    privacy = PrivacyFilter(Policy())
    first = document("private-record-123", "private-record-123456", "Public first")
    for i in (0, 1):
        first.elements[i] = first.elements[i].model_copy(update={"sensitive": True})
    privacy.sanitize(first, "obs")
    followup = document("Prefix-private-record-123", "456", "Public second")
    for _ in range(3):
        clean = privacy.sanitize(followup, "obs")
        assert [row["text"] for row in clean["elements"]] == ["Public second"]
    assert "tail" not in privacy.redact("private-record-123456tail")


@pytest.mark.parametrize(
    "parts",
    [
        ("pass", "word: SYNTHETIC"),
        ("S123", "4567A"),
        ("sk-ABCD", "EFGHIJKLMN"),
        ("A", "B", "C", "D", "E", "F"),
    ],
)
def test_unrelated_neighbours_cannot_break_boundaries_around_a_private_value(parts):
    privacy = PrivacyFilter(Policy(patterns=[r"\bABCDEF\b"]), allowed_labels=["PUBLIC"])
    view = document("Heading", *parts, "Ending")
    clean = privacy.sanitize(view, "example")
    assert {row["text"] for row in clean["elements"]} <= {"Heading", "Ending"}


def test_hidden_short_word_does_not_return_in_the_middle_of_a_document():
    privacy = PrivacyFilter(Policy())
    first = document("OMEGA")
    first.elements[0] = first.elements[0].model_copy(update={"sensitive": True})
    privacy.sanitize(first, "first")
    second = privacy.sanitize(document("Heading", "OM", "EGA", "Tail"), "second")
    assert [r["text"] for r in second["elements"]] == ["Heading", "Tail"]


def test_over_budget_group_never_provides_partial_results():
    view = document(*(f"Synthetic row {i}" for i in range(65)))
    assert not PrivacyFilter(Policy()).sanitize(view, "obs")["elements"]


@pytest.mark.parametrize("parts", [["internal", "only"], ["1200@", "company.example"]])
def test_category_denial_applies_across_fragments_even_with_optional_rules_off(
    parts: list[str],
) -> None:
    from orbit.privacy.masking import correlate
    from orbit.privacy.text import TextFilter

    result = correlate(
        document(*parts),
        [],
        TextFilter(Policy(categories=[])),
        allowed_labels=frozenset({"PUBLIC"}),
    )
    assert result.hidden == {0, 1}


def ordinary(*lines: str) -> RawView:
    view = document(*lines)
    for i, row in enumerate(view.elements):
        view.elements[i] = row.model_copy(update={"id": f"control_{i}"})
    return view


@pytest.mark.parametrize(
    ("parts", "echo"),
    [
        (["BIRCH", "WOOD"], "Birchwood"),
        (["B", "IR", "C", "H", "WO", "OD"], "BIRCHWOOD"),
        (["Car", "p", "et"], "CARPET"),
        (["Name Birch", "Wood studio"], "BIRCHWOOD"),
        (["Stra", "ße"], "STRASSE"),
        (["Cafe", "\u0301teria"], "Caféteria"),
    ],
)
def test_adjacent_private_fragments_hide_rejoined_words_in_this_and_later_views(
    parts: list[str], echo: str
) -> None:
    view = document(*parts)
    for i, row in enumerate(view.elements):
        view.elements[i] = row.model_copy(update={"sensitive": True})
    # The echo occurs before its constituent pieces, so an ordered filter
    # that emits ordinary rows immediately would leak it in the first view.
    title = Element(
        id="title",
        role="heading",
        text=f"Topic: {echo}",
        bounds=Rect(x=90, y=0, width=95, height=10),
    )
    view.elements.insert(0, title)
    privacy = PrivacyFilter(Policy())
    first = privacy.sanitize(view, "first")
    assert not first["elements"]
    goal, _, history = first.outbound(echo, [echo])
    assert goal == "[redacted]" and history == ["[redacted]"]
    later = ordinary(echo, "Public row")
    clean = privacy.sanitize(later, "later")
    assert [row["text"] for row in clean["elements"]] == ["Public row"]
    assert len(PrivacyFilter(Policy()).sanitize(later, "new-task")["elements"]) == 2


def test_manual_masks_protect_every_subrun_without_creating_an_echo_chain() -> None:
    view = document("Red", "Birch", "Wood", "Elm")
    privacy = PrivacyFilter(Policy(masks=[Rect(x=10, y=10, width=50, height=111)]))
    assert not privacy.sanitize(view, "first")["elements"]
    for word in ("RedBirch", "BirchWood", "WoodElm", "RedBirchWoodElm", "BirchWoodElm"):
        assert privacy.redact(word) == "[redacted]"
    assert privacy.redact("RedElm") == "RedElm"
    later = document("BirchWood mirror", "mirror remains", "remains public")
    for i, row in enumerate(later.elements):
        later.elements[i] = row.model_copy(
            update={"bounds": Rect(x=200, y=10 + i * 30, width=60, height=20)}
        )
    for _ in range(4):
        visible = privacy.sanitize(later, "later")["elements"]
        assert [row["text"] for row in visible] == ["mirror remains", "remains public"]


@pytest.mark.parametrize(
    "kind", ["public-gap", "separate-block", "ordinary", "punctuation", "space"]
)
def test_private_joins_never_span_unrelated_rows_or_separators(kind: str) -> None:
    view = document("Birch", "Wood")
    if kind == "public-gap":
        view = document("Birch", "Public", "Wood")
    elif kind == "separate-block":
        view.elements[1] = view.elements[1].model_copy(update={"id": "volatile_pre_other_0"})
    elif kind == "ordinary":
        view = ordinary("Birch", "Wood")
    elif kind == "punctuation":
        view = document("Birch:", "Wood")
    elif kind == "space":
        view = document("Birch ", "Wood")
    for i in (0, len(view.elements) - 1):
        view.elements[i] = view.elements[i].model_copy(update={"sensitive": True})
    privacy = PrivacyFilter(Policy())
    privacy.sanitize(view, "obs")
    assert privacy.redact("BirchWood") == "BirchWood"


def test_interleaved_groups_and_unbounded_private_joins_fail_closed() -> None:
    view = document("Birch", "Wood")
    view.elements.insert(1, ordinary("Outside").elements[0])
    with pytest.raises(PrivacyBlocked):
        PrivacyFilter(Policy()).sanitize(view, "bad-order")
    # Even a group withheld for exceeding the detector budget can produce
    # an echo. Refuse the frame if its join index cannot be built safely.
    oversized = document(*("x" * 100 for _ in range(60)))
    with pytest.raises(PrivacyBlocked):
        PrivacyFilter(Policy()).sanitize(oversized, "over-budget")


@pytest.mark.parametrize(
    ("left", "right"),
    [
        ("ab@", "org.invalid"),
        ("6543", "1234"),
        ("S123", "4567A"),
        ("41111111", "11111111"),
        ("US", "D 25"),
        ("Pass", "word: example"),
        ("sk-Exam", "pleOnly"),
        ("ht", "tps://example.invalid"),
        ("pri", "vatekey"),
        ("confi", "dential"),
    ],
)
def test_detector_prefilter_still_checks_inner_windows_with_denied_grants(
    left: str, right: str
) -> None:
    # Labels still apply when optional category detection is disabled.
    view = document("Foreword", left, right, "Afterword")
    privacy = PrivacyFilter(Policy(categories=[]), allowed_labels=["PUBLIC"])
    visible = privacy.sanitize(view, "grant")["elements"]
    assert {row["text"] for row in visible} <= {"Foreword", "Afterword"}


def test_anchored_custom_rule_keeps_its_exact_window_boundaries() -> None:
    view = document("Foreword", "Al", "man", "ac", "Afterword")
    privacy = PrivacyFilter(Policy(patterns=[r"^Almanac$"]))
    visible = privacy.sanitize(view, "pattern")["elements"]
    assert [row["text"] for row in visible] == ["Foreword", "Afterword"]
