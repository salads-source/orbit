"""Local, read-only file discovery for the authenticated desktop. No model or journal."""

from __future__ import annotations

import hmac
import os
import re
import secrets
import stat
import unicodedata
from collections.abc import Iterator
from contextlib import ExitStack, contextmanager
from pathlib import Path
from threading import Event
from time import monotonic
from typing import Annotated, Any, Literal

from pydantic import Field, field_validator

from orbit.ipc.control import Fault
from orbit.privacy import Policy, PrivacyBlocked, PrivacyFilter
from orbit.privacy.flow import infer
from orbit.privacy.text import REPLACEMENT, normalise

from .contract import TRASH, FilesList, absolute_folder, components
from .filesystem import changed, descend, directory, identity

MAX_DEPTH = 6
MAX_ENTRIES = 8192
MAX_RESULTS = 32
MAX_SECONDS = 3.0
MAX_READ = 16 * 1024
MAX_EXCERPT = 4096
MAX_SUGGESTIONS = 3
_DOCUMENTS = frozenset({"pdf", "png", "jpg", "jpeg", "gif", "tif", "tiff", "txt", "text"})
_TEXT = frozenset({"txt", "text", "md", "markdown", "rst", "csv", "tsv"})
_REFUSED = frozenset(
    """app bundle pkg mpkg dmg command sh bash zsh dylib exe com msi bat ps1 webloc alias
       scpt scptd applescript workflow action service plugin xpc kext prefpane desktop url
       key pem der p12 p8 pfx ppk crt cer gpg asc jks kdb kdbx keychain keychain-db
       env netrc mobileprovision provisionprofile keystore mobileconfig""".split()
)
_PRIVATE_DIRECTORIES = frozenset(
    {
        "cache",
        "caches",
        "cachestorage",
        "code cache",
        "gpucache",
        "__pycache__",
        "node_modules",
        "keychains",
        "cookies",
    }
)
_CREDENTIAL_NAME = re.compile(
    r"(?:^|[^a-z0-9])(?:id_(?:rsa|ecdsa|ed25519|dsa)|passwords?|passphrases?|"
    r"credentials?|secrets?|private[ _-]?keys?|api[ _-]?keys?|(?:access[ _-]?)?tokens?|"
    r"cookies?|login[ _-]?data)"
    r"(?:$|[^a-z0-9])"
)
_KEY_CONTENT = re.compile(
    r"-----BEGIN [^-\r\n]{1,64}-----|(?:ssh-(?:rsa|ed25519|dss)|ecdsa-sha2-\S{1,64})\s+\S{16,}",
    re.IGNORECASE,
)
# Finder invisibility and dataless cloud placeholders. Never hydrate files for preview.
_INELIGIBLE_FLAGS = getattr(stat, "UF_HIDDEN", 0x8000) | getattr(stat, "SF_DATALESS", 0x40000000)
_KEY = secrets.token_bytes(32)
type Packet = dict[str, Any]
type Hit = tuple[tuple[int, str, str], Packet]
type Extension = Annotated[str, Field(pattern=r"^[a-zA-Z0-9]{1,16}$")]


def _fold(text: str) -> str:
    return unicodedata.normalize("NFC", text).casefold()


class SearchFiles(FilesList):
    query: str = Field(default="", max_length=256, repr=False)
    extensions: list[Extension] = Field(default_factory=list, max_length=32, repr=False)
    order: Literal["recent", "name", "oldest"] = "recent"
    suggest_names: bool = False
    policy: Policy = Field(default_factory=Policy, repr=False)

    @field_validator("query")
    @classmethod
    def plain_words(cls, value: str) -> str:
        words = value.split()
        if (
            len(words) > 16
            or any(word in {".", ".."} for word in words)
            or any(c in "/\\:*?[]{}" or not c.isprintable() for c in value)
        ):
            raise ValueError("Use plain filename words without paths or wildcards")
        return " ".join(words)

    @field_validator("extensions")
    @classmethod
    def extensions_set(cls, value: list[str]) -> list[str]:
        return sorted({ext.lower() for ext in value})


