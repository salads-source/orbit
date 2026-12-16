"""Consent and type boundaries independent of the browser."""

import base64
import json
from pathlib import Path
from uuid import uuid4

import pytest
from pydantic import ValidationError

from orbit.browser.wire import INBOUND, OUTBOUND, Binding, extension_id, web_origin


@pytest.mark.parametrize(
    "url,origin",
    [
        ("https://EXAMPLE.test:443/account?query=1#token", "https://example.test"),
        ("http://localhost:12345/", "http://localhost:12345"),
        ("https://[::1]/index.html", "https://[::1]"),
    ],
)
def test_exact_origins_without_location_data(url: str, origin: str) -> None:
    assert web_origin(url) == origin


@pytest.mark.parametrize(
    "url",
    [
        "file:///tmp/index.html",
        "chrome://settings",
        "javascript:alert(1)",
        "https://example.net@evil.net",
        "https://a.test\\evil",
        "https://a.test:99999",
        "//my.site",
        "https://my.site/path with spaces",
        "https://bad%20host/",
    ],
)
def test_rejects_opaque_and_ambiguous_origins(url: str) -> None:
    with pytest.raises(ValueError):
        web_origin(url)


def test_binding_cannot_include_path() -> None:
    with pytest.raises(ValidationError):
        Binding(
            id=str(uuid4()),
            browser_id=str(uuid4()),
            tab_id=1,
            window_id=1,
            session_id=str(uuid4()),
            cdp_target_id="test",
            generation=1,
            origin="https://example.test/private",
        )


def test_bridge_accepts_no_rpc_or_unbounded_cdp_calls() -> None:
    invalid = [
        {"version": 1, "type": "hello", "browser_id": str(uuid4()), "method": "start"},
        {"version": 1, "type": "command", "op": "Runtime.evaluate", "expression": "1"},
        {
            "version": 1,
            "type": "command",
            "op": "execute",
            "task_id": "abc",
            "request_id": str(uuid4()),
            "binding_id": str(uuid4()),
            "deadline_ms": 1,
        },
        {"version": 2, "type": "ready"},
    ]
    for raw in invalid:
        for adapter in (INBOUND, OUTBOUND):
            with pytest.raises(ValidationError):
                adapter.validate_json(json.dumps(raw))


def test_public_key_pins_development_extension() -> None:
    manifest = Path(__file__).resolve().parents[2] / "extension" / "manifest.json"
    key = json.loads(manifest.read_text())["key"]
    assert extension_id(base64.b64decode(key)) == "gjndhnmmmfogpdkpleoclhfimfakojdj"


@pytest.mark.parametrize("name,adapter", [("browser-in-v1", INBOUND), ("browser-out-v1", OUTBOUND)])
def test_shared_browser_schemas_current(name, adapter) -> None:
    path = Path(__file__).resolve().parents[2] / "shared" / "schemas" / (name + ".schema.json")
    assert json.loads(path.read_text()) == adapter.json_schema()
