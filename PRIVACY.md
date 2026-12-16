# Privacy in Orbit

Orbit starts in dry-run with the offline **Mock** provider, local-only model access, images off and no live target. No analytics, background microphone permission, account, saved browser profile or upload is required. **Local only** restricts configured model endpoints and disables network speech recognition. Loading a website still contacts that site. A server running on localhost can itself forward data elsewhere. Only configure endpoints you trust.

## Where data goes

| Channel | Trusted local processing | Potential disclosure or retention |
| --- | --- | --- |
| Instruction | Typed or locally transcribed, then filtered per task | Sanitised goal, bounded history and observation may reach selected planner and optional decision provider. Text remains in current task memory. |
| Assigned Chrome tab | A fixed script in the assigned tab reads visible top-level controls. An optional screenshot uses that tab's debugger session. | Data crosses the extension, local native host and private browser socket in memory. Your existing Chrome session and its website can observe page actions. |
| Isolated browser | A new browser process and context per task. A synthetic demo is intercepted locally. | Authorised web URLs make real requests. Isolation does not make those requests anonymous. Browser cache binaries are installed separately. |
| Selected native app | Window-scoped accessibility tree, optional window capture and local Apple Vision OCR | Only a permitted, filtered view is eligible for inference. macOS may log permission use. |
| Selected display windows | Local snapshots of explicitly included windows, even for text-only Vision OCR. Covered portions may appear. | Limited to local Guide and Dry run. No remote provider or agent-to-agent transfer. No new window automatically inherits a grant. |
| Microphone | Opt-in local Apple Speech or Whisper, visible listening status and interruptible speech | Final text can become an instruction. With local-only off, an additional session consent allows Apple Speech to send **raw, unredacted audio** to Apple. A local speech model download contacts the download host. Spoken responses can be overheard. |
| Private field | Short-lived, task-bound placeholder resolved on the Mac after approval | The destination application or website receives the value. Orbit excludes it from workflow values, diagnostic rows and provider inputs. |
| Managed files | User-selected folder, exact operation review, private recovery versions | Edits may retain original file data, relative names and metadata until history cleanup. File content is never passed to the planner by the file tools. |
| Credentials | Per-provider entries in macOS Keychain, passed to an authenticated child for the task | Sent to the configured endpoint for authentication. Never enter a secret in a goal or workflow name. |
| Diagnostics | Timings, counters, opaque resource and task IDs, verdicts and action categories | Local SQLite and explicit exports. No remote diagnostics collector. |

Orbit has no general clipboard reader, arbitrary file extraction tool, global keystroke recorder or shared agent memory. Reading a document through an authorised window uses the same UI filtering as other observations.

## Observation pipeline

1. Match the assigned target, permitted source and exact origin. A binding cannot change under an existing filter. The original window or tab remains pinned.
2. Validate the frame. Resolve protected element identities, roles and bounds. Missing or ambiguous protected geometry prevents use of the affected observation. Fixed masks include the original and proportionally scaled region when dimensions change.
3. Classify visible text and OCR locally. Deterministic rules cover email, phone, government identifiers including NRIC, payment cards, financial terms, password and authentication markers. Additional bounded regular expressions can be supplied for the current session.
4. Remove protected elements, rows matching disallowed confidentiality categories and correlated semantic values. Task-local word digests guard against reappearance through other channels. This can hide unrelated rows that share common words. Replace restricted pixels with opaque black. Mask before downscaling. Strip URL paths, credentials, queries and fragments from origin metadata. Exclude raw fingerprints from provider requests.
5. When OCR, alignment or image validation fails, withhold the image or the whole observation. A task has a six-frame buffer of filtered states. Duplicate observations replace the previous frame. The engine does not write a screen recording.
6. Seal the current observation. Providers validate the revision and digest before using it. **What Orbit sees** displays the model-facing view, including permitted text, dimensions, categories and any filtered image. Transport encoding varies by provider. The preview is not an HTTP transcript. It excludes authentication headers, provider instructions and task history. During local-only work it shows eligible input even when no request is made. Large event snapshots can omit a preview to respect the transport cap.

Protected fields can appear in more than one representation. Tests use synthetic markers in DOM text, images, OCR and task context. Automatic detection can still miss an unusual string, a face, an image with unreadable writing, a translated label, or data encoded in page structure. A new website can change element identities. Use a narrower target or disable images for sensitive work. Display selection is limited to pinned application windows on one or all displays. Orbit excludes recognised browsers and sensitive system surfaces. A display layout or target change can invalidate the grant. See [scope and permissions](docs/DESKTOP.md).

## Controls

- **Start live local preview** samples the selected target until you stop it, its grant expires or Orbit loses access. The eye icon in the menu bar opens the stop control. Sampling slows down when the view is stable. A paused session discards its buffered frames. This session cannot use either model, dispatch actions or transfer observations to another task. Opening a web target can send requests to the website.
- **Privacy** shows the current agent and destination. Draw, move, resize or remove a region in the mask editor. Existing masks stay black in this preview. Select the hide control beside a visible element for a persistent rule. Policy changes pause affected work and invalidate stale proposals. Application exclusions and website allowlist changes revoke incompatible live work and retire matching completed previews. Excluding Chrome applies to the assigned-tab connector too.
- **Settings → Privacy** controls local-only inference, image inclusion, categories and session patterns. A new grant is needed to expand a running task from semantic-only to images.
- **Library → Sharing** controls managed data categories and explicit single-element transfers. New tasks default to public data. Category checks can restrict remote access even after ordinary redaction. A recipient must be paused and permitted to receive the selected content. Credential-labelled transfers are blocked. Audit records contain IDs and categories. Recipients inherit the source task’s grant categories as a floor. Policy changes withdraw managed context from downstream recipients, including indirect recipients. They cannot erase content already sent elsewhere.
- For a private field, choose a waiting editable task and permitted textbox. Enter a non-credential value locally and review the new action. The token is bound to task, target, origin, element, action and expiry. It is consumed locally. Do not put passwords or authentication material into this tool.
- Use emergency stop, revoke the assignment or close Orbit to end observation. A request already received by an external provider cannot be recalled.

## Storage and erasure

The default private directory is `~/Library/Application Support/Orbit/`. It can contain `orbit.sqlite3`, its WAL and shared-memory sidecars, an exported unpacked extension, local speech models and `file-recovery/`. User preferences and saved scopes are held by the native app. Chrome retains its own profile and host manifest. No raw screenshots or audio are persisted in normal operation. The explicit UI test harness renders synthetic app windows into the checkout's **build/ui-check** directory.

Task records include timestamps, state, target class and provider kind. Journal rows contain action metadata and dependency references. Workflow records retain the given name, exact origin, opaque element references, relative geometry, parameter names and version. Saved workflows do not contain field values. Names and origins can themselves be sensitive. Sample browser recordings are exported only when the user chooses to save a reviewed JSON file.

Use **Settings → Storage** to manage retention, clear eligible history and recovery copies, clear workflows or reset data. Remove provider entries through **Models**. Remove the native host from **Chrome** and the extension from Chrome itself when no longer needed. Explicit exports, local test artifacts, Keychain backups, browser site data and files already changed by an action may require separate cleanup. **Orbit Trash** remains inside the selected folder. See [file retention and recovery](docs/RECOVERY.md).

Directory permissions and SQLite secure deletion are defence in depth. The database and private file snapshots have no independent encryption. Filesystem snapshots and backups can preserve older data. A compromised process running as your macOS user, a malicious application, or a website's own network activity is outside Orbit's managed information-flow boundary.
