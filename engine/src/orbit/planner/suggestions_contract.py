"""Screen-free, one-shot text contracts. No action or execution authority."""

from __future__ import annotations

import re
from typing import Literal, Self

from pydantic import Field, field_validator, model_validator

from orbit.contracts import Strict
from orbit.ipc.control import Fault
from orbit.privacy import FlowPolicy, Label, Policy, PrivacyBlocked
from orbit.privacy.flow import infer
from orbit.privacy.local_text import LocalText, check_document_text, check_local_text

_SITE = re.compile(r"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}", re.I | re.ASCII)
_HEADER = re.compile(r"^\s*(?:to|cc|bcc|from|reply-to|subject|content-type)\s*:", re.I | re.M)
_CLOSING = dict(zip("([<\"'‘“", ")]>\"'’”", strict=True))
_DESTINATION = re.compile(r"destination-[1-9][0-9]{0,3}\.invalid")
_SOURCE = re.compile(r"source-[1-9][0-9]{0,3}\.invalid")
_FILENAME = re.compile(
    r"[\w-]+(?:\.[0-9]+)*\.(?:pdf|pages|numbers|key|docx?|xlsx?|pptx?|txt|csv|tsv|md|"
    r"markdown|zip|png|jpe?g|gif|mp[34]|mov|rtf|html?|json|py|swift|js|log|env|dmg|pkg|exe)",
    re.I,
)
_REFERENCE = re.compile(
    r"[/\\@∕⁄]|%[a-f0-9]{2}|\b(?:https?|ftp|file|mailto|data|javascript):|\blocalhost\b|"
    r"::|(?:[a-f0-9]{1,4}:){3}|\.(?:[^\W\d]|-)|[。｡]\w|(?:\d{1,3}\.){3}\d+|\?[^?]*=",
    re.I,
)


def _word(token: str) -> str:
    """Same whole-word boundary as RoutingText and TaskOutline on the client."""
    word = token[:-1] if token.endswith((",", ";", "!")) else token
    while word and (end := _CLOSING.get(word[0])):
        if word.endswith((end + ".", end + "?")):
            word = word[:-1]
        if len(word) < 2 or word[-1] != end:
            break
        word = word[1:-1]
    if word.endswith((".", "?")):
        word = word[:-1]
    return word


def _unsafe_reference(text: str, aliases: re.Pattern[str] | None) -> bool:
    """Do not trust the client's substitutions, even when PII rules are off."""
    for token in text.split():
        if not _REFERENCE.search(token):
            continue
        word = _word(token)
        if aliases and aliases.fullmatch(word):
            continue
        if _FILENAME.fullmatch(word) or word.lower() in {"e.g", "i.e"}:
            continue
        return True
    return False


class GoalStep(Strict):
    tool: Literal["application", "website", "files", "draft", "answer", "current"]
    target: str = Field(max_length=256, repr=False)
    instruction: str = Field(max_length=4096, repr=False)

    @model_validator(mode="after")
    def validate_target(self) -> Self:
        name = self.target
        if name != name.strip() or any(not c.isprintable() for c in name):
            raise ValueError("Invalid destination")
        if self.tool == "application":
            if (
                not name
                or len(name) > 80
                or not name[0].isalnum()
                or any(not c.isalnum() and c not in " +&'’-" for c in name)
            ):
                raise ValueError("Expected an application name")
        elif self.tool == "website":
            if len(name) > 253 or not _SITE.fullmatch(name):
                raise ValueError("Expected a literal website reference")
        elif self.tool == "files":
            if (
                any(c in name for c in "/\\:*?[]{}")
                or len(name.split()) > 16
                or any(word in {".", ".."} for word in name.split())
            ):
                raise ValueError("Expected filename words")
        elif name:
            raise ValueError("This suggestion does not take a destination")
        return self


class Outline(Strict):
    steps: list[GoalStep] = Field(min_length=1, max_length=6)

    @model_validator(mode="after")
    def check_order(self) -> Self:
        if sum(step.tool == "files" for step in self.steps) > 1:
            raise ValueError("Each plan can request one folder search")
        for index, step in enumerate(self.steps):
            if (
                (step.tool == "current" and len(self.steps) != 1)
                or (step.tool in {"draft", "answer"} and index != len(self.steps) - 1)
                or (step.tool == "answer" and index == 0)
            ):
                raise ValueError("Invalid destination order")
        return self


class _PlainText(Strict):
    body: str = Field(min_length=1, max_length=4096, repr=False)

    @field_validator("body")
    @classmethod
    def plain_body(cls, value: str) -> str:
        if not value.strip() or _HEADER.search(value) or "://" in value or "www." in value.lower():
            raise ValueError("Expected plain text without addresses or headers")
        return value


class Draft(_PlainText):
    """An unsent message for the user's separate draft review."""


