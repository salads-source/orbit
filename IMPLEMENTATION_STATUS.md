# Orbit implementation log

This checklist is the continuation point. A checked phase means its integration gate ran. Intermediate counts are historical snapshots. See the evidence below for supported scope, gaps and test status. No cloud inference or personal profiles are used for development.

- [x] 0 · Inspect macOS, research references, decide architecture and protocol
- [x] 1 · Typed contracts, local runtime, WAL journal, RPC, mock, test harness
- [x] 2 · Isolated Playwright, observations, verification, provider codecs, fixtures
- [x] 3 · Tab-bound MV3 extension, dedicated native messaging bridge, lifecycle
- [x] 4 · Swift client, onboarding, menu, command panel, dashboard, settings
- [x] 5 · Scoped macOS execution, capture, AX and overlays
- [x] 6 · Privacy controls, redaction, preview, permission tests, enable inference gates
- [x] 7 · Local voice, interruption and shortcuts
- [x] 8 · Scheduler, independent contexts, reservations, version and information flow
- [x] 9 · File recovery, dependencies, workflow recording and deterministic replay
- [ ] 10 · Integration, visual QA, benchmark, packaging, docs and final acceptance

## 0 · Decisions
Empty workspace on macOS 26.6.2 arm64, Swift 6.3.3, Xcode 27.2 installed separately from selected CLI tools, Node 24.20, npm 11, uv 0.12.17, Chrome 159. Target macOS 14. See [reference review](docs/REFERENCES.md) and [wire contract](shared/protocol/v1.md).

Swift owns human interaction and privileged OS APIs. Python owns the single policy-checked action loop and serves the Swift child connection. A second, restricted socket only accepts browser bindings and replies. A task owns a backend. Neither remote models nor page contents can open IPC methods. Planning occurs outside resource locks. All writes to live targets require explicit review. Start with synthetic data only.

## 1 · Runtime foundations
- Python 3.12.14 project-local uv environment, locked dependencies in engine/uv.lock. Playwright 1.66 Chromium revision 1259 installed separately. On this Mac Finder marked the editable package path file hidden. Restored the project path file's visibility and set pytest pythonpath explicitly.
- engine/src/orbit/{contracts.py,agent/state.py,storage/db.py,ipc/control.py,providers/mock.py}: strict Pydantic actions, guarded lifecycle, WAL migrations and interruption on restart, private same-user authenticated RPC with bounded coalescing and reverse desktop calls, offline model.
- 5/5 core tests passed, including real Unix socket authentication/rejection and disconnect. macOS sandbox blocked bind so reran in the permitted local test environment. 15 browser wire tests passed. Ruff and mypy passed for core modules.

## 2 · Live local loop
- Typed one-action planner, deterministic commands, permission checks, exact confirmation, isolated Playwright and synthetic browser fixtures. Resource locks and re-observation before dispatch run from the beginning. Early dependent scheduler primitives are in place for the safety tests.
- 13 provider mock/config tests and five Playwright tests passed. Ten core and loop tests passed together including three parallel real Chromium searches, changed-state reapproval and stop during suspended inference. Two child-process tests passed checking event stream, journal, disconnect, EOF and shutdown. Desktop agent reports 13 Swift tests plus one real Swift → Python → Chromium integration passing.
- engine/launch.py explicitly pins the checkout import path for isolated Python because Finder's hidden flag returned on editable .pth files. The desktop client uses this launcher.
- Provider wire adapters use offline fixtures. No external model access is used.
- Phase 2 gate passed with 131 Python tests overall, mypy for 43 modules and Ruff. Includes 51 provider wire tests covering six adapters, streaming and non-streaming offline transports, and 27 synthetic privacy tests. Live endpoint behavior remains untested. The CLI initially stalled after successful execution due to an already-finished asyncio worker callback. Replaced drain with a yielding wait, added a regression test, and reran make demo to clean exit.

## 3 · Chrome
Real native messaging host process with temporary profile and registered synthetic extension caller passed 4 hub tests and 3 end-to-end service tests covering a stale approval after policy edit, exact binding, execution and target loss.
- Real Chrome for Testing 160 in fresh temporary profiles with the unpacked MV3 extension and native host passed background tab and window tests B/C. Verified active tab/window IDs, focus, inactive DOM and screenshot capture, human intervention, navigation and target closure. The popup's production assignment message is sent programmatically inside the real popup. No personal Chrome registration. Headless pages can both report visible, so tests use the actual active tab IDs. Applied viewport clipping for the browser warning bar.
- Ten integration tests passed together covering service + real extension background click, paired host with simulated tab responses, native process lifecycle and extension behavior. Seven TypeScript tests and strict compilation passed. Worker only operates on explicit bindings. Further recording and download scope work tracked below.

