from __future__ import annotations

from typing import Any

import pytest

from orbit.contracts import Action, Element, RawView, Target
from orbit.privacy import (
    Classified,
    FlowPolicy,
    PlaceholderVault,
    Policy,
    PrivacyBlocked,
    PrivacyFilter,
)

VALUE = "Synthetic-Canary-Twelve@example.invalid"
ORIGIN = "https://fixture.invalid"
TARGET = "chrome:fixture"


def test_managed_labels_propagate_across_derivations_and_explicit_transfers() -> None:
    finance = FlowPolicy(["PUBLIC", "FINANCIAL"])
    derived = finance.derive("A summary with no financial words")
    assert "FINANCIAL" in derived.labels
    public = FlowPolicy(["PUBLIC"])
    assert "FINANCIAL" in public.derive("short excerpt", derived).labels
    with pytest.raises(PrivacyBlocked):
        finance.transfer(derived, public, approved=True)
    with pytest.raises(PrivacyBlocked):
        finance.transfer(Classified("forced downgrade"), public, approved=True)
    with pytest.raises(PrivacyBlocked):
        finance.check_external()
    receiver = FlowPolicy(["FINANCIAL", "PERSONAL"], external_labels=["FINANCIAL"])
    with pytest.raises(PrivacyBlocked):
        finance.transfer(derived, receiver, approved=False)
    allowed = finance.transfer(derived, receiver, approved=True)
    assert allowed.text == derived.text and "PERSONAL" in allowed.labels
    assert allowed.text not in repr(allowed)
    with pytest.raises(PrivacyBlocked):
        receiver.check_external(allowed)
    FlowPolicy(["FINANCIAL"], ["FINANCIAL"]).check_external(derived)
    with pytest.raises(PrivacyBlocked):
        FlowPolicy(["PUBLIC"], ["FINANCIAL"])


@pytest.mark.parametrize(
    "sample",
    [
        "Balance: $14.50",
        "internal only",
        "confidential",
        VALUE,
        "S1234567X",
        "Credentials: password=never-send-this",
        "[redacted]",
        "<PERSON_42>",
    ],
)
def test_public_transfer_cannot_implicitly_declassify(sample: str) -> None:
    public = FlowPolicy()
    with pytest.raises(PrivacyBlocked):
        public.transfer(Classified(sample), public, approved=True)


def test_credentials_are_not_shareable_even_with_category_access() -> None:
    privileged = FlowPolicy(["CREDENTIAL"], ["CREDENTIAL"])
    with pytest.raises(PrivacyBlocked):
        privileged.transfer(privileged.derive("masked summary"), privileged, approved=True)
    with pytest.raises(PrivacyBlocked):
        privileged.check_external()


def type_text(value: str) -> Action:
    return Action(
        action="type",
        observation_id="article",
        target=Target(type="element", id="field"),
        value=value,
        expected_result="The local value is entered",
    )


def make_token(vault: PlaceholderVault, ttl: int = 300) -> str:
    return vault.issue(
        VALUE, kind="EMAIL", target=TARGET, origin=ORIGIN, element_id="field", ttl_seconds=ttl
    )