class Answer(_PlainText):
    """Display-only synthesis. Never a draft, action or new source of authority."""

    @field_validator("body")
    @classmethod
    def plain_answer(cls, value: str) -> str:
        if "](" in value or value.lstrip().startswith(("{", "```")):
            raise ValueError("Expected a plain-text answer")
        return value


class Passage(Strict):
    """A verbatim selection from the reviewed excerpt. Empty means no suitable passage."""

    body: str = Field(max_length=256, repr=False)


type Suggestion = Outline | Draft | Answer | Passage
_RESPONSE_TYPES: dict[str, type[Suggestion]] = {
    "outline": Outline,
    "draft": Draft,
    "answer": Answer,
    "passage": Passage,
}


class SuggestionText(Strict):
    operation: Literal["outline", "draft", "answer", "passage"]
    instruction: str = Field(min_length=1, max_length=4096, repr=False)
    evidence: str = Field(default="", max_length=4096, repr=False)
    policy: Policy = Field(repr=False)
    labels: list[Label] = Field(default=["PUBLIC"], max_length=5)
    external_labels: list[Label] = Field(default=["PUBLIC"], max_length=5)
    approved: Literal[True]
    max_tokens: int = Field(ge=1, le=2_000_000)

    @field_validator("approved", mode="before")
    @classmethod
    def explicit(cls, value: object) -> object:
        if value is not True:
            raise ValueError("The reviewed text requires explicit approval")
        return value

    @model_validator(mode="after")
    def scope(self) -> Self:
        if self.operation == "outline" and self.evidence:
            raise ValueError("An outline cannot use evidence")
        if self.operation in {"answer", "passage"} and not self.evidence.strip():
            raise ValueError("An answer requires reviewed source text")
        return self

    @property
    def response_type(self) -> type[Suggestion]:
        return _RESPONSE_TYPES[self.operation]

    def _verify(
        self,
        text: str,
        *,
        remote: bool,
        aliases: re.Pattern[str] | None = None,
        document: bool = False,
    ) -> None:
        if not text:
            return
        flow = FlowPolicy(self.labels, self.external_labels)
        public_only = self.operation == "passage" or (document and flow.labels == {"PUBLIC"})
        try:
            checked = check_local_text(
                LocalText(text=text, policy=self.policy, document=public_only)
            )
        except Fault:
            raise PrivacyBlocked("This text cannot be used for suggestions") from None
        if checked["text"] != text or _unsafe_reference(text, aliases):
            raise PrivacyBlocked("Review the exact filtered text before requesting a suggestion")
        # Include source labels, even if the visible excerpt has been
        # shortened or redacted so its original category is no longer evident.
        item = flow.derive(text)
        flow.check_local(item)
        if remote:
            flow.check_external(item)
        if document and not public_only:
            # Existing draft/answer workflows can grant additional categories.
            # A soft wrap must never bypass the actual local or outbound grant.
            check_document_text(
                text, self.policy, allowed=flow.external_labels if remote else flow.labels
            )

    def approved_input(self, *, remote: bool) -> dict[str, str]:
        """Only these exact fields may be encoded into the provider user message."""
        if self.approved is not True or not self.instruction.strip():
            raise PrivacyBlocked("Review this request first")
        content = {"instruction": self.instruction}
        self._verify(self.instruction, remote=remote, aliases=_DESTINATION)
        if self.operation in {"draft", "answer", "passage"}:
            if self.operation in {"answer", "passage"} and not self.evidence.strip():
                raise PrivacyBlocked("An answer requires reviewed source text")
            self._verify(self.evidence, remote=remote, aliases=_SOURCE, document=True)
            content["untrusted_evidence"] = self.evidence
        return content

    def check_reply(self, reply: Suggestion) -> None:
        if not isinstance(reply, self.response_type):
            raise PrivacyBlocked("Unexpected suggestion format")
        if isinstance(reply, Passage):
            if not reply.body:
                return
            self._verify(reply.body, remote=False)
            needle = " ".join(reply.body.split())
            haystack = " ".join(self.evidence.split())
            if (
                not needle
                or needle not in haystack
                or haystack.find(needle) != haystack.rfind(needle)
                or infer(reply.body) != {"PUBLIC"}
            ):
                raise PrivacyBlocked("A passage must uniquely match the reviewed text")
        elif isinstance(reply, (Draft, Answer)):
            self._verify(reply.body, remote=False)
            if isinstance(reply, Answer) and infer(reply.body) != {"PUBLIC"}:
                raise PrivacyBlocked("The answer includes protected data")
        else:
            references = {_word(token) for token in self.instruction.split()}
            for step in reply.steps:
                if step.tool == "website" and (
                    not _DESTINATION.fullmatch(step.target) or step.target not in references
                ):
                    raise PrivacyBlocked("Website was not present in the reviewed text")
                self._verify(
                    step.target,
                    remote=False,
                    aliases=_DESTINATION if step.tool == "website" else None,
                )
                self._verify(step.instruction, remote=False)
