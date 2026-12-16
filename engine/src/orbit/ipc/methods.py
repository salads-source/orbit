"""Control schemas. These methods are never exposed as model tools."""

from typing import Any

from pydantic import Field

from orbit.agent.sharing import BindValue, Share
from orbit.configuration.run import Run
from orbit.contracts import Identity, Strict
from orbit.privacy import Policy
from orbit.recovery import METHODS as FILE_METHODS
from orbit.workflows.library import PlayRecipe, SaveRecipe


class Ref(Strict):
    id: Identity


class Priority(Ref):
    priority: int = Field(ge=0, le=9)


class Approval(Ref):
    nonce: str = Field(pattern="^[a-f0-9]{48}$")
    allow: bool


class Followup(Ref):
    goal: str = Field(min_length=1, max_length=4096)


class UpdatePolicy(Ref):
    policy: Policy


class Configuration(Strict):
    max_concurrency: int | None = Field(None, ge=1, le=8)
    retention_days: int | None = Field(None, ge=1, le=365)


class Unassign(Strict):
    binding_id: Identity


class Learn(Strict):
    binding_id: Identity
    policy: Policy


class NativeResult(Strict):
    request_id: Identity
    result: dict[str, Any] | None = None
    error: str | None = Field(None, max_length=2048)


METHODS: dict[str, type[Strict]] = {
    **FILE_METHODS,
    **dict.fromkeys(
        (
            "health",
            "snapshot",
            "stop",
            "pause_all",
            "reset_stop",
            "clear_history",
            "shutdown",
            "journal",
            "end_learning",
            "clear_workflows",
            "workflows",
            "reset_data",
            "transfers",
        ),
        Strict,
    ),
    **dict.fromkeys(("pause", "resume", "cancel", "revoke", "intervene", "forget_context"), Ref),
    "start": Run,
    "share": Share,
    "bind_value": BindValue,
    "configure": Configuration,
    "approve": Approval,
    "followup": Followup,
    "priority": Priority,
    "native.result": NativeResult,
    "update_policy": UpdatePolicy,
    "unassign": Unassign,
    "learn": Learn,
    "save_workflow": SaveRecipe,
    "play_workflow": PlayRecipe,
}
