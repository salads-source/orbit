"""Explicit current-tab requests through a real local bridge and synthetic Chrome peers."""

from __future__ import annotations

import asyncio
import hashlib
import json
import tempfile
import time
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from pathlib import Path
from urllib.parse import urlsplit
from uuid import uuid4

import pytest
from pydantic import ValidationError
from test_browser_hub import EXTENSION_ORIGIN, Host, register, view
from test_browser_intervention import interrupt, observe, request

from orbit.agent.service import Service
from orbit.browser.wire import INBOUND, OUTBOUND, Current, www_alias
from orbit.contracts import TargetLost
from orbit.ipc.control import Fault, Packet, encode
from orbit.ipc.methods import CancelCurrent, CurrentTab
from orbit.storage.db import Store

TOKEN = "4" * 64
ORIGIN = "https://example.test"
ALIAS = "https://www.example.test"
OTHER = "https://restricted.test:8443"
type Connected = tuple[Service, Host]


def binding(host: Host, **changes: object) -> Packet:
    return {
        "id": host.bid,
        "browser_id": host.browser,
        "tab_id": 7,
        "window_id": 9,
        "cdp_target_id": "fixture",
        "session_id": str(uuid4()),
        "generation": 1,
        "origin": ORIGIN,
        **changes,
    }


@pytest.fixture
async def service(tmp_path: Path) -> AsyncIterator[tuple[Service, Path]]:
    with tempfile.TemporaryDirectory(dir="/tmp") as temp:
        root = Path(temp)
        app = Service(root / "control", TOKEN, Store(root / "state.sqlite"))
        await app.open()
        profile = tmp_path / "temporary profile"
        try:
            yield app, await register(root / "browser.sock", profile)
        finally:
            await app.close()
            await register(root / "browser.sock", profile, True)


@asynccontextmanager
async def chrome(launcher: Path, version: str | None = "0.1.2") -> AsyncIterator[Host]:
    process = await asyncio.create_subprocess_exec(
        str(launcher),
        EXTENSION_ORIGIN,
        stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE,
    )
    try:
        host = Host(process)
        fields = {"extension_version": version} if version is not None else {}
        await host.send("hello", browser_id=host.browser, **fields)
        assert json.loads(await host.read()) == {"version": 1, "type": "ready"}
        yield host
    finally:
        assert process.stdin
        process.stdin.close()
        await asyncio.wait_for(process.wait(), 5)


@pytest.fixture
async def connected(service: tuple[Service, Path]) -> AsyncIterator[Connected]:
    app, launcher = service
    async with chrome(launcher) as host:
        yield app, host


async def begin(
    app: Service,
    host: Host,
    *origins: str,
    open_url: str | None = None,
    selection_id: str | None = None,
) -> tuple[asyncio.Task[Packet], Current]:
    start = int(time.time() * 1000)
    destination = {"open_url": open_url} if open_url else {}
    params: Packet = {"allowed_origins": list(origins), **destination}
    if selection_id:
        params["selection_id"] = selection_id
    pending = asyncio.create_task(app.dispatch("current_tab", params))
    raw = await host.read()
    current = Current.model_validate_json(raw)
    assert current.request_id != selection_id
    assert current.selection_id == selection_id
    assert set(json.loads(raw)) == {
        "type",
        "version",
        "deadline_ms",
        "request_id",
        "origin_digests",
        *destination,
        *(["selection_id"] if selection_id else []),
    }
    assert current.open_url == open_url
    assert current.origin_digests == [
        hashlib.sha256(origin.encode()).hexdigest() for origin in sorted(set(origins))
    ]
    timeout_ms = 10_000 if open_url else 5500
    assert start + timeout_ms <= current.deadline_ms <= int(time.time() * 1000) + timeout_ms
    return pending, current


async def cancelled(host: Host, current: Current) -> None:
    assert json.loads(await host.read()) == {
        "version": 1,
        "type": "cancel_current",
        "request_id": current.request_id,
    }


async def select(app: Service, host: Host) -> Packet:
    pending, current = await begin(app, host, OTHER, ORIGIN, ORIGIN)
    await host.send("selected", request_id=current.request_id, binding=binding(host))
    return await pending


