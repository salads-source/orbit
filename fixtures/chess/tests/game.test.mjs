import assert from "node:assert/strict";
import { test } from "node:test";
import { Chess } from "chess.js";
import { Game, startLabel } from "../game.mjs";
import { chooseBlack } from "../opponent.mjs";

function begin(game) {
  assert.equal(game.submit(0, startLabel), "accepted");
  assert.equal(game.turn, 1);
  return game;
}

function replay(game) {
  const board = new Chess();
  board.loadPgn(game.pgn(), { strict: true });
  assert.equal(board.fen(), game.state.fen);
  assert.deepEqual(board.history(), game.state.moves);
  assert.equal(board.getHeaders().Result, game.state.result);
  assert.equal(board.getHeaders().TimeControl, "600+0");
  assert.ok(game.pgn().trimEnd().endsWith(game.state.result));
}

test("real opponent returns legal replies and the move list exactly matches the published FEN", () => {
  const game = begin(new Game());
  const board = new Chess();
  for (let i = 1; i <= 6 && !game.over; i++) {
    const before = game.state;
    assert.equal(before.turn, i);
    assert.equal(before.fen, board.fen());
    assert.deepEqual(before.choices, board.moves().sort());
    const san = before.choices[Math.floor(before.choices.length / 2)];
    const start = performance.now();
    assert.equal(game.submit(i, san), "accepted");
    assert.ok(performance.now() - start < 500);
    const after = game.state;
    const plies = after.moves.slice(before.moves.length);
    assert.equal(plies[0], san);
    if (!after.over) assert.equal(plies.length, 2);
    for (const ply of plies) board.move(ply, { strict: true });
    assert.equal(after.fen, board.fen());
    assert.equal(after.turn, board.moveNumber());
    assert.equal(after.over, board.isGameOver());
    assert.deepEqual(after.moves, board.history());
    assert.ok(after.blackMs <= before.blackMs);
  }
});

test("the independent search takes a forced mate in one", () => {
  const board = new Chess();
  for (const move of ["f3", "e5", "g4"]) board.move(move);
  const reply = chooseBlack(board.fen());
  board.move(reply, { strict: true });
  assert.ok(board.isCheckmate());
});

test("clocks start on explicit start, do not reset on rejection, and use monotonic elapsed time", () => {
  let now = 0;
  const game = new Game({
    now: () => now,
    reply: () => {
      now += 147;
      return "e5";
    },
  });
  const initial = game.state;
  now = 3_000_000;
  assert.equal(game.expire(), false);
  assert.deepEqual(game.state, initial);
  begin(game);
  now += 2500;
  assert.equal(game.submit(1, "e4 "), "rejected");
  assert.equal(game.submit(0, startLabel), "rejected");
  assert.equal(game.submit(1, "e2e4"), "rejected");
  now += 600;
  assert.equal(game.submit(1, "e4"), "accepted");
  assert.equal(game.state.whiteMs, 596_900);
  assert.equal(game.state.blackMs, 599_853);
  const before = game.state;
  now += 596_899;
  assert.equal(game.expire(), false);
  assert.deepEqual(game.state, before);
  now++;
  assert.equal(game.submit(2, before.choices[0]), "expired");
  assert.equal(game.state.whiteMs, 0);
  assert.equal(game.state.result, "0-1");
  assert.equal(game.state.reason, "White ran out of time");
  assert.deepEqual(game.state.moves, before.moves);
  assert.deepEqual(game.state.choices, []);
  assert.equal(game.expire(), false);
  replay(game);
});

test("a late Black reply is not applied", () => {
  let now = 200;
  const game = begin(
    new Game({
      now: () => now,
      reply: () => {
        now += 600_001;
        return "c5";
      },
    }),
  );
  assert.equal(game.submit(1, "e4"), "accepted");
  assert.deepEqual(game.state.moves, ["e4"]);
  assert.equal(game.state.turn, 1);
  assert.equal(game.state.blackMs, 0);
  assert.equal(game.state.reason, "Black ran out of time");
  assert.equal(game.state.result, "1-0");
  replay(game);
});

for (const [outcome, turn, moves, black, reason] of [
  ["1-0", 4, ["e4", "Bc4", "Qh5", "Qxf7#"], ["e5", "Nc6", "Nf6"], "Checkmate"],
  ["0-1", 3, ["f3", "g4"], ["e5", "Qh4#"], "Checkmate"],
  [
    "1/2-1/2",
    5,
    ["Nf3", "Ng1", "Nf3", "Ng1"],
    ["Nf6", "Ng8", "Nf6", "Ng8"],
    "Threefold repetition",
  ],
]) {
  test("exact terminal turn numbering and complete PGN on " + outcome, () => {
    const replies = [...black];
    const game = begin(new Game({ reply: () => replies.shift() }));
    for (const san of moves) assert.equal(game.submit(game.turn, san), "accepted");
    assert.equal(game.state.over, true);
    assert.equal(game.state.turn, turn);
    assert.equal(game.state.reason, reason);
    assert.equal(game.state.result, outcome);
    assert.deepEqual(game.state.choices, []);
    const terminal = game.state;
    assert.equal(game.submit(game.turn, startLabel), "rejected");
    assert.deepEqual(game.state, terminal);
    replay(game);
  });
}

test("available castling, en passant and promotion choices use exact SAN", () => {
  for (const [fen, example] of [
    ["r3k2r/8/8/8/8/8/8/R3K2R w KQkq - 0 1", "O-O-O"],
    ["4k3/8/8/3pP3/8/8/8/4K3 w - d6 0 1", "exd6"],
    ["4k3/P7/8/8/8/8/8/4K3 w - - 0 1", "a8=Q+"],
  ]) {
    const game = begin(new Game({ fen }));
    assert.ok(game.state.choices.includes(example));
    assert.deepEqual(game.state.choices, new Chess(fen).moves().sort());
    assert.equal(game.submit(1, example), "accepted");
    assert.equal(game.state.moves[0], example);
  }
});
