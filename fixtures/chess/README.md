# Daybreak

A temporary, loopback-only chess practice game for Orbit browser tests. White selects one legal move by standard algebraic notation (SAN). Black searches the position locally. The board artwork, page, clock and opponent are original to this fixture. The chess rules and PGN serialization use [chess.js 1.4.0](https://www.npmjs.com/package/chess.js/v/1.4.0), distributed under the [BSD two-clause license](THIRD_PARTY_LICENSE.txt).

## Running locally on macOS

Use Node 24 LTS and run these commands in `fixtures/chess`. Installing the pinned dependency requires npm registry access or a populated local npm cache. Gameplay needs no network service, credentials or model.

```sh
npm ci --ignore-scripts --no-audit --no-fund
game="/private/tmp/orbit-chess-$(uuidgen)"
mkdir -m 700 "$game"
node server.mjs "$game" &
server_pid=$!
```

When the private `ready` file appears, open its URL in a disposable browser profile. Its random path grants access to this game. Keep it out of logs and avoid sharing it.

The clock starts when White presses **Start 10 minute game**. To stop the fixture, create its `finish` file. It also exits after 23 minutes. The owner retains the private directory for review and cleanup.

```sh
touch "$game/finish"
wait "$server_pid"
```

## Verifying the game

- The server binds only to `127.0.0.1` with an ephemeral port and a random 128-bit URL prefix. The visible client uses a same-origin JSON move request. The server checks the exact origin, turn and SAN against its own state. A stale duplicate cannot advance the game again.
- Each side starts with 600 seconds and receives no increment. Monotonic server time governs both clocks. The display and `state.json` show clocks at turn boundaries. An idle timeout publishes the final position even after the page closes.
- `state.json` is replaced atomically at startup, after starting, after each complete exchange and on terminal events. `turn` starts at zero. Thereafter it is the FEN fullmove number, incremented after Black's move. `choices` exactly matches the visible buttons. `moves` holds all SAN plies.
- Terminal positions have no move controls. `game.pgn` is available before the final audit snapshot. Stopping the fixture before a result preserves the last state without adjudicating the unfinished game.
- Black uses a time-bounded material and positional search, up to three plies, with random equal-score choices. This local opponent has no published rating. Practice rules automatically apply threefold repetition and the fifty-move draw. A flag against a lone king is a draw. Rare positions with no possible mating sequence beyond the library's material checks are outside the timeout adjudicator's scope.

## Tests

```sh
npm test
../../engine/.venv/bin/python -I -B tests/browser.py
```

The Node suite exercises independent legal replay, special moves, adjudication, clocks, duplicate submissions and access controls. The browser check uses Orbit's installed Playwright and Chrome for Testing, a private disposable directory and a new profile. It blocks requests outside the test URL, checks the two desktop viewport sizes, times synthetic turns, verifies static idle state and tests graceful shutdown.