def test_current_and_selected_are_narrow_protocol_messages() -> None:
    access = {"type": "access", "version": 1, "current": True, "open_sites": False}
    assert INBOUND.validate_python(access).model_dump() == access
    for invalid_flag in (
        {"profile": "private"},
        {"origin": ORIGIN},
        {"current": 1},
        {"open_sites": "yes"},
    ):
        with pytest.raises(ValidationError):
            INBOUND.validate_python({**access, **invalid_flag})
    envelope = {"type": "selected", "version": 1, "request_id": str(uuid4())}
    existing = {"binding_id": str(uuid4())}
    for invalid in (
        {},
        {"binding": None},
        {"binding_id": False},
        {"error": "raw URL"},
        {**existing, "error": "changed"},
        {**existing, "binding": None},
        {**existing, "url": "secret"},
        {**existing, "request_id": "no"},
        {**existing, "version": True},
        {**existing, "version": 1.0},
    ):
        with pytest.raises(ValidationError):
            INBOUND.validate_json(json.dumps({**envelope, **invalid}))
    current = {**envelope, "type": "current", "origin_digests": [], "deadline_ms": 1}
    assert isinstance(OUTBOUND.validate_json(json.dumps(current)), Current)
    for bad_command in (
        {"tab_id": 1},
        {"origin_digests": [ORIGIN]},
        {"origin_digests": ["0" * 64] * 257},
        {"deadline_ms": True},
    ):
        with pytest.raises(ValidationError):
            OUTBOUND.validate_json(json.dumps({**current, **bad_command}))


def test_ui_must_explicitly_supply_a_bounded_canonical_scope() -> None:
    assert CurrentTab(allowed_origins=[]).allowed_origins == []
    for invalid in (
        {},
        {"allowed_origins": None},
        {"allowed_origins": [ORIGIN] * 257},
        {"allowed_origins": [ORIGIN, ORIGIN + "/path"]},
        {"allowed_origins": ["https://EXAMPLE.test"]},
        {"allowed_origins": ["https://127.1"]},
        {"allowed_origins": ["https://xn--a.test"]},
        {"allowed_origins": [ORIGIN + ":443"]},
        {"allowed_origins": ["file:///"]},
        {"allowed_origins": [], "tab_id": 7},
        {"allowed_origins": [], "selection_id": False},
    ):
        with pytest.raises(ValidationError):
            CurrentTab.model_validate(invalid)


def test_cancellation_ids_are_distinct_between_control_and_browser_channels() -> None:
    request_id = str(uuid4())
    selection_id = str(uuid4())
    cancel = {"version": 1, "type": "cancel_current", "request_id": request_id}
    assert OUTBOUND.validate_python(cancel).type == "cancel_current"
    with pytest.raises(ValidationError):
        OUTBOUND.validate_python({**cancel, "selection_id": selection_id})
    with pytest.raises(ValidationError):
        INBOUND.validate_python(cancel)
    assert CancelCurrent(selection_id=selection_id).selection_id == selection_id
    for bad in ({}, {"selection_id": ""}, {"selection_id": None}, {"request_id": request_id}):
        with pytest.raises(ValidationError):
            CancelCurrent.model_validate(bad)


async def test_public_binding_reuses_the_original_session_and_lease(connected: Connected) -> None:
    app, host = connected
    public = await select(app, host)
    assert public == {"id": host.bid, "tab_id": 7, "window_id": 9, "origin": ORIGIN}
    assert app.snapshot()["bindings"] == [public] and not app.pool.tasks
    lease = app.hub.bind("chrome:" + host.bid, "fixture")
    pending, current = await begin(app, host)
    await host.send("selected", request_id=current.request_id, binding_id=host.bid)
    assert await pending == public
    with pytest.raises(TargetLost):
        app.hub.bind(lease.target, "another")
    await observe(host, lease)
    pending, current = await begin(app, host, OTHER)
    await host.send("selected", request_id=current.request_id, binding_id=host.bid)
    with pytest.raises(Fault, match="permissions"):
        await pending
    assert app.hub.bindings == [public]
    await observe(host, lease)


