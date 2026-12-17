"""Decision metadata for the local inspector. Never part of a planner request or grant."""

from __future__ import annotations

from enum import StrEnum
from typing import TypedDict

from orbit.contracts import Verb, Verdict


class ProposedBy(StrEnum):
    MODEL = "model"
    ORDERED_MODEL = "ordered_model"
    APPLE = "apple"
    MOCK = "mock"
    COMMAND = "command"
    CUES = "cues"
    STARTUP = "startup"
    VERIFIER = "verifier"
    WORKFLOW = "workflow"
    OTHER = "other"


class RecordedStep(TypedDict):
    verb: Verb
    outcome: Verdict
    proposed_by: ProposedBy
    reviewed: bool
