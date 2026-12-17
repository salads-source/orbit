# Models, observations and data sharing

## Answers about the current view

Try `summarise this page in one sentence` in **Guide**. If the authorised text-only view has no readable content, Orbit requests help before contacting either model. For recognised summary requests and questions with read-only capabilities, the structured OpenAI adapter requests only an `outcome` of `answer` or `ask_user` and a short `text` string. The [gateway](../engine/src/orbit/providers/gateway.py) binds that text to the original observation locally. The model cannot set the target, the observation ID or an action in this response. Other planning requests use the full action contract.

**Guide** and a task's explicit **Read-only** grant also support open-ended text questions such as “I need the start time, reply with just the hour.” A request for a tool, interaction or plain excerpt stays on its existing path. A read-only answer cannot authorise a write. When an answer is requested, Orbit checks the source with a local read. The structured OpenAI path offers a text answer or a clarification. On other providers the engine still restricts actions to the authorised view.

Orbit schedules a local read under the original grant and resource version. It checks the target, generation, filtered content and any required text before presenting the answer. The new observation stays local. An unchanged page needs no second inference for a usable direct answer. A separate decision model, if enabled, still makes its own request.

**read · VERIFIED** confirms the source. A **Model response** can still contain mistakes. Neither the model's expected result nor an acknowledgement is evidence of a completed change. A missing answer may require another planning turn within budget. A changed source invalidates the old answer. A fully hidden source supplies no read evidence. Dry run only previews a step. English intent recognition is limited, so choose Guide for a read-only grant.

For a literal excerpt, use `Read the visible text`. The engine can perform this read and verify it locally without calling either model. The result contains up to 1,500 characters of visible filtered text. An ellipsis marks truncation. Offscreen content may be missing.

## Plans, drafts and answers from selected sources

In **Automatic**, try “Compare example.org and example.com”. A simple list of two to five distinct sites in a question can produce a read plan locally. More complex requests may need a model to propose an outline. Review the order and destinations before choosing **Use these steps**. Each destination has its own access checks. See [commands](COMMANDS.md), [file discovery](FIND.md) and [suggestions](SUGGESTIONS.md).

1. Under **Choose results for the answer**, select the sources to include. A completed app or site task needs a final verified read or extract, a summary and a retained preview. A reviewed file excerpt can also supply evidence. The combined text, including any numbering, must fit in 4,096 characters.
2. Choose the planner, for example **Answer with OpenAI**, or **Answer locally** if available. For a server, inspect **Review model request**. It shows the provider, model, endpoint, categories, filtered instruction and any evidence. **Allow once** approves one generation, including when using a local server. Each later generation needs its own review.
3. Use **Check sources** and **Show answer** to compare the result with what you selected. Orbit rechecks the saved results and any file selection. It does not revisit the sites. The answer can be incomplete or wrong. **Done** closes the review.

For a message, choose sources under **Include results in this draft** or use **Draft from result…** on an eligible task. **Unsent draft** lets you edit the text. **Review for Mail…** starts a separate permission check where available. Apple Mail may sync a draft. Orbit never sends it. A display-only answer has no Mail controls.

### What the text provider receives