def _shorter_stems(req: SearchFiles) -> set[str]:
    """Exact word order, omitting one word only. Never guess an extension."""
    if not req.suggest_names or not req.extensions or not _DOCUMENTS.issuperset(req.extensions):
        return set()
    words = unicodedata.normalize("NFC", req.query).split()
    if (
        not 2 <= len(words) <= 8
        or not all(word.isalpha() for word in words)
        or any(word.casefold() in _DOCUMENTS for word in words)
        or _CREDENTIAL_NAME.search(_fold(req.query))
    ):
        return set()
    letters = sum(map(len, words))
    return {
        " ".join(words[:index] + words[index + 1 :]).casefold()
        for index, word in enumerate(words)
        if letters - len(word) >= 6
    }


class InspectFile(FilesList):
    relative: str = Field(min_length=1, max_length=2048, repr=False)
    stamp: str = Field(pattern=r"^[0-9a-f]{64}$", repr=False)
    excerpt: bool = False
    policy: Policy = Field(default_factory=Policy, repr=False)

    @field_validator("relative")
    @classmethod
    def validate_relative(cls, value: str) -> str:
        if len(components(value)) > MAX_DEPTH + 1:
            raise ValueError("File outside search depth")
        return value


def _check(stop: Event) -> None:
    if stop.is_set():
        raise Fault("File search interrupted.")


def _allowed_name(name: str, *, folder: bool) -> bool:
    folded = unicodedata.normalize("NFKC", name).casefold()
    if (
        folded.startswith((".", "~$"))
        or folded.endswith((".", " "))
        or any(c in folded for c in "/\\:")
        or folded == TRASH.casefold()
        or _CREDENTIAL_NAME.search(folded)
    ):
        return False
    # Finder can treat directories with third-party extensions as packages.
    # Never assume an unfamiliar dotted directory is safe to recurse into.
    if folder:
        return "." not in folded and folded not in _PRIVATE_DIRECTORIES
    return not _REFUSED.intersection(folded.split(".")[1:])


def folder_for(request: SearchFiles | InspectFile) -> Path:
    """Validate intent before opening any root descriptor or taking a reservation."""
    p = request.policy
    if (
        p.allowed_origins
        or p.masks
        or p.hidden_ids
        or p.mask_width
        or p.share_image
        or "files" in p.excluded_targets
        or set(p.allowed_targets) - {"files"}
        or set(p.allowed_sources) - {"files"}
    ):
        raise Fault("This privacy policy does not allow local file discovery.")
    root = absolute_folder(request.folder)
    if any(not _allowed_name(part, folder=True) for part in root.parts[1:]):
        raise Fault("Choose a visible, ordinary folder outside application packages.")
    return root


def _eligible(info: os.stat_result, device: int, *, folder: bool) -> bool:
    if (
        info.st_uid != os.getuid()
        or info.st_dev != device
        or getattr(info, "st_flags", 0) & _INELIGIBLE_FLAGS
    ):
        return False
    if folder:
        return stat.S_ISDIR(info.st_mode)
    return (
        stat.S_ISREG(info.st_mode)
        and info.st_nlink == 1
        and not info.st_mode & (stat.S_ISUID | stat.S_ISGID | 0o111)
    )


def _stamp(grant: str, relative: str, chain: tuple[str, ...], info: os.stat_result) -> str:
    # A process-local capability binds exactly this result to its metadata
    # and containing directories. No file is opened to compute it.
    fields = (
        grant,
        relative,
        *chain,
        info.st_dev,
        info.st_ino,
        info.st_mode,
        info.st_uid,
        info.st_gid,
        info.st_nlink,
        info.st_size,
        info.st_mtime_ns,
        info.st_ctime_ns,
        getattr(info, "st_flags", 0),
    )
    return hmac.digest(_KEY, "\0".join(map(str, fields)).encode(), "sha256").hex()


