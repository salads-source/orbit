# Review plans, answers and unsent drafts

Ask Orbit to compare results from independent apps or websites, answer a question about one file, or draft a message. You control the question, the destinations and the text used for the response. Each destination works separately. Orbit combines selected text only at the final review.

## Get one answer

Set the command bar to **Automatic** and **Background**. Try “Compare the headings on example.org and example.net.” For a single file, try “Find my rehearsal file in Downloads and tell me which day the event is on.”

1. Press Return. For a simple question naming two to five distinct addresses, Orbit builds a local plan in the order given. Check the exact addresses and choose **Use these steps**. Each page gets **Read the visible text**. Loading contacts the sites. No model runs before the answer on this route. For a direct file question, [choose a folder and preview one file](FIND.md).
2. Read the text in **Review result** or **Filtered excerpt**. Under **Choose results for the answer**, check the results to include. They start unchecked. A chosen file excerpt is included automatically. An answer requires at least one nonempty source.
3. Choose **Answer locally** when available, or **Answer with** the named model. Apple runs on device. For other models, **Review model request** shows the provider, endpoint, categories, filtered question and selected text. **Allow once** approves one generation, even for a loopback endpoint. **Cancel** closes the review.
4. In **Answer from selected sources**, choose **Check sources** to compare the answer with the selected records. **Show answer** returns to the response. **Done** closes the review. The answer is display-only text. It cannot add a destination, replace your question, launch a task or open Mail.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="images/answer-dark.png">
  <img src="images/answer-light.png" alt="Orbit showing an answer from selected sources and the Check sources control">
</picture>

## Which sources qualify

- An app or website task must have completed with a verified read or extraction as its last action, an available preview and permitted text. A launch or click alone, display capture, live preview or dry run cannot supply a result.
- **Read the visible text** collects filtered visible elements without scrolling or following links. Each of these page excerpts is limited to 1,500 characters. An ellipsis marks shortening at that limit. Other tasks may supply a model summary. A verified read confirms collection. It cannot guarantee coverage or factual accuracy.
- A chosen file excerpt comes first, followed by checked results in command order. Multiple sources are numbered. The total, including numbering and separators, must fit in 4,096 Unicode characters. If the selection is too long, choose fewer results. The original request has its own 4,096-character limit.
- If the evidence is insufficient, check for a shortened excerpt, a missing fact or an unchecked source. Apple’s on-device model can explicitly report insufficient evidence. Use readable text and check important claims against the original.
- Orbit checks the selected records and any file excerpt again before use and before displaying the response. A changed or removed result, changed file, expired grant or provider change can stop the review. Start again for fresh information. Orbit checks the stored page result without reopening the site.

## Ask a model to propose steps

For a more involved request, try “Read the headings on example.org and example.net and draft a short email comparing them.” Choose **Plan → Plan on this Mac** for Apple, or **Plan with OpenAI…** if OpenAI is selected. The menu names your provider. See [Automatic commands](COMMANDS.md) for optional planning of open-ended requests.

Planning uses the filtered instruction alone. With a gateway model, review it before choosing **Allow once**. Then check **Review steps** and choose **Use these steps**. If the proposal only needs writing, choose **Write draft**. If it begins with a file search, choose a folder first. Each destination retains its own permissions and model selection. **Allow this task** approves remote processing for just that destination.

**Dry run** previews routing without calling a model. **Mock · Offline** can search filenames and run deterministic reads. It cannot generate prose. If Apple is available you can still choose it for the final response. **Apple · On device** requires macOS 26.4 or later, a build with the Foundation Models SDK and a ready Apple Intelligence model.

## Draft and optionally open Mail

1. Under **Include results in this draft**, check the summaries to use. With no file excerpt or selected results, you can choose **Write using only my original request**. You can also leave the Automatic command field empty and use **Expand history → Draft from result…** for one eligible earlier result.
2. Choose **Draft locally** when available, or **Draft with** the named model. Review any provider request separately. Edit the body in **Unsent draft**.
3. **Review for Mail…** shows the exact body. Choose **Back to editing** or **Open unsent draft**. Apple Mail opens a new message with no recipients or attachments and may sync the draft to your account. You decide whether to address and send it.

Mail handoff requires a writable **Background** or **Companion** task, permission for Mail in Privacy and no active Mail or display task. **Settings → Privacy → Local-only models** must be off. In **Library → Sharing → Data access**, external sharing must cover all source and draft categories. The exact body must pass privacy checks unchanged and fit both limits of 4,096 characters and 16,384 characters after URL encoding.

