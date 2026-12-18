"""Wire types. Model output constructs exactly one Action, never an RPC request."""

from __future__ import annotations

from typing import Annotated, Literal, Protocol, Self, runtime_checkable

from pydantic import BaseModel, ConfigDict, Field, model_validator


class Strict(BaseModel):
    # Avoid retaining recently decoded field values in the JSON parser's cache.
    model_config = ConfigDict(
        extra="forbid",
        strict=True,
        allow_inf_nan=False,
        frozen=True,
        cache_strings=False,
        hide_input_in_errors=True,
    )


class TargetLost(Exception):
    """The backend can no longer honour its original authority."""


class Stale(Exception):
    """The target changed before dispatch. Observe and replan."""


class Rect(Strict):
    x: float
    y: float
    width: float = Field(ge=0)
    height: float = Field(ge=0)


Identity = Annotated[str, Field(min_length=1, max_length=512)]
WriteRestriction = Literal["external_link", "new_context", "download", "unsafe_form"]


class NavigationHint(Strict):
    """Local browser evidence only. No labels, selectors or destination addresses."""

    binding: Annotated[str, Field(pattern="^[0-9a-f]{32}$")]
    panel: Annotated[str, Field(pattern="^e_[0-9a-f]{32}$")]
    content: list[Annotated[str, Field(pattern="^e_[0-9a-f]{32}$")]] = Field(
        min_length=1, max_length=32
    )
    enabled: bool


class ControlState(Strict):
    """Optional native AX evidence. Missing and explicitly false are distinct."""

    enabled: bool | None = None
    selected: bool | None = None
    expanded: bool | None = None
    focused: bool | None = None


class Element(ControlState):
    id: Identity
    role: str = Field(min_length=1, max_length=128)
    text: str = Field(max_length=16384)
    bounds: Rect | None = None
    sensitive: bool = False
    # Browser-local policy evidence. Never transport the underlying href or form URL.
    write_restriction: WriteRestriction | None = None
    navigation: NavigationHint | None = None


class RawView(Strict):
    target: Identity
    generation: int = Field(ge=0)
    fingerprint: Identity
    width: int = Field(gt=0, le=65536)
    height: int = Field(gt=0, le=65536)
    scale: float = Field(default=1, gt=0, le=16)
    origin: str = Field(default="", max_length=4096)
    elements: list[Element] = Field(max_length=2000)
    image: str | None = Field(default=None, max_length=3_000_000, repr=False)
    source: Identity
    # A known absence of document-level movement removes one planning option.
    # Native backends and older clients may have no such measurement.
    scrollable: bool | None = None
    ocr_complete: bool = False
    ocr: list[Element] = Field(default_factory=list, max_length=2000)

    @model_validator(mode="after")
    def unique_ids(self) -> Self:
        if len({e.id for e in self.elements}) != len(self.elements):
            raise ValueError("Ambiguous element identities")
        return self


class Target(Strict):
    type: Literal["element", "point", "application"]
    id: Identity | None = None
    x: float | None = None
    y: float | None = None

    @model_validator(mode="after")
    def check_reference(self) -> Self:
        if self.type == "point":
            if self.id is not None or self.x is None or self.y is None or min(self.x, self.y) < 0:
                raise ValueError("Invalid point")
        elif not self.id or self.x is not None or self.y is not None:
            raise ValueError("Expected an identifier only")
        return self


Verb = Literal[
    "click",
    "double_click",
    "type",
    "press",
    "scroll",
    "drag",
    "select",
    "navigate",
    "open_application",
    "focus_window",
    "wait",
    "read",
    "extract",
    "highlight",
    "ask_user",
    "finish",
]
Mode = Literal["dry_run", "guide", "background", "companion", "autonomous"]
Verdict = Literal["VERIFIED", "FAILED", "INCONCLUSIVE"]
READ = frozenset({"wait", "read", "extract", "highlight", "finish", "ask_user"})


class Action(Strict):
    action: Verb
    observation_id: Identity
    target: Target | None = None
    value: str | None = Field(default=None, max_length=4096)
    expected_result: str = Field(min_length=1, max_length=1024)

    @model_validator(mode="after")
    def validate_arguments(self) -> Self:
        if not self.expected_result.strip() or not self.observation_id.strip():
            raise ValueError("Missing evidence or observation")
        if self.value is not None and self.action in {
            "click",
            "double_click",
            "focus_window",
            "highlight",
            "wait",
            "read",
            "extract",
        }:
            raise ValueError("This action takes no value")
        if self.target:
            if self.action in {"ask_user", "finish", "wait", "navigate", "focus_window"}:
                raise ValueError("This action takes no control target")
            if self.target.type == "application" and self.action != "open_application":
                raise ValueError("Use an application reference only to open an application")
            if self.target.type == "point" and self.action not in {
                "click",
                "double_click",
                "drag",
                "highlight",
            }:
                raise ValueError("This action needs a stable element")
            if self.action == "open_application" and (
                self.target.type != "application"
                or (self.value is not None and self.value != self.target.id)
            ):
                raise ValueError("Conflicting application references")
        if self.action in {"click", "double_click", "type", "select", "highlight", "drag"}:
            if not self.target or self.target.type == "application":
                raise ValueError("Missing UI reference")
        if (
            self.action in {"type", "press", "select", "navigate", "scroll", "drag"}
            and self.value is None
        ):
            raise ValueError("Missing value")
        if self.action == "scroll" and self.value not in {"up", "down"}:
            raise ValueError("Invalid scroll direction")
        if self.action == "open_application" and not (
            self.value or (self.target and self.target.type == "application")
        ):
            raise ValueError("Missing application")
        return self


class Receipt(Strict):
    verified: Verdict
    detail: str = Field(max_length=2048)


class IndicatorReceipt(Receipt):
    """Internal only. A visible directional indicator rechecked after input."""

    generation: int = Field(ge=1)
    fingerprint: Annotated[str, Field(pattern="^[0-9a-f]{32}$")]
    key: Literal["ArrowLeft", "ArrowUp", "ArrowRight", "ArrowDown"]


class BrowserReceipt(Receipt):
    """Transient evidence. Match it to a fresh filtered frame before journalling success."""

    generation: int = Field(ge=1)
    fingerprint: Annotated[str, Field(pattern="^[0-9a-f]{32}$")]
    element: Annotated[str, Field(pattern="^[a-zA-Z][a-zA-Z0-9_-]{0,60}$")] | None = None
    removed: bool = False

    @model_validator(mode="after")
    def validate_evidence(self) -> Self:
        if self.verified != "VERIFIED" or (self.removed and not self.element):
            raise ValueError("Invalid browser effect")
        return self


class ObservationBackend(Protocol):
    async def observe(self) -> RawView: ...


class ExecutionBackend(Protocol):
    @property
    def capabilities(self) -> frozenset[str]: ...
    async def execute(self, action: Action, generation: int, fingerprint: str) -> Receipt: ...
    async def close(self) -> None: ...


@runtime_checkable
class ArrowBackend(Protocol):
    """Delivery of a locally authorised direction with a monotonic expiration."""

    async def execute_arrow(
        self, action: Action, generation: int, fingerprint: str, deadline: float
    ) -> Receipt: ...


@runtime_checkable
class ReviewedBackend(Protocol):
    """A second execution gate can check the desktop's single-use review token."""

    async def execute_reviewed(
        self, action: Action, generation: int, fingerprint: str, nonce: str
    ) -> Receipt: ...


class Backend(ObservationBackend, ExecutionBackend, Protocol):
    """One immutable workspace assignment; never resolve an active app or tab."""
