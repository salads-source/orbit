# Architecture

For native clicks the Swift client keeps the original control and eligible linked outputs in memory for one dispatch. It rechecks a matching witness on the engine’s follow-up observation. The engine requires a changed view and a positive receipt. The command bar pairs the resulting action with its recorded decision source only when the two sequences match. [Native verification](docs/DESKTOP.md#how-orbit-checks-native-input) describes the limits.

Orbit has a native control surface, a local asynchronous runtime, one optional extension and one dedicated native messaging bridge. It needs no background account service. [Design research](docs/REFERENCES.md) records the architectural references and choices.

```mermaid
flowchart LR
    User --> Mac["SwiftUI and AppKit"]
    Mac <--> Native["AX, ScreenCaptureKit, Vision, Quartz"]
    Mac <--> Speech["Apple Speech, local Whisper, synthesis"]
    Mac -->|Explicit approval of one clip| Dictation["OpenAI transcription"]
    Mac <--> Keys["Keychain"]
    Mac <-->|"Private v1 control socket"| Engine["Agent runtime and scheduler"]
    Engine <--> Store["SQLite WAL and private recovery files"]
    Engine --> Isolated["Playwright workspaces"]
    Engine <-->|"Restricted browser socket"| Host["Native messaging host"]
    Host <--> Worker["Chrome MV3 debugger worker"]
    Worker <--> Tab["Assigned tab"]
    Engine --> Filter["Local privacy policy"]
    Filter --> View["Sanitised observation"]
    View --> Mac
    View --> Models["Mock or authorised model providers"]
    Models --> Gate["Action validation and approval"]
    Gate --> Engine
```

## Ownership

- [OrbitApp](desktop/Sources/OrbitApp) hosts the menu, ordinary windows, floating panel, global hotkeys and interruption path. [OrbitUI](desktop/Sources/OrbitUI) coordinates settings, task controls, previews, workflows, review and local file tools. [OrbitCore](desktop/Sources/OrbitCore) holds wire types, brand metadata and settings.
- [OrbitAccessibility](desktop/Sources/OrbitAccessibility), [OrbitCapture](desktop/Sources/OrbitCapture), OrbitOverlay and OrbitPrivacy own OS handles, scoped capture, OCR, visual targeting and human intervention. OrbitAudio and OrbitWhisper own microphone processing, local transcription and speech. OrbitKeychain and OrbitIPC keep credentials and process control outside the planner.
- [ProviderAccess](desktop/Sources/OrbitUI/ProviderAccess.swift) validates both model profiles before calling [CredentialSession](desktop/Sources/OrbitKeychain/CredentialSession.swift). One submission shares a lookup between identical profiles. Optional cross-task reuse is bounded by provider, endpoint and a fixed deadline. A revision change cancels an outstanding submission.
- [Engine contracts](engine/src/orbit/contracts.py) separate observation, execution and model-generated actions. [Service](engine/src/orbit/agent/service.py) constructs one backend per task. [Runner](engine/src/orbit/agent/loop.py) executes the verified loop. [Pool](engine/src/orbit/scheduler/pool.py) schedules one step at a time. No planner receives executable Python, arbitrary native events, script evaluation or a shell.
- [Browser adapters](engine/src/orbit/browser) share a fixed isolated-world DOM function. [Extension](extension/src) manages Chrome assignments. [Native host](bridge/native_messaging) handles Chrome framing. [Workflows](engine/src/orbit/workflows) and [recovery](engine/src/orbit/recovery) provide separate reviewable mechanisms for browser reuse and local file rollback.

## Automatic command routing

[LiveSession](desktop/Sources/OrbitUI/LiveSession.swift) attaches the command bar, optional on-device recognition and interrupt controls to one session identity. A completed utterance or a submitted line can start a new task, address a ready workspace, or invoke a local tool such as a document reader. A session can outlast any individual task. An asynchronous result still has to match its originating session and scope.

[LiveObservation](desktop/Sources/OrbitUI/LiveObservation.swift) optionally samples an eligible front window for local preview. It backs off on unchanged observations and clears a sample that has gone four seconds without a refresh. The preview never issues commands. Each running task gets its own observation from the backend bound to its target. An application switch cannot steer an existing task into the newly active window.

```mermaid
flowchart LR
    U[Typed command or final speech] --> R[Local intent parser]
    R -->|Named site| I[Fresh browser]
    R -->|Multiple destinations or files| Q[Review ordered steps]
    Q -->|One step at a time| P
    Q -->|Choose folder and file| F[Local filtered excerpt]
    F --> E[Select evidence]
    E --> B[Display answer or review unsent draft]
    R -->|Signed-in opt-in| C[New inactive Chrome tab]
    R -->|Existing Chrome page| T[Pin current document once]
    R -->|Named or focused app| A[Exact application and window]
    R -->|Follow-up| W[Revalidate existing workspace]
    I & C & T & A & W --> P[Access and provider review]
    P --> L[Observe, plan, check, act, verify]
    L -->|Verified private turn| H[Ready, no polling]
    L -->|Verified step| Q
    Q -->|End of reviewed sequence| E
    H -->|Next command| W
    H -->|Done or idle timeout| D[Release workspace]
```

[CommandIntent](desktop/Sources/OrbitCore/CommandIntent.swift) handles English destinations, control phrases, spoken dots, follow-ups and unsafe URL rejection. [AutomaticRouting](desktop/Sources/OrbitUI/AutomaticRouting.swift) resolves a private, per-submission target. A dry run can show the proposed site locally. The selected app remains unseen when a website is explicitly requested. A new signed-in tab is created only after consent and provider validation. A grant to open a stopped application is consumed once before dispatch. Subsequent operating system input is still governed by the native gate and its current window.

[ListeningSession](desktop/Sources/OrbitUI/ListeningSession.swift) re-arms recognition on state changes. A partially transcribed command is scoped to the current input session and foreground revision. Mutations, approvals, network speech and model permissions have independent gates. A committed result can be spoken without waiting for a ready workspace to expire.

[Current tab resolution](extension/src/debugger/current.ts) returns a binding or a reason for stopping. The active tab is never consulted during an already bound action. A per-command selection UUID ties automatic resolution to one first read, including when the user was reviewing model access. The page script keeps local references and a bounded effect check. Browser adapters perform later read-only checks, verify the observed effect against a filtered frame and discard stale evidence on intervention or navigation.

During Chrome approval, an observation can still be running when the user responds. [The browser adapter](engine/src/orbit/browser) waits briefly for that one reply, discards the stale view and checks the target again. An abandoned mutation or lost reply invalidates the assignment. This prevents a late read from colliding with the dispatch check or causing a second click.

### Background Mac windows

When an instruction names a running application, Automatic can resolve a single matching process without reading other apps’ controls. For an inactive app without a focused window, [window resolution](desktop/Sources/OrbitAccessibility/WindowResolution.swift) requires the same sole eligible window twice. A failure to query focus cannot authorise this fallback.

[NativeSession](desktop/Sources/OrbitAccessibility/NativeSession.swift) checks the process, window handle and local document digest on subsequent reads. A change during traversal discards the observation. The [native tree](desktop/Sources/OrbitAccessibility/NativeTree.swift) distinguishes the field label from a local digest of its actual value. Dispatch requires fresh matching controls. Verified replacement requires a transition to the requested value and a second observation. A button press needs a change on the exact control or an explicitly linked visible control. A different tree hash alone supplies no such evidence. These Accessibility calls cannot exclude a simultaneous external edit.

### Cross-application work

[OrderedCommand](desktop/Sources/OrbitCore/OrderedCommand.swift) parses two to eight explicit destinations, respecting quoted text. [TaskOutline](desktop/Sources/OrbitCore/TaskOutline.swift) checks an optional model proposal of one to six typed steps. The desktop can ask for a plan before resolving the front window. It filters the instruction and substitutes website aliases. Other sources are unavailable at this stage. A proposed website must resolve to an exact address from the request. An application must pass normal local resolution. The user reviews the proposal before execution.

[OrderedExecution](desktop/Sources/OrbitUI/OrderedExecution.swift) runs each destination as a separate task. It checks the saved scope, policy revision, session and credential revision before starting a child. Time, steps, retries, reported tokens and estimated costs consume a [single budget](desktop/Sources/OrbitUI/SequenceBudget.swift). A missing receipt, stop, changed scope or missing usage can prevent subsequent steps. Independently started agents remain eligible for concurrent scheduling.

A plan may include a [folder search](docs/FIND.md) and a final [answer or draft](docs/SUGGESTIONS.md). The folder path and file selection come from the desktop. Earlier reads are referenced by task ID and a digest until explicitly selected. Their contents never populate later action parameters. A selected file is checked again against its stamp and the reviewed excerpt. The final generation has no action tools. A Mail handoff is a separate, explicit approval. Answers remain in the review panel.

### Which decisions use a model?

An explicit list of one text file and up to four sites can take the [local source route](desktop/Sources/OrbitCore/MixedSourceQuestion.swift). The desktop validates the list and prompts for a file selection. Site reads are separate tasks. A final answer uses only selected receipts. [Evidence matching](desktop/Sources/OrbitCore/AnswerGrounding.swift) recognises a subset of two-source questions with a repeated record structure and a shared name or identifier. It can focus local inference and veto answers contradicted by a unique record. A missing match never grants additional browsing. The remote branch preserves the reviewed request and checks the returned text locally.

For explicit literal requests the [answer check](engine/src/orbit/execution/answer_evidence.py) compares the model's proposal with text in the current, revalidated frame. It accepts equivalent complete calendar dates and unambiguous 12-hour or 24-hour times and rejects partial identifier matches. These checks do not establish the correctness of general explanations. A model reading a wrong line can still return a value that occurs elsewhere on the page.

[Direct browser scrolling](engine/src/orbit/planner/scroll.py) has a closed vocabulary and a bounded count. The desktop recognises the whole instruction before any key lookup. The engine revalidates it, observes the selected page and verifies every movement. An invalid shortcut cannot fall back to remote planning.

For a straightforward comparison of two to five exact website addresses, the client constructs a read-only outline locally and shows it for review. Each website contributes up to 1,500 filtered characters without vision or a model request. After collection the user chooses which excerpts to include. The bounded synthesis call receives the filtered question and selected evidence. Ambiguous goals can still use the ordinary proposal flow.

For an open-ended goal, the planner receives filtered controls on each turn and chooses a supported operation or answer. Where the user supplied an unambiguous ordered instruction, [sequence checks](engine/src/orbit/planner/sequence.py) can limit a proposal to the next matching control. An optional planner-selected [text reference](engine/src/orbit/providers/grounding.py) can keep the planner looking for an item beyond the first visible section. These hints do not contain fixture answers or choose a website. The [offline mock](engine/src/orbit/providers/mock.py) has a narrow scripted vocabulary for reproducible tests. The user must select a real configured provider for flexible planning.

[Progress tracking](engine/src/orbit/planner/progress.py) carries a compact record of verified actions across changing observations. [Required effects](engine/src/orbit/execution/requirements.py) can veto a premature completion when explicit steps lack receipts. These checks are conservative and cover a subset of language. The [routine navigation gate](engine/src/orbit/execution/navigation.py) can authorise a bounded repeat of a specific reviewed control only after independent verification of the related region.

### Following a live document

After an isolated read, the task can retain one filtered question to resolve a dependent follow-up. The [topic](engine/src/orbit/planner/dialogue.py) is bound to task ID, origin, document generation and privacy scope. It never supplies evidence for the answer. Each answer needs a fresh permitted view. The preview shows the prior subject when included. New grants, navigation, a transfer, editing protected data or a failed privacy check can invalidate it.

For a short, user-initiated direction session, [the Swift controller](desktop/Sources/OrbitUI/ArrowControls.swift) binds the displayed page, active session, consent, policy, origin, generation and Ready version. It admits one complete direction at a time. [The service](engine/src/orbit/agent/service.py) issues a single-use gesture and [the renderer](engine/src/orbit/browser/page.js) checks the time still available. It targets the isolated document, never the macOS keyboard. The engine independently reobserves the response and stops on an unconfirmed write. A visible stroked chevron that turns synchronously to the requested direction on the same node can confirm an input if its orientation and fingerprint still match after dispatch. This only verifies the control response. A separate test oracle measures a score or a game outcome.

The [trial drivers](docs/TRIAL_VIDEO.md) live outside the shipping runtime. Test-only programs choose legal moves or generate synthetic commands for timing measurements. The normal planner has no privileged access to the drivers, fixture data, browser internals or referee.

### What survives a new instruction

Opening an application by name can leave an exact, short-lived window reference in [LiveAppWindow](desktop/Sources/OrbitUI/LiveAppWindow.swift). A matching follow-up goes through normal task permissions. After a verified text-only Background turn, the engine can instead retain the existing native workspace for up to two minutes. It keeps the grant, remaining budget and original window. The scheduler releases its worker while idle. [The next turn](shared/protocol/v1.md#ready-turns-and-direct-input) rechecks the timestamp and underlying observation, including changes that redaction might hide. It discards earlier model history. A request like “read the display without clicking” can use the existing window once and then closes the grant. A changed or expired window requires a new task.

Local tools keep different state. The [PDF reader](desktop/Sources/OrbitUI/PDFReaderSession.swift) owns a checked file reference, current page and private working copy. Questions and passage selection go through the filtered excerpt gateway. Page navigation, PDFKit selection checks and saving a separate copy are local operations. The player verifies progression and supports local transport controls. Neither tool gives a planner a path-based file interface or an unrestricted application command.

### Who chose each action

The planner proposes structured actions from the permitted observation. Direct commands, workflow replay, launch, verification and rapid cue tracking have separate sources. [RecordedStep](engine/src/orbit/execution/provenance.py) distinguishes these in the inspector, including when an ordered step constrained a model proposal. The engine handles authority and verification regardless of who proposed an action. A task's selected provider does not imply that it chose every action. [Recording notes](docs/TRIAL_VIDEO.md) describe the additional controls used only in tests.

## Lifecycle and execution

```mermaid
stateDiagram-v2
    [*] --> CREATED
    CREATED --> QUEUED
    QUEUED --> OBSERVING
    OBSERVING --> PLANNING
    OBSERVING --> EXECUTING: revalidated approval
    PLANNING --> WAITING_FOR_USER: review or question
    WAITING_FOR_USER --> QUEUED: explicit response
    PLANNING --> EXECUTING: permitted local or read action
    EXECUTING --> WAITING_FOR_EVENT
    WAITING_FOR_EVENT --> VERIFYING
    EXECUTING --> VERIFYING
    VERIFYING --> QUEUED: verified step
    VERIFYING --> WAITING_FOR_USER: uncertain effect
    PLANNING --> COMPLETED: preview or evidence
    VERIFYING --> COMPLETED: local command verified
    PAUSED --> QUEUED: resume
    COMPLETED --> [*]
    CANCELLED --> [*]
    FAILED --> [*]
```

Any nonterminal state can be paused, failed or cancelled. The exact allowed transitions are in [state.py](engine/src/orbit/agent/state.py). A queued task has a grant deadline, bounded steps, token limit, retry budget, permission scope, context and independent observation history. Interrupting an in-flight write marks its result uncertain.

1. Create an immutable target assignment. Discover the verbs offered by that backend, intersect with read-only or guide restrictions and check target policy.
2. Acquire a shared read reservation, observe and filter locally. Release the reservation before planning. Retain filtered states and a digest covering generation, target, controls and relevant rendered pixels. The AF_UNIX transport never provides a direct planner connection.
3. Prefer a validated replay, then an exact local intent. Otherwise run the optional advisory decision model and planner. Providers use their native request formats, bounded streaming parsers and one complete validated output. A partial frame cannot dispatch.
4. Reject incompatible, out-of-scope or stale actions. Dry-run ends with a preview. Guide restricts the available verbs. Live changes stop for a single-use review except for [explicitly permitted browser scrolling](SECURITY.md#action-gate). An adaptive local watcher refreshes waiting approvals without running inference.
5. Reserve the required resources in deterministic order. Compare expected versions. Reobserve and check the action against the current view. Persist a dispatch intent, check revocation again and execute one supported action. Each backend validates its target immediately before acting.
6. Compare the backend receipt and observed state, then append a verification row. A write with no observed change is inconclusive. The model cannot close a task without a fresh verified action. An optional user-provided completion literal is matched only in the permitted view. When the literal is absent after a verified action, resuming enters a read-only check with no dispatch or inference. A verified local effect cannot prove an arbitrary business outcome.

For a recognised, read-only OpenAI question, the [structured request](engine/src/orbit/providers/requests.py) allows an answer or a request for clarification. The gateway supplies the sealed observation ID and maps the validated text to a local finish proposal or a user question. A finish proposal on the first turn triggers the same read, revalidation and journal path as an explicit read. Only the local read receives a verification receipt. Orbit cannot certify the factual accuracy of model prose.

OpenAI structured action requests use a single complete response whenever the local capability set permits a change. Read-only questions and advisory decisions retain the selected streaming preference. The same request determines the HTTP body, acceptable response format and decoder. There is no stream retry or speculative action. Browser schemas may enumerate the already-filtered opaque references. The local permission evaluator remains authoritative even when the schema constrains a choice.

An opt-in live preview is a Guide task that goes from OBSERVING to WAITING_FOR_EVENT after its first sample. It skips planning entirely. A watcher acquires a shared read reservation per sample. Up to three watchers can sample at once, with one frame in flight per task and an adaptive delay of 250 ms to 2 s after each sample. Expiry, stop, loss of the binding, uncertain protected geometry and privacy edits end or pause the session and purge its buffer.

Approval can arrive while a Chrome watcher is still waiting for a page read. Cancelling that watcher stops its caller immediately. The [browser hub](engine/src/orbit/browser/hub.py) keeps the request ID until Chrome answers or the original six-second deadline expires. Only the affected tab waits. Orbit discards the old view and requests another before using the approval. A changed page invalidates the approval. Closing the lease with an outstanding request, losing the target or cancelling a dispatched action revokes the assignment. The [integration checks](engine/tests/test_chrome_new_tab.py) hold a real browser response across approval, a change to the page or emergency stop.

The optional [on-device planner](desktop/Sources/OrbitCore/OnDeviceModel.swift) runs as a reverse request through the supervised IPC link. The engine sends filtered, numbered roles and labels. No tool is registered with the system language model. The desktop validates the model role and task grant. Only after the stream completes can the engine map the chosen ordinal to a control. A fresh observation checks completion after inference. Outside explicitly recorded workflows, a repeated change with the same verb, value and target as the last verified write is blocked. Sequential scrolling is exempt.

The [budget](engine/src/orbit/planner/budget.py) aggregates reported usage from the planner and the optional decision provider. A configured price limit requires per-model rates. Both roles are checked before and after each call. Local deterministic work does not incur inference charges.

The engine limits task history, action repetitions, frame queues and active tasks. Completed tasks release sessions and keep at most their latest preview while present in the dashboard. A bounded snapshot prefers active previews. Older previews can be omitted to fit the envelope.

## Target routing and concurrency

| Workspace | Mechanism | Boundaries |
| --- | --- | --- |
| External Chrome tab | DOM interaction and target-specific CDP | Exact assignment and origin. Each root debugger attachment has one owner. The active tab is consulted only in the assignment UI. |
| Isolated web or demo | One Playwright process and context per task | No automatic profile import. Off-origin requests, WebSockets and service workers are blocked in the isolated adapter. |
| Display inspection | Scoped ScreenCaptureKit snapshots and Apple Vision OCR | Explicitly included windows across selected displays, local Guide and Dry run, no transfer or action backend. |
| Native background | Suitable AX actions on the selected app/window | No forced focus or fallback to the physical pointer. |
| Native companion | AX first, optional scoped Quartz for supported gestures | Global foreground, keyboard and pointer reservations. A human takeover invalidates pending actions. |
| Local files | Trusted desktop RPCs and descriptor-relative filesystem operations | User-selected root, current-state checks, per-path dependencies, snapshots and explicit nonce approval. |

The [coordinator](engine/src/orbit/concurrency/resources.py) gives shared access to readers and exclusive access to writers. Pending writers block later readers. Sorted resource sets are acquired together under bounded waits and version checks. A change between observation and mutation cancels the stale step and allows bounded re-planning. A waiting confirmation occupies no scheduler slot. Native applications without reliable finer-grained identity use conservative app-level coordination. Uninstrumented applications and server-side state can change at any time. There is no general serialisability claim.

## Interfaces, storage and failure handling

The desktop launches the engine and authenticates over a private socket. One task can request an observation, an approved native operation or local OCR from Swift. Events coalesce while replies are delivered individually. Loss of the supervisor invalidates current work. [Protocol v1](shared/protocol/v1.md) describes the validated wire methods. [Browser protocol](docs/BROWSER.md) describes the separate native messaging channel, attachment generations and service-worker limits.

[SQLite migrations](engine/src/orbit/storage/db.py) run before connection setup. One writer thread handles durable task metadata, journal intents and results, resource versions, dependency edges, checkpoints, workflow versions, transfer audit and non-secret engine settings. Raw prompts, screenshots and browser state are excluded from that journal. [Recovery](docs/RECOVERY.md) explains the separate private file manifests. [Privacy](PRIVACY.md) covers the observation buffer, local substitution, information flow and retention.

Developer builds look up the checkout embedded in the local bundle's Info.plist. Packaged builds use a relative runtime under Resources/OrbitRuntime. Both use isolated CPython with bytecode writes disabled, and a separately installed Playwright browser. Rebranding starts with OrbitCore/Brand.swift and desktop/Resources/Info.plist. The extension display name, host identity, Keychain service and data-directory migration require coordinated changes.