def search_files(req: SearchFiles, stop: Event) -> Packet:
    _check(stop)
    path = folder_for(req)
    grant = str(path) + "\0" + req.policy.model_dump_json()
    words = _fold(req.query).split()
    extensions = set(req.extensions)
    stems = _shorter_stems(req)
    suggested_stem: str | None = None
    suggestions: list[Hit] = []
    deadline = monotonic() + MAX_SECONDS
    hits: list[Hit] = []
    scanned = 0
    truncated = False

    def visit(fd: int, prefix: str, chain: tuple[str, ...]) -> bool:
        nonlocal scanned, truncated, suggested_stem
        with os.scandir(fd) as entries:
            for entry in entries:
                _check(stop)
                if scanned >= MAX_ENTRIES or monotonic() >= deadline:
                    truncated = True
                    return False
                scanned += 1
                if not _allowed_name(entry.name, folder=False):
                    continue
                relative = prefix + entry.name
                try:
                    components(relative)
                    info = entry.stat(follow_symlinks=False)
                    folder = stat.S_ISDIR(info.st_mode)
                    if not _eligible(info, device, folder=folder):
                        continue
                    if folder:
                        if not _allowed_name(entry.name, folder=True):
                            continue
                        if len(chain) > MAX_DEPTH:
                            truncated = True
                            continue
                        with descend(fd, [entry.name]) as child:
                            opened = os.fstat(child)
                            if not os.path.samestat(info, opened) or not _eligible(
                                opened, device, folder=True
                            ):
                                raise changed()
                            complete = visit(child, relative + "/", (*chain, identity(child)))
                            # A held descriptor remains readable if another process
                            # moves its directory outside the grant. Drop the entire
                            # result if a traversed subtree no longer belongs here.
                            try:
                                current = os.stat(entry.name, dir_fd=fd, follow_symlinks=False)
                            except OSError:
                                raise changed() from None
                            if not os.path.samestat(opened, current) or not _eligible(
                                current, device, folder=True
                            ):
                                raise changed()
                            if not complete:
                                return False
                        continue
                except (ValueError, OSError):
                    truncated = True
                    continue
                name = _fold(entry.name)
                if extensions and Path(name).suffix[1:] not in extensions:
                    continue
                match = all(word in name for word in words)
                if not match:
                    if not stems or hits or truncated:
                        continue
                    stem = re.sub(r"[ _-]+", " ", Path(name).stem)
                    if stem not in stems:
                        continue
                    if len(suggestions) == MAX_SUGGESTIONS or (
                        suggested_stem is not None and stem != suggested_stem
                    ):
                        # No ranking or first-directory bias. Keep looking for
                        # ordinary matches but withhold all ambiguous alternatives.
                        stems.clear()
                        suggestions.clear()
                        continue
                    suggested_stem = stem
                when = {"name": 0, "recent": -info.st_mtime_ns, "oldest": info.st_mtime_ns}[
                    req.order
                ]
                hit: Hit = (
                    (when, name, relative),
                    {
                        "relative": relative,
                        "size": info.st_size,
                        "modified": info.st_mtime,
                        "stamp": _stamp(grant, relative, chain, info),
                    },
                )
                if not match:
                    suggestions.append(hit)
                    continue
                hits.append(hit)
                hits.sort(key=lambda hit: hit[0])
                if len(hits) > MAX_RESULTS:
                    truncated = True
                    hits.pop()
        return True

    try:
        with directory(path) as root:
            device = os.fstat(root).st_dev
            if not _eligible(os.fstat(root), device, folder=True):
                raise changed()
            visit(root, "", (identity(root),))
            with directory(path) as current:
                if identity(current) != identity(root) or not _eligible(
                    os.fstat(current), device, folder=True
                ):
                    raise changed()
    except (OSError, ValueError):
        raise Fault("Cannot search that folder. Check the selection and access.") from None
    _check(stop)
    result: Packet = {
        "matches": [hit for _, hit in hits],
        "scanned": scanned,
        "truncated": truncated,
    }
    if suggestions and not hits and not truncated:
        result["suggestions"] = [hit for _, hit in sorted(suggestions)]
    return result


