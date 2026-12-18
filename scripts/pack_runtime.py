"""Stage Orbit's locked runtime without the editable environment or a browser profile.

Invoked by assemble.py with the project Python. Swift and the browser host use -I -B
with this copy. The release can move without writing bytecode into signed resources.
"""

from __future__ import annotations

import base64
import hashlib
import importlib.metadata
import json
import os
import platform
import shutil
import subprocess
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
from metadata_macos import preserve_quarantine  # noqa: E402

ENGINE = ROOT / "engine"
LIB = Path("lib/python3.12")
SITE = LIB / "site-packages"
IGNORED = {"__pycache__", ".DS_Store", ".pytest_cache", ".mypy_cache", ".ruff_cache"}


def copy(source: Path, destination: Path) -> None:
    if source.is_symlink() or not source.is_file() or destination.exists():
        raise ValueError(f"Expected a regular file and a new destination for {source.name}")
    destination.parent.mkdir(exist_ok=True, parents=True)
    shutil.copyfile(source, destination)
    os.chmod(destination, 0o755 if os.access(source, os.X_OK) else 0o644)
    preserve_quarantine(source, destination)


def packages() -> dict[str, str]:
    manifest = tomllib.loads((ENGINE / "uv.lock").read_text())
    lock = {p["name"]: p for p in manifest["package"]}
    needed = {}
    stack = ["orbit-engine"]
    while stack:
        name = stack.pop()
        if name not in needed:
            needed[name] = lock[name]["version"]
            stack.extend(dep["name"] for dep in lock[name].get("dependencies", []))
    del needed["orbit-engine"]
    return needed


def install_wheels(runtime: Path) -> None:
    installed = Path(sys.prefix) / SITE
    versions = packages()
    for name, version in sorted(versions.items()):
        wheel = importlib.metadata.distribution(name)
        if wheel.version != version or not wheel.files:
            raise RuntimeError(f"Run make bootstrap for the locked {name} distribution")
        notices = []
        for member in wheel.files:
            relative = Path(member)
            # RECORD can reference the console scripts above site-packages.
            if ".." in relative.parts or relative.is_absolute() or relative.suffix == ".pyc":
                continue
            if relative.name in {"REQUESTED", "INSTALLER", "direct_url.json", "RECORD"}:
                continue
            source = installed / relative
            if not source.resolve().is_relative_to(installed.resolve()):
                raise RuntimeError("Wheel references a file outside site-packages")
            if member.hash and member.hash.mode == "sha256":
                with source.open("rb") as handle:
                    value = base64.urlsafe_b64encode(hashlib.file_digest(handle, "sha256").digest())
                if value.rstrip(b"=").decode() != member.hash.value:
                    raise RuntimeError(f"Installed wheel file has changed: {relative}")
            if relative.name.lower().startswith(("license", "licence")):
                notices.append(str(relative))
            copy(source, runtime / SITE / relative)
        if not notices:
            raise RuntimeError(f"No license notice found for {name}")
    (runtime / "packages.json").write_text(json.dumps(versions, indent=2, sort_keys=True) + "\n")


