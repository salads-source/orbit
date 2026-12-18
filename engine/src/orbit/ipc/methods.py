"""Control schemas. These methods are never exposed as model tools."""

from typing import Annotated, Any, Self

from pydantic import AnyHttpUrl, ConfigDict, Field, model_validator

from orbit.agent.sharing import BindValue, Share
from orbit.browser.finder import CancelSite, FindSite
from orbit.browser.recordings import FindRecordings
from orbit.browser.wire import (
    UUID,
    SelectionStart,
    opening_scope_schema,
    validate_opening_scope,
    web_origin,
)
from orbit.configuration.run import Run
from orbit.contracts import Identity, Strict
from orbit.planner.arrows import arrow_key
from orbit.planner.scroll import ScrollReview, ScrollTurn
from orbit.planner.suggestions import CancelSuggestion, SuggestGoal
from orbit.privacy import Policy
from orbit.privacy.local_text import LocalText
from orbit.privacy.window import EndWindow, WindowSample
from orbit.recovery import METHODS as FILE_METHODS
from orbit.workflows.library import PlayRecipe, SaveRecipe


class Ref(Strict):
    id: Identity


class Priority(Ref):
    priority: int = Field(ge=0, le=9)


class Approval(Ref):
    nonce: str = Field(pattern="^[a-f0-9]{48}$")
    allow: bool
    routine_navigation: bool = False


class Followup(Ref):
    ready_at: float | None = Field(default=None, gt=0, allow_inf_nan=False)
    goal: str = Field(min_length=1, max_length=4096)
    direct_arrow: bool = False
    direct_scroll: ScrollReview | None = None
    planner_scroll: bool = False

    @model_validator(mode="after")
    def check_scroll(self) -> Self:
        if self.direct_arrow and (
            not arrow_key(self.goal)
            or self.ready_at is None
            or self.direct_scroll is not None
            or self.planner_scroll
        ):
            raise ValueError("A single arrow requires an exact ready turn")
        if self.direct_scroll is not None:
            if self.planner_scroll:
                raise ValueError("Choose a direct command or a planner turn")
            ScrollTurn.parse(self.goal, self.direct_scroll)
        return self


class UpdatePolicy(Ref):
    policy: Policy


class Configuration(Strict):
    max_concurrency: int | None = Field(None, ge=1, le=8)
    retention_days: int | None = Field(None, ge=1, le=365)


class Unassign(Strict):
    binding_id: Identity


class CurrentTab(Strict):
    model_config = ConfigDict(json_schema_extra=opening_scope_schema("allowed_origins"))
    # An omitted scope must never be interpreted as an unrestricted one.
    allowed_origins: list[Annotated[str, Field(max_length=2048)]] = Field(max_length=256)
    open_url: str | None = Field(default=None, min_length=1, max_length=2048, repr=False)
    selection_id: UUID | None = None
    unchanged_since_ms: SelectionStart | None = None

    @model_validator(mode="after")
    def exact_origins(self) -> Self:
        if self.unchanged_since_ms is not None and (self.open_url or not self.selection_id):
            raise ValueError("Continuity requires a pinned current tab")
        if self.open_url is not None:
            validate_opening_scope(self.open_url, self.allowed_origins)
        else:
            try:
                if any(
                    web_origin(origin) != origin or str(AnyHttpUrl(origin)) != origin + "/"
                    for origin in self.allowed_origins
                ):
                    raise ValueError
            except ValueError:
                raise ValueError("Expected canonical HTTP(S) origins") from None
        return self


class CancelCurrent(Strict):
    selection_id: UUID


class Learn(Strict):
    binding_id: Identity
    policy: Policy


class NativeResult(Strict):
    request_id: Identity
    result: dict[str, Any] | None = None
    error: str | None = Field(None, max_length=2048)


METHODS: dict[str, type[Strict]] = {
    **FILE_METHODS,
    "preview_window": WindowSample,
    "end_preview_window": EndWindow,
    "find_site": FindSite,
    "find_recordings": FindRecordings,
    "cancel_site": CancelSite,
    "check_local_text": LocalText,
    "suggest_goal": SuggestGoal,
    "cancel_suggestion": CancelSuggestion,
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
    **dict.fromkeys(
        ("pause", "resume", "cancel", "revoke", "intervene", "forget_context", "finish_workspace"),
        Ref,
    ),
    "start": Run,
    "share": Share,
    "bind_value": BindValue,
    "configure": Configuration,
    "approve": Approval,
    "followup": Followup,
    "priority": Priority,
    "native.result": NativeResult,
    "update_policy": UpdatePolicy,
    "current_tab": CurrentTab,
    "cancel_current": CancelCurrent,
    "unassign": Unassign,
    "learn": Learn,
    "save_workflow": SaveRecipe,
    "play_workflow": PlayRecipe,
}
