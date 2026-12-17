"""Model-independent checks for the Apple transport and bounded reference mapping."""

import asyncio

import pytest
from pydantic import ValidationError
from test_loop import Fixture

from orbit.configuration.run import Run
from orbit.privacy import Policy, PrivacyFilter
from orbit.providers import Provider, ProviderError, create_provider
from orbit.providers.apple import AppleProvider


def planned(**overrides):
    return {
        "step": {"verb": "click", "element": 1, "entry": "", "message": "Save", **overrides},
        "input_tokens": 96,
        "output_tokens": 15,
        "first_token_ms": 0.2,
    }


async def observation():
    privacy = PrivacyFilter(Policy())
    view = privacy.sanitize(await Fixture().observe(), "visible")
    view["available_actions"] = ["read", "click", "finish", "ask_user"]
    return view


@pytest.mark.parametrize(
    ("category", "code", "word"),
    [
        ("busy", "rate_limit", "busy"),
        ("declined", "unavailable", "declined"),
        ("context", "unavailable", "context"),
        ("language", "unavailable", "language"),
        ("timeout", "timeout", "timed out"),
        ("unavailable", "unavailable", "Apple Intelligence"),
        ("unsupported", "invalid_response", "format"),
        ("incomplete", "invalid_response", "incomplete"),
    ],
)
async def test_known_local_failures_are_distinct_and_do_not_retry(category, code, word):
    async def local(*args):
        return {"failure": category}

    planner = AppleProvider(local, "test", "native:fixture")
    with pytest.raises(ProviderError, match=word) as error:
        await planner.plan("Save", await observation(), [])
    assert error.value.code == code
    assert planner.metrics["llm_calls"] == 1


@pytest.mark.parametrize(
    "packet",
    [
        {"failure": "PRIVATE_MARKER"},
        {"failure": "busy", "message": "PRIVATE_MARKER"},
        {**planned(), "failure": "busy"},
    ],
)
async def test_failure_may_not_contain_untrusted_text_or_propose_an_action(packet):
    async def local(*args):
        return packet

    planner = AppleProvider(local, "test", "native:fixture")
    with pytest.raises(ProviderError, match="invalid choice") as error:
        await planner.plan("Click", await observation(), [])
    assert "PRIVATE_MARKER" not in str(error.value)
    assert error.value.code == "invalid_response"


@pytest.mark.parametrize(
    "settings",
    [
        {"endpoint": "http://127.0.0.1:1234"},
        {"api_key": "test"},
        {"allow_remote": True},
        {"model": "custom"},
        {"vision": True},
        {"stream": False},
        {"structured": False},
        {"input_usd_per_million": 2.1},
    ],
)
def test_apple_accepts_no_overrides(settings):
    with pytest.raises(ValidationError):
        Provider(kind="apple", **settings)


def test_no_fallback_without_native_application():
    cfg = Provider(kind="apple")
    assert not cfg.remote
    with pytest.raises(ProviderError, match="native app"):
        create_provider(cfg)
    Run(provider=cfg, goal="Read", max_cost_usd=1)
    with pytest.raises(ValidationError):
        Run(provider=cfg, goal="Read", policy=Policy(share_image=True))


async def test_planner_sees_only_filtered_text_and_ephemeral_ordinals():
    calls = []

    async def local(task, target, query):
        assert (task, target) == ("test", "native:fixture")
        calls.append(query)
        return planned()

    planner = create_provider(
        Provider(kind="apple"), local=local, task_id="test", target="native:fixture"
    )
    view = await observation()
    result = await planner.plan(
        "For test-owner@example.invalid, save", view, ["contact person@example.com"]
    )
    assert result.observation_id == "visible"
    assert result.target is not None and result.target.id == "button"
    assert len(calls) == 1 and calls[0].role == "planner"
    encoded = calls[0].model_dump_json()
    for value in ("CANARY", "password", "test-owner", "person@example", "observation_id", "image"):
        assert value not in encoded
    assert [e.number for e in calls[0].controls] == [1]
    assert "finish" not in calls[0].actions
    assert planner.metrics["llm_calls"] == 1 and planner.metrics["input_tokens"] == 96
    await planner.close()
    with pytest.raises(ProviderError, match="closed"):
        await planner.plan("Read", view, [])
    assert len(calls) == 1


async def test_evidence_ordinals_cannot_be_used_to_redirect_a_click():
    async def local(task, target, query):
        assert query.changed_controls == [1]
        assert query.omitted_clicks == [1]
        return planned()

    planner = AppleProvider(local, "test", "native:fixture")
    with pytest.raises(ProviderError, match="invalid choice"):
        await planner.plan(
            "Select once",
            await observation(),
            ["click · VERIFIED"],
            omitted_clicks=(0, 1, 2),
            changed_controls=(1, 3),
        )


@pytest.mark.parametrize(
    "output",
    [
        planned(verb="finish", element=0),
        planned(element=2),
        planned(element=0),
        planned(verb="press"),
        planned(verb="navigate", entry="url"),
        planned(extra="data"),
        planned(element="1"),
        planned(message=""),
        {"step": {}},
    ],
)
async def test_rejects_missing_or_incompatible_choices(output):
    async def local(*args):
        return output

    planner = AppleProvider(local, "test", "native:fixture")
    with pytest.raises(ProviderError, match="invalid choice"):
        await planner.plan("Save", await observation(), [])


async def test_cannot_bypass_the_sealed_preview_or_use_changed_privacy_settings():
    async def unexpected(*args):
        pytest.fail("Unfiltered data was submitted")

    planner = AppleProvider(unexpected, "test", "native:fixture")
    view = await observation()
    with pytest.raises(ProviderError) as error:
        await planner.plan("Read", dict(view), [])
    assert error.value.code == "privacy"
    view["elements"][0]["text"] = "Changed"
    with pytest.raises(ProviderError) as error:
        await planner.plan("Read", view, [])
    assert error.value.code == "privacy"
    assert not planner.metrics["llm_calls"]


async def test_native_planner_cancellation():
    started = asyncio.Event()

    async def local(*args):
        started.set()
        await asyncio.Future()

    planner = AppleProvider(local, "test", "native:fixture")
    result = asyncio.create_task(planner.plan("Read", await observation(), []))
    await asyncio.wait_for(started.wait(), 2)
    result.cancel()
    with pytest.raises(asyncio.CancelledError):
        await result
    await planner.close()