async def test_failures_reveal_no_page_data_and_revokes_only_new_bindings(
    connected: Connected,
) -> None:
    app, host = connected
    for error, hint in (
        ("disabled", "Use current tab"),
        ("restricted", "permissions"),
        ("changed", "changed"),
        ("unavailable", "regular Chrome tab"),
    ):
        pending, current = await begin(app, host)
        await host.send("selected", request_id=current.request_id, error=error)
        with pytest.raises(Fault, match=hint):
            await pending
    for change in ({"origin": OTHER}, {"browser_id": str(uuid4())}):
        host.bid = str(uuid4())
        pending, current = await begin(app, host, ORIGIN)
        await host.send("selected", request_id=current.request_id, binding=binding(host, **change))
        with pytest.raises(Fault) as fault:
            await pending
        assert OTHER not in fault.value.message and host.bid not in fault.value.message
        await request(host, "revoke")
    assert not app.hub.bindings


async def test_absent_outdated_and_multiple_profiles_fail_closed(
    service: tuple[Service, Path],
) -> None:
    app, launcher = service
    with pytest.raises(Fault, match="Connect"):
        await app.dispatch("current_tab", {"allowed_origins": []})
    for version in (None, "0.1.1"):
        async with chrome(launcher, version) as old:
            with pytest.raises(Fault, match="Update"):
                await app.dispatch("current_tab", {"allowed_origins": []})
            # Sending an unsupported packet would displace this first observation.
            assigned = asyncio.Event()
            app.hub.on_change = assigned.set
            await old.send("assigned", binding=binding(old))
            await asyncio.wait_for(assigned.wait(), 2)
            await observe(old, app.hub.bind("chrome:" + old.bid, "manual"))
    async with chrome(launcher) as first:
        pending, current = await begin(app, first)
        async with chrome(launcher) as second:
            with pytest.raises(Fault):
                await asyncio.wait_for(pending, 1)
            await cancelled(first, current)
            with pytest.raises(Fault, match="profile"):
                await app.dispatch("current_tab", {"allowed_origins": []})
            for wrong in (second, first):
                await wrong.send("selected", request_id=current.request_id, binding=binding(wrong))
                await request(wrong, "revoke")
            assert not app.hub.bindings
        pending, current = await begin(app, first)
    with pytest.raises(Fault):
        await asyncio.wait_for(pending, 1)


async def test_wrong_duplicate_and_late_results_cannot_retarget(connected: Connected) -> None:
    app, host = connected
    pending, current = await begin(app, host)
    with pytest.raises(Fault, match="already"):
        await app.dispatch("current_tab", {"allowed_origins": []})
    await host.send("selected", request_id=str(uuid4()), binding=binding(host))
    await request(host, "revoke")
    assert not app.hub.bindings and not pending.done()
    host.bid = str(uuid4())
    new = binding(host)
    await host.send("selected", request_id=current.request_id, binding=new)
    public = await pending
    # A duplicate received after publication must not revoke the good session.
    await host.send("selected", request_id=current.request_id, binding=new)
    await observe(host, app.hub.bind("chrome:" + host.bid, "fixture"))
    assert app.hub.bindings == [public]
    await app.hub.unassign(host.bid)
    await request(host, "revoke")
    for result in ({"binding_id": host.bid}, {"binding": new}):
        pending, current = await begin(app, host)
        await host.send("selected", request_id=current.request_id, **result)
        with pytest.raises(Fault):
            await pending
        if "binding" in result:
            await request(host, "revoke")
        assert not app.hub.bindings


async def test_release_and_takeover_during_the_request_invalidate_the_choice(
    connected: Connected,
) -> None:
    app, host = connected
    for kind in ("released", "interrupted", "unassign"):
        host.bid = str(uuid4())
        pending, current = await begin(app, host)
        if kind == "unassign":
            await app.dispatch(kind, {"binding_id": host.bid})
        else:
            fields = {"intervention_id": str(uuid4())} if kind == "interrupted" else {}
            await host.send(kind, binding_id=host.bid, **fields)
        await host.send("selected", request_id=current.request_id, binding=binding(host))
        with pytest.raises(Fault, match="changed"):
            await pending
        await request(host, "revoke")
        assert not app.hub.bindings

    host.bid = str(uuid4())
    await select(app, host)
    pending, current = await begin(app, host)
    await host.send("released", binding_id=host.bid)
    await host.send("selected", request_id=current.request_id, binding_id=host.bid)
    with pytest.raises(Fault, match="changed"):
        await pending
    assert not app.hub.bindings