async def test_vault_single_use_is_bound_to_exact_confirmed_destination_and_task() -> None:
    privacy = PrivacyFilter(Policy(categories=[]))
    vault = PlaceholderVault("first", privacy)
    token = make_token(vault)
    assert token.startswith("<EMAIL_") and vault.contains("Enter " + token)
    assert token in privacy.redact(f"Type {token} into the selected field")
    assert VALUE not in repr(vault) and VALUE not in repr(vault._grants)
    grant: dict[str, Any] = {
        "task_id": "first",
        "origin": ORIGIN,
        "target": TARGET,
        "confirmed": True,
    }
    action = type_text(token)
    overrides: list[dict[str, Any]] = [
        {"task_id": "other"},
        {"origin": "https://another.invalid"},
        {"target": "chrome:2"},
        {"confirmed": False},
    ]
    for override in overrides:
        with pytest.raises(PrivacyBlocked):
            vault.resolve(action, **{**grant, **override})
    for bad in [
        type_text("prefix " + token),
        type_text(token + " "),
        type_text("<EMAIL_1>"),
        action.model_copy(update={"target": Target(type="element", id="another")}),
        action.model_copy(update={"action": "select"}),
        action.model_copy(update={"target": Target(type="point", x=0, y=0)}),
    ]:
        with pytest.raises(PrivacyBlocked):
            vault.resolve(bad, **grant)
    assert vault.resolve(action, **grant) == VALUE
    assert not vault._grants and not vault._timers
    with pytest.raises(PrivacyBlocked):
        vault.resolve(action, **grant)
    # A subsequent renderer echo must stay hidden even after consumption.
    raw = RawView(
        target=TARGET,
        generation=1,
        width=100,
        height=50,
        fingerprint="one",
        source="playwright",
        origin=ORIGIN,
        elements=[
            Element(id="field", role="textbox", text="Email: " + VALUE),
            Element(id="label", role="label", text="prefixSynthetic-Canary…"),
            Element(id="heading", role="heading", text="CANARY-TWELVE"),
        ],
    )
    preview = privacy.sanitize(raw, "new")
    assert preview["origin"] == ORIGIN
    assert "canary" not in str(preview).casefold()
    assert "synthetic" not in privacy.redact(VALUE).casefold()


def test_vault_monotonic_expiry_and_clear() -> None:
    now = 1.0
    vault = PlaceholderVault("a", PrivacyFilter(Policy()), clock=lambda: now)
    token = make_token(vault, ttl=10)
    now += 10
    with pytest.raises(PrivacyBlocked):
        vault.resolve(type_text(token), task_id="a", origin=ORIGIN, target=TARGET, confirmed=True)
    assert not vault._grants
    token = make_token(vault)
    vault.clear()
    with pytest.raises(PrivacyBlocked):
        vault.resolve(type_text(token), task_id="a", origin=ORIGIN, target=TARGET, confirmed=True)


@pytest.mark.parametrize(
    "bad",
    [
        "",
        "two\nlines",
        "Bearer TEST",
        "api_key=fixture",
        "password",
        "otp: 000000",
        "<PERSON_OTHER>",
        "sk-fake-credential",
        "-----BEGIN PRIVATE KEY-----",
    ],
)
def test_vault_rejects_unsafe_values(bad: str) -> None:
    vault = PlaceholderVault("a", PrivacyFilter(Policy(categories=[])))
    with pytest.raises(PrivacyBlocked):
        vault.issue(bad, target=TARGET, origin=ORIGIN, element_id="field")


def test_policy_switch_invalidates_preview_and_preserves_post_substitution_protection() -> None:
    privacy = PrivacyFilter(Policy())
    vault = PlaceholderVault("a", privacy)
    token = make_token(vault)
    raw = RawView(
        target=TARGET,
        generation=1,
        width=100,
        height=50,
        fingerprint="one",
        source="playwright",
        origin=ORIGIN,
        elements=[Element(id="field", role="textbox", text="Visible")],
    )
    old = privacy.sanitize(raw, "one")
    vault.resolve(type_text(token), task_id="a", origin=ORIGIN, target=TARGET, confirmed=True)
    updated = privacy.reconfigure(Policy(categories=[]))
    with pytest.raises(PrivacyBlocked):
        old.outbound("read", [])
    assert "canary" not in updated.redact("echo: " + VALUE).casefold()
    echo = raw.model_copy(update={"elements": [Element(id="field", role="textbox", text=VALUE)]})
    assert not updated.sanitize(echo, "two")["elements"]


def test_expired_token_loses_special_handling_without_releasing_hidden_value() -> None:
    privacy = PrivacyFilter(Policy(categories=[], patterns=[r"<EMAIL_[A-Z]+>"]))
    vault = PlaceholderVault("fixture", privacy)
    token = make_token(vault)
    assert privacy.redact(token) == token
    vault.clear()
    assert privacy.redact(token) == "[redacted]"
    assert "canary" not in privacy.redact(VALUE).casefold()