def stage(root: Path) -> None:
    if sys.version_info[:2] != (3, 12) or sys.platform != "darwin":
        raise RuntimeError("Run the macOS bootstrap first")
    base = Path(sys.base_prefix).resolve()
    if not base.is_relative_to((ROOT / ".local/python").resolve()):
        raise RuntimeError("Use Orbit's project-local uv CPython for packaging")
    root.mkdir(parents=True, exist_ok=False)
    runtime = root / "engine/.venv"
    python = runtime / "bin/python"
    copy(base / "bin/python3.12", python)
    for source in sorted((base / LIB).rglob("*")):
        relative = source.relative_to(base)
        if (
            SITE in relative.parents
            or relative == SITE
            or set(relative.parts) & IGNORED
            or source.suffix == ".pyc"
        ):
            continue
        if source.is_file():
            copy(source, runtime / relative)
            # uv rewrites build_time_vars to its installation path. Never ship
            # the builder's home directory and resolve paths again after a move.
            if source.match("_sysconfigdata_*.py"):
                target = runtime / relative
                template = target.read_text().replace(
                    json.dumps(str(base))[1:-1], "@ORBIT_PYTHON_PREFIX@"
                )
                target.write_text(
                    template + "\nimport sys\n"
                    "build_time_vars = {\n"
                    "    k: v.replace('@ORBIT_PYTHON_PREFIX@', sys.base_prefix)\n"
                    "    if isinstance(v, str) else v for k, v in build_time_vars.items()\n"
                    "}\n"
                )
    copy(base / "BUILD", runtime / "PYTHON_BUILD")
    install_wheels(runtime)

    # Explicitly include only runtime source and public project material.
    for location, suffixes in {
        "engine/src/orbit": {".py", ".js"},
        "fixtures/browser": {".html", ".txt", ".css", ".js"},
        "extension/dist": {".json", ".html", ".css", ".js", ".png"},
        "docs": {".md"},
        "shared/protocol": {".md"},
        "shared/schemas": {".json"},
    }.items():
        for source in sorted((ROOT / location).rglob("*")):
            path = source.relative_to(ROOT)
            if not IGNORED.intersection(path.parts) and source.suffix in suffixes:
                if not source.resolve().is_relative_to(ROOT / location):
                    raise ValueError("Runtime source outside the checkout")
                copy(source, root / path)
    for path in (
        "bridge/native_messaging/host.py",
        "bridge/native_messaging/register.py",
        "engine/launch.py",
        "engine/uv.lock",
        "extension/manifest.json",
        "extension/package-lock.json",
        "docs/images/agents-light.png",
        "docs/images/answer-light.png",
        "docs/images/automatic.png",
        "docs/images/automatic-named.png",
        "docs/images/controller-workflow-light.png",
        "docs/images/live-activity-dark.png",
        "docs/images/live-command.png",
        "docs/images/live-setup-dark.png",
        "docs/images/onboarding-demo.png",
        "docs/images/apple-search.png",
        "docs/images/tools-dark.png",
        "benchmarks/results/local-models-arm64.json",
        "docs/images/command.png",
        "docs/images/masked.png",
        "benchmarks/results/macos-arm64.json",
        "benchmarks/results/v0111-macos-arm64.json",
        "benchmarks/results/v0112-native.json",
        "README.md",
        "LICENSE",
        "THIRD_PARTY.md",
        "PRIVACY.md",
        "SECURITY.md",
        "ARCHITECTURE.md",
        "IMPLEMENTATION_STATUS.md",
        "ROADMAP.md",
        "BENCHMARKS.md",
    ):
        copy(ROOT / path, root / path)
    # Confirm that Python finds its new stdlib and dependencies in isolation.
    subprocess.run(
        [
            python,
            "-I",
            "-B",
            "-c",
            (
                "import sys,sysconfig,sqlite3,playwright,PIL.Image,regex,httpx,pydantic;"
                "from pathlib import Path;"
                "assert Path(sys.prefix).resolve()==Path(sys.argv[1]).resolve();"
                "assert Path(sysconfig.get_config_var('BINDIR')).resolve()=="
                "Path(sys.argv[1]).resolve()/'bin';"
                "assert all(Path(p).resolve().is_relative_to(sys.prefix) for p in sys.path)"
            ),
            runtime,
        ],
        check=True,
        cwd=root,
    )
    subprocess.run(
        [python, "-I", "-B", root / "engine/launch.py", "--help"],
        stdout=subprocess.DEVNULL,
        check=True,
        cwd=root,
    )
    print(f"Staged CPython {platform.python_version()} and {len(packages())} locked distributions")


if __name__ == "__main__":
    stage(Path(sys.argv[1]))