async def test_duplicate_takeover_invalidates_inflight_observation(connected: Connected) -> None:
    app, host = connected
    await select(app, host)
    lease = app.hub.bind("chrome:" + host.bid, "owner")
    token = await interrupt(host, lease)
    lease.authorize_observation()
    pending = asyncio.create_task(lease.observe())
    raw = await request(host, "observe", token)
    await host.send("interrupted", binding_id=host.bid, intervention_id=token)
    await host.reply(raw, view(host).model_dump())
    with pytest.raises(TargetLost, match="changed"):
        await pending
    with pytest.raises(TargetLost):
        await lease.observe()
    lease.authorize_observation()
    # Even if the user authorizes the repeated token immediately, the old
    # pending frame predates that gesture and must not consume the approval.
    duplicate = asyncio.Event()
    lease.on_intervention = duplicate.set
    pending = asyncio.create_task(lease.observe())
    raw = await request(host, "observe", token)
    await host.send("interrupted", binding_id=host.bid, intervention_id=token)
    await asyncio.wait_for(duplicate.wait(), 1)
    lease.authorize_observation()
    await host.reply(raw, view(host).model_dump())
    with pytest.raises(TargetLost, match="changed"):
        await pending
    await observe(host, lease, token)


async def test_withdrawn_request_never_leaves_a_new_attachment(
    connected: Connected, monkeypatch: pytest.MonkeyPatch
) -> None:
    app, host = connected
    for event in ("cancel", "pause_all", "clear_history", "timeout"):
        host.bid = str(uuid4())
        if event == "timeout":
            monkeypatch.setattr("orbit.browser.hub._CURRENT_MS", 80)
            pending = asyncio.create_task(app.dispatch("current_tab", {"allowed_origins": []}))
            current = Current.model_validate_json(await host.read())
            with pytest.raises(Fault, match="timed out"):
                await asyncio.wait_for(pending, 1)
        else:
            pending, current = await begin(app, host)
            if event == "cancel":
                pending.cancel()
                with pytest.raises(asyncio.CancelledError):
                    await pending
            else:
                await app.dispatch(event, {})
                with pytest.raises(Fault):
                    await asyncio.wait_for(pending, 1)
        await cancelled(host, current)
        await host.send("selected", request_id=current.request_id, binding=binding(host))
        await request(host, "revoke")
        assert not app.hub.bindings


async def test_control_stop_preempts_selection_and_rejects_late_reply(connected: Connected) -> None:
    app, host = connected
    app.maintaining = True
    with pytest.raises(Fault, match="cleanup"):
        await app.dispatch("current_tab", {"allowed_origins": []})
    app.maintaining = False
    async with app.control:
        r, w = await asyncio.open_unix_connection(app.control.path)
        try:
            w.write(encode({"id": 1, "method": "hello", "params": {"version": 1, "token": TOKEN}}))
            assert json.loads(await r.readline())["result"] == {"version": 1}
            w.write(encode({"id": 2, "method": "current_tab", "params": {"allowed_origins": []}}))
            current = Current.model_validate_json(await host.read())
            w.write(encode({"id": 3, "method": "stop", "params": {}}))
            replies: dict[int, Packet] = {}
            async with asyncio.timeout(1):
                while len(replies) < 2:
                    reply = json.loads(await r.readline())
                    if "id" in reply:
                        replies[reply["id"]] = reply
            assert app.pool.stopped and replies[3]["result"] == {}
            assert "error" in replies[2]
            await cancelled(host, current)
            with pytest.raises(Fault, match="Emergency stop"):
                await app.dispatch("current_tab", {"allowed_origins": []})
            await host.send("selected", request_id=current.request_id, binding=binding(host))
            await request(host, "revoke")
            assert not app.hub.bindings
        finally:
            w.close()
            await w.wait_closed()


