"""User-controlled configuration. No model response is parsed as a Run."""

from typing import Self

from pydantic import Field, model_validator

from orbit.browser.wire import web_origin
from orbit.contracts import Mode, Strict
from orbit.privacy.policy import Policy
from orbit.providers import Provider


class Run(Strict):
    goal: str = Field(min_length=1, max_length=4096, repr=False)
    target: str = Field(
        default="demo",
        pattern=r"^(demo|web|chrome:[a-z0-9-]+|native:[A-Za-z0-9._-]+)$",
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
    read_only: bool = False

    @model_validator(mode="after")
    def scope(self) -> Self:
        if not self.goal.strip():
            raise ValueError("Empty instruction")
        family = self.target.partition(":")[0]
        if family == "web":
            if not web_origin(self.url):
                raise ValueError("No URL")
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
        return self
