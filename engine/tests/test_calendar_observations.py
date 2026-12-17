"""Controlled semantic dates must never relax other privacy protections."""

from __future__ import annotations

import json

import pytest
import test_browser_isolated

from orbit.browser import PlaywrightBackend
from orbit.contracts import Element, RawView, Rect
from orbit.privacy import Policy, PrivacyFilter

SITE = "https://catalogue.invalid"
DAY = "2028-02-29"
WRITTEN = "29 February 2028"
AREA = Rect(x=10, y=10, width=100, height=25)
desk = test_browser_isolated.desk


def page(*, value: str = DAY, role: str = "time", link: str = "/2028/papers/elm") -> RawView:
    return RawView(
        target="web",
        origin=SITE,
        source="playwright",
        generation=1,
        fingerprint="first",
        width=800,
        height=600,
        elements=[
            Element(id="day", role=role, text=value, bounds=AREA),
            Element(
                id="paper",
                role="link",
                text=SITE + link,
                bounds=Rect(x=10, y=60, width=205, height=24),
            ),
            Element(
                id="other",
                role="text",
                text="papers",
                bounds=Rect(x=10, y=120, width=100, height=25),
            ),
        ],
    )


def privacy(**kw) -> PrivacyFilter:
    return PrivacyFilter(Policy(allowed_origins=[SITE], **kw), allowed_labels=["PUBLIC"])


@pytest.mark.parametrize("day", [DAY, WRITTEN])
def test_visible_day_and_same_origin_path_are_independent(day):
    view = page(value=day)
    p = privacy()
    for _ in range(3):
        preview = p.sanitize(view, "sample")
        assert preview["origin"] == SITE
        assert [e["text"] for e in preview["elements"]] == [WRITTEN]
        _, data, _ = preview.outbound("When?", [])
        assert data == dict(preview)
        assert "elm" not in json.dumps(data) and "papers" not in json.dumps(data)
        assert p.redact("elm") == "[redacted]"
    assert view.elements[0].text == day


@pytest.mark.parametrize(
    "settings",
    [
        {"patterns": ["2028"]},
        {"patterns": ["02-29"]},
        {"hidden_ids": ["day"]},
        {"masks": [AREA]},
        {"share_image": True},
    ],
)
def test_strict_frame_or_masks_keep_original_protection(settings):
    preview = privacy(**settings).sanitize(page(), "sample")
    assert not any(row["id"] == "day" for row in preview["elements"])


@pytest.mark.parametrize(
    "value", ["2025-02-29", "2024-13-12", "2024-01-33", "2024-02-298", "20240229", "2123-12-10"]
)
def test_no_reinterpretation_of_possible_phone_numbers(value):
    assert not privacy().sanitize(page(value=value), "sample")["elements"]


def test_other_roles_profiles_and_private_fields_get_no_date_conversion():
    for view in [
        page(role="textbox"),
        page(role="text"),
        page().model_copy(update={"source": "chrome"}),
        page().model_copy(update={"origin": SITE + "/account"}),
        page().model_copy(update={"image": "abc"}),
    ]:
        assert not privacy().sanitize(view, "sample")["elements"]
    view = page()
    view.elements[0] = view.elements[0].model_copy(update={"sensitive": True})
    assert not privacy().sanitize(view, "sample")["elements"]


@pytest.mark.parametrize(
    "path",
    [
        "/2028/archive?ref=x",
        "/2028/index#x",
        "/2028/user%20id",
        "/2028/../elm",
        "/2028//elm",
    ],
)
def test_untrusted_url_aliases_are_not_exempt(path):
    view = page(value=WRITTEN, link=path)
    assert not any(row["id"] == "day" for row in privacy().sanitize(view, "x")["elements"])


@pytest.mark.parametrize("where", ["same", "previous", "vault"])
def test_protected_date_aliases_are_not_reintroduced(where):
    p = privacy()
    view = page()
    echo = Element(
        id="alias", role="text", text=DAY, bounds=Rect(x=20, y=220, width=103, height=24)
    )
    if where == "same":
        view.elements.append(echo)
    elif where == "previous":
        p.sanitize(page(role="text"), "prev")
    else:
        p.protect_value(DAY, "<VALUE_1>")
    target = p.sanitize(view, "sample")
    assert not any(row["id"] == "day" for row in target["elements"])


@pytest.mark.integration
async def test_only_eligible_printed_time_elements_supply_calendar_semantics(
    desk: PlaywrightBackend,
):
    await desk.observe()
    assert desk._page
    await desk._page.set_content("""
        <p><time datetime="2028-02-29">2028-02-29</time></p>
        <p><time datetime="2024-11-15">15 November 2024</time></p>
        <p><time datetime="2022-03-12" title="2022-03-12">two weeks ago</time></p>
        <p><time datetime="2023-01-12">2023-01-01</time></p>
        <p><span role="time">2025-01-01</span></p>
        <p><time datetime="2023-02-29">2023-02-29</time></p>
        <p><time datetime="2028-02-29" contenteditable>2028-02-29</time></p>
        <p><time datetime="2021-04-29" style="display:none">2021-04-29</time></p>
    """)
    raw = await desk.observe()
    assert [e.text for e in raw.elements if e.role == "time"] == [DAY, "15 November 2024"]
    assert any(e.text == "two weeks ago" for e in raw.elements)
    assert all(e.text not in ("2022-03-12", "2021-04-29", "2023-01-12") for e in raw.elements)
