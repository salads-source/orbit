"""Small exact intent grammar. Capability and confirmation checks still apply."""

from orbit.contracts import Action, Target, Verb

SHORTCUTS: dict[str, tuple[Verb, str]] = {
    "scroll down": ("scroll", "down"),
    "scroll up": ("scroll", "up"),
    "next tab": ("press", "cmd+shift+]"),
    "previous tab": ("press", "cmd+shift+["),
    "zoom in": ("press", "cmd++"),
    "zoom out": ("press", "cmd+-"),
    "open safari": ("open_application", "com.apple.Safari"),
}
CONTROLS = {
    "stop": "cancel",
    "pause": "pause",
    "continue": "resume",
    "resume": "resume",
    "cancel": "cancel",
}


def normalise(goal: str) -> str:
    return " ".join(goal.split()).casefold().rstrip(".!")


def command(goal: str, observation_id: str) -> Action | None:
    text = normalise(goal)
    pair = SHORTCUTS.get(text)
    if not pair:
        return None
    verb, value = pair
    return Action(
        action=verb,
        observation_id=observation_id,
        value=value,
        target=Target(type="application", id=value) if verb == "open_application" else None,
        expected_result=text.capitalize(),
    )
