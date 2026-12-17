# Third-party software

The optional developer-only [private practice fixture](fixtures/chess/README.md) uses [chess.js 1.4.0](https://www.npmjs.com/package/chess.js/v/1.4.0) for rule checking and portable game records. Its [BSD-2-Clause notice](fixtures/chess/THIRD_PARTY_LICENSE.txt) is included with the fixture. Neither the game nor its npm dependency ships in Orbit.app.

Orbit source uses the MIT licence in LICENSE. Reference projects were studied, with no source or assets copied. The [design notes](docs/REFERENCES.md) credit each project. A debug build uses the checkout. The release builder stages the Python runtime, engine wheels, extension and bridge in `Contents/Resources/OrbitRuntime` within the app. It omits browser binaries, personal profiles, npm build modules, speech models and Apple frameworks. This is a local development build. Review component licences, export requirements and notices before distributing a compiled package.

[pack_runtime.py](scripts/pack_runtime.py) stages uv-managed [CPython](https://github.com/python/cpython) 3.12 with its PSF and historical notices under `engine/.venv/lib/python3.12/LICENSE.txt`. The build ID is in `engine/.venv/PYTHON_BUILD`. The Python wheel versions and source checksums are in [engine/uv.lock](engine/uv.lock). The included runtime dependency list is in `engine/.venv/packages.json`. Licence identifiers below come from installed distribution metadata. The builder preserves the packages' licence files and checks for their presence.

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

[Playwright](https://github.com/microsoft/playwright) includes a Node.js driver. Its Node and third-party licence text is in `engine/.venv/lib/python3.12/site-packages/playwright/driver/LICENSE` with Playwright's `package/LICENSE`, `package/NOTICE` and `package/ThirdPartyNotices.txt` alongside it. [Pillow](https://github.com/python-pillow/Pillow) also ships native libraries with separate notices in the wheel.

When built with [build-whisper.sh](scripts/build-whisper.sh), the app includes [whisper.cpp](https://github.com/ggml-org/whisper.cpp) and its linked ggml components. See `Contents/Resources/Whisper-Notices.txt` for the included MIT notices and [the model guide](docs/WHISPER.md) for the separately downloadable weights.

Test and build tools include uv, pytest, pytest-asyncio, Ruff, mypy, TypeScript, Prettier and Chrome extension declarations. See [npm lockfile](extension/package-lock.json) for the exact dependency set. Extension runtime scripts contain original Orbit code and require no npm modules after compilation. Apple SDK symbols and system fonts are referenced at runtime using their platform APIs. Chrome for Testing is installed by Playwright for isolated browser work. Follow the upstream redistribution terms and include all relevant notices before bundling dependencies in a standalone installer.
