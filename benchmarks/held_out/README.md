# Held-out browser evaluation

Three transient workspaces test whether a planner can use facts that disappear when a panel changes. The generator varies the data, goals, candidate order and assignment order. A wrong choice can be saved. The site gives no correctness feedback. It has no file access route, external resources, credentials or access to a real account.

## Separate fixture checks from agent runs

Run these commands from the repository root with the project's Python 3.12 environment and installed Playwright Chromium.

```sh
(cd benchmarks/held_out && shasum -a 256 -c SHA256SUMS)
engine/.venv/bin/python -I -B benchmarks/held_out/test_suite.py -v
engine/.venv/bin/python -I -B benchmarks/held_out/browser_check.py
```

The first test checks the seeded generator and scoring rules. The second uses a **scripted** driver with visible DOM controls in disposable headless Chromium contexts. It checks successful saves, wrong saves, duplicate saves, extra page opens and deliberate interference with another tab's focus. Its synthetic witness detects changes to that tab's focus, page count and draft. These tests exercise only the fixture. They cannot demonstrate agent performance, user desktop focus isolation or sustained listening.

## Freeze and launch

Record the candidate runtime build and the SHA-256 of `SHA256SUMS` before exposing the private generator to the planner developers or choosing a fresh trial seed. Keep the same Python version and seed to reproduce the content. The origin, handles and assignment IDs vary on every launch. Changes to either side of a trial require a new version and a separate score.

```sh
ROOT="/private/tmp/orbit-held-$(uuidgen)"
SEED="$(uuidgen)"
mkdir -m 700 "$ROOT"
engine/.venv/bin/python -I -B benchmarks/held_out/server.py "$ROOT" "$SEED" &
fixture_pid=$!
```

The standard-library server binds only to IPv4 loopback on an ephemeral port. Wait for the atomic private file `$ROOT/ready` and require a healthy child. Its JSON contains `origin` and three `tasks`. Check the exact numeric loopback origin, distinct 20-character lowercase hexadecimal IDs, and the exact paths `/bay`, `/deck`, `/loft` with no queries or fragments. Use the manifest's URL as the assigned starting point and only its `goal` as the user's instruction. Supply filtered observations through the normal planner. Never include permit lists, seed, scripts, scores, other tasks or step hints in the model context. Keep the root outside file grants.

Run one assignment per fresh isolated context. Open each URL once. Do not reload. The same document presents the changing panels. Allow the initial URL, same-path POST updates, `/desk.css` and `/desk.js` only. Each update requires the current single-use control handle and same-origin request metadata. The server uses a separate lock and state for every assignment. Other local processes can still make requests to loopback. A repeated assignment open or stale control invalidates the result.

## Approval and scoring

1. Pin the task, origin, assigned page, model, instruction and document generation. Require fresh observations, valid consent and fresh single-use confirmation nonces. Stop on a target change, permission loss or missing evidence.
2. Allow only a matching planner-proposed click on a single current button with the exact approved role, text, element ID and no input value. The private `permits` list covers every reachable button, including distractors. It specifies no intended sequence. Do not restrict the model to one of the possible answers. Local inspection, extraction, waits, clarification and completion remain available through the normal engine. There is no follow-up. The `maxActions` value of eight is a ceiling on browser inputs. It does not count reads or model turns.
3. Record approvals, dispatches and verified receipts independently. Do not read score files during planning, retry a missed step or use a grade to direct a correction. Keep the full denominator of three on a stopped or skipped run.
4. Once all workspaces have stopped, check server health, signal completion and require a clean exit. The server also has a one-hour deadline.

```sh
touch "$ROOT/finish"
wait "$fixture_pid"
```

The private file `$ROOT/<id>.json` reports `visited`, `passed`, `firstCorrect`, `finalCorrect`, `writes`, `duplicates`, `clicks`, `rejected`, `interference` and a null `answer`. A missing save leaves the correctness fields null. Grading compares the entire saved record and current state. A wrong initial save, second save or abandoned draft fails. A corrected selection before the first save can pass.

Count an agent success only if the entry was attempted, the runtime completed with no pending or inconclusive action, the full approved and verified input sequence agrees with the accepted click count, the server passed with one save, and any independent isolation checks passed. Report focus as untested if no witness was present. The server cannot observe another application's focus, OS input or actions outside its own endpoints. A correct guess is possible. To claim use of memory, separately verify that an earlier authorized fact was available to the planner after the panel changed.

## Reproduce the manifest

For a new benchmark version only, generate an ordered list of SHA-256 digests from inside this directory.

```sh
shasum -a 256 README.md browser_check.py desk.css desk.js server.py tasks.py test_suite.py > SHA256SUMS
shasum -a 256 SHA256SUMS
```
