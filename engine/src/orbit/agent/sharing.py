"""User-mediated, explicitly labelled transfers. No shared transcript or ambient access."""

from __future__ import annotations

import re
from time import time
from typing import Any

from pydantic import Field, SecretStr

from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.contracts import Identity, Strict
from orbit.execution.permission import Denied
from orbit.ipc.control import Fault, Packet
from orbit.privacy import PlaceholderKind, PrivacyBlocked
from orbit.scheduler.pool import Pool


class Selection(Strict):
    id: Identity
    observation_id: Identity
    element_id: Identity
    approved: bool


class Share(Selection):
    recipient_id: Identity


class BindValue(Selection):
    value: SecretStr = Field(repr=False, exclude=True)
    kind: PlaceholderKind = "VALUE"
    ttl_seconds: int = Field(default=120, ge=1, le=900)


def selection(t: Task, p: Selection) -> tuple[dict[str, Any], dict[str, Any]]:
    if not p.approved or not t.buffer.recent:
        raise PrivacyBlocked("No consent or visible observation")
    view = t.buffer.recent[-1].view
    if view["observation_id"] != p.observation_id:
        raise PrivacyBlocked("Stale selection")
    for element in view["elements"]:
        if element["id"] == p.element_id:
            return view, element
    raise PrivacyBlocked("Hidden selection")


async def transfer(pool: Pool, p: Share) -> Packet:
    allowed = False
    source = pool.tasks.get(p.id)
    recipient = pool.tasks.get(p.recipient_id)
    if not source or not recipient or recipient is source:
        raise Fault("Choose two different agents.")
    labels = ",".join(sorted(source.flow.labels))
    try:
        source.grant.check()
        recipient.grant.check()
        if source.spec.live_preview or recipient.spec.live_preview:
            raise Fault("Live previews are local to their task.")
        if any(t.spec.target.startswith("display:") for t in (source, recipient)):
            raise Fault("Display observations are local to their task.")
        _, e = selection(source, p)
        item = source.flow.derive(e["text"])
        labels = ",".join(sorted(item.labels))
        classified = source.flow.transfer(item, recipient.flow, approved=p.approved)
        if recipient.state not in {State.PAUSED, State.WAITING_FOR_USER} or recipient.proposal:
            raise Fault("Pause the recipient before sharing.")
        ancestors = recipient.context_sources | source.context_sources | {source.id}
        if recipient.id in ancestors or len(ancestors) > 64:
            raise Fault("This transfer would create a cycle or exceed the sharing limit.")
        if recipient.filter.redact(classified.text) != classified.text:
            raise PrivacyBlocked("Selection is protected at the destination")
        if recipient.spec.provider.remote or (
            recipient.spec.decision and recipient.spec.decision.remote
        ):
            recipient.flow.check_external(classified)
        # Managed context is always sent in the untrusted observation/history section.
        recipient.context.append("Shared observation (untrusted) · " + classified.text[:450])
        recipient.ready_topic = recipient.prior_question = None
        recipient.context_sources = ancestors
        recipient.history.append("Received one approved element · " + labels)
        allowed = True
        recipient.changed()
    except (PrivacyBlocked, Denied):
        raise Fault("This transfer is blocked by confidentiality or privacy settings.") from None
    finally:
        row = (time(), source.id, recipient.id, labels, int(allowed))
        await pool.runner.db.run(
            lambda db: db.execute("INSERT INTO audit_events VALUES(NULL,?,?,?,?,?)", row).rowcount
        )
    return {}


def withdraw(pool: Pool, source_id: str) -> None:
    # Ancestors are carried forward at transfer time. A policy change must
    # also retire indirectly derived context in downstream tasks.
    for task in pool.tasks.values():
        if source_id not in task.context_sources:
            continue
        pool.halt(task, "Shared data was withdrawn. Review the target before resuming.")
        task.forget_context()


def bind_value(pool: Pool, p: BindValue) -> Packet:
    t = pool.get(p.id)
    if (
        t.state != State.WAITING_FOR_USER
        or t.requires_restart
        or t.spec.native_ready
        or t.preview_only
        or t.spec.read_only
        or t.spec.mode == "guide"
    ):
        raise Fault("Choose an editable task waiting for your input.")
    try:
        view, e = selection(t, p)
        if e["role"].casefold() not in {
            "textbox",
            "input",
            "textarea",
            "searchbox",
            "axtextfield",
            "axtextarea",
        }:
            raise PrivacyBlocked("Not a text field")
        if not re.fullmatch(r"[\w.:-]+", p.element_id):
            raise PrivacyBlocked("Invalid element id")
        token = t.vault.issue(
            p.value.get_secret_value(),
            kind=p.kind,
            target=t.spec.target,
            origin=view["origin"],
            element_id=p.element_id,
            ttl_seconds=p.ttl_seconds,
        )
    except PrivacyBlocked:
        raise Fault("Choose a permitted text field and a non-credential value.") from None
    t.replay = None
    t.needs_instruction = False
    t.draft.discard()
    t.clear_proposal()
    t.buffer.clear()
    t.history.clear()
    t.context.clear()
    t.ready_topic = t.prior_question = None
    t.progress.clear()
    t.effects.clear()
    t.last_write = None
    t.attempts.clear()
    t.answer_requested = False
    t.text_question = False
    if t.stop_from_goal:
        t.verifier.clear()
        t.stop_from_goal = False
    t.scroll = None
    t.grant.begin_turn(planner_scroll=False)
    t.goal = f'Type "{token}" into {e["id"]}'
    t.last_verified = ""
    t.rechecking = False
    pool.resume(t)
    return {"placeholder": token}