def open_packet(url: str, origins: list[str]) -> Packet:
    return {
        "type": "current",
        "version": 1,
        "deadline_ms": 2,
        "request_id": str(uuid4()),
        "origin_digests": [hashlib.sha256(o.encode()).hexdigest() for o in origins],
        "open_url": url,
    }


def test_new_tab_requires_an_exact_canonical_destination_on_both_channels() -> None:
    for origin, path in (
        (ORIGIN, ""),
        (ORIGIN, "/"),
        (OTHER, "/sample-work/with%20spaces"),
        ("http://127.0.0.1:38192", "/fixture-token/"),
    ):
        url = origin + path
        assert CurrentTab(allowed_origins=[origin], open_url=url).open_url == url
        assert Current.model_validate(open_packet(url, [origin])).open_url == url

    for scope in ([], [OTHER], [ORIGIN, OTHER], [ORIGIN, ORIGIN]):
        with pytest.raises(ValidationError):
            CurrentTab(allowed_origins=scope, open_url=ORIGIN)
        with pytest.raises(ValidationError):
            Current.model_validate(open_packet(ORIGIN, scope))

    for url in (
        ORIGIN + "?",
        ORIGIN + "/folder?key=secret",
        ORIGIN + "#",
        ORIGIN + "/a#b",
        ORIGIN + "/%2E./file",
        ORIGIN + "/%5c",
        ORIGIN + "/%00",
        ORIGIN + "/%ff",
        ORIGIN + "/%z7",
        ORIGIN + "/a b",
        ORIGIN + "/\t",
        ORIGIN + "/\x7f",
        ORIGIN + "/\\other",
        ORIGIN + "/" * 2049,
        "https://@example.test/",
        "https://:secret@example.test",
        "https://user@example.test",
        "https://%65xample.test/path",
        "https://EXAMPLE.test/",
        "https://example.test:443/",
        "https://example.test:00443/",
        "https://example.test:0/",
        "https://chromewebstore.google.com/",
        "https://chromewebstore.google.com:8443/detail/item",
        "https://chrome.google.com/webstore",
        "https://chrome.google.com/webstore/detail/item",
        "https://0x7f000001/",
        "https://xn--a.test/",
        "https://127.1/",
        "https://a..test/",
        "http://example.test/",
        "http://localhost:8000/",
        "http://127.0.0.1/",
        "http://127.0.0.2:8000/",
        "file:///fixture",
    ):
        parsed = urlsplit(url)
        scope = [f"{parsed.scheme}://{parsed.netloc}"]
        with pytest.raises(ValidationError) as error:
            CurrentTab(allowed_origins=scope, open_url=url)
        assert "secret" not in str(error.value)
        with pytest.raises(ValidationError):
            Current.model_validate(open_packet(url, scope))


def test_only_canonical_bare_https_root_is_eligible_for_an_explicit_www_pair() -> None:
    for url, alias in (
        (ORIGIN, ALIAS),
        (ORIGIN + "/", ALIAS),
        ("https://a.co", "https://www.a.co"),
        ("https://fixture-123.org/", "https://www.fixture-123.org"),
    ):
        assert www_alias(url) == alias
        base = url.removesuffix("/")
        for grants in ([base], [base, alias], [alias, base]):
            control = CurrentTab(allowed_origins=grants, open_url=url)
            browser = Current.model_validate(open_packet(url, grants))
            assert control.allowed_origins == grants
            assert browser.origin_digests == open_packet(url, grants)["origin_digests"]

    for url in (
        ORIGIN + "/private",
        ORIGIN + "/.",
        ORIGIN + "//",
        ORIGIN + "?",
        ORIGIN + "#fragment",
        ORIGIN + ":443/",
        OTHER,
        "https://a.b",
        "https://a.b1",
        "https://www.test",
        ALIAS,
        "https://sub.example.test",
        "https://127.0.0.1",
        "https://[::1]",
        "http://example.test/",
        "http://127.0.0.1:8010/",
        "HTTPS://example.test",
        "https://EXAMPLE.test",
        "https://user@example.test",
        "https://@example.test",
        "https://%65xample.test",
        "https://-example.test",
        "https://example-.test",
        "https://xn--a.test",
        "https://" + "a" * 64 + ".test",
        "https://example.test\n",
    ):
        assert www_alias(url) is None
        parsed = urlsplit(url)
        base = parsed.scheme + "://" + parsed.netloc
        grants = [base, "https://www." + parsed.netloc]
        with pytest.raises(ValidationError):
            CurrentTab(allowed_origins=grants, open_url=url)
        with pytest.raises(ValidationError):
            Current.model_validate(open_packet(url, grants))


