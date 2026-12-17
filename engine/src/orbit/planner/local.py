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
_HOURS = re.compile(
    r"^(?:(?:please|can you|could you|would you) )*(?:what time|when) "
    r"(?:do|does|did|will) (?:[\w'-]+ ){1,8}(?:open|close)\b"
)


def asks_about_view(goal: str) -> bool:
    """Only trust the original user instruction when selecting local read evidence."""
    text = normalise(unicodedata.normalize("NFKC", goal).replace("’", "'"))
    # A verb in an opening-hours question describes a fact. Exclude only
    # that verb so any other requested operation still requires a plan.
    if hours := _HOURS.match(text):
        text = hours[0].rsplit(" ", 1)[0] + " " + text[hours.end() :]
    return bool(_QUESTION.match(text)) and not _CHANGE.search(_NO_INPUT.sub("", text))


def read_only_question(goal: str) -> bool:
    """A read-only grant permits a text reply without a fixed question prefix.

    Keep explicit control operations on the normal action path so they can be
    refused or individually verified. Never interpret page content here.
    """
    text = normalise(unicodedata.normalize("NFKC", goal).replace("’", "'"))
    if not text or requests_preview(text) or text in SHORTCUTS or text in CONTROLS:
        return False
    if re.search(r"\b(?:highlight|point out|annotate|outline|wait|inspect|show me where)\b", text):
        return False
    if asks_about_view(text):
        return needs_written_answer(text)
    # In a read-only context a request for a reply format may appear anywhere
    # in the instruction. Sending an actual message remains unavailable.
    task = re.sub(r"\breply with\b", "", _NO_INPUT.sub("", text))
    return not _CHANGE.search(task) and not re.search(
        r"^(?:please )?(?:email|message|book|schedule|complete|post|order|respond to)\b", task
    )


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
    if text == "read the visible text":
        # An explicit excerpt is observation work. Only a subsequent question
        # about the excerpt needs a model. Never interpret the excerpt itself.
        return Action(
            action="read",
            observation_id=observation_id,
            expected_result="Readable text remains in the authorised view.",
        )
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
