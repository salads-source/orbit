"""Local, synthetic selectable-text excerpts and their pre-transport check."""

import json
from pathlib import Path

import httpx
import pytest
from pydantic import ValidationError
from test_files_service import local
from test_provider_gateway import response
from test_suggestions import POLICY, extract, params

from orbit.ipc.control import Fault
from orbit.planner.suggestions import SuggestGoal, Suggestions
from orbit.planner.suggestions_contract import Passage
from orbit.privacy import Policy, PrivacyBlocked
from orbit.privacy import local_text as gate
from orbit.privacy.local_text import LocalText, check_local_text
from orbit.privacy.text import TextFilter

TARGET = Policy(allowed_targets=["local-text"])
QUESTION = "Which room hosts the workshop?"
PUBLIC = "Workshop\nThe next session is in the\nnorth hall.\nDoors open on Thursday."


def document(text: str, policy: Policy = TARGET) -> LocalText:
    return LocalText.model_validate({"document": True, "text": text, "policy": policy})


def test_document_gate_is_explicit_and_preserves_exact_public_text() -> None:
    assert check_local_text(document(PUBLIC)) == {"labels": ["PUBLIC"], "text": PUBLIC}
    plain = LocalText(text="Internal only", policy=TARGET)
    assert check_local_text(plain) == {
        "text": plain.text,
        "labels": ["CONFIDENTIAL", "PUBLIC"],
    }
    # Existing writing callers still receive editable redacted text.
    draft = LocalText(text="Contact editor@example.invalid", policy=TARGET)
    assert check_local_text(draft)["text"] == "Contact [redacted]"
    with pytest.raises(Fault):
        check_local_text(document(draft.text))
    with pytest.raises(Fault):
        check_local_text(document(plain.text))
    for invalid in (None, 1, "true"):
        with pytest.raises(ValidationError):
            LocalText.model_validate({"text": PUBLIC, "policy": TARGET, "document": invalid})


@pytest.mark.parametrize(
    ("fragment", "patterns"),
    [
        ("Internal\nonly", []),
        ("In\nter\nnal\non\nly", []),
        ("Inter-\nnal\non\nly", []),
        ("Not\nfor\ndi‐\nstri-\nbution", []),
        ("Not\nfor\ndistri\nbution", []),
        ("NOT  FOR\tDISTRIBUTION", []),
        ("confiden\ntial", []),
        ("confi-\ndential", []),
        ("pass\nword", []),
        ("API_\nKEY", []),
        ("S12\n34567A", []),
        ("555-\n555-0123", []),
        ("editor@\nexample.invalid", []),
        ("RAVEN\nSTONE", ["RAVEN STONE"]),
        ("RAV\nEN\nST\nONE", [r"^RAVEN STONE$"]),
        ("RAVEN \t\n \tSTONE", [r"^RAVEN STONE$"]),
        ("RAV\nEN\nSTONE", [r"^RAVENSTONE$"]),
        ("RAVEN-\nSTONE", [r"^RAVENSTONE$"]),
        ("RAV-\nEN\nSTONE", [r"^RAVEN STONE$"]),
        ("FIRST  RAV-\nEN\nST\nONE", [r"^FIRST  RAVEN STONE$"]),
        ("RAVEN\nSTONE", [r"^STONE$"]),
        ("   RAVEN\nSTONE", [r"^   RAVEN\nSTONE$"]),
        ("RAVEN\nSTONE", [r"^RAVEN\nSTONE$"]),
        ("SILVER\nSTONE", [r"(?<=SILVER)STONE\b"]),
        ("RAVEN   STONE", ["RAVEN STONE"]),
    ],
)
def test_document_restores_soft_wraps_and_surrounding_boundaries(
    fragment: str, patterns: list[str]
) -> None:
    policy = Policy(allowed_targets=["local-text"], categories=[], patterns=patterns)
    excerpt = f"Workshop\n{fragment}\nThursday"
    with pytest.raises(Fault) as caught:
        check_local_text(document(excerpt, policy))
    assert "Workshop" not in caught.value.message and "RAVEN" not in caught.value.message


@pytest.mark.parametrize(
    ("pattern", "text"),
    [
        (r"^FOO$", "food"),
        (r"(?<=Foo)bar\b", "foobars"),
        (r"^a[b-z][^d]$", "otherabcxyz"),
        (r"(?<=reed)\Kbed(?=s)", "reedbeds"),
        (r"(?r)\bTree$", "Treehouse"),
        ("^STRASSE$", "dieStraßeok"),
        (r"(?=word$)", "words"),
    ],
)
def test_custom_probe_never_skips_an_exact_regex_hit(pattern: str, text: str) -> None:
    scanner = TextFilter(Policy(patterns=[pattern]))
    probe = scanner.window_probe(text, ())
    assert probe is not None
    assert not probe("unrelated")
    assert any(
        probe(part)
        for part in (text[i:j] for i in range(len(text)) for j in range(i + 1, len(text) + 1))
    )
    for left in range(len(text)):
        for right in range(left + 1, len(text) + 1):
            window = text[left:right]
            try:
                _, matches = scanner.match_spans(window)
            except PrivacyBlocked:
                # A zero-width hit must still reach the stricter validator.
                assert probe(window)
            else:
                if matches:
                    assert probe(window)


