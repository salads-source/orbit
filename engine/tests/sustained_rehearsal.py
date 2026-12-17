"""Loopback Responses fixture exclusively for the unpaid sustained rehearsal."""

import json
import re

from test_browser_extension import SITE
from test_chrome_openai_search import Packet, ResponsesSearch, completed

from orbit.contracts import Action, Target, Verb


class Rehearsal(ResponsesSearch):
    def __init__(self) -> None:
        super().__init__(None)
        self.key = "sustained-synthetic-only"

    def reply(self, request: Packet) -> bytes:
        assert request["model"] == "gpt-6-luna" and request["store"] is False
        assert request["reasoning"] == {"effort": "medium"}
        assert not request["stream"] and request["max_output_tokens"] == 4096
        assert "tools" not in request and "TAB-B-PRIVATE" not in json.dumps(request)
        schema = request["text"]["format"]
        assert schema["name"] == "action" and schema["strict"]
        (message,) = request["input"]
        (part,) = message["content"]
        assert message["role"] == "user" and part["type"] == "input_text"
        payload = json.loads(part["text"])
        goal, history, view = payload["goal"], payload["history"], payload["observation"]
        assert view["origin"] == SITE and view["source"] == "chrome"
        assert view["shared_categories"] == ["ui_text"] and "image" not in view
        assert all(v["observation_id"] != view["observation_id"] for v in self.views)
        self.views.append(view)
        field = next(e for e in view["elements"] if e["role"] == "textbox")
        buttons = {e["text"]: e["id"] for e in view["elements"] if e["role"] == "button"}
        value = target = None
        verb: Verb
        # The rehearsal sees only the same user instruction, current filtered
        # view and action history. It never consults the independent witness.
        query = re.fullmatch(r"Type ([A-Za-z]+) into the Search field, then click Search\.", goal)
        if history and history[-1] == "click · VERIFIED":
            verb = "finish"
        elif query and not history:
            verb, value = "type", query[1]
            target = Target(type="element", id=field["id"])
        else:
            verb = "click"
            if query:
                assert history == ["type · VERIFIED"] and field["text"] == "Search: " + query[1]
                label = "Search"
            else:
                assert not history and goal in {"Click Load messages.", "Click Mark as read."}
                label = goal[6:-1]
            target = Target(type="element", id=buttons[label])
        fields = schema["schema"]["properties"]
        assert verb in fields["action"]["enum"]
        action = Action(
            action=verb,
            target=target,
            value=value,
            observation_id=view["observation_id"],
            expected_result="Review the changed view.",
        ).model_dump()
        if "landmark" in fields:
            action["landmark"] = None
        assert set(action) == set(fields)
        self.actions.append(action)
        return completed(action, request["model"], self.calls)
