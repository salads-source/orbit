"""Private browser socket. A connection can only advertise targets and answer its own requests."""

from __future__ import annotations

import asyncio
import hmac
import os
import secrets
import time
from collections.abc import Callable
from contextlib import suppress
from dataclasses import dataclass, field
from pathlib import Path
from typing import Literal
from uuid import uuid4

from orbit.contracts import Action, RawView, Receipt, Stale, TargetLost
from orbit.ipc.control import check_dir, same_user
from orbit.privacy import Policy, PrivacyBlocked

from .wire import (
    CAPABILITIES,
    INBOUND,
    MAX_TO_HOST,
    Assigned,
    Auth,
    Binding,
    Command,
    Fault,
    Hello,
    Learning,
    Ready,
    Released,
    Result,
    host_token,
    web_origin,
)

type Answer = RawView | Receipt | Fault
type Operation = Literal["observe", "execute", "release", "revoke", "learn", "forget"]


@dataclass
class _Peer:
    writer: asyncio.StreamWriter
    browser_id: str
    pending: dict[str, tuple[str, asyncio.Future[Answer]]] = field(default_factory=dict)

    def send(self, packet: Command | Ready) -> None:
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


class BrowserHub:
    """Each tab gets one task lease and one pinned debugger attachment."""

    def __init__(self) -> None:
        self._server: asyncio.AbstractServer | None = None
        self._path: Path | None = None
        self._token = ""
        self._peers: dict[str, _Peer] = {}
        self._tabs: dict[str, _Tab] = {}
        self._connections: set[asyncio.StreamWriter] = set()
        self.on_change: Callable[[], None] | None = None

    def _changed(self) -> None:
        if self.on_change:
            self.on_change()

    @property
    def connected(self) -> bool:
        return bool(self._peers)

    @property
    def bindings(self) -> list[dict[str, str | int]]:
        return [
            tab.binding.model_dump(include={"id", "tab_id", "window_id", "origin"})
            for tab in self._tabs.values()
        ]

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
            peer = _Peer(writer, hello.browser_id)
            self._peers[hello.browser_id] = peer
            peer.send(Ready(version=1, type="ready"))
            self._changed()
            while (line := await reader.readline()) and not writer.is_closing():
                if len(line) > MAX_TO_HOST or not line.endswith(b"\n"):
                    return
                packet = INBOUND.validate_json(line)
                if isinstance(packet, Assigned):
                    binding = packet.binding
                    if (
                        len(self._tabs) >= 32
                        or binding.browser_id != peer.browser_id
                        or binding.id in self._tabs
                        or any(
                            t.peer is peer
                            and (
                                t.binding.tab_id == binding.tab_id
                                or t.binding.session_id == binding.session_id
                            )
                            for t in self._tabs.values()
                        )
                    ):
                        return
                    self._tabs[binding.id] = _Tab(peer, binding)
                    self._changed()
                elif isinstance(packet, Released):
                    tab = self._tabs.get(packet.binding_id)
                    if tab and tab.peer is peer:
                        self._remove(tab)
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

    def end_learning(self) -> None:
        """Revoke live grants and terminate recording on emergency stop."""
        for tab in list(self._tabs.values()):
            if tab.learning:
                self._revoke(tab)

    async def allow_recording(self, binding_id: str, policy: Policy) -> None:
        """Grant an idle tab one local recording attempt, still requiring a popup gesture."""
        tab = self._tabs.get(binding_id)
        if not tab or tab.lease or len(tab.peer.pending) >= 32:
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

    def bind(self, target: str, task_id: str, capture_image: bool = False) -> ChromeBackend:
        tab = self._tabs.get(target.removeprefix("chrome:"))
        if not target.startswith("chrome:") or not tab or tab.lease:
            raise TargetLost("Assign an available tab in the Orbit extension.")
        if tab.learning:
            tab.peer.send(_packet(tab, "forget"))
            tab.learning = False
        lease = ChromeBackend(self, tab, task_id, capture_image)
        tab.lease = lease
        return lease

    async def close(self) -> None:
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
        self.on_lost: Callable[[], None] | None = None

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
        future: asyncio.Future[Answer] = asyncio.get_running_loop().create_future()
        peer.pending[packet.request_id] = (packet.binding_id, future)
        try:
            peer.send(packet)
            async with asyncio.timeout(6):
                answer = await future
        except asyncio.CancelledError:
            if op == "execute":
                self._hub._revoke(tab)
            raise
        except (OSError, TimeoutError, TargetLost):
            self._hub._revoke(tab)
            raise TargetLost(
                "Browser disconnected. Review the last action before restarting."
            ) from None
        finally:
            peer.pending.pop(packet.request_id, None)
        if tab.lease is not self:
            raise TargetLost("The browser assignment ended.")
        if isinstance(answer, Fault) and answer.code == "lost":
            self._hub._revoke(tab)
            raise TargetLost("The original tab is unavailable. Reassign it explicitly to continue.")
        if isinstance(answer, Fault) and answer.code == "stale":
            raise Stale("The tab changed before execution.")
        return answer

    async def observe(self) -> RawView:
        async with self._lock:
            answer = await self._request("observe")
            tab = self._tab
            if (
                not isinstance(answer, RawView)
                or answer.target != self.target
                or answer.origin != tab.binding.origin
                or answer.generation < tab.binding.generation
                or answer.source != "chrome"
                or answer.ocr_complete
                or answer.ocr
                or (answer.image is not None and not self.capture_image)
            ):
                self._hub._revoke(tab)
                raise TargetLost("Unexpected browser response. Assignment ended.")
            tab.binding = tab.binding.model_copy(update={"generation": answer.generation})
            self._observed = (answer.generation, answer.fingerprint)
            return answer

    async def execute(self, action: Action, generation: int, fingerprint: str) -> Receipt:
        async with self._lock:
            if self._tab.lease is not self:
                raise TargetLost("The browser assignment ended.")
            if self._observed != (generation, fingerprint):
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
            if self._lock.locked():
                # Do not transfer a tab to another agent with an operation in flight.
                self._hub._revoke(self._tab)
                return
            with suppress(TargetLost, OSError):
                self._tab.peer.send(_packet(self._tab, "release"))
            self._tab.lease = None
