# Third-party software

Orbit source uses the MIT licence in LICENSE. Reference projects were studied, with no source or assets copied. The [design notes](docs/REFERENCES.md) credit each project. Orbit's local builder installs these dependencies separately. The local .app uses the checkout's environment. It does not redistribute a browser, Python, node_modules, speech models or Apple frameworks.

The Python runtime manifest and checksums are in [engine/uv.lock](engine/uv.lock). Licence identifiers below come from the installed distribution metadata. Licence files are preserved in the packages' dist-info directories.

| Packages | Licence |
|---|---|
| [Playwright](https://github.com/microsoft/playwright-python) | Apache-2.0 |
| [Pillow](https://github.com/python-pillow/Pillow) | MIT-CMU |
| [httpx](https://github.com/encode/httpx), httpcore, idna | BSD-3-Clause |
| [Pydantic](https://github.com/pydantic/pydantic), pydantic-core, annotated-types, typing-inspection, anyio, h11 | MIT |
| [regex](https://pypi.org/project/regex/) | Apache-2.0 AND CNRI-Python |
| certifi | MPL-2.0, unmodified CA bundle |
| typing-extensions | PSF-2.0 |
| greenlet | MIT AND PSF-2.0 |

Test and build tools include uv, pytest, pytest-asyncio, Ruff, mypy, TypeScript, Prettier and Chrome extension declarations. See [npm lockfile](extension/package-lock.json) for the exact dependency set. Extension runtime scripts contain original Orbit code and require no npm modules after compilation. Apple SDK symbols and system fonts are referenced at runtime using their platform APIs. Chrome for Testing is installed by Playwright for isolated browser work. Follow the upstream redistribution terms and include all relevant notices before bundling dependencies in a standalone installer.
