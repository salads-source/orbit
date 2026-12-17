"""User-controlled configuration. No model response is parsed as a Run."""

from typing import Self

from pydantic import Field, model_validator

from orbit.browser.wire import UUID, validate_opening_scope, web_origin
from orbit.contracts import Mode, Strict
from orbit.planner.local import command, requests_preview, restricted_view_request
from orbit.planner.scroll import ScrollReview, ScrollTurn
from orbit.privacy import Label, Policy
from orbit.providers import Provider


class Run(Strict):
    goal: str = Field(min_length=1, max_length=4096, repr=False)
    verify_text: str | None = Field(default=None, min_length=1, max_length=256, repr=False)
    finish_on_match: bool = False
    target: str = Field(
        default="demo",
        pattern=r"^(demo|web|chrome:[a-z0-9-]+|native:[A-Za-z0-9._-]+|display:(all|[1-9][0-9]{0,9}))$",
        max_length=256,
    )
    mode: Mode = "dry_run"
    provider: Provider = Field(default_factory=Provider)
    decision: Provider | None = None
    policy: Policy = Field(default_factory=Policy)
    url: str = Field(default="", max_length=2048, repr=False)
    headless: bool = True
    priority: int = Field(default=5, ge=0, le=9)
    ttl_seconds: int = Field(default=900, ge=1, le=86400)
    max_steps: int = Field(default=24, ge=1, le=100)
    max_retries: int = Field(default=2, ge=0, le=5)
    max_tokens: int = Field(default=100000, ge=1, le=2000000)
    max_cost_usd: float | None = Field(default=None, gt=0, le=100000)
    read_only: bool = False
    live_preview: bool = False
    open_only: bool = False
    keep_ready: bool = False
    follow_cues: bool = False
    allow_www_redirect: bool = False
    launch_if_needed: bool = False
    selection_id: UUID | None = Field(default=None, repr=False)
    allow_visual_input: bool = False
    direct_scroll: ScrollReview | None = None
    planner_scroll: bool = False
    labels: list[Label] = Field(default=["PUBLIC"], max_length=5)
    external_labels: list[Label] = Field(default=["PUBLIC"], max_length=5)

    @property
    def native_ready(self) -> bool:
        return self.keep_ready and self.target.startswith("native:")

    def native_turn(self, goal: str) -> bool:
        """A launch can precede a real instruction, but never be the turn itself."""
        if requests_preview(goal):
            return not self.launch_if_needed and restricted_view_request(goal)
        local = command(goal, "validation", self.target)
        return not (local and local.action == "open_application")

    @model_validator(mode="after")
    def scope(self) -> Self:
        if self.direct_scroll is not None:
            ScrollTurn.parse(self.goal, self.direct_scroll)
        if self.follow_cues and self.provider.kind != "mock":
            if not self.goal.strip().casefold().startswith("play "):
                raise ValueError("The user must explicitly request play")
        elif self.open_only and self.goal.strip().casefold() != "open website":
            raise ValueError("Open only requires a website without a trailing instruction")
        self.check_scope()
        return self

    def check_scope(self) -> None:
        if not self.goal.strip():
            raise ValueError("Empty instruction")
        if self.live_preview and (
            not self.read_only
            or self.mode != "guide"
            or self.provider.kind != "mock"
            or self.decision is not None
            or self.verify_text is not None
        ):
            raise ValueError("Live preview is a local read-only Guide session without inference")
        if self.verify_text is not None and not self.verify_text.strip():
            raise ValueError("Empty verification condition")
        if self.finish_on_match and (
            self.mode in {"dry_run", "guide"} or self.read_only or not self.verify_text
        ):
            raise ValueError("Early completion requires a writable task and a local text check")
        if self.max_cost_usd is not None and any(
            p
            and p.kind not in {"mock", "apple"}
            and (p.input_usd_per_million is None or p.output_usd_per_million is None)
            for p in (self.provider, self.decision)
        ):
            raise ValueError("A task cost limit requires both prices for all model providers")
        family = self.target.partition(":")[0]
        if self.follow_cues and (
            not self.keep_ready
            or not self.open_only
            or self.read_only
            or self.provider.kind == "apple"
            or self.decision
            or self.verify_text
            or self.policy.share_image
            or self.policy.hidden_ids
            or self.policy.masks
            or self.policy.allowed_origins != [web_origin(self.url)]
            or self.policy.allowed_targets != ["web"]
            or self.allow_www_redirect
            or self.allow_visual_input
            or self.live_preview
            or self.selection_id
            or self.planner_scroll
            or self.direct_scroll
        ):
            raise ValueError("Following visible directions needs one isolated, unmasked page.")
        if self.planner_scroll and (
            family not in {"web", "chrome"}
            or self.mode not in {"autonomous", "background"}
            or self.read_only
            or self.direct_scroll is not None
            or self.live_preview
            or self.open_only
        ):
            raise ValueError("Planner scrolling requires a writable browser task")
        if self.direct_scroll is not None and (
            family not in {"web", "chrome"}
            or self.open_only
            or self.live_preview
            or self.read_only
            or self.mode == "guide"
        ):
            raise ValueError("Direct scrolling requires a permitted browser or a dry run")
        if self.selection_id is not None and family != "chrome":
            raise ValueError("Only an automatic Chrome command may pin a document")
        if self.native_ready:
            if (
                self.mode != "background"
                or self.policy.allowed_targets != [self.target]
                or self.policy.allowed_origins
                or self.policy.share_image
                or self.verify_text
                or self.live_preview
                or self.open_only
                or self.follow_cues
                or not self.native_turn(self.goal)
            ):
                raise ValueError(
                    "Native follow-ups require a background instruction in one text-only application"
                )
        elif self.keep_ready and (
            family != "web" or self.mode != "autonomous" or self.verify_text or self.live_preview
        ):
            raise ValueError(
                "Follow-up time is only available in an isolated browser without a fixed completion check"
            )
        if self.allow_www_redirect:
            if (
                family != "web"
                or self.live_preview
                or self.policy.hidden_ids
                or self.policy.masks
                or len(self.policy.allowed_origins) != 2
            ):
                raise ValueError("An initial redirect requires an unmasked two-origin grant")
            validate_opening_scope(self.url, self.policy.allowed_origins)
        if self.open_only and (
            family not in {"web", "chrome"} or self.mode not in {"autonomous", "background"}
        ):
            raise ValueError("Open only requires an isolated or assigned website")
        if self.launch_if_needed and (
            family != "native"
            or self.mode not in {"dry_run", "companion", "background"}
            or self.read_only
        ):
            raise ValueError("Launching requires a named, writable application or a dry run")
        if self.allow_visual_input and (
            family != "native" or self.mode not in {"companion", "dry_run"}
        ):
            raise ValueError("Visual input requires a native companion target")
        if family == "display" and (
            self.policy.allowed_targets != [self.target]
            or self.policy.allowed_origins
            or self.policy.hidden_ids
            or any(p and p.remote for p in (self.provider, self.decision))
        ):
            raise ValueError(
                "Display observation requires exact, local-only access and stable masks"
            )
        if family == "web":
            origin = web_origin(self.url)
            if (
                any(c in self.url for c in ("?", "#"))
                or self.policy.allowed_origins
                and origin not in self.policy.allowed_origins
            ):
                raise ValueError("Initial URL is outside the allowed site or contains parameters")
        elif self.url:
            raise ValueError("Extra URL")
        if self.mode not in {"dry_run", "guide"} and family not in {
            "autonomous": {"demo", "web"},
            "background": {"chrome", "native"},
            "companion": {"native"},
        }.get(self.mode, set()):
            raise ValueError("Incompatible target")
        if self.target in self.policy.excluded_targets or (
            self.policy.allowed_targets and self.target not in self.policy.allowed_targets
        ):
            raise ValueError("Target excluded")
        if self.policy.share_image and any(
            p and p.kind != "mock" and not p.vision for p in (self.provider, self.decision)
        ):
            raise ValueError("Enable model vision to share images")