@contextmanager
def _verified(
    req: InspectFile, path: Path, stop: Event
) -> Iterator[tuple[int, str, os.stat_result]]:
    _check(stop)
    parts = components(req.relative)
    with ExitStack() as stack:
        fd = stack.enter_context(directory(path))
        device = os.fstat(fd).st_dev
        chain = [identity(fd)]
        if not _eligible(os.fstat(fd), device, folder=True):
            raise changed()
        for part in parts[:-1]:
            _check(stop)
            if not _allowed_name(part, folder=True):
                raise changed()
            fd = stack.enter_context(descend(fd, [part]))
            if not _eligible(os.fstat(fd), device, folder=True):
                raise changed()
            chain.append(identity(fd))
        name = parts[-1]
        info = os.stat(name, dir_fd=fd, follow_symlinks=False)
        grant = str(path) + "\0" + req.policy.model_dump_json()
        if (
            not _allowed_name(name, folder=False)
            or not _eligible(info, device, folder=False)
            or not hmac.compare_digest(req.stamp, _stamp(grant, req.relative, tuple(chain), info))
        ):
            raise changed()
        yield fd, name, info


def _read(fd: int, name: str, info: os.stat_result, stop: Event) -> str:
    if _fold(Path(name).suffix)[1:] not in _TEXT or not 0 <= info.st_size <= MAX_READ:
        raise Fault("Choose a plain UTF-8 text file up to 16 KiB for an excerpt.")
    _check(stop)
    handle = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK, dir_fd=fd)
    try:
        opened = os.fstat(handle)
        if (
            not os.path.samestat(info, opened)
            or info.st_ctime_ns != opened.st_ctime_ns
            or not _eligible(opened, info.st_dev, folder=False)
            or opened.st_size != info.st_size
        ):
            raise changed()
        content = bytearray()
        while len(content) < info.st_size:
            _check(stop)
            chunk = os.read(handle, info.st_size - len(content))
            if not chunk:
                raise changed()
            content.extend(chunk)
        if os.fstat(handle).st_ctime_ns != opened.st_ctime_ns:
            raise changed()
    finally:
        os.close(handle)
    text = content.decode("utf-8-sig")
    if any(unicodedata.category(c) == "Cc" and c not in "\t\r\n" for c in text):
        raise Fault("Binary content cannot be previewed.")
    return text.replace("\r\n", "\n").replace("\r", "\n")


def inspect_file(req: InspectFile, stop: Event) -> Packet:
    _check(stop)
    path = folder_for(req)
    try:
        with _verified(req, path, stop) as (fd, name, info):
            if not req.excerpt:
                _check(stop)
                return {"excerpt": "", "truncated": False, "labels": []}
            text = _read(fd, name, info, stop)
        _check(stop)
        labels = set(infer(text))
        clean = normalise(text)
        if "CREDENTIAL" in labels or _KEY_CONTENT.search(clean):
            raise Fault("Credential material cannot be previewed.")
        # Scan the complete file before clipping. A match straddling the
        # display boundary must not leave its prefix in the returned text.
        safe = PrivacyFilter(req.policy).redact(text)
        if safe != clean and labels == {"PUBLIC"}:
            labels.add("CONFIDENTIAL")
        end = MAX_EXCERPT
        marker = safe.rfind(REPLACEMENT, 0, end + len(REPLACEMENT))
        if marker >= 0 and marker < end < marker + len(REPLACEMENT):
            end = marker
        with _verified(req, path, stop):
            _check(stop)
            return {"excerpt": safe[:end], "truncated": len(safe) > end, "labels": sorted(labels)}
    except (ValueError, OSError, PrivacyBlocked):
        raise Fault(
            "Cannot inspect this selection safely. Search again or choose another file."
        ) from None
