"""No billable model access. The fake meter simulates vendor-reported counts only."""

import pytest
from pydantic import ValidationError
from test_loop import submit, until

from orbit.agent.state import State
from orbit.configuration.run import Run
from orbit.execution.permission import Denied
from orbit.planner.budget import Budget
from orbit.providers import MockProvider, Provider


class Measured(MockProvider):
    def account(self):
        self.metrics["llm_calls"] += 1
        self.metrics["input_tokens"] += 6
        self.metrics["output_tokens"] += 4
        self.metrics["estimated_cost_usd"] = 0.05 * self.metrics["llm_calls"]

    async def decide(self, *args):
        self.account()
        return await super().decide(*args)

    async def plan(self, *args):
        self.account()
        return await super().plan(*args)


def test_limit_requires_explicit_pair_of_prices():
    p = Provider(kind="ollama", model="test")
    with pytest.raises(ValidationError):
        Run(goal="Read", max_cost_usd=0.5, provider=p)
    with pytest.raises(ValidationError):
        Run(goal="Read", max_cost_usd=0.5, decision=p)
    priced = p.model_copy(update={"input_usd_per_million": 0.0, "output_usd_per_million": 0.0})
    assert Run(goal="Read", max_cost_usd=0.001, provider=priced).max_cost_usd


@pytest.mark.parametrize("limits", [{"max_tokens": 10}, {"max_cost_usd": 0.05}])
async def test_cumulative_limit_checked_before_planning_and_on_resume(pool, limits):
    primary, second = Measured(), Measured()
    t = submit(pool, planner=primary, **limits)
    t.decider = second
    await until(t, State.PAUSED)
    assert "No further inference" in t.summary
    assert second.metrics["llm_calls"] == 1 and primary.metrics["llm_calls"] == 0
    assert t.backend.writes == 0 and not t.proposal
    pool.resume(t)
    await until(t, State.PAUSED)
    assert second.metrics["llm_calls"] == 1 and primary.metrics["llm_calls"] == 0


async def test_combined_limit_blocks_overrun_before_dispatch(pool):
    t = submit(pool, planner=Measured(), max_cost_usd=0.075)
    t.decider = Measured()
    await until(t, State.PAUSED)
    assert not t.proposal and t.backend.writes == 0
    data = t.snapshot()["metrics"]
    assert data["combined_model_calls"] == 2 and data["combined_tokens"] == 20
    assert data["combined_estimated_cost_usd"] == 0.1


def test_interrupted_generation_with_unknown_usage_stops_further_billed_calls():
    b = Budget(Run(goal="Read", max_cost_usd=1))
    provider = Measured()
    with pytest.raises(TimeoutError), b.call(provider):
        provider.metrics["llm_calls"] += 1
        raise TimeoutError
    with pytest.raises(Denied, match="usage unavailable"), b.call(provider):
        pytest.fail("Missing usage was ignored")
    assert b.metrics["missing_usage"] == 1 and "combined_estimated_cost_usd" not in b.metrics


def test_partial_stream_usage_cannot_be_used_for_cost_bound():
    b = Budget(Run(goal="Read", max_cost_usd=1))
    model = Measured()
    with pytest.raises(Denied, match="usage unavailable"), b.call(model):
        model.account()
        model.metrics["incomplete_usage"] = 1
    assert b.metrics["missing_usage"] == 1
    assert "combined_estimated_cost_usd" not in b.metrics
