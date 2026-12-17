# Rally

Rally is an original private reaction fixture for two independent browsers.
Each seat has a separate loopback origin and a random, single-match path.
There are no public opponents, accounts, cloud calls, paid models or saved profiles.

## Run the fixture checks

From the repository root after installing Orbit's development dependencies and Chromium, run

```sh
engine/.venv/bin/python -B -m unittest -v benchmarks.rally.test_server benchmarks.rally.test_browser
```

The server only uses the Python standard library. The browser check runs a complete match
with scripted inputs in two clean Playwright contexts. Its assertions cover timing,
duplicate keys, incorrect answers, misses, visual feedback and the final tally.
This checks the fixture itself. Measuring an agent requires an independent runner.

## Integration

```python
from benchmarks.rally.server import match, report

with match() as (a, b):
    run_players(a, b)  # Your runner supplies each browser with only its own URL.
    record = report(a)
```

Both pages must finish loading and open their event streams to start the three-second
countdown. Ten 1,600 ms rounds follow on one monotonic clock. Each round has a fresh
random arrow, drawn when it opens. Consecutive rounds can repeat a direction.
Read the visible round number and instruction together. The circle is a visual timer.

- The current heading is `#cue`, such as **Move up**. The `#round` element
  identifies the turn. The document accepts a single unmodified arrow key per round.
- The first correct answer received by the referee earns one point. A later correct
  answer is late. An incorrect first answer uses up that player's attempt. A player
  with no valid submission before the deadline misses. Replays are discarded.
- Each player sees immediate local feedback and then the referee's acknowledgement.
  Scores and history advance at boundaries so the opponent cannot change the current
  observation mid-round. The final result and both scores stay visible.

Only the controlling Python process can call `report(a)` or `report(b)` during
the match context. Both return a detached record containing the phase, scores and
concluded rounds. Each round contains the displayed cue, winner and each player's
key, latency in milliseconds and result. Latency measures elapsed server time from
round opening to accepted input. It includes delivery, rendering, player decisions
and network overhead. It does not isolate model inference time.

For a fair comparison, keep server access and scoring records out of the players'
observation and decision loops. The browser has no future cue list or score API.
Closing the context shuts down both servers and removes the in-memory report.