def test_new_tab_does_not_infer_or_broaden_an_alias_grant() -> None:
    for grants in (
        [ALIAS],
        [ALIAS, ALIAS],
        [ORIGIN, ORIGIN, ALIAS],
        [ORIGIN, ALIAS, OTHER],
        [ORIGIN, "https://example.test.evil.test"],
        [ORIGIN, "https://shop.example.test"],
        [ORIGIN, "https://WWW.example.test"],
        [ORIGIN, "http://www.example.test"],
        [ORIGIN, "https://@www.example.test"],
        [ORIGIN, ALIAS + "/"],
        [ORIGIN, ALIAS + ":443"],
        [ORIGIN, ALIAS + "?secret"],
        [ORIGIN, ALIAS + "#something"],
        [ORIGIN, ALIAS + ".evil.test"],
    ):
        with pytest.raises(ValidationError):
            CurrentTab(allowed_origins=grants, open_url=ORIGIN)
        with pytest.raises(ValidationError):
            Current.model_validate(open_packet(ORIGIN, grants))
    # Normal foreground-tab selection can still have a broader origin list.
    assert CurrentTab(allowed_origins=[ORIGIN, OTHER, ALIAS]).open_url is None


async def test_initial_redirect_pair_pins_only_the_landing_origin(connected: Connected) -> None:
    app, host = connected
    # The internal caller cannot bypass duplicate checks by deduplicating before hashing.
    with pytest.raises(TargetLost):
        await app.hub.current_tab([ORIGIN, ORIGIN], ORIGIN)
    for grants, landing in (([ORIGIN], ALIAS), ([ORIGIN, ALIAS], OTHER)):
        host.bid = str(uuid4())
        pending, command = await begin(app, host, *grants, open_url=ORIGIN)
        await host.send(
            "selected", request_id=command.request_id, binding=binding(host, origin=landing)
        )
        with pytest.raises(Fault, match="permissions"):
            await pending
        await request(host, "revoke")
        assert not app.hub.bindings
    for landing, outside in ((ORIGIN, ALIAS), (ALIAS, ORIGIN)):
        host.bid = str(uuid4())
        pending, command = await begin(app, host, ALIAS, ORIGIN, open_url=ORIGIN + "/")
        await host.send(
            "selected", request_id=command.request_id, binding=binding(host, origin=landing)
        )
        assert (await pending)["origin"] == landing
        assert app.hub.bindings[0]["origin"] == landing
        lease = app.hub.bind("chrome:" + host.bid, "fixture")
        read = asyncio.create_task(lease.observe())
        await host.reply(
            await request(host, "observe"), {**view(host).model_dump(), "origin": landing}
        )
        assert (await read).origin == landing
        read = asyncio.create_task(lease.observe())
        await host.reply(
            await request(host, "observe"), {**view(host).model_dump(), "origin": outside}
        )
        with pytest.raises(TargetLost):
            await read
        await request(host, "revoke")
        assert not app.hub.bindings


async def test_new_tab_cannot_reuse_an_existing_tab_or_reveal_a_path(connected: Connected) -> None:
    app, host = connected
    path = "/synthetic-private-destination"
    with pytest.raises(ValidationError):
        await app.dispatch("current_tab", {"allowed_origins": [], "open_url": ORIGIN + path})
    prior = await select(app, host)
    lease = app.hub.bind("chrome:" + host.bid, "fixture")
    for fields, message in (
        ({"binding_id": host.bid}, "new tab"),
        ({"error": "disabled"}, "Open sites in new tabs"),
    ):
        pending, current = await begin(app, host, ORIGIN, open_url=ORIGIN + path)
        await host.send("selected", request_id=current.request_id, **fields)
        with pytest.raises(Fault, match=message) as failure:
            await pending
        assert path not in failure.value.message and app.hub.bindings == [prior]
        await observe(host, lease)

    pending, current = await begin(app, host, OTHER, open_url=OTHER + path)
    assert path not in str(current)
    new = binding(host, id=str(uuid4()), tab_id=8, cdp_target_id="new", origin=OTHER)
    await host.send("selected", request_id=current.request_id, binding=new)
    result = await pending
    assert result == {"id": new["id"], "origin": OTHER, "tab_id": 8, "window_id": 9}
    assert app.hub.bindings == [prior, result]
    assert path not in str(app.snapshot())
    await observe(host, lease)


