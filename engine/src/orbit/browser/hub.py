"""Private browser socket. A connection can only advertise targets and answer its own requests."""

from __future__ import annotations

import asyncio
import hashlib
import hmac
import os
import secrets
import time
from collections import deque
from collections.abc import Callable
from contextlib import suppress
from dataclasses import dataclass, field
from pathlib import Path
from typing import Literal
from uuid import uuid4

from orbit.contracts import Action, BrowserReceipt, RawView, Receipt, Stale, TargetLost
from orbit.ipc.control import check_dir, same_user
from orbit.privacy import Policy, PrivacyBlocked

from .wire import (
    CAPABILITIES,
    INBOUND,
    MAX_TO_HOST,
    Access,
    Assigned,
    Auth,
    Binding,
    CancelCurrent,
    Command,
    Current,
    Fault,
    Hello,
    Interrupted,
    Learning,
    Ready,
    Released,
    Result,
    Selected,
    host_token,
    validate_opening_scope,
    web_origin,
)

type Answer = RawView | Receipt | Fault
type Operation = Literal["observe", "execute", "release", "revoke", "learn", "forget"]
_CURRENT_MS = 5500
_REPLY_TIMEOUT = 6.0
_MAX_SPEECH_MS = 90_000
_OPEN_MS = 10000
_SELECTION_FAILURE = {
    "disabled": "Open the Orbit extension once and turn on Use current tab.",
    "unavailable": "Open a regular Chrome tab with a website and try again.",
    "changed": "The Chrome target changed. Return to the intended tab and try again.",
    "restricted": "Check the website permissions in Orbit and Chrome.",
}
_OPEN_FAILURE = {
    "disabled": "Enable “Open sites in new tabs” in the Orbit extension for Chrome.",
    "unavailable": "Chrome could not open a new background tab. Check Chrome before continuing.",
    "changed": "The new tab changed or closed. Check Chrome before continuing.",
    "restricted": _SELECTION_FAILURE["restricted"],
}


@dataclass
class _Peer:
    writer: asyncio.StreamWriter
    browser_id: str
    extension_version: str | None
    access: Access | None = None
    pending: dict[str, tuple[str, asyncio.Future[Answer]]] = field(default_factory=dict)
    retired: deque[str] = field(default_factory=lambda: deque(maxlen=64))

    def send(self, packet: Command | Ready | Current | CancelCurrent) -> None:
        if self.writer.is_closing() or self.writer.transport.get_write_buffer_size() > 256_000:
            self.writer.close()
            raise TargetLost("Browser transport is unavailable.")
        self.writer.write(packet.model_dump_json(exclude_none=True).encode() + b"\n")


@dataclass
class _Tab:
    peer: _Peer
    binding: Binding
    lease: ChromeBackend | None = None
    learning: bool = False
    intervention: str | None = None
    # A pending pin has no access on its own. It binds one start to the
    # selected document until the extension has checked the first observation.
    selection_id: str | None = None


@dataclass(slots=True)
class _Selection:
    peer: _Peer
    request_id: str
    selection_id: str | None
    reply: asyncio.Future[Selected | None]
    guarded: bool = False
    sent: bool = False
    invalidated: set[str] = field(default_factory=set)


def _public(binding: Binding) -> dict[str, str | int]:
    return binding.model_dump(include={"id", "tab_id", "window_id", "origin"})