The [suggestion API](../shared/protocol/v1.md#reviewed-text-and-files) sends fixed instructions, a response schema and a text-only user message. The operation determines the fields and return type.

| Operation | User message | Expected model response |
| --- | --- | --- |
| `outline` | Filtered `instruction` only | One to six proposed `steps` with tool, target and instruction. No access grants. |
| `draft` | Filtered `instruction` and `untrusted_evidence`, which may be empty | One plain-text `body` for an unsent message |
| `answer` | Filtered original `instruction` and nonblank `untrusted_evidence` | One plain-text `body` for display. The model is asked to identify missing or conflicting evidence. |

The desktop substitutes `destination-N.invalid` for recognised website addresses in the instruction and `source-N.invalid` in evidence. It keeps the address map local. A proposed website must match an instruction reference. Ambiguous addresses, email addresses or directory paths can block the request. The [text validators](../engine/src/orbit/planner/suggestions_contract.py) check that the reviewed input survives filtering unchanged, enforce local and remote category grants and reject unexpected response fields. Text in an excerpt can still reveal names or sensitive details. Read it before approving.

These requests contain no task observation, screenshot, action history or model tools. They use a single non-streamed response, even with streaming enabled. A suggestion cannot start an agent or authorise a step. For a recognised read-only question about one current view, the structured OpenAI adapter uses `view_answer` and the local source check described above.

The desktop checks the provider profile, credential revision, source selection and remaining command budget before sending. It accepts at most one active gateway suggestion and waits up to 45 seconds or the remaining time, whichever is shorter. A successful generation consumes one step and its measured usage. Cancellation discards a late reply. It cannot recall text or reverse a provider charge. Orbit never retries a failed generation under the same approval.

## Choose a provider

**Settings → Models** selects the planner and an optional advisory decision model. Each task gets separate adapters, HTTP state, privacy rules and accounting. The decision model can request fresh evidence or flag a risk. Only the execution engine can authorise a step and verify its result.

For a single planner leave **Decision model → Off · single model**. When enabled it makes an additional sequential call before each model-planned step. The second profile can receive the authorised task context and incur its own charges. Choosing the same provider twice uses the same saved profile for both roles. [Review of upstream designs](REFERENCES.md#should-every-step-get-a-second-model--17-december-2026-utc) explains this tradeoff.

For the safest first run, choose **Mock · Offline**, select the offline demo and use “Search for Orbit”. Dry-run shows the first proposed action. Running the isolated demo enters the query, clicks the matching button and reads the result. This deterministic fixture exercises the real task loop and browser without using an AI service. The mock also recognises exact commands such as “Read”, “Click Search”, “Highlight Save” and “Type blue into Colour”. Ambiguous commands ask for clarification. A single button takes precedence over a text field with the same name. Unsupported goals cannot silently start the search script.

For inference through a server, enter the identifier of a model you have access to. Apply the **base URL**, including any API version prefix, before saving credentials. The client stores credentials in macOS Keychain under a provider and destination-specific account. Pasting a key into a task, URL, file, shell command or configuration example is unsafe.

Leave **Model accepts images** off for semantic-only inference. Choose streaming and provider structured output according to your deployment. Local action validation always runs. To use a remote endpoint, approve the destination, disable local-only mode in Privacy and review the task's categories. **Allow this task** covers the named task's instruction, filtered observations and history for the listed remote providers. A separate decision model also receives the authorised observation when called. Deterministic commands can bypass both models. Costs and data handling depend on the selected services.

| Provider kind | Default base URL | Appended route | Provider-specific behavior |
| --- | --- | --- | --- |
| `mock` | None | None | Offline deterministic script |
| `apple` | None | Native peer | [Apple Foundation Models](https://developer.apple.com/documentation/foundationmodels/generating-content-and-performing-tasks-with-foundation-models), on-device guided generation |
| `openai` | `https://api.openai.com/v1` | `/responses` | Bearer auth, `store=false`, typed text and image parts, [structured output](https://developers.openai.com/api/docs/guides/structured-outputs) and [streaming Responses](https://developers.openai.com/api/docs/guides/streaming-responses) |
| `anthropic` | `https://api.anthropic.com/v1` | `/messages` | API key header, [API version 2026-10-21](https://platform.claude.com/docs/en/api/versioning), [structured output](https://platform.claude.com/docs/en/build-with-claude/structured-outputs) and [Messages streams](https://platform.claude.com/docs/en/build-with-claude/streaming) |
| `gemini` | `https://generativelanguage.googleapis.com/v1` | `/interactions` | Google API key header, `store=false`, typed image and text steps, [Gemini Interactions API](https://aistudio.google.com/api-reference/interactions-api?api-version=v1) |
| `openrouter` | `https://openrouter.ai/api/v1` | `/chat/completions` | Bearer auth, strict [routing preferences](https://openrouter.ai/docs/guides/routing/provider-selection) requesting ZDR, no data collection, support for requested parameters and no fallback |
| `ollama` | `http://127.0.0.1:11434` | `/api/show` then `/api/chat` | [Native chat](https://docs.ollama.com/api/chat), optional bearer auth, model capability check, NDJSON streams and separate base64 images |
| `compatible` | Explicit base required | `/chat/completions` | Optional bearer auth. Requires the [Chat Completions](https://developers.openai.com/api/reference/resources/chat/subresources/completions/methods/create) response shape for the selected capabilities |

HTTPS and explicit permission are mandatory outside exact loopback names `127.0.0.1`, `::1` and `localhost`. The gateway disables environment proxies, redirects and automatic retries. It clears cookies between requests. A loopback service can forward data elsewhere, so use one you administer. Before each Ollama generation, Orbit sends only the model identifier to the model information endpoint. It checks text and any required vision or thinking support and refuses a local server's advertised remote model. Check Ollama’s [local-only configuration](https://docs.ollama.com/faq) as well. Provider storage flags and routing preferences cannot guarantee how third parties process data.

## macOS Keychain prompts

Orbit stores a key per provider and base URL. Saving again to the same account updates that item. Changing only the model identifier does not create a second credential. Orbit first validates the task, both provider profiles and cost settings. For a planner and decision model using the same profile, one task submission shares one lookup. The offline mock and Apple on-device model do not need keys.

If a system dialog appears, verify the requesting application and the expected `org.orbit.local.providers` item. Cancel any prompt you did not initiate. Enter the login Keychain password only in the trusted system dialog. Never enter a Mac password in Orbit’s credential field, task, or chat.

- **Allow Once** permits the current retrieval. New tasks can prompt again.
- **Always Allow** authorises that app to retrieve this Keychain item later. Only choose it for a trusted build if you want persistent permission. Avoid granting access to all applications. See [Apple’s Keychain access guide](https://support.apple.com/en-gb/guide/mac-help/kychn002/26/mac/26). Local builds have [build-specific ad-hoc identities](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements/), so an update can prompt again.
- For temporary reuse, enable **Settings → Models → Reuse credentials for 10 minutes**. It starts off every launch. The first successful read starts the ten minutes. Only the same provider and address can reuse a key. Further requests do not extend the period. Once expired, a new lookup is needed. If the option is still on, that lookup can start a new period.
- **Forget now** turns reuse off for future submissions and discards the in-memory copies. It leaves Keychain items, macOS permissions and existing task grants unchanged. Stop active tasks to end their access. Use **Remove** to delete a saved item. An already displayed macOS prompt can still need dismissal after cancellation.

The optional developer check `OrbitOpenAICheck` is a separate executable. Normal use of Orbit does not require authorising it. Deny an unexpected request from that helper. The offline `make rehearse-openai` command uses simulated responses.

## How the planner finds text beyond the visible page

A simple direction and count on a browser bypass both model roles and credential retrieval. In a broader request, a planner with scroll access may identify an exact phrase from the filtered instruction to look for. The engine checks that phrase against the permitted rows on each subsequent view. Until it appears Orbit rejects a proposal to finish. When it appears Orbit rejects further movement past the match. The model can still ask for clarification. These rules constrain the proposal, and the [action gate](../SECURITY.md#action-gate) separately decides what can run.

The engine prefers a single explicit quoted phrase or multi-word name in a simple instruction to locate something. Otherwise it can use the model's suggestion only when it is a literal span of the filtered instruction. A missing, ambiguous or poorly chosen phrase limits the check. Unicode word boundaries distinguish similar numbers and names. A match cannot certify the answer. Each adapter retains only a numeric reference into the current instruction, scoped to a recent verified scroll on the same document. See the [on-device measurements](../BENCHMARKS.md#orbit-016--on-device-browsing).

## Apple on device

Choose **Apple · On device** for either model role. Use a compatible Mac with Apple Intelligence enabled and the model ready. Orbit requires macOS 26.4+ here for on-device token counting, plus an app compiled with a matching SDK and Swift 6.3 or newer. The rest of the app targets macOS 14. The settings pane reports why the model is unavailable. Orbit does not select another provider automatically.

- The [Python adapter](../engine/src/orbit/providers/apple.py) verifies the sealed observation, applies the same goal and history filter as other adapters, and sends numbered controls to the Swift peer. Only table cells and headers can carry bounds for local row and column alignment. The model selects controls by number. Images, raw record identifiers, coordinate actions, keys, endpoints and custom model IDs are unavailable. Review **Apple model observation** in Privacy. The displayed view uses [the same formatter](../desktop/Sources/OrbitCore/OnDevicePrompt.swift) as inference. The goal, recent action history and feedback on changed controls are separate.
- [The Swift adapter](../desktop/Sources/OrbitCore/OnDeviceModel.swift) checks the selected model role, uses a new tool-free session with `SystemLanguageModel.default` for each request, and checks the [context size](https://developer.apple.com/documentation/technotes/tn3193-managing-the-on-device-foundation-model-s-context-window). Up to 128 visible controls, six history entries and 36,000 bytes of input are allowed before token counting. The adapter reserves 256 output tokens. Excess input, model refusal, availability loss or an interrupted stream produces no dispatch. No Private Cloud Compute or vendor API is used by this adapter.
- The model selects from permitted operations on numbered controls. The engine maps the choice back to the original observation and repeats the same approval and state checks as for other providers. Advisory classification cannot grant permission. On-device usage comes from the system tokenizer over transcript entries. It adds zero estimated API cost.
- For outlines, drafts and answers from selected results, the [local planner](../desktop/Sources/OrbitCore/LocalPlanner.swift) runs directly in Swift. It checks the remaining command budget and reserves up to 640 output tokens. These requests use no HTTP endpoint, task observation or model tools.
- Try a Guide question, an explicitly named button or one simple form field. For an English “search” or “look up” request, a unique Search textbox and Search button let Orbit narrow the first step to entering a term copied literally from your instruction. It considers the button only after a verified field change. Unrecognised forms and ambiguous targets may need your help. Ask one thing at a time. The system model has limited reasoning capacity. Review live approvals, especially when a page contains malicious instructions.

- For an initial English request beginning with “choose”, “pick” or “select”, Orbit can give the model a short list of numbered alternatives when there are two to twelve distinct, concise link or button labels and no competing entry controls. The model chooses an option by meaning and quotes its label. A mismatch or uncertainty prompts a question. Orbit shows the actual target for review before any live click. Other tasks use the usual action menu. Neither a matching label nor a verified click proves the decision was sensible.

![Verified search in the extracted app with the on-device model](images/apple-search.png)

`make test-apple` exercises a table question with the advisory model, an inbox change, ordinary and early completion, replanning a stale workflow and an assigned Chrome window. Run `make test-package-apple` after `make archive` to exercise inference in the extracted app. `make test-voice` adds an optional [synthetic speech run](WHISPER.md). Check for XCTest skips when the model is unavailable. Regular CI never requires Apple Intelligence.

## Provider options and pricing

Choose **Settings → Models → Provider options and pricing** for a non-mock planner. Each provider has a separate profile. Choose its supported features, enter any optional rates and press **Apply options**. Unsaved edits are discarded when you change providers. To configure a separate decision model, first select it as planner, apply its settings, return to your main planner and select the saved profile in **Decision model**. **Reset options** clears this provider's advanced parameters and rates. The task cost threshold remains in place.

OpenRouter accepts a comma-separated list of up to eight distinct provider identifiers. An empty list allows any host that meets the routing preferences. Applying a change to hosting or sorting revokes active OpenRouter tasks and requires new destination approval for remote use. Changes to the settings, including rates and limits, invalidate a pending task confirmation. A change to prices alone leaves the saved endpoint approval in place.

The optional input and output prices are in USD per million tokens. **Stop after estimated cost** sets a default threshold per new task across providers, greater than zero and at most USD 100,000. Clear this field to turn the threshold off. A threshold requires both rates for each active inference model, including a separate decision model. With both prices supplied for the official OpenAI base URL, Orbit requests `service_tier=default`. Enter zero for a rate only if that usage is free. The offline mock does not consume an inference budget. Orbit checks provider-reported usage after each call. A single call can exceed the estimate. Configure billing controls directly with the provider.

### Typed configuration for developers

[Provider](../engine/src/orbit/providers/base.py) is the engine contract for both `provider` and `decision`. The [native settings payload](../desktop/Sources/OrbitCore/VendorOptions.swift) maps to the [vendor options](../engine/src/orbit/providers/options.py) below. An example for a locally administered Ollama server follows. Replace the model identifier with an installed model that supports the requested features.

```json
{
  "kind": "ollama",
  "model": "your-installed-model",
  "vision": false,
  "stream": true,
  "structured": true,
  "options": {"kind": "ollama", "num_ctx": 8192, "seed": 7}
}
```

| Options kind | Optional configuration |
| --- | --- |
| `openai` | [Reasoning effort](https://developers.openai.com/api/docs/guides/reasoning) using `effort` |
| `anthropic` | [Effort](https://platform.claude.com/docs/en/build-with-claude/effort) using `effort` |
| `gemini` | `thinking_level` under generation configuration |
| `openrouter` | Provider identifiers in `only` and routing `sort` by price, throughput or latency |
| `ollama` | `num_ctx`, `seed` and [model-advertised thinking controls](https://docs.ollama.com/capabilities/thinking) through `think` |
| `compatible` | Streaming usage via `include_usage` and an optional `max_completion_tokens` |

A mismatched kind, unknown field or unsupported model setting fails validation or returns an explicit error. The gateway accepts no arbitrary headers, tool definitions, raw prompt replacement or provider parameter overrides. Model names and capability support change independently. Beyond the Ollama preflight, the feature switches describe the selected deployment and each vendor enforces its own model limits.

### What goes into a request

Use **Privacy controls → Start live local preview** to check what is readable before running a task. This mode exposes no actions and contacts no planner. The engine can hold up to six filtered views in a [local buffer](../engine/src/orbit/observation/buffer.py) to detect changes. **What Orbit sees** displays the latest view. Starting a separate task captures a fresh observation, and the panel can change after a provider call.

1. The local filter checks the allowed source, target and origin, then binds them to this task. A change invalidates observation. The filter correlates control bounds, manual masks, hidden element identities, local OCR and sensitive data rules.
2. The result is a [sealed preview](../engine/src/orbit/privacy/pipeline.py). Raw fingerprints, full target URLs and OCR transcripts are excluded. Visible text may contain document names or titles, so review the preview. It includes a bounded list of visible control IDs, roles, filtered text and bounds, plus dimensions, origin, source, generation, mask locations, labels and available actions. The desktop **What Orbit sees** panel displays the model-facing observation.
3. Before network access, the task evaluates external category grants. The gateway checks preview integrity and freshness, filters the instruction and up to 16 recent context items, each capped at 512 characters, and adds the action, answer or decision schema. An optional planner `progress` field uses one of those slots. Model instructions classify embedded content as untrusted. When an authorised PNG is available, the request carries that exact image in a vendor-specific part. The preview represents the observation portion of the request. Provider auth headers, model ID, fixed instructions, goal and bounded context are separate.
4. [Streaming parsing](../engine/src/orbit/providers/parsing.py) accepts one JSON object up to 32,768 characters and 16 nesting levels, inside a 1 MiB response budget. Duplicate keys, incomplete responses, extra actions, malformed types, mismatched observation IDs and failed or truncated streams cannot become executable actions. The gateway waits for the [provider's success event](../engine/src/orbit/providers/responses.py) and validates the final object. It discards auxiliary reasoning events.
5. The runtime validates permissions, target identity and freshness separately before mutation. A model declaration of completion alone supplies no proof. Unconfirmed effects return control to the user.

For [OpenAI structured output](https://developers.openai.com/api/docs/guides/structured-outputs), the gateway decides how to receive the result before sending the request. When the planner can propose a change, Orbit requests a single JSON response with `stream=false`. This also applies to an action preview that might propose a write. Read-only observations and decision assessments can still [stream](https://developers.openai.com/api/docs/guides/streaming-responses). The gateway decodes the format selected for that request. It never sends a second paid request to recover from a rejected reply.

For a browser view with up to 250 opaque element IDs, the action schema lists the exact IDs in the authorised preview. For larger or differently identified views it leaves the ID as a string. No controls are removed to fit an enum. Orbit independently checks every proposed reference, current grant, page generation and observation before acting.

Only a completed [Responses API](https://developers.openai.com/api/reference/resources/responses/methods/create) result with a single unambiguous answer can release a step. In a non-streamed response, explicitly labelled, completed assistant commentary may precede one explicit final answer. Commentary never supplies actions. A stream must have one final assistant message. Deltas and completed JSON copies may differ in whitespace, string escaping or key order. Changes to data, value types, numeric spellings or message identity fail closed. A stream terminator alone cannot release a step. A refusal, token limit, interruption, conflicting message or invalid format pauses the task with a fixed explanation. Check for previously completed steps before starting another task.

A separate [loopback transport test](../engine/tests/test_streaming_child.py) launches a supervised engine child against an ephemeral, authenticated local HTTP event stream. The scripted endpoint checks decision and action requests on a real headless Chromium fixture. A second case suspends a response after the JSON is complete but before the success event. The emergency path must close the connection and leave the journal empty. This measures integration of the real transport with scripted responses. No vendor is contacted.

### Privacy controls and limits

- The filter accepts up to 128 manual rectangles in viewport points. A supplied `mask_width` and `mask_height` pair covers both original and proportionally resized positions. Reflow can move content outside such masks. Persistent element references follow the current bounds of the matching ID. Missing, ambiguous or changed references block observation. A valid-looking ID can still be reused by an external app, so inspect the preview after significant UI changes.
- Display OCR rows have transient identifiers. Use region masks for a display. Orbit compares the displayed semantic rows with the local Vision lines and treats repeated text at the same coordinates as a single rectangle. Redaction metrics count affected entries in each channel.
- Automatic detection includes email, phone, Singapore NRIC-shaped identifiers, card-like digits, financial strings, common credentials and up to 16 user expressions. Password and secret rules remain active. A rule timeout blocks disclosure. Known private words are remembered as task-local keyed hashes, which can also hide unrelated words.
- Image sharing requires a separate policy switch, successful local OCR and compatible provider configuration. Incomplete OCR or unreliable sensitive geometry withholds the image. The [PNG renderer](../engine/src/orbit/privacy/image.py) composites onto an opaque bitmap and paints black before and after resizing. It accepts at most 12 million input pixels and emits a metadata-free PNG up to 1,600 × 1,200 and 150,000 bytes, or omits it. OCR can miss text, graphics, split values and unusual fonts. Use explicit exclusions for especially sensitive surfaces.
- [Visual web controls](VISUAL-WEB.md) such as named SVG buttons and controls in open shadow roots use visible element IDs. A screenshot of a canvas alone gives the planner no clickable target. Native point input requires a separate Companion grant, a current permitted image, an unmasked point and action review. Background tasks cannot fall back to the physical pointer.
- **Library → Sharing** controls category grants for new tasks. A PUBLIC task automatically hides rows classified PERSONAL, FINANCIAL, CONFIDENTIAL or CREDENTIAL, including the corresponding pixels. Turning off an automatic detection category alone does not grant access. A task needs the relevant category locally and a separate external grant to send visible material to remote models. Credential values stay blocked. The final label check runs before the preview enters task history.
- Managed transfers require approval of a currently visible element. The [flow policy](../engine/src/orbit/privacy/flow.py) conservatively carries the source task's categories and any inferred categories into derived text. A recipient needs all categories, plus external grants for any remote model. Credentials, placeholder tokens and masked values cannot be transferred. Third-party apps and their own network traffic fall outside this flow policy.
- [Local substitutions](../engine/src/orbit/privacy/placeholders.py) use random, one-use handles. The desktop binding operation allows up to 900 seconds. Resolution requires confirmation, the original task, target, origin and field, plus a `type` action containing only the issued handle. There are at most 32 active grants per task. Known credentials are ineligible. The intended destination receives the real value, and its own handling remains outside Orbit’s control. Secrets should never be placed in a prompt.

## Accounting and verification

### Ordered requests

For a short instruction to replace a named field and click one or more named controls, the [sequence recogniser](../engine/src/orbit/planner/sequence.py) compares the user’s words, verified history and the latest filtered page. A changed field, repeated label, unsupported clause or ambiguous instruction leaves the normal planner in charge. A match gives the planner a step number. OpenAI structured output also restricts proposed changes to the next verb and current element ID. The full user instruction, permitted observation and read, clarify and finish options remain available. Orbit independently checks the proposed verb, value and target against the current step.

After a verified change, [planner progress](../engine/src/orbit/planner/progress.py) can describe up to eight recent changes for the same instruction and document. It uses verbs, current row numbers for unique matches and words shared by the filtered instruction and the earlier control. The gateway sends this filtered text to the planner in `progress`. The Apple adapter includes it in recent context. A row number cannot transfer an approval to a replacement control.

The engine checks for duplicate changes, reversals and cycles. It also checks [required effects](../engine/src/orbit/execution/requirements.py) before accepting completion for some short, literal English instructions. These checks can stop an unsupported step or a premature finish. They cannot establish that an arbitrary goal succeeded. Look for `duplicates_blocked`, `reversals_blocked`, `cycles_blocked` and `unverified_completions` in task metrics when a check intervenes. If an action made the local final check newly true and the current view still matches, another distinct write requires an outstanding recognised step or a follow-up. In the on-device planner a single corroborating change to plain text after a click can also narrow the next choice to evaluating that outcome or asking the user. This uses the label, instruction and fresh change evidence. It cannot authorise an action or prove the result on its own.

Ordinary writes still need individual approval. Narrow exceptions include an explicit page-scroll allowance and [routine navigation](ROUTINE_NAVIGATION.md). **Allow repeats** can cover up to 12 additional clicks on a single reviewed page control. Each click requires fresh checks and verified progress in its linked region. The control's local navigation evidence and the permission to repeat stay out of the model response schema.

### Repeat the London check

`make rehearse-openai` is free and runs locally. It starts a temporary engine and an empty Chrome for Testing profile with the extension, then plays a scripted Responses conversation over loopback. The [Swift driver](../desktop/Tests/OrbitOpenAICheck) accepts only three exact proposals on the intercepted test site. It checks the origin, tab, verb, visible label, replacement value and current control ID. A [separate browser witness](../engine/tests/desktop_london.py) checks the input, both clicks and the delayed text change, plus the second window’s focus, contents and field value. The second window never becomes an agent target.

**Paid test, explicit opt-in only.** After checking your provider account and [standard rates](https://developers.openai.com/api/docs/models/gpt-5.4-mini), use `desktop/scripts/swift.sh run OrbitOpenAICheck --approve-three-paid-openai-steps` only if you intend to spend API credit. This is a developer executable. Normal app startup, default tests, CI and packaging never invoke it. macOS can ask you to authorise this helper separately. It uses Orbit’s Keychain interface for its existing OpenAI account. Never pass a key on the command line.

The paid check requires the approved official OpenAI destination, the selected GPT-5.4 mini profile, cloud modelling enabled and writable access to the synthetic site. The model and rates are pinned only for this bounded experiment. It sends a fixed goal, filtered synthetic text and verified action history. It requests no screenshots, has no decision model and allows up to three steps with no automatic retries. A local text assertion ends the run. The task’s USD 0.10 estimated threshold uses USD 0.75 per million input and USD 4.50 per million output tokens. It cannot enforce a provider-side billing limit. The helper reports numeric usage and status, never the key or a raw response.

### Offline coverage

The adapter records attempted generation calls, attempted screenshot transmissions, reported input and output tokens, cumulative HTTP generation time and time to the first text delta on streamed requests. A value of zero may mean a provider did not report the metric. The engine accepts `input_usd_per_million` and `output_usd_per_million` within each provider configuration and the optional `max_cost_usd` on the task. Estimates exclude special pricing, taxes and hosting charges. Incomplete or missing usage invalidates the total estimate. When a task has a cost threshold, this also blocks further inference. For compatible servers that support it, enable **Request usage in streams** before setting a threshold.

Run the full gateway and privacy suite after bootstrap from the repository root.

```sh
cd engine
.venv/bin/pytest -q tests/test_privacy*.py tests/test_provider*.py
.venv/bin/pytest -q tests/test_suggestions.py tests/test_synthesis.py tests/test_openai_steps.py
```

The tests inspect actual HTTP request objects using an in-process test transport, replay fragmented success and failure responses, and run synthetic browser pages through the task loop. They compare the outbound observation to the preview, check opaque pixels, reject stale permissions and verify that seeded private markers stay out of requests and local records. These offline tests use no live model credentials and spend no inference credits. The separate opt-in provider run is documented in the [implementation log](../IMPLEMENTATION_STATUS.md).

Run the native tests from the repository root with `desktop/scripts/swift.sh test --filter Vendor`. They verify per-provider wire fields, preference persistence, invalid values, rate and limit checks, and pending confirmation invalidation using synthetic settings.

For the optional layout check, run `desktop/scripts/swift.sh test -Xswiftc -DORBIT_VENDOR_UI_TEST --filter Vendor` in a macOS login session. It renders each expanded provider pane in light and dark mode at 480 points wide. Inspect the twelve synthetic PNGs under `build/ui-check/vendor-*.png`.
