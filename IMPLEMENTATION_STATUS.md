# Orbit implementation log

This checklist is the continuation point. A checked phase means its integration gate ran. See the evidence below for supported scope, gaps and test status. No cloud inference or personal profiles are used for development.

- [x] 0 · Inspect macOS, research references, decide architecture and protocol
- [x] 1 · Typed contracts, local runtime, WAL journal, RPC, mock, test harness
- [x] 2 · Isolated Playwright, observations, verification, provider codecs, fixtures
- [ ] 3 · Tab-bound MV3 extension, dedicated native messaging bridge, lifecycle
- [ ] 4 · Swift client, onboarding, menu, command panel, dashboard, settings
- [ ] 5 · Scoped macOS execution, capture, AX and overlays
- [ ] 6 · Privacy controls, redaction, preview, permission tests, enable inference gates
- [ ] 7 · Local voice, interruption and shortcuts
- [ ] 8 · Scheduler, independent contexts, reservations, version and information flow
- [ ] 9 · File recovery, dependencies, workflow recording and deterministic replay
- [ ] 10 · Integration, visual QA, benchmark, packaging, docs and final acceptance

## 0 · Decisions
Empty workspace on macOS 26.6.2 arm64, Swift 6.3.3, Xcode 27.2 installed separately from selected CLI tools, Node 24.20, npm 11, uv 0.12.17, Chrome 159. Target macOS 14. See [reference review](docs/REFERENCES.md) and [wire contract](shared/protocol/v1.md).

Swift owns human interaction and privileged OS APIs. Python owns the single policy-checked action loop and serves the Swift child connection. A second, restricted socket only accepts browser bindings and replies. A task owns a backend. Neither remote models nor page contents can open IPC methods. Planning occurs outside resource locks. All writes to live targets require explicit review. Start with synthetic data only.

## 1 · Runtime foundations
- Python 3.12.14 project-local uv environment, locked dependencies in engine/uv.lock. Playwright 1.66 Chromium revision 1259 installed separately. On this Mac Finder marked the editable package path file hidden. Restored the project path file's visibility and set pytest pythonpath explicitly.
- engine/src/orbit/{contracts.py,agent/state.py,storage/db.py,ipc/control.py,providers/mock.py}: strict Pydantic actions, guarded lifecycle, WAL migrations and interruption on restart, private same-user authenticated RPC with bounded coalescing and reverse desktop calls, offline model.
- 5/5 core tests passed, including real Unix socket authentication/rejection and disconnect. macOS sandbox blocked bind so reran in the permitted local test environment. 15 browser wire tests passed. Ruff and mypy passed for core modules. Full runtime binding and execution to follow.

## 2 · Live local loop
- Typed one-action planner, deterministic commands, permission checks, exact confirmation, isolated Playwright and synthetic browser fixtures. Resource locks and re-observation before dispatch run from the beginning. Early dependent scheduler primitives are in place for the safety tests.
- 13 provider mock/config tests and five Playwright tests passed. Ten core and loop tests passed together including three parallel real Chromium searches, changed-state reapproval and stop during suspended inference. Two child-process tests passed checking event stream, journal, disconnect, EOF and shutdown. Desktop agent reports 13 Swift tests plus one real Swift → Python → Chromium integration passing.
- engine/launch.py explicitly pins the checkout import path for isolated Python because Finder's hidden flag returned on editable .pth files. The desktop client uses this launcher.
- Provider wire adapters are being validated with offline fixtures. No external model access is used.
- Phase 2 gate passed with 131 Python tests overall, mypy for 43 modules and Ruff. Includes 51 provider wire tests covering six adapters, streaming and non-streaming offline transports, and 27 synthetic privacy tests. Live endpoint behavior remains untested. The CLI initially stalled after successful execution due to an already-finished asyncio worker callback. Replaced drain with a yielding wait, added a regression test, and reran make demo to clean exit.

## 3 · Chrome
Real native messaging host process with temporary profile and registered synthetic extension caller passed 4 hub tests and 3 end-to-end service tests covering a stale approval after policy edit, exact binding, execution and target loss. Actual extension integration pending.
