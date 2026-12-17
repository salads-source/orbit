"""Synthetic desktop observations, including Swift's actual accessibility source name."""

import pytest
from test_provider_gateway import provider
from test_visual_wait import Canvas

from orbit.agent.task import Task
from orbit.configuration.run import Run
from orbit.contracts import Action, Mode, RawView
from orbit.execution.permission import Denied
from orbit.privacy import Policy, PrivacyBlocked
from orbit.providers.requests import encode
from orbit.scheduler.pool import Pool


class VisualDesk(Canvas):
    capabilities = frozenset({"read", "click", "double_click", "highlight", "drag"})
    source = "accessibility"

    async def observe(self) -> RawView:
        frame = await super().observe()
        return frame.model_copy(update={"source": self.source})


@pytest.mark.parametrize(
    ("source", "allow", "share", "complete", "mode", "expected"),
    [
        ("accessibility", True, True, True, "companion", True),
        ("native", True, True, True, "companion", True),
        ("accessibility", True, True, True, "dry_run", True),
        ("accessibility", False, True, True, "companion", False),
        ("native", False, True, True, "companion", False),
        ("accessibility", True, False, True, "companion", False),
        ("accessibility", True, True, False, "companion", False),
        ("accessibility", False, True, True, "background", False),
        ("chrome", True, True, True, "companion", False),
    ],
)
async def test_native_point_contract(
    pool: Pool, source: str, allow: bool, share: bool, complete: bool, mode: Mode, expected: bool
) -> None:
    page = VisualDesk()
    page.source = source
    page.complete = complete
    task = Task(
        Run(
            goal="Click the blue rectangle",
            target=page.target,
            allow_visual_input=allow,
            mode=mode,
            policy=Policy(share_image=share, hidden_ids=["private"]),
        ),
        pool.changed,
    )
    task.backend = page
    config = provider("openai", False, vision=True, structured=True)
    try:
        frame = await pool.runner.observe(task)
        view = frame.view
        request = encode(config, Action, task.goal, view, [])
        fields = request.body["text"]["format"]["schema"]["properties"]
        target = next(option for option in fields["target"]["anyOf"] if option["type"] == "object")
        kinds = target["properties"]["type"]["enum"]
        assert ("point" in kinds) is expected
        assert "application" not in kinds
        assert bool(view.get("allow_points")) is expected
        assert "element" in kinds
        assert page.hidden not in str(request.body)

        def click(x: int, y: int) -> Action:
            return Action.model_validate(
                {
                    "action": "click",
                    "observation_id": view["observation_id"],
                    "target": {"type": "point", "x": x, "y": y},
                    "expected_result": "A visible change",
                }
            )

        if expected:
            task.grant.validate(click(60, 100), view, page.capabilities)
            assert "top-left" in request.body["instructions"]
            assert request.has_image
        else:
            with pytest.raises(Denied):
                task.grant.validate(click(60, 100), view, page.capabilities)
        for x, y in [(10, 10), (320, 0), (270, 200)]:
            with pytest.raises(Denied):
                task.grant.validate(click(x, y), view, page.capabilities)
        view["allow_points"] = not expected
        with pytest.raises(PrivacyBlocked):
            encode(config, Action, task.goal, view, [])
    finally:
        await task.close()