class BrowserHub:
    """Each tab gets one task lease and one pinned debugger attachment."""

    def __init__(self) -> None:
        self._server: asyncio.AbstractServer | None = None
        self._path: Path | None = None
        self._token = ""
        self._peers: dict[str, _Peer] = {}
        self._tabs: dict[str, _Tab] = {}
        self._selection: _Selection | None = None
        self._gesture_ids: deque[str] = deque(maxlen=512)
        self._connections: set[asyncio.StreamWriter] = set()
        self.on_change: Callable[[], None] | None = None

    def _changed(self) -> None:
        if self.on_change:
            self.on_change()

    @property
    def connected(self) -> bool:
        return bool(self._peers)

    @property
    def status(self) -> dict[str, str | int | None] | None:
        if not self._peers:
            return None
        if len(self._peers) != 1:
            return {"profiles": len(self._peers)}
        peer = next(iter(self._peers.values()))
        return {
            "profiles": 1,
            "extension_version": peer.extension_version,
            "current": peer.access.current if peer.access else None,
            "open_sites": peer.access.open_sites if peer.access else None,
        }

    @property
    def bindings(self) -> list[dict[str, str | int]]:
        return [_public(tab.binding) for tab in self._tabs.values()]

    def _publish(self, peer: _Peer, binding: Binding) -> None:
        if (
            len(self._tabs) >= 32
            or binding.browser_id != peer.browser_id
            or binding.id in self._tabs
            or binding.id in peer.retired
            or any(
                t.peer is peer
                and (
                    t.binding.tab_id == binding.tab_id or t.binding.session_id == binding.session_id
                )
                for t in self._tabs.values()
            )
        ):
            raise TargetLost("The Chrome assignment conflicts with another tab.")
        self._tabs[binding.id] = _Tab(peer, binding)
        self._changed()

    def cancel_selection(self, selection_id: str | None = None) -> None:
        """Only internal stop paths can invalidate an untagged or unrelated gesture."""
        if selection_id is not None and selection_id not in self._gesture_ids:
            # A UI cancellation may beat the corresponding async IPC call.
            self._gesture_ids.append(selection_id)
        pending = self._selection
        if not pending or (selection_id is not None and selection_id != pending.selection_id):
            return
        self._selection = None
        if pending.sent and (not pending.reply.done() or pending.reply.cancelled()):
            with suppress(TargetLost, OSError):
                pending.peer.send(
                    CancelCurrent(version=1, type="cancel_current", request_id=pending.request_id)
                )
        if not pending.reply.done():
            pending.reply.set_result(None)

    def _invalidate(self, peer: _Peer, binding_id: str) -> None:
        # A release or takeover can arrive immediately before a selection
        # result, while the new attachment is still absent from the tab list.
        pending = self._selection
        if pending and pending.peer is peer:
            if len(pending.invalidated) >= 32:
                self.cancel_selection()
            else:
                pending.invalidated.add(binding_id)

    def _discard_new(self, peer: _Peer, binding: Binding) -> None:
        # A duplicate reply must never detach an already published assignment.
        current = self._tabs.get(binding.id)
        if current and current.peer is peer:
            return
        self._invalidate(peer, binding.id)
        peer.retired.append(binding.id)
        with suppress(TargetLost, OSError):
            peer.send(_packet(_Tab(peer, binding), "revoke"))

    def _selected(self, peer: _Peer, packet: Selected) -> None:
        pending = self._selection
        if (
            pending
            and pending.sent
            and pending.peer is peer
            and packet.request_id == pending.request_id
        ):
            if not pending.reply.done():
                pending.reply.set_result(packet)
                return
            # Two results before delivery are ambiguous, including a success
            # followed by an error. The waiting coroutine cleans up the first.
            self.cancel_selection()
        if packet.binding:
            self._discard_new(peer, packet.binding)

    async def current_tab(
        self,
        allowed_origins: list[str],
        open_url: str | None = None,
        selection_id: str | None = None,
        unchanged_since_ms: int | None = None,
    ) -> dict[str, str | int]:
        """Resolve a single explicit desktop invocation, without observing the page."""
        if selection_id is not None:
            if selection_id in self._gesture_ids:
                raise TargetLost("This Chrome selection has ended. Check Chrome before continuing.")
            self._gesture_ids.append(selection_id)
        if not self._peers:
            raise TargetLost("Connect the Orbit extension in Chrome first.")
        if len(self._peers) != 1:
            raise TargetLost("Connect only the Chrome profile you want to use.")
        peer = next(iter(self._peers.values()))
        version = tuple(int(n) for n in (peer.extension_version or "0").split("."))
        guarded = unchanged_since_ms is not None
        if version[0] != 0 or version < ((0, 1, 6) if guarded else (0, 1, 2)):
            raise TargetLost("Update and reload the Orbit extension in Chrome.")
        if self._selection:
            raise TargetLost("Orbit is already checking a Chrome tab.")
        fresh = open_url is not None
        if open_url is not None:
            try:
                validate_opening_scope(open_url, allowed_origins)
            except ValueError:
                raise TargetLost(_OPEN_FAILURE["restricted"]) from None
        prior = [tab.binding for tab in self._tabs.values() if fresh and tab.peer is peer]
        scope = frozenset(allowed_origins)
        loop = asyncio.get_running_loop()
        timeout_ms = _OPEN_MS if fresh else _CURRENT_MS
        started = loop.time()
        wall_ms = int(time.time() * 1000)
        expires = started + timeout_ms / 1000

        def check_continuity() -> None:
            if unchanged_since_ms is None:
                return
            if not peer.access or not peer.access.current:
                raise TargetLost(_SELECTION_FAILURE["disabled"])
            now_ms = int(time.time() * 1000)
            if (
                fresh
                or not selection_id
                or type(unchanged_since_ms) is not int
                or not 0 <= now_ms - unchanged_since_ms <= _MAX_SPEECH_MS
                or abs(now_ms - wall_ms - 1000 * (loop.time() - started)) > 100
            ):
                raise TargetLost(_SELECTION_FAILURE["changed"])

        check_continuity()
        command = Current(
            version=1,
            type="current",
            request_id=str(uuid4()),
            selection_id=selection_id,
            deadline_ms=wall_ms + timeout_ms,
            unchanged_since_ms=unchanged_since_ms,
            origin_digests=[hashlib.sha256(o.encode()).hexdigest() for o in sorted(scope)],
            open_url=open_url,
        )
        pending = _Selection(
            peer, command.request_id, selection_id, loop.create_future(), guarded=guarded
        )
        self._selection = pending
        accepted = False
        try:
            # Give already-buffered controls priority over a new network effect.
            await asyncio.sleep(0)
            if self._selection is not pending:
                raise TargetLost("Chrome selection ended. Check Chrome before continuing.")
            # A laptop can suspend between the gesture and this event-loop turn.
            if loop.time() >= expires or time.time() * 1000 >= command.deadline_ms:
                raise TimeoutError
            check_continuity()
            peer.send(command)
            pending.sent = True
            async with asyncio.timeout_at(expires):
                answer = await pending.reply
            if (
                answer is None
                or self._selection is not pending
                or self._peers.get(peer.browser_id) is not peer
                or len(self._peers) != 1
                or peer.writer.is_closing()
            ):
                raise TargetLost("Chrome selection ended. Check Chrome before continuing.")
            if loop.time() >= expires or time.time() * 1000 >= command.deadline_ms:
                raise TimeoutError
            if answer.error:
                errors = _OPEN_FAILURE if fresh else _SELECTION_FAILURE
                raise TargetLost(errors[answer.error])
            check_continuity()
            if (
                answer.selection_id != selection_id
                or answer.unchanged_since_ms != unchanged_since_ms
            ):
                raise TargetLost(
                    "Chrome did not confirm the page selection. Check the extension and try again."
                )
            # Opening a site cannot reuse a live assignment, even if Chrome
            # released it while this command was in flight.
            if fresh and (
                not answer.binding
                or any(
                    old.tab_id == answer.binding.tab_id
                    or old.session_id == answer.binding.session_id
                    or old.cdp_target_id == answer.binding.cdp_target_id
                    for old in prior
                )
            ):
                raise TargetLost(
                    "Chrome did not provide a new tab. Check Chrome before continuing."
                )
            if answer.binding:
                binding = answer.binding
            else:
                existing = self._tabs.get(answer.binding_id or "")
                if not existing or existing.peer is not peer:
                    raise TargetLost(_SELECTION_FAILURE["changed"])
                binding = existing.binding
            if binding.id in pending.invalidated:
                raise TargetLost(_SELECTION_FAILURE["changed"])
            if scope and binding.origin not in scope:
                raise TargetLost(_SELECTION_FAILURE["restricted"])
            if answer.binding:
                self._publish(peer, binding)
            self._tabs[binding.id].selection_id = selection_id
            accepted = True
            result = _public(binding)
            if selection_id is not None:
                result["created"] = answer.binding is not None
            return result
        except TimeoutError:
            if fresh:
                raise TargetLost(
                    "Opening the tab timed out. Check Chrome before continuing."
                ) from None
            raise TargetLost("Chrome selection timed out. Check the tab and try again.") from None
        except OSError:
            raise TargetLost("The Chrome connection ended. Reconnect the extension.") from None
        finally:
            if self._selection is pending:
                # Task cancellation and timeout cancel the awaited future;
                # Chrome still needs its own targeted stop packet.
                self.cancel_selection()
            if not accepted and pending.reply.done() and not pending.reply.cancelled():
                unused = pending.reply.result()
                if unused and unused.binding:
                    self._discard_new(peer, unused.binding)

    async def start(self, path: Path) -> None:
        if self._server:
            raise RuntimeError("Browser hub is already listening.")
        check_dir(path.parent)
        self._path = path
        self._token = secrets.token_hex(32)
        self._server = await asyncio.start_unix_server(
            self._accept, path=path, limit=MAX_TO_HOST + 1
        )
        os.chmod(path, 0o600)
        auth_path = host_token(path)
        temp = auth_path.with_name(uuid4().hex)
        with os.fdopen(os.open(temp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "w") as f:
            f.write(self._token)
        temp.replace(auth_path)

    async def _accept(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        peer = None
        try:
            if (
                not self._server
                or not self._server.is_serving()
                or len(self._connections) >= 8
                or not same_user(writer.get_extra_info("socket"))
            ):
                return
            self._connections.add(writer)
            async with asyncio.timeout(4):
                auth = Auth.model_validate_json(await reader.readline())
                if not hmac.compare_digest(self._token, auth.token):
                    return
                hello = Hello.model_validate_json(await reader.readline())
                if (
                    hello.browser_id in self._peers
                    or not self._server
                    or not self._server.is_serving()
                ):
                    return
            self.cancel_selection()  # A second profile makes the current tab ambiguous.
            peer = _Peer(writer, hello.browser_id, hello.extension_version)
            self._peers[hello.browser_id] = peer
            peer.send(Ready(version=1, type="ready"))
            self._changed()
            while (line := await reader.readline()) and not writer.is_closing():
                if len(line) > MAX_TO_HOST or not line.endswith(b"\n"):
                    return
                packet = INBOUND.validate_json(line)
                if isinstance(packet, Assigned):
                    self._publish(peer, packet.binding)
                elif isinstance(packet, Access):
                    selection = self._selection
                    if (
                        selection
                        and selection.guarded
                        and selection.peer is peer
                        and not packet.current
                    ):
                        self.cancel_selection()
                    if peer.access != packet:
                        peer.access = packet
                        self._changed()
                elif isinstance(packet, Selected):
                    self._selected(peer, packet)
                elif isinstance(packet, Released):
                    self._invalidate(peer, packet.binding_id)
                    tab = self._tabs.get(packet.binding_id)
                    if tab and tab.peer is peer:
                        self._remove(tab)
                    elif not tab:
                        peer.retired.append(packet.binding_id)
                elif isinstance(packet, Interrupted):
                    self._invalidate(peer, packet.binding_id)
                    tab = self._tabs.get(packet.binding_id)
                    if tab and tab.peer is peer:
                        if tab.learning:
                            self._revoke(tab)
                        else:
                            tab.intervention = packet.intervention_id
                            tab.selection_id = None
                            if tab.lease:
                                tab.lease.intervene()
                            self._changed()
                elif isinstance(packet, Result):
                    pending = peer.pending.pop(packet.request_id, None)
                    if pending and not pending[1].done():
                        pending[1].set_result(
                            packet.answer if pending[0] == packet.binding_id else Fault(code="lost")
                        )
                    del pending
                else:
                    return
                # An idle native connection must not pin the previous raw frame.
                del packet, line
        except (OSError, TimeoutError, ValueError, TargetLost):
            pass
        finally:
            if peer and self._peers.get(peer.browser_id) is peer:
                if self._selection and self._selection.peer is peer:
                    self.cancel_selection()
                self._peers.pop(peer.browser_id, None)
                for current in list(self._tabs.values()):
                    if current.peer is peer:
                        self._remove(current)
                self._changed()
            self._connections.discard(writer)
            writer.close()
            with suppress(OSError):
                await writer.wait_closed()

    def _remove(self, tab: _Tab) -> None:
        if self._tabs.get(tab.binding.id) is not tab:
            return
        self._tabs.pop(tab.binding.id, None)
        tab.peer.retired.append(tab.binding.id)
        self._invalidate(tab.peer, tab.binding.id)
        for binding_id, future in tab.peer.pending.values():
            if binding_id == tab.binding.id and not future.done():
                future.set_result(Fault(code="lost"))
        lease, tab.lease = tab.lease, None
        if lease and lease.on_lost:
            lease.on_lost()
        self._changed()

    def _revoke(self, tab: _Tab) -> None:
        if self._tabs.get(tab.binding.id) is not tab:
            return
        with suppress(TargetLost, OSError):
            tab.peer.send(_packet(tab, "revoke"))
        self._remove(tab)

    async def unassign(self, binding_id: str) -> None:
        if tab := self._tabs.get(binding_id):
            self._revoke(tab)
        elif self._selection:
            self._invalidate(self._selection.peer, binding_id)

    def end_learning(self) -> None:
        """Revoke live grants and terminate recording on emergency stop."""
        for tab in list(self._tabs.values()):
            if tab.learning:
                self._revoke(tab)

    async def allow_recording(self, binding_id: str, policy: Policy) -> None:
        """Grant an idle tab one local recording attempt, still requiring a popup gesture."""
        tab = self._tabs.get(binding_id)
        if not tab or tab.lease or tab.intervention or len(tab.peer.pending) >= 32:
            raise TargetLost("Use an idle assigned tab for demonstrations.")
        scoped = policy.allowed_targets
        target = "chrome:" + binding_id
        if (
            policy.patterns
            or target in policy.excluded_targets
            or (scoped and target not in scoped)
            or (policy.allowed_sources and "chrome" not in policy.allowed_sources)
            or (policy.allowed_origins and tab.binding.origin not in policy.allowed_origins)
        ):
            if tab.learning:
                tab.peer.send(_packet(tab, "forget"))
                tab.learning = False
            raise PrivacyBlocked("Recording is unavailable for this privacy policy.")
        try:
            learn = Learning(
                expires_ms=int(time.time() * 1000) + 300_000,
                masks=policy.masks,
                hidden_ids=policy.hidden_ids,
            )
        except ValueError:
            if tab.learning:
                tab.peer.send(_packet(tab, "forget"))
                tab.learning = False
            raise PrivacyBlocked("Recording needs stable element masks.") from None
        packet = _packet(tab, "learn", learning=learn)
        future: asyncio.Future[Answer] = asyncio.get_running_loop().create_future()
        tab.peer.pending[packet.request_id] = (binding_id, future)
        tab.learning = True
        try:
            tab.peer.send(packet)
            async with asyncio.timeout(6):
                answer = await future
            if not isinstance(answer, Receipt) or answer.verified != "VERIFIED" or not tab.learning:
                raise TargetLost("Could not authorise recording on this tab.")
        except (TimeoutError, OSError, TargetLost):
            self._revoke(tab)
            raise TargetLost("The recording grant was interrupted.") from None
        except asyncio.CancelledError:
            self._revoke(tab)
            raise
        finally:
            tab.peer.pending.pop(packet.request_id, None)

    def bind(
        self,
        target: str,
        task_id: str,
        capture_image: bool = False,
        *,
        selection_id: str | None = None,
    ) -> ChromeBackend:
        tab = self._tabs.get(target.removeprefix("chrome:"))
        if not target.startswith("chrome:") or not tab or tab.lease:
            raise TargetLost("Choose an available Chrome tab and start a new task.")
        if selection_id is not None and tab.selection_id != selection_id:
            raise TargetLost("The selected page changed before the task could begin.")
        if tab.learning:
            tab.peer.send(_packet(tab, "forget"))
            tab.learning = False
        lease = ChromeBackend(self, tab, task_id, capture_image)
        lease.selection_id, tab.selection_id = selection_id, None
        tab.lease = lease
        return lease

    async def close(self) -> None:
        self.cancel_selection()
        if self._server:
            self._server.close()
        for tab in list(self._tabs.values()):
            self._revoke(tab)
        connections = list(self._connections)
        for writer in connections:
            writer.close()
        await asyncio.gather(
            *(writer.wait_closed() for writer in connections), return_exceptions=True
        )
        # Python 3.12 waits for active clients as well as the listening socket.
        # Closing clients first lets a running Chrome window survive a restart.
        if self._server:
            await self._server.wait_closed()
            self._server = None
        self._peers.clear()
        if self._path:
            self._path.unlink(missing_ok=True)
            host_token(self._path).unlink(missing_ok=True)
            self._path = None


def _packet(
    tab: _Tab,
    op: Operation,
    action: Action | None = None,
    generation: int | None = None,
    fingerprint: str | None = None,
    learning: Learning | None = None,
) -> Command:
    return Command(
        version=1,
        type="command",
        op=op,
        request_id=str(uuid4()),
        task_id=tab.lease.task_id if tab.lease else "unassigned",
        binding_id=tab.binding.id,
        deadline_ms=int(time.time() * 1000) + 5500,
        capture_image=bool(op == "observe" and tab.lease and tab.lease.capture_image),
        intervention_id=tab.intervention if op == "observe" else None,
        selection_id=tab.lease.selection_id if op == "observe" and tab.lease else None,
        action=action,
        learning=learning,
        generation=generation,
        fingerprint=fingerprint,
    )


class ChromeBackend:
    capabilities = CAPABILITIES

    def __init__(self, hub: BrowserHub, tab: _Tab, task_id: str, capture_image: bool):
        self._hub = hub
        self._tab = tab
        self.task_id = task_id
        self.capture_image = capture_image
        self.target = "chrome:" + tab.binding.id
        self._observed: tuple[int, str] | None = None
        self._lock = asyncio.Lock()
        self._draining: asyncio.Event | None = None
        self.on_lost: Callable[[], None] | None = None
        self.on_intervention: Callable[[], None] | None = None
        self._authorized = tab.intervention
        self.selection_id: str | None = None
        self._interventions = 0

    def intervene(self) -> None:
        self._interventions += 1
        self._observed = None
        self._authorized = None
        if self.on_intervention:
            self.on_intervention()

    def authorize_observation(self) -> None:
        # Only a desktop resume or a fresh user instruction calls this method.
        self._authorized = self._tab.intervention

    def _valid_view(self, answer: RawView) -> bool:
        return (
            answer.target == self.target
            and answer.origin == self._tab.binding.origin
            and answer.generation >= self._tab.binding.generation
            and answer.source == "chrome"
            and not answer.ocr_complete
            and not answer.ocr
            and (answer.image is None or self.capture_image)
        )

    def _drain_read(self, request_id: str, future: asyncio.Future[Answer], deadline: float) -> None:
        """Cancel the caller immediately, but don't overlap CDP work on this attachment."""
        tab = self._tab
        self._observed = None
        ready = self._draining = asyncio.Event()

        def expire() -> None:
            if not future.done() and tab.lease is self:
                self._hub._revoke(tab)

        def discard(done: asyncio.Future[Answer]) -> None:
            timer.cancel()
            tab.peer.pending.pop(request_id, None)
            # A discarded observation cannot acknowledge an intervention,
            # consume the selection pin, or authorise a subsequent write.
            answer = done.result()
            if tab.lease is self and not (
                isinstance(answer, RawView)
                and self._valid_view(answer)
                or isinstance(answer, Fault)
                and answer.code == "stale"
            ):
                self._hub._revoke(tab)
            self._draining = None
            ready.set()

        timer = asyncio.get_running_loop().call_at(deadline, expire)
        future.add_done_callback(discard)

    async def _request(
        self,
        op: Operation,
        action: Action | None = None,
        generation: int | None = None,
        fingerprint: str | None = None,
    ) -> Answer:
        tab = self._tab
        peer = tab.peer
        if tab.lease is not self or len(peer.pending) >= 32:
            raise TargetLost("This browser assignment is no longer available.")
        packet = _packet(tab, op, action, generation, fingerprint)
        loop = asyncio.get_running_loop()
        deadline = loop.time() + _REPLY_TIMEOUT
        future: asyncio.Future[Answer] = loop.create_future()
        peer.pending[packet.request_id] = (packet.binding_id, future)
        try:
            peer.send(packet)
            async with asyncio.timeout_at(deadline):
                answer = await asyncio.shield(future) if op == "observe" else await future
        except asyncio.CancelledError:
            if op == "observe":
                self._drain_read(packet.request_id, future, deadline)
            else:
                self._hub._revoke(tab)
            raise
        except (OSError, TimeoutError, TargetLost):
            self._hub._revoke(tab)
            raise TargetLost(
                "Browser disconnected. Review the last action before restarting."
            ) from None
        finally:
            if self._draining is None:
                peer.pending.pop(packet.request_id, None)
        if tab.lease is not self:
            raise TargetLost("The browser assignment ended.")
        if isinstance(answer, Fault) and answer.code == "lost":
            self._hub._revoke(tab)
            raise TargetLost(
                "The original tab is unavailable. Start a new task on the intended tab."
            )
        if isinstance(answer, Fault) and answer.code == "stale":
            if packet.selection_id:
                raise TargetLost(
                    "The selected page changed before the first observation. Start a new task."
                )
            raise Stale("The tab changed before execution.")
        return answer

    async def observe(self) -> RawView:
        async with self._lock:
            if self._draining is not None:
                await self._draining.wait()
            tab = self._tab
            token = tab.intervention
            prior = self._interventions
            if token != self._authorized:
                raise TargetLost("You took control of this tab. Resume to check it again.")
            answer = await self._request("observe")
            # A repeated token and immediate resume must not revive an older frame.
            if prior != self._interventions or token != tab.intervention:
                raise TargetLost("The tab changed while checking it.")
            if not isinstance(answer, RawView) or not self._valid_view(answer):
                self._hub._revoke(tab)
                raise TargetLost("Unexpected browser response. Assignment ended.")
            tab.binding = tab.binding.model_copy(update={"generation": answer.generation})
            # Never fall back to an unpinned read after failure or cancellation.
            self.selection_id = None
            tab.intervention = self._authorized = None
            self._observed = (answer.generation, answer.fingerprint)
            return answer

    async def execute(self, action: Action, generation: int, fingerprint: str) -> Receipt:
        async with self._lock:
            if self._tab.lease is not self:
                raise TargetLost("The browser assignment ended.")
            if self._tab.intervention or self._observed != (generation, fingerprint):
                raise Stale("Browser observation is no longer current.")
            if (
                action.action not in self.capabilities
                or (action.action == "press" and not action.target)
                or action.target
                and action.target.type != "element"
            ):
                return Receipt(
                    verified="FAILED", detail="The browser needs a supported element operation."
                )
            if action.action == "navigate":
                try:
                    if web_origin(action.value or "") != self._tab.binding.origin:
                        raise ValueError
                except ValueError:
                    return Receipt(
                        verified="FAILED", detail="Navigation is outside the assigned origin."
                    )
            self._observed = None
            answer = await self._request("execute", action, generation, fingerprint)
            # Only fixed details reach task history. Never surface browser strings.
            if isinstance(answer, BrowserReceipt):
                return answer.model_copy(update={"detail": "Checked the assigned tab."})
            if isinstance(answer, Receipt) and answer.verified == "VERIFIED":
                return Receipt(
                    verified="VERIFIED", detail="Observed the browser action on the assigned tab."
                )
            if (
                isinstance(answer, Fault)
                and answer.code == "denied"
                or isinstance(answer, Receipt)
                and answer.verified == "FAILED"
            ):
                return Receipt(
                    verified="FAILED", detail="The assigned tab rejected this operation."
                )
            return Receipt(
                verified="INCONCLUSIVE", detail="Tab outcome is uncertain. Review before retrying."
            )

    async def close(self) -> None:
        if self._tab.lease is self:
            if self._lock.locked() or self._draining is not None:
                # Do not transfer a tab to another agent with an operation in flight.
                self._hub._revoke(self._tab)
                return
            with suppress(TargetLost, OSError):
                self._tab.peer.send(_packet(self._tab, "release"))
            self._tab.lease = None