## 4 · Native shell
- The local ad-hoc signed build/Orbit.app was launched via desktop/scripts/test-ui.sh against temporary state. The self-check exercised onboarding, the command panel, authenticated engine, offline preview and real Playwright search, agent window, settings, stop, rearm and shutdown. Inspected light and dark renders in build/ui-check. Corrected initial row clipping and a transparent settings background. Library sharing pane compiled in OrbitUI. Registration and real credentials remained untouched.
- IPC now includes content-free journal, replay-resistant numbered requests, retention, live policy replacement and placeholder/transfer schemas. Tests include the local regex filtering, Apple Vision still to be verified separately, and a one-shot field secret through a controlled backend. Eight TypeScript tests passed including recording consent schema. All model tests remain offline.

## 5 · Scoped macOS
- Native gate, window pinning, AX control, ScreenCaptureKit, Vision, guarded Quartz and companion highlights compiled. Twenty native and client XCTest cases passed at this gate. Apple Vision recognized a synthetic 2× image, invalid inputs were withheld. Native request/confirmation/cancellation passed with a synthetic desktop client and real engine child.
- fixtures/desktop/build.sh --self-test built and launched build/OrbitFixture.app, verifying its search, checkbox and accessibility metadata. desktop/scripts/test-fixture.sh returned 77 at the cross-process AX permission check without prompting. Cross-app automation, live ScreenCaptureKit and physical intervention need explicit macOS grants and manual verification. No permissions were changed.

## 6–9 · Early integration checks
- A real Chrome fixture exercised masking through movement, resize, and disappearance. Image tests use a synthetic OCR success flag outside native XCTest. Local-only and mock-provider coverage includes matching the exact sanitized bytes against an intercepted model request. No live inference.
- Live approvals now invalidate on local changes under an adaptive sampling loop. No model calls during review. Tests cover confirmation, changed-state rejection, bounded waits, cancellation, lock conflicts, one-field substitution and audited transfers.
- Versioned local workflows replay verified search steps with substituted inputs. Observed zero inference during replay. Moving the target interrupted before writing. Captured and replayed a demonstration in two newly assigned Chrome for Testing tabs. Tests confirmed typed values absent from exported recipe and saved database.
- make test-integration passed 27 Python integration tests plus the Swift engine test before the recovery migration. See final verification below for the final totals.

## 6 · Privacy and control gate
- The signed application self-check exercised real Vision OCR on the synthetic browser image, a blacked-out search field, removal of the corresponding semantic control, and rearming after two synthetic in-app Escape events. Reviewed light/dark settings, the mask editor, filtered preview, Files and Sharing screens in build/ui-check.
- engine/src/orbit/privacy, providers and desktop/Sources/OrbitPrivacy implement the privacy boundary. Coverage includes matching a sealed preview to an intercepted HTTP payload and rejecting modified or stale observations. Live endpoints are deliberately untested. Content detection remains probabilistic where OCR is involved.
- Optional verify_text is a task-local postcondition. The supervisor checks it against one visible, filtered element before completing a run. It is excluded from inference, journal and workflow storage. Tests covered matching, missing and masked values.
- During phase 7, whisper.cpp 1.9.6 compiled and transcribed a system-synthesized utterance in an opt-in isolated test using a SHA-256 checked temporary tiny.en download. Physical microphone and Apple Speech permission tests remain outstanding.

## 8–9 · Additional integration evidence
- Test cancelled one of three live Chromium agents at a planning barrier. The remaining two verified different results and only their two task IDs appeared in the journal. Scheduler, verification, intercepted provider, workflow and Chrome runtime group passed 17 tests.
- Reviewed file RPCs now share the engine coordinator. Service tests through the authenticated child create, edit, move, checkpoint and undo files, reject a subsequent human edit, clear history, and invalidate pending reviews on stop, pause, shutdown, reset and disconnect. All 15 tests in the combined desktop/IPC/managed group passed. Recovery module tests include APFS rollback and terminated child workers. Details in [docs/RECOVERY.md](docs/RECOVERY.md).
- A clean-copy bootstrap passed before adding the managed-Python preference. Staging in a temporary private directory fixed an intermittent Finder metadata signing failure. Release assembly stages CPython and locked runtime dependencies.

## 7 · Local voice gate
- desktop/Sources/{OrbitAudio,OrbitWhisper} and OrbitUI/Voice.swift build with push-to-talk, opt-in continuous mode, local voice activity detection, on-device Apple Speech, local Whisper and interruptible synthesis. 12 Whisper unit tests and the separate download/transcription test passed. A signed synthetic UI check passed partial and final voice events without opening a microphone. Live Apple Speech, acoustic performance and hardware shortcut behavior still require a Mac grant. See [docs/WHISPER.md](docs/WHISPER.md).

