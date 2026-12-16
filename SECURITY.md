# Security model

Orbit is a local developer preview for a trusted macOS user. It can operate real applications and web accounts. Keep the default offline mock and dry-run mode until you have reviewed the code and your grants. Use synthetic data and fresh profiles when testing. No audit of the full application by an independent security team has been performed.

## Boundary and authority

| Principal | Authority | Restrictions |
| --- | --- | --- |
| Signed native client | User input, Keychain access, selection of windows and permissions, task management and emergency stop | Privileged macOS actions require the appropriate OS grants and an active native session. |
| Engine child | Validate requests, bind workspaces, filter observations locally, contact configured providers and operate the journal | Accepts one authenticated desktop supervisor. Does not listen on a network port. |
| MV3 extension and native host | Act on an explicitly assigned Chrome target, send replies for that binding | Validated browser protocol, intended extension ID, exact origin, tab, window, attachment, request and document identity. |
| Planner and optional decision model | Propose a single structured step or provide advisory information | Cannot call the controller, issue grants, choose an arbitrary backend or execute supplied code. |
| Website, document or application | Provide untrusted content and visible controls | An apparent instruction in content grants no authority. A site can still have its own side effects. |
| File tools | Execute a reviewed local change or rollback under a chosen directory | Only the trusted desktop has file-management RPCs. No model tool to operate on a filesystem path. |

The engine and app run with the user's normal privileges. There is no OS-level containment boundary between Orbit and a malicious process already running as that user. Debug builds also trust the checkout, installed toolchain, generated extension, virtual environment and dependency cache. Protect them accordingly. A local ad-hoc signature supports integrity checking but does not establish a verified publisher.

## Credential access

The signed app queries a Keychain item scoped to the provider and endpoint. It leaves system access controls intact. [CredentialSession](desktop/Sources/OrbitKeychain/CredentialSession.swift) can reuse up to two credentials in memory for a fixed ten minutes only after opt-in. Expiry and profile or credential changes clear the copies. Emergency stop, sleep, user-session changes and termination turn reuse off. Screen-lock notification is best effort. The client checks a session revision after waiting for macOS and discards stale results. Clearing this cache cannot undo Keychain access permissions or retract requests that already reached a provider. Stop existing tasks separately.

## Action gate

The engine accepts one complete action of a known kind, with a current observation ID. Unknown fields, malformed parameters, absent capabilities and ambiguous references are rejected. A proposal does not convey authority. The task checks its explicit target, policy, mode, expiry, resource identity and current observation before dispatch. Browser operations cannot silently become hardware input. Only companion mode can use the supported foreground fallback. The offline demo has intercepted content and is the sole target with automatic writes.

Every live write receives an exact review, including clicks, typing, form submission, publishing, downloads initiated through page controls, settings changes and other possible external effects. The description identifies the action, value if permitted and destination. A random single-use approval is bound to the held proposal, current signature, resource version and a 90-second window. A target change drops the proposal or causes re-planning. The engine checks the deadline again after durable journal preparation. Native input also consumes the matching review token, action type and expiry in Swift. A stale token cannot authorise the next action. An unrelated page may have an identical-looking control. Review the actual origin and expected effect independently before approving. Sensitive actions can have consequences even when their labels look harmless.

Orbit also rechecks the live view after the model proposes completion. Outside reviewed workflow steps, another identical write to the same reference is blocked after a verified change, even if the proposal has a new observation ID or forecast. Repeated scrolls are allowed. If the local text condition newly appeared and survived another check, the runtime can complete instead of waiting or dispatching a duplicate. A missing or pre-existing match cannot establish a new effect. This protects against a class of accidental repeats. Changing the reference, value or action type can still produce an equivalent external result, so review the real destination.

The model receives the goal separately from untrusted content. Prompt text requests one structured reply and treats embedded instructions as data. Recognised OpenAI read-only questions use a text schema with no action, target or observation ID. Only Orbit binds that text to the original observation and verifies a fresh read. This reduces prompt-injection opportunities, with no guarantee of model compliance. The deterministic gate still runs on local shortcuts, replay and model output. Schema validation alone cannot determine whether a selected action is sensible. Review consequential effects and avoid handing untrusted applications privileged content.

Outcomes distinguish verified effects, explicit failure and insufficient evidence. A local UI change cannot prove an external transaction succeeded. Optional required text must appear in a permitted element before completion. If that condition is missing after a verified action, the recheck path reads the assigned target again and cannot dispatch another write. A missing or uncertain write receipt stops the loop. Inspect the destination before issuing a new instruction. There is no universal idempotency key, duplicate-prevention guarantee or undo facility for external sites.

## Interruptions and process lifetime

- Double Escape in the app, the menu-bar command or the red stop control latches stop locally. Global monitoring needs Input Monitoring. Check this grant before depending on an emergency shortcut outside Orbit.
- The native client invalidates local input, stops speech and signals the engine. The stop request has a reserved path even when regular RPC slots are saturated. If a hung engine fails to acknowledge stop, the supervisor terminates it and retains the local stop latch. The engine rejects new dispatches, cancels tasks and review watchers, invalidates file reviews, releases reservations during unwinding and ends outstanding learning permissions. Resetting permits new work. Cancelled tasks are never resumed by reset.
- A single native event, browser-side script or filesystem rename can already have crossed the dispatch boundary. Stopping prevents subsequent operations as cancellation propagates. It cannot retract an already sent request. Verify its outcome.
- Loss of the controlling connection stops work. Parent pipe EOF or termination ends the child. On restart unfinished tasks are marked cancelled. Pending browser commands are never replayed. File recovery compares durable evidence with the actual folder before resolving interrupted entries.

## Local transport

The child accepts an unpredictable 256-bit supervisor token over its stdin pipe. The first request negotiates version 1 and authenticates with that token. The Unix sockets live in a directory owned by the current user with mode 0700. Their mode is 0600 and peer credentials must match. Message sizes, request order, timeouts, concurrent operations and write queues are bounded. Errors returned over RPC omit invalid payloads and provider responses. Native actions use a narrow reverse-RPC contract and task-specific gate.

A release bundles its own runtime, engine, extension and native host. Signing at build time is ad hoc. Protect the local browser binary cache, model weights and extension export from modification by untrusted programs. The helper runs only for local Whisper recognition. Enabling Apple network recognition is a separate consent. See [privacy](PRIVACY.md) for the unfiltered audio boundary.

The Chrome host uses the caller origin, a separate browser socket and per-run token. Its schema excludes desktop management operations. Chrome's [debugger permission](https://developer.chrome.com/docs/extensions/reference/api/debugger) is powerful. The extension's own code enforces assignment scope. A compromised extension, host executable or same-user process can exceed the intended trust model. Remove the extension and native host when no longer required. See [browser security and setup](docs/BROWSER.md).

## Recovery and disclosure

For a suspected problem, stop Orbit, disconnect affected assignments, review the external application, and preserve any relevant recovery snapshots before clearing history. Remove or rotate affected credentials through the provider if exposure is suspected. Send reports privately to the maintainer of the checkout. Include reproduction steps with synthetic content, platform and tool versions, and sanitised diagnostics. Omit API keys, personal screenshots, microphone recordings, private versions and authentication cookies. The [privacy](PRIVACY.md) and [recovery](docs/RECOVERY.md) notes cover retention and residual risk.
