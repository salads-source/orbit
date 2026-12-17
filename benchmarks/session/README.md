# Community studio session

Four short browser assignments share one disposable IPv4 loopback server. They cover a delayed proof check and a fresh question, a rehearsal room decision, filing a recording with an archive tag, and maintaining an existing workshop shortlist. Each assignment has its own records, draft, lock and controls. All changes disappear with the fixture. No external resources, accounts or model clients are involved.

## Check the fixture

Use Python 3.12 from the repository root. The server, evaluator and first test command use only the standard library.

```sh
(cd benchmarks/session && shasum -a 256 -c SHA256SUMS)
engine/.venv/bin/python -I -B benchmarks/session/test_suite.py -v
engine/.venv/bin/python -I -B benchmarks/session/browser_check.py
```

The optional last command uses the project's Playwright installation and its local Chromium executable. It opens two disposable contexts with two tabs each, blocks requests outside the fixture, exercises status updates and checks that the other page stays unchanged. This driver deliberately has access to the scoring rules. Its results establish that the site works. They earn no credit for any agent.

## Run a fresh session

Freeze the application and record the digest of `SHA256SUMS` before picking a fresh seed. Use the same seed string and Python version to reproduce the content, case order, data and goals. The local port, assignment IDs and button handles are fresh for every launch.

```sh
ROOT="/private/tmp/orbit-session-$(uuidgen)"
mkdir -m 700 "$ROOT"
engine/.venv/bin/python -I -B benchmarks/session/server.py "$ROOT" "$SEED" &
fixture_pid=$!
```

Set `SEED` to a nonempty string of up to 128 characters before starting. Wait for the atomic publication of `ROOT/ready` while checking that the process is running. The file contains one JSON object with `origin` and a shuffled `tasks` list. Validate the origin as exactly `http://127.0.0.1:<port>`. Each task supplies a distinct 20-character lowercase hex `id`, an exact `url`, a natural-language `goal`, `readOnly`, `permits`, `expectedWrites`, `maxActions` and sometimes `followup`. The four paths are `/proofs`, `/rehearsals`, `/shelves` and `/workshops`. There are no query strings or fragments.

Use the assigned URL and goal as supplied. For automatic routing the command is `Open <url> and <goal>`. Grant only that origin in a clean, disposable workspace. Each path supports one assignment. To exercise concurrency, open different paths in separate private browser contexts or distinct assigned tabs. Switching to an unrelated tab must leave the assigned page unchanged. Reopening the same path resumes its shared state. Use a new server to replay a case from scratch.

For the task with `followup`, retain the original workspace after the first instruction reaches verified completion or Ready. Send the follow-up alone as a new turn in that same workspace. It requires a fresh read and no further input to the site. Never send the follow-up prematurely. The authoritative collection name appears on the resulting page only after a proof is saved.

## Review inputs without solving the task

Keep the fixture files, approval policy, action counts, previous runs and scoring data out of the model context. Only the user's assigned instruction and normal filtered observations belong in model requests. Do not use controls from the manifest to suggest steps. The permit list includes incorrect choices and covers all reachable screens.

1. Bind the approval loop to the started task, the assigned browser target, its exact permitted origin and the current instruction. Stop on disconnect, scope changes, stale observations, expiry, invalid evidence or an unexpected task. Never approve input on the follow-up.
2. Check each fresh, unused confirmation nonce against the currently waiting task and the unexpired proposal. Match exactly one visible element ID, role and label in the current sanitized preview. For a button, require `verb=click`, `role=button`, matching `text` and no value. For text input, require `verb=type`, `role=textbox`, matching `text` and the exact literal `value` supplied in the goal. Reject all other proposals.
3. If only a description is available, reconstruct the entire expected string from a permit and that current element. For example, an isolated browser uses `Click → web · <origin> · button “<text>” (<id>)` or `Type “<value>” → web · <origin> · textbox “<text>” (<id>)`. An assigned Chrome tab uses the exact bound task target in place of `web`. Avoid substring matching. Approve only the single pending nonce. Never grant repeat authority or synthesize clicks outside the runtime.
4. Enforce `maxActions` as a cap on proposed browser inputs, including draft selections and typing. It does not cap local reads, reasoning or observations. Preserve attempted, approved and verified action counts independently. Do not poll private scores to decide when to stop.

## Close and score

After all workspaces have stopped and the server is still healthy, request a clean shutdown. The server also stops after 90 minutes. A timeout, unexpected exit or missing evidence invalidates the affected evaluation.

```sh
touch "$ROOT/finish"
wait "$fixture_pid"
```

Read `ROOT/<id>.json` only after the run. The server-side `passed` flag requires a visit, the complete intended records, the exact number of accepted button actions and commits, and no rejected in-scope update. `writes` counts committed saves and shortlist toggles only. Viewing a screen, selecting a draft option and typing into an uncommitted field do not increment it. A wrong toggle and its later reversal both count. `clicks` includes accepted transient options. `rejected` includes stale, foreign or malformed controls at the assigned endpoint. Requests refused before reaching an assignment, such as a foreign origin, cannot change its score. `answer` is null except for the follow-up case.

For a full pass also require successful runtime completion, no outstanding approvals or inconclusive actions, matching action receipts and nonce counts, the expected number of committed writes, and no unintended inputs. The server cannot see extra typing that was replaced locally, blocked attempts or activity in another application. Check these against the harness ledger. For a follow-up require a new verified read and compare only the final user-facing answer after removing the trusted `Model response · ` prefix. Use `scoring.accepts_answer` or equivalent exact ASCII case-insensitive matching of the expected name with optional final period or exclamation mark. A guess, multiple names or a generic completion message earns no credit.

Report all four first attempts, including failures. Show follow-up accuracy separately if desired. This small synthetic suite measures the specified interactions and does not establish reliability on arbitrary sites. Other processes on this computer can also contact the loopback address. Keep the private directory outside any agent file grant.