## 8 · Scheduling and flow gate
- Independent browser agents, cancellation of one at a three-party barrier, emergency queue stop, concurrent approval watchers and reader/writer conflicts are covered. engine/tests/test_managed.py tests explicit labelled transfer, refusal, content-free audit and local field substitution. engine/tests/test_resources.py checks conflict after version change, bounded contention, cancellation and release.
- The native XCTest ChromeEngineIntegrationTests exercises the command handler, real Python child, native host, MV3 extension and a second focused Chrome for Testing window. It verified the confirmed click and visible result and checked the second input remained focused and unchanged. The synthetic URL route and temporary profile are isolated. No personal Chrome configuration was touched.

## 9 · Recovery and workflow gate
- The workflow library supports reviewed save, JSON import and step removal, versioning, fresh inputs, origin and geometry checks, field echo, explicit replay and local invalidation. Tested one-time delayed start and a visible-text trigger within the live grant. Waiting holds no inference or scheduler slot. Pause and emergency cancellation release pending timers. Conditions and inputs are excluded from the saved recipe. No external scheduler is used.
- Latest combined loop and workflow run passed 16 tests and mypy passed all 59 engine source modules. Three Swift Library contract tests passed. The file manager's independent suite passed 37 tests, including real child termination at journal boundaries. A changed resource invalidates overlapping pending changes while an independent pending change remains applicable.
- The first release build with CPython 3.12.14, 15 locked runtime distributions and Whisper 1.9.6 launched from a relocated, temporary path. Extension export, host registration in an empty fixture profile, UI, private engine startup, Vision redaction and stop all passed. codesign verification passed before and after launch. Subsequent changes require a new build.

## 10 · Integration and verification

- Commands, release staging and verification live in [Makefile](Makefile), [desktop/scripts/assemble.py](desktop/scripts/assemble.py), [scripts/pack_runtime.py](scripts/pack_runtime.py) and [scripts/check_package.py](scripts/check_package.py). The local release includes the engine, extension, bridge, fixtures, notices and optional Whisper executable. It requires a separately installed matching Chromium binary.
- Native and isolated browser adapters refine visible control roles with bounded accessibility-tree lookups. A fresh Chrome profile test covered worker termination and assignment loss. The six model backends use separate request and stream parsers. [Combined usage and price checks](engine/src/orbit/planner/budget.py) cover planner and decision roles.
- Enforcing confidentiality initially blocked the entire synthetic demo when one disallowed marker was present. Filtering now removes those rows and correlated pixels first. Retested the browser demo, label withholding and user-managed transfers. Scopes are shared by normal tasks and workflow replays. A privacy edit retires all completed previews for that scope. The display test used Vision with synthetic pixels, private Unix transport, a read-only Guide task and a returned masked preview.
- Updated the completion path so a delayed required-text result can be checked without repeating a verified step. A regression test paused and resumed twice after one scroll and confirmed a single write. The native control changes to **Recheck required text** in this state.
- [Measured local results](BENCHMARKS.md) include warm-up, 19 verified Chromium searches, semantic and PNG filtering and cancellation through cleanup. Reviewed the synthetic native layouts in light and dark modes. See the [command bar](docs/images/command.png), [workspace](docs/images/agents-light.png) and [masked view](docs/images/masked.png).
- A clean source export under a temporary directory with spaces passed bootstrap, lint, offline demo, debug app assembly and clean. Strengthened approval binding, restricted visual input, revoked previous Chrome previews after application exclusion and exercised IPC failure during streaming. The suite at this point passed 292 Python unit and 48 integration checks, 9 TypeScript cases, 64 standard Swift and 4 Swift integration tests and the synthetic native walkthrough.
- [Cooperative AppKit fixture](engine/tests/test_appkit.py) now exercises launch, observing, typing, invoking its real button and result verification via a test-only application API. This leaves the system Accessibility end-to-end test outstanding on a Mac with consent. [Release verification](scripts/check_package.py) extracted the ZIP to another directory and exercised the packaged bridge, MV3 and engine on an assigned tab in a background window. Removed checkout paths from CPython metadata, Swift debug maps and Whisper source locations.
- [Live preview](engine/tests/test_live_preview.py) deduplicated frames, maintained a moving element mask, stopped on a lost identity, expired and released its grant. The real Swift walkthrough exercised Vision, rendered filtered previews twice and cancelled with no model calls. [Chrome toolbar tests](engine/tests/chrome_toolbar.py) now open the extension’s actual popup using a Chrome for Testing action gesture in a temporary profile, without asking for broader permissions. The [scripted streaming provider test](engine/tests/test_chrome_stream.py) verified two separate approvals for a type-and-click search while editing a second tab and a second window. Both variants checked focus, journal and outbound data.
- Remaining gates include re-running all tests and the relocation checks after the final changes.
