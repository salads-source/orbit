from enum import StrEnum, auto
from time import time
from uuid import uuid4


class State(StrEnum):
    @staticmethod
    def _generate_next_value_(name: str, start: int, count: int, last_values: list[str]) -> str:
        return name

    CREATED = auto()
    QUEUED = auto()
    PLANNING = auto()
    OBSERVING = auto()
    EXECUTING = auto()
    VERIFYING = auto()
    WAITING_FOR_USER = auto()
    WAITING_FOR_EVENT = auto()
    PAUSED = auto()
    COMPLETED = auto()
    FAILED = auto()
    CANCELLED = auto()


TERMINAL = {State.COMPLETED, State.FAILED, State.CANCELLED}

# Transitions on interrupt are valid from any nonterminal state.
EDGES = {
    State.CREATED: {State.QUEUED},
    State.QUEUED: {State.OBSERVING, State.WAITING_FOR_EVENT},
    State.OBSERVING: {
        State.PLANNING,
        State.WAITING_FOR_EVENT,
        State.EXECUTING,
        State.QUEUED,
        State.WAITING_FOR_USER,
        State.COMPLETED,
    },
    State.PLANNING: {
        State.OBSERVING,
        State.EXECUTING,
        State.QUEUED,
        State.WAITING_FOR_USER,
        State.COMPLETED,
    },
    State.EXECUTING: {State.VERIFYING, State.WAITING_FOR_EVENT, State.QUEUED},
    State.VERIFYING: {State.COMPLETED, State.QUEUED, State.WAITING_FOR_USER},
    State.WAITING_FOR_EVENT: {State.QUEUED, State.VERIFYING},
    State.WAITING_FOR_USER: {State.QUEUED, State.COMPLETED},
    State.PAUSED: {State.QUEUED},
}


class Lifecycle:
    def __init__(self) -> None:
        self.id = uuid4().hex
        self.created_at = self.updated_at = time()
        self.state = State.CREATED
        self.summary = "Created"

    def move(self, state: State, summary: str) -> None:
        if self.state in TERMINAL or (
            state not in {State.CANCELLED, State.PAUSED, State.FAILED}
            and state not in EDGES[self.state]
        ):
            raise RuntimeError(f"Invalid transition {self.state} to {state}")
        self.state, self.summary, self.updated_at = state, summary, time()
