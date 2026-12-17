"""Small exact intent grammar. Capability and confirmation checks still apply."""

import re
import unicodedata
from enum import Enum, auto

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


class ViewIntent(Enum):
    """A view can supply a verbatim read, a written reply, or require a plan."""

    PLAN = auto()
    READ = auto()
    ANSWER = auto()


# Decide the response contract once from the original user instruction.
# Only a plain read can be fulfilled by a raw excerpt. In particular, adding
# a new question form must not require changing a second list in the gateway.
_PREFACE = r"^(?:(?:please|can you|could you|would you|will you)[, ]+)*"
_READ = re.compile(_PREFACE + r"read\b")
# “Archive” and “toggle” can also name visible controls. A follow-up
# imperative has to be explicit to leave the read-only answer path.
_AFTER_READ = re.compile(
    r" (?:and|then) (?:please )?(?:archive|toggle) "
    r"(?:(?:it|them|this|that|these|those)|(?:the|this|that|these|those) "
    r"[\w-]+(?: [\w-]+){0,5})$"
)
_DISCUSSION = re.compile(
    r"\b(?:how|why|whether|which|what|where|when|explain|describe|instructions?|"
    r"if|or|unless|no|not|never|without|avoid|instead|except|before|after|ignore|"
    r"skip|should|would|could|might)\b|[\"“”‘’'`?]"
)
_QUESTION = re.compile(
    r"\b(?:summari[sz]e|describe|explain|extract|list|identify|compare|"
    r"what|which|who|whose|when|where|why|how|tell me|give me|"
    r"provide (?:a |the )?(?:summary|overview|list|description))\b"
)
_YES_NO = re.compile(r"^(?:is|are|was|were|does|did|has|have|can) (?!you\b).+\?$")
_INSPECT = re.compile(
    r"(?:^|[.!?,;:]\s*|\b(?:and|then|also)\s+)(?:(?:please|can you|could you|would you) )*"
    r"(?:highlight|point out|annotate|outline|wait|inspect|show me where)\b"
)
_DEPENDENT = re.compile(
    r"^(?:(?:what|how) about\b|what else\b|and (?:on |for |at )?.+\?$|"
    r"(?:the )?same (?:question|for|about)\b|elaborate(?: on that)?\??$|"
    r"(?:tell me|explain|describe) more\b|"
    r"(?:what|which|who|whose|how|where|when|why|is|are|was|were|does|did|has|have|can)\b.{0,90}"
    r"\b(?:that|those|them|they|their|it|its|he|she|him|her|his|the other|instead|"
    r"the (?:next|previous|second) one)\b)"
)


def contextual_question(goal: str) -> bool:
    text = normalise(unicodedata.normalize("NFKC", goal).replace("’", "'"))
    return bool(_DEPENDENT.match(re.sub(_PREFACE, "", text, count=1)))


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
_EXPLAIN_ACTION = re.compile(
    r"^(?:how (?:do|can|should|would) (?:i|we)|where (?:is|are|can i find)|"
    r"what (?:happens if|would happen if) (?:i|we)|which .{1,50} should i|"
    r"(?:explain|tell me|show me) how (?:i can|to))\b"
)
_MORE_TASKS = re.compile(r"(?:\b(?:then|also|and|afterwards)\b|[?!;,]\s*\w|[.]\s+\w)")
_FORMAT = re.compile(r"(?<=[?.!]) (?:please )?reply (?:with|in) ([^?.!;]{1,160})\??$")
_RECIPIENT = re.compile(
    r"[@<>:/]|\b(?:to|via|using|cc|bcc|on|email|mail|message|chat|thread|recipient|"
    r"post|text them|respond to|notify|attach)\b"
)


def view_intent(goal: str, *, read_only: bool = False) -> ViewIntent:
    """Narrow capabilities for queries. Mixed goals still need separate action evidence."""
    text = normalise(unicodedata.normalize("NFKC", goal).replace("’", "'"))
    if not text or text in SHORTCUTS or text in CONTROLS:
        return ViewIntent.PLAN
    if (reading := _READ.match(text)) and _AFTER_READ.search(text):
        if read_only or _DISCUSSION.search(text, reading.end()):
            return ViewIntent.ANSWER if _QUESTION.search(text, reading.end()) else ViewIntent.READ
        return ViewIntent.PLAN
    # A verb in an opening-hours question describes a fact. Exclude only
    # that verb so any other requested operation still requires a plan.
    if hours := _HOURS.match(text):
        text = hours[0].rsplit(" ", 1)[0] + " " + text[hours.end() :]
    task = _NO_INPUT.sub("", text)
    # A final answer-format instruction on a question describes this
    # conversation. Keep checking the rest of the request for mutations.
    # This can only remove write authority, never issue a reply externally.
    if (style := _FORMAT.search(task)) and not _RECIPIENT.search(style[1]):
        head = task[: style.start()]
        if _QUESTION.match(re.sub(_PREFACE, "", head, count=1)) or _YES_NO.match(head):
            task = head + " " + style[1]
            if not _CHANGE.search(task) and not _INSPECT.search(head):
                return ViewIntent.ANSWER
    explanation = re.sub(_PREFACE, "", task, count=1)
    if _EXPLAIN_ACTION.match(explanation) and not _MORE_TASKS.search(explanation):
        return ViewIntent.ANSWER
    if not _CHANGE.search(task):
        if _INSPECT.search(text):
            # Guidance can highlight or inspect a control, but a question
            # must not regain write capabilities just because it mentions it.
            return (
                ViewIntent.READ
                if _QUESTION.match(re.sub(_PREFACE, "", text, count=1)) or _READ.match(text)
                else ViewIntent.PLAN
            )
        if read := _READ.match(text):
            return ViewIntent.ANSWER if _QUESTION.search(text, read.end()) else ViewIntent.READ
        question = re.sub(_PREFACE, "", text, count=1)
        if _QUESTION.match(question) or _YES_NO.match(question) or _DEPENDENT.match(question):
            return ViewIntent.ANSWER
    # In an explicitly read-only context the user may use a free-form
    # question, e.g. in another language. This cannot enable any input.
    if not read_only or requests_preview(text):
        return ViewIntent.PLAN
    task = re.sub(r"\breply with\b", "", task)
    if _CHANGE.search(task) or re.search(
        r"^(?:please )?(?:email|message|book|schedule|complete|post|order|respond to)\b", task
    ):
        return ViewIntent.PLAN
    return ViewIntent.ANSWER


def asks_about_view(goal: str) -> bool:
    return view_intent(goal) is not ViewIntent.PLAN


def restricted_view_request(goal: str) -> bool:
    """A read or question whose only preview marker forbids input.

    Keep the original text for all permission checks. This classification
    allows a terminal read of an existing window, never a launch or write.
    """
    text = normalise(unicodedata.normalize("NFKC", goal).replace("’", "'"))
    remaining, count = _NO_INPUT.subn(" ", text)
    return count > 0 and not requests_preview(remaining) and asks_about_view(goal)


def read_only_question(goal: str) -> bool:
    return view_intent(goal, read_only=True) is ViewIntent.ANSWER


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