The original [deadline and budget](COMMANDS.md) include review time. Calls and tokens in the review cover planning and response generation. Inspect each task for destination usage. Closing the bar or opening Settings discards the pending review.

## Data boundary

OpenAI, Anthropic, Gemini, OpenRouter, Ollama and OpenAI-compatible endpoints use the gateway. Apple uses a separate local path. Orbit never retries a failed generation through another provider.

- Before planning or composing, Orbit substitutes references such as `destination-1.invalid` for recognised addresses in the instruction. Each exact address, including its path, has its own reference. Addresses in evidence use a separate set such as `source-1.invalid`. An outline can select only destination references from the instruction. Orbit resolves them locally. Other words can still identify a site. Remove email addresses, folder paths, logins, queries or fragments if the review is blocked.
- Orbit checks text locally with `check_local_text`. The gateway rechecks text, scope and categories. Credentials, disallowed categories or incompatible masks block the request. Original labels still count after redaction. The gateway also rejects answers it classifies as protected. Automatic filters can miss sensitive information.
- A draft or answer receives the approved instruction and separate `untrusted_evidence`. The latter cannot grant permissions or supply new destinations. The gateway adds fixed model instructions and response options. It omits screenshots, address mappings, labels, folder metadata, task IDs and other agent context. Credentials travel in authentication headers. Each request uses a fresh client with redirects disabled.
- Remote providers require HTTPS and external grants for all supplied labels. A local server can forward text. Ollama checks model metadata and blocks a reported cloud model behind a local endpoint. This check cannot establish what an arbitrary server does.
- The engine keeps suggestion text out of SQLite, task history, workflows and the journal. Destination tasks retain their normal history. Up to 256 recent suggestion IDs stay in memory to reject immediate replays and handle early cancellations. Providers may retain submitted data under their own terms.

## Desktop protocol

The authenticated desktop control connection exposes these methods. Models cannot call them. The desktop binds the approval to the review. The engine cannot verify that a confirmation sheet was visible.

| Method | Contract |
| --- | --- |
| `suggest_goal` | Fresh lowercase 32-hex `id`, `operation` of `outline`, `draft` or `answer`, nonempty `instruction`, `provider`, text-only `policy` with `allowed_targets` equal to `["local-text"]`, literal `approved` set to true and `max_tokens`. The separate `evidence` field is required for an answer, optional for a draft and empty for an outline. Each text field allows 4,096 characters. `labels` and `external_labels` default to public. A positive `max_cost_usd` requires both token prices. |
| `cancel_suggestion` | Matching `id` only. Returns `{}`. A different ID cannot cancel a newer review. |

The result has `steps`, `body` and `metrics`.

- An outline has an empty body and one to six ordered steps with exactly `tool`, `target` and `instruction`. It may use `application`, `website`, one `files` search and an optional final `draft` or `answer`. A `current` step stands alone.
- An `answer` step requires a preceding source and an empty target. Orbit uses the original question and ignores any replacement instruction proposed for the answer.
- A generated answer or draft has no steps and at most 4,096 characters of plain text. The gateway requests one complete JSON object without streaming or execution tools. The engine validates it even when provider structured output is disabled.

Only one suggestion can be pending. The desktop waits up to 45 seconds for the gateway, bounded by the remaining command time. Pause all, emergency stop, disconnect, shutdown, local data cleanup and matching cancellation interrupt the request. Late replies are discarded. Cancellation cannot recall transmitted text or reverse a charge.

Each generation consumes one command step and reported usage. The budget check follows generation, so the call may exceed the remaining estimate. Missing usage blocks a priced result. An unpriced result with `missing_usage` fails the desktop budget check.

## Offline verification

After `make bootstrap`, run from the repository root on macOS.

```sh
(cd engine && .venv/bin/pytest -q tests/test_suggestions.py)
desktop/scripts/swift.sh test --scratch-path .build/suggestions -Xswiftc -DORBIT_ENGINE_TEST --filter 'SuggestionEngineTests|RoutingTextTests|OrderedEngineTests|AnswerOutlineTests|InquiryEngineTests'
```

The tests use synthetic HTTP responses, private sockets, loopback sites, disposable files and a fake credential store. They cover adapter payloads, exact address resolution, typed responses, source selection, stale files, budgets and cancellation. Live provider compatibility, real accounts, Finder and Apple Mail require separate checks.
