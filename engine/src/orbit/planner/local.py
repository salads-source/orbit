"""Small exact intent grammar. Capability and confirmation checks still apply."""

import re
import unicodedata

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


# These phrases may only narrow an execution grant. Classify the original
# user instruction before redaction, never a model answer or page content.
_PREVIEW = re.compile(
    r"\b(?:dry[ -]?run|preview[ -]only|proposal[ -]only|only (?:a )?preview)\b"
    r"|\b(?:propose|suggest|preview|recommend|simulate)\s+"
    r"(?:(?:a|an|the|my|this|next|first|possible|to|how to|which|what to)\s+)*"
    r"(?:action|steps?|click(?:s|ing)?|double[ -]?click(?:ing)?|press(?:ing)?|"
    r"typ(?:e|ing)|enter(?:ing)?|select(?:ing)?|navigat(?:e|ing)|scroll(?:ing)?|"
    r"drag(?:ging)?|open(?:ing)?|submit(?:ting)?|send(?:ing)?|delet(?:e|ing)|"
    r"purchas(?:e|ing)|chang(?:e|ing)|mov(?:e|ing)|renam(?:e|ing))\b"
    r"|\b(?:do not|don't|never|without)\s+(?:actually\s+)?"
    r"(?:act(?:ing)?|tak(?:e|ing) (?:any )?actions?|execut(?:e|ing)|"
    r"click(?:ing)?|interact(?:ing)?|mak(?:e|ing) (?:any )?changes?)\b"
)


def requests_preview(goal: str) -> bool:
    text = unicodedata.normalize("NFKC", goal).replace("’", "'")
    return bool(_PREVIEW.search(normalise(text)))


# Recognise questions about the current view, not an instruction to go out and
# get something. A mixed goal must still supply evidence for its other steps.
_QUESTION = re.compile(
    r"^(?:(?:please|can you|could you|would you) )*"
    r"(?:read|summari[sz]e|describe|explain|extract|list|what|which|who|when|where|"
    r"how (?:many|much|does|do|can|is)|tell me|give me (?:a |the )?(?:summary|overview))\b"
)
_CHANGE = re.compile(
    r"\b(?:click|double[ -]?click|type|press|scroll|drag|select|navigate|open|focus|"
    r"close|submit|buy|pay|send|publish|delete|edit|modify|change|fill|"
    r"enter|save|create|download|upload|install|rename|move|search|visit|forward|"
    r"copy|paste|reply|run|update|mark|remove|add|share|print|approve|sign|export|"
    r"transfer|execute|write|cancel)\b"
    # These are also common objects of a question, e.g. "Summarise this email".
    r"|(?:\b(?:and|then|also|before|after) |[.!?,;:]\s*)(?:please )?"
    r"(?:email|message|book|schedule|complete|post|order)\b"
)
_NO_INPUT = re.compile(
    r"\b(?:(?:do not|don't|never) (?:actually )?(?:click|interact|make changes)"
    r"|without (?:clicking|interacting|making changes))\b"
)


def asks_about_view(goal: str) -> bool:
    """Only trust the original user instruction when selecting local read evidence."""
    text = normalise(unicodedata.normalize("NFKC", goal).replace("’", "'"))
    return bool(_QUESTION.match(text)) and not _CHANGE.search(_NO_INPUT.sub("", text))


def needs_written_answer(goal: str) -> bool:
    """A raw excerpt can answer a plain read, but is not a summary or explanation."""
    return bool(
        re.search(
            r"\b(?:summari[sz]e|summary|overview|explain|what|which|who|when|where|how)\b",
            normalise(goal),
        )
    )


def command(goal: str, observation_id: str, target: str = "") -> Action | None:
    text = normalise(goal)
    pair = SHORTCUTS.get(text)
    if target.startswith("native:") and text in {
        "open app",
        "open application",
        "open selected app",
    }:
        pair = ("open_application", target.removeprefix("native:"))
    if target.startswith("native:") and text in {"focus window", "show window"}:
        return Action(
            action="focus_window",
            observation_id=observation_id,
            expected_result="The selected window is active.",
        )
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