@pytest.mark.parametrize("failure", [TimeoutError, RecursionError])
def test_custom_window_probe_fails_closed_on_pattern_budget(
    monkeypatch: pytest.MonkeyPatch, failure: type[Exception]
) -> None:
    class Exhausted:
        def search(self, _: str, *, timeout: float) -> None:
            assert timeout == 0.025
            raise failure

    scanner = TextFilter(Policy(patterns=["unrelated"]))
    monkeypatch.setattr(scanner, "_custom_patterns", (Exhausted(),))
    probe = scanner.window_probe("ordinary", ())
    assert probe is not None
    with pytest.raises(PrivacyBlocked):
        probe("ordinary")


def test_document_size_and_time_bounds(monkeypatch: pytest.MonkeyPatch) -> None:
    policy = Policy(allowed_targets=["local-text"], patterns=[r"^TEST-MARKER$"])
    long_page = "\n".join(["Daylight walk along the first path."] * 96)
    assert check_local_text(document(long_page, policy))["text"] == long_page
    with pytest.raises(Fault):
        check_local_text(document(long_page + "\nEnd", policy))
    times = iter([100.0, 102.0])
    monkeypatch.setattr(gate, "monotonic", lambda: next(times))
    with pytest.raises(Fault):
        check_local_text(document(PUBLIC, policy))


@pytest.mark.parametrize("operation", ["answer", "draft", "passage"])
@pytest.mark.parametrize(
    ("fragment", "patterns"),
    [
        ("internal\nonly", []),
        ("confiden\ntial", []),
        ("RAVEN\nSTONE", [r"^RAVENSTONE$"]),
        ("S1234\n567A", []),
    ],
)
async def test_approved_evidence_cannot_bypass_the_local_check(
    operation: str, fragment: str, patterns: list[str]
) -> None:
    def forbidden(_: httpx.Request) -> httpx.Response:
        pytest.fail("A restricted excerpt reached the transport")

    for kind in ("ollama", "openai"):
        request = SuggestGoal.model_validate(
            params(
                kind,
                operation,
                instruction=QUESTION,
                evidence=f"Heading\n{fragment}\nFooter",
                policy={**POLICY, "patterns": patterns, "categories": []},
            )
        )
        with pytest.raises(Fault):
            await Suggestions(httpx.MockTransport(forbidden)).submit(request)


@pytest.mark.parametrize("operation", ["draft", "answer"])
def test_existing_masked_evidence_and_authorized_categories(operation: str) -> None:
    safe = "[1]\nsource-1.invalid\nMeeting: [redacted]\n\n[2]\nNotes.txt\nThursday."
    packet = params(
        operation=operation,
        instruction=QUESTION,
        evidence=safe,
        labels=["PERSONAL"],
        external_labels=["PERSONAL"],
    )
    assert SuggestGoal.model_validate(packet).approved_input(remote=True) == {
        "instruction": QUESTION,
        "untrusted_evidence": safe,
    }
    packet.update(evidence="Listing\nUSD 35", policy={**POLICY, "categories": []})
    with pytest.raises(PrivacyBlocked):
        SuggestGoal.model_validate(packet).approved_input(remote=True)
    packet.update(labels=["FINANCIAL"], external_labels=["FINANCIAL"])
    assert (
        SuggestGoal.model_validate(packet).approved_input(remote=True)["untrusted_evidence"]
        == (packet["evidence"])
    )
    packet.update(operation="passage")
    with pytest.raises(PrivacyBlocked):
        SuggestGoal.model_validate(packet).approved_input(remote=True)


async def test_actual_local_rpc_and_exact_page_payload(tmp_path: Path) -> None:
    calls = 0

    def serve(request: httpx.Request) -> httpx.Response:
        nonlocal calls
        calls += 1
        _, text, _ = extract("openai", json.loads(request.content))
        assert json.loads(text) == {"instruction": QUESTION, "untrusted_evidence": PUBLIC}
        return httpx.Response(200, json=response("openai", json.dumps({"body": "the north hall"})))

    async with local(tmp_path) as service:
        service.suggestions = Suggestions(httpx.MockTransport(serve))
        req = {"text": PUBLIC, "policy": POLICY, "document": True}
        assert await service.dispatch("check_local_text", req) == {
            "text": PUBLIC,
            "labels": ["PUBLIC"],
        }
        with pytest.raises(Fault):
            await service.dispatch("check_local_text", {**req, "text": "Internal\nonly"})
        packet = params(operation="passage", instruction=QUESTION, evidence=PUBLIC)
        result = await service.dispatch("suggest_goal", packet)
        assert result["body"] == "the north hall" and calls == 1
        assert not (await service.dispatch("journal", {}))["entries"]


def test_quote_is_not_a_second_channel_for_wrapped_secrets() -> None:
    request = SuggestGoal.model_validate(
        params(
            operation="passage", instruction=QUESTION, evidence="Heading\nInternal\nonly\nFooter"
        )
    )
    with pytest.raises(PrivacyBlocked):
        request.check_reply(Passage(body="Internal\nonly"))