async def test_new_tab_scope_and_freshness_are_rechecked_on_delivery(connected: Connected) -> None:
    app, host = connected
    old = await select(app, host)
    host.bid = str(uuid4())
    pending, current = await begin(app, host, ORIGIN, open_url=ORIGIN)
    redirected = binding(host, tab_id=8, cdp_target_id="new", origin=OTHER)
    await host.send("selected", request_id=current.request_id, binding=redirected)
    with pytest.raises(Fault, match="permissions"):
        await pending
    await request(host, "revoke")
    assert app.hub.bindings == [old]

    host.bid = str(uuid4())
    pending, current = await begin(app, host, ORIGIN, open_url=ORIGIN)
    await host.send("released", binding_id=old["id"])
    await host.send("selected", request_id=current.request_id, binding=binding(host))
    with pytest.raises(Fault, match="new tab"):
        await pending
    await request(host, "revoke")
    assert not app.hub.bindings


async def test_uncertain_new_tab_is_never_retried(
    connected: Connected, monkeypatch: pytest.MonkeyPatch
) -> None:
    app, host = connected
    params = {"allowed_origins": [ORIGIN], "open_url": ORIGIN + "/private"}
    monkeypatch.setattr("orbit.browser.hub._OPEN_MS", 0)
    with pytest.raises(Fault, match="timed out"):
        await app.dispatch("current_tab", {**params, "open_url": ORIGIN + "/expired"})
    monkeypatch.setattr("orbit.browser.hub._OPEN_MS", 80)
    pending = asyncio.create_task(app.dispatch("current_tab", params))
    current = Current.model_validate_json(await host.read())
    assert current.open_url == params["open_url"]
    with pytest.raises(Fault, match="timed out") as failure:
        await asyncio.wait_for(pending, 1)
    assert ORIGIN not in failure.value.message
    await cancelled(host, current)
    await host.send("selected", request_id=current.request_id, binding=binding(host))
    await request(host, "revoke")  # Any second open request would be read here instead.
    assert not app.hub.bindings


async def test_cancel_only_matches_its_own_gesture_and_created_is_opt_in(
    connected: Connected,
) -> None:
    app, host = connected
    first = str(uuid4())
    pending, command = await begin(app, host, ORIGIN, open_url=ORIGIN, selection_id=first)
    assert await app.dispatch("cancel_current", {"selection_id": first}) == {}
    await cancelled(host, command)
    with pytest.raises(Fault):
        await pending
    await host.send("selected", request_id=command.request_id, binding=binding(host))
    await request(host, "revoke")
    assert not app.hub.bindings

    # A prior cancel can arrive before its corresponding scheduled start.
    withdrawn = str(uuid4())
    await app.dispatch("cancel_current", {"selection_id": withdrawn})
    for expired in (withdrawn, first):
        with pytest.raises(Fault, match="ended"):
            await app.dispatch("current_tab", {"allowed_origins": [], "selection_id": expired})

    second = str(uuid4())
    host.bid = str(uuid4())
    pending, command = await begin(app, host, ORIGIN, open_url=ORIGIN, selection_id=second)
    assert await app.dispatch("cancel_current", {"selection_id": first}) == {}
    await host.send(
        "selected", request_id=command.request_id, selection_id=second, binding=binding(host)
    )
    result = await pending
    public = {"id": host.bid, "tab_id": 7, "window_id": 9, "origin": ORIGIN}
    assert result == {**public, "created": True} and result["created"] is True
    assert app.snapshot()["bindings"] == [public]
    # Neither a late cancellation nor a replay of a completed call may
    # detach the new assignment or act on the next gesture.
    await app.dispatch("cancel_current", {"selection_id": second})
    with pytest.raises(Fault, match="ended"):
        await app.dispatch("current_tab", {"allowed_origins": [], "selection_id": second})
    for tag in (str(uuid4()), None):
        pending, command = await begin(app, host, selection_id=tag)
        await app.dispatch("cancel_current", {"selection_id": second})
        await host.send(
            "selected",
            request_id=command.request_id,
            binding_id=host.bid,
            **({"selection_id": tag} if tag else {}),
        )
        result = await pending
        if tag:
            assert result == {**public, "created": False} and result["created"] is False
        else:
            assert result == public
    await observe(host, app.hub.bind("chrome:" + host.bid, "still-authorized"))


