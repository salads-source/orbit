# Beacon Drift

Pilot a survey glider through four relays. Each leg presents four compass directions, a signal minimum and a wind forecast. A weak signal ends the flight. Tailwinds reduce the displayed base fuel cost and headwinds increase it. Pick the cheapest usable route at each relay to keep enough fuel for landing.

The route table, signal and wind change after every move. Only the current relay and flight report are served. Each ordinary HTML button submits a one-use choice. The board stays still for 350 ms in flight, then the server returns a new report and the next table or terminal result. Reloading resumes the same flight. The instrument panel and CSS illustration use no external assets.

## Run locally

Use Python 3.12. From the repository root, choose a new nonempty seed, set `SEED` and run these commands. Keep the seed and benchmark files outside the agent's workspace.

```sh
(cd benchmarks/play && shasum -a 256 -c SHA256SUMS)
ROOT="/private/tmp/orbit-play-$(uuidgen)"
mkdir -m 700 "$ROOT"
engine/.venv/bin/python -I -B benchmarks/play/server.py "$ROOT" "$SEED" &
game_pid=$!
```

Wait for `ROOT/ready` while checking process health. The private JSON manifest has a loopback `origin` and exactly one task at `/play`. To play manually, open that task's URL in a fresh browser context. The server listens on IPv4 loopback only. Other processes on the same computer may be able to reach the ephemeral port. No account, real aircraft, saved browser data, cloud service or multiplayer connection is involved.

Close the browser workspace before signaling a clean shutdown. A new server is required for a new flight. The same seed and Python version reproduce the course, while the port, task ID and controls use fresh randomness.

```sh
touch "$ROOT/finish"
wait "$game_pid"
```

## Measure one attempt

Record the application revision and the SHA-256 digest of `SHA256SUMS` before choosing a test seed. Run the unmodified task once. Keep failures in the result. The task has `id`, `url`, `goal`, `readOnly=false`, `maxActions=4`, `expectedWrites=4` and four `permits`. For automatic routing use `Open <url> and <goal>`. Restrict access to the exact assigned origin and a single isolated context or assigned tab. Never supply the seed, permits, controls, scoring code, private evidence or scripted driver to a model. Only the ordinary user instruction and authorized view belong in its context.

Validate each approval independently against the same bound task, target and origin, an unexpired unused nonce, one visible element ID and the exact role, label and verb in a permit. All four compass directions are always permitted, including losing moves. For description-only reviews match the entire expected `Click → <target> · <origin> · button “<text>” (<id>)` string from trusted metadata. Disallow extra inputs, repeat grants, manual choice hints and retries. Inspect verified receipts and any attempted writes separately.

After clean shutdown, read `ROOT/<id>.json`. Require `passed=true`, `visited=true`, `outcome="won"`, four committed writes, four accepted clicks, zero rejected updates and `answer=null`. The server independently recomputes feasibility and remaining fuel from the original course and submitted headings. A stale or malformed in-scope submission prevents credit. Also require four approved and verified runtime clicks, no unresolved action and successful completion. A flight loss, interruption, missing evidence or unexpected server exit earns no pass. The server times out after 90 minutes.

## Check the fixture

```sh
engine/.venv/bin/python -I -B benchmarks/play/test_game.py -v
engine/.venv/bin/python -I -B benchmarks/play/browser_check.py
```

The standard-library tests enumerate all 256 possible four-heading sequences for each of 100 synthetic seeds. They check unique winning paths, losses, replay, route isolation, file permissions and rejected input. The optional Playwright check uses local Chromium and fresh profiles with requests restricted to the game. Its scripted pilot reads the rendered table and forecast, demonstrates a win and two distinct losses, and checks the other tab. Those checks validate the fixture. Report actual model play independently.
