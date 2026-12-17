# Repeating a page control

Orbit can turn pages inside a browser document while you work elsewhere. This is an optional permission for **one reviewed button in one task**. It starts off. There is no global click permission.

1. Give a browsing instruction in an assigned Chrome tab in Background mode or an isolated website in Autonomous mode. For example, “Browse the atlas pages until you find the entry for Orion.”
2. Check the exact site, button and intended action in the review panel. **Allow once** authorizes that click alone.
3. On an eligible control, you can check **Allow routine navigation on this page** and click **Allow repeats**. The panel states the maximum number of additional clicks. The planner still chooses each action separately.
4. Inspect the allowance and activity under **Agents**. **Pause** removes the permission. Resume cannot restore it. Stop or revoke the task to end it.

Only use this on sites you trust. Page scripts can attach behavior that is invisible to accessibility and DOM inspection. Orbit can check what became visible after an action. It cannot prove what a server did or undo an external side effect.

## Stopping at text

For a simple command such as “Click Next page until you see ‘Blue Hills’”, the final clause supplies a local text check. A separate **Check for text** setting takes precedence. Use quotation marks around a phrase with punctuation or conjunctions. The English parser skips compound instructions, negation, unclear conditions and redactions. A verified action must reveal the text outside an input field. Orbit checks it in a fresh observation before ending the task. Already-visible text stops the first change for review.

The check never permits inputs. For each new page, the planner still proposes a step and the engine rechecks the matching button and all permissions. An unrelated clock changing in the view cannot justify an extra write while the required result remains visible. An additional, clearly requested action stays subject to its own controls.

## Limits and evidence

- At most 12 **additional** clicks per task, further bounded by the remaining step budget. Existing time, cost, provider, privacy and resource limits still apply.
- The button must be a unique, visible, directly named HTML button of type `button` with a stable ID. Its `aria-controls` must identify a single visible read-only region with identifiable text. Supported English names include “Next page”, “Previous result” and “Next slide”. A label alone is insufficient.
- No general-purpose buttons, links, form operations, keyboard actions, editing controls, nested browser frames, coordinate targets, or ambiguous “Continue” controls qualify. Masked or sensitive views, elevated or unknown decision-model risk and indicators of consequential actions rule out the offer. An older extension without this evidence also gets ordinary review.
- The initial click still requires a fresh single-use review nonce. Orbit checks the binding, origin, document, control, role, name, concrete DOM nodes, content fingerprint and resource version again before dispatch.
- A repeat requires a verified browser receipt and new readable text in the linked region, confirmed in the filtered view. A moved element, unrelated clock, transient loading message or previously seen result does not qualify. Orbit spends the permission before dispatch and only makes the next click available after verification. Missing or contradictory evidence stops the sequence.
- Changing the instruction, leaving the document, changing permissions, pausing, taking over, losing the connection, an uncertain result or finishing the goal ends the allowance. A new task, saved workflow or follow-up cannot inherit it. Another action never receives authority from this checkbox.

## Local implementation and tests

The browser's optional `Element.navigation` evidence contains only opaque control and panel references, a document-bound fingerprint and an enabled flag. It contributes to local stale-state checks. The privacy pipeline constructs the model view without these fields. The review exposes an optional additional-click limit in `confirmation.routine_navigation`. Only an explicit `approve` with the current nonce, `allow: true` and `routine_navigation: true` can request that offer. Active tasks expose a remaining count and a cumulative `routine_clicks` metric.

After bootstrapping, build the extension and run the targeted tests from the repository root.

```sh
(cd extension && npm run build)
(cd engine && .venv/bin/python -m pytest -q tests/test_routine_navigation.py)
desktop/scripts/swift.sh test -Xswiftc -DORBIT_VENDOR_UI_TEST --filter RoutineNavigationTests
```

The browser tests use synthetic content, disposable Chromium profiles and a deterministic test planner. The Swift tests exercise the checkbox, wire encoding and light and dark review layouts. They do not measure a real language model’s ability to select the next page.

`make test-apple` includes [real on-device pagination](../desktop/Tests/OrbitUITests/PagingAppleModelTests.swift) on a random local collection. A single synthetic approval covers just the validated button. The tests check the exact sequence against the site's independent log, once with a manual check and once with a stopping phrase in the command.