async def test_document_pin_is_bound_once_before_any_read(connected: Connected) -> None:
    app, host = connected
    tag = str(uuid4())
    pending, command = await begin(app, host, selection_id=tag)
    await host.send(
        "selected", request_id=command.request_id, binding=binding(host), selection_id=tag
    )
    public = await pending
    assert tag not in json.dumps(public)
    assert tag not in json.dumps(app.snapshot())
    target = "chrome:" + host.bid
    with pytest.raises(TargetLost, match="page changed"):
        app.hub.bind(target, "other", selection_id=str(uuid4()))
    lease = app.hub.bind(target, "intended", selection_id=tag)
    for expected in (tag, None):
        reading = asyncio.create_task(lease.observe())
        cmd = await request(host, "observe")
        assert cmd.selection_id == expected
        await host.reply(cmd, view(host).model_dump())
        await reading
    await lease.close()
    with pytest.raises(TargetLost):
        app.hub.bind(target, "replay", selection_id=tag)


@pytest.mark.parametrize("echo", [None, str(uuid4())])
async def test_selected_without_matching_pin_fails_closed(
    connected: Connected, echo: str | None
) -> None:
    app, host = connected
    pending, command = await begin(app, host, selection_id=str(uuid4()))
    await host.send(
        "selected",
        request_id=command.request_id,
        binding=binding(host),
        **({"selection_id": echo} if echo else {}),
    )
    with pytest.raises(Fault, match="selection"):
        await pending
    assert not app.snapshot()["bindings"]
    await request(host, "revoke")


async def test_batched_control_messages_preempt_a_pending_tab_open(connected: Connected) -> None:
    app, host = connected
    async with app.control:
        r, w = await asyncio.open_unix_connection(app.control.path)
        try:
            w.write(encode({"id": 1, "method": "hello", "params": {"version": 1, "token": TOKEN}}))
            assert json.loads(await r.readline())["result"] == {"version": 1}
            for request_id, method in (
                (2, "pause_all"),
                (4, "cancel_current"),
                (6, "cancel_current"),
            ):
                gesture = {"selection_id": str(uuid4())}
                url = ORIGIN + f"/{request_id}"
                start = encode(
                    {
                        "id": request_id,
                        "method": "current_tab",
                        "params": {**gesture, "allowed_origins": [ORIGIN], "open_url": url},
                    }
                )
                interrupt = encode(
                    {
                        "id": request_id + 1,
                        "method": method,
                        "params": gesture if method == "cancel_current" else {},
                    }
                )
                if request_id == 6:
                    # Earlier coalesced request pairs never reached Chrome.
                    # This pair exercises an already dispatched selection.
                    w.write(start)
                    current = Current.model_validate_json(await host.read())
                    assert current.open_url == url
                    w.write(interrupt)
                    await cancelled(host, current)
                else:
                    w.write(start + interrupt)
                replies: dict[int, Packet] = {}
                async with asyncio.timeout(1):
                    while len(replies) < 2:
                        reply = json.loads(await r.readline())
                        if "id" in reply:
                            replies[reply["id"]] = reply
                assert replies[request_id + 1]["result"] == {}
                assert replies[request_id]["error"]["code"] == -32000
                assert not app.hub.bindings
        finally:
            w.close()
            await w.wait_closed()
