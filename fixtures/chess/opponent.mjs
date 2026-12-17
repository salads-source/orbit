import { randomInt } from "node:crypto";
import { Chess } from "chess.js";

const material = { p: 100, n: 320, b: 330, r: 500, q: 900, k: 0 };
const mate = 100_000;

// Evaluate from Black's perspective. A little central control, development,
// pawn progress and king safety differentiate otherwise quiet positions.
function score(fen) {
  let total = 0;
  let rank = 8;
  let file = 0;
  for (const ch of fen) {
    if (ch === " ") break;
    if (ch === "/") {
      file = 0;
      rank--;
      continue;
    }
    if (ch >= "1" && ch <= "8") {
      file += Number(ch);
      continue;
    }
    const piece = ch.toLowerCase();
    const black = ch === piece;
    const advance = black ? 8 - rank : rank - 1;
    const center = 7 - Math.abs(file - 3.5) - Math.abs(rank - 4.5);
    let value = material[piece];
    switch (piece) {
      case "p":
        value += 2 * advance ** 2 + center * 4;
        break;
      case "n":
        value += center * 7;
        break;
      case "b":
        value += center * 3 + (advance > 0 ? 9 : 0);
        break;
      case "r":
        value += advance === 6 ? 18 : 0;
        break;
      case "q":
        value += center;
        break;
      case "k":
        value += advance ? -20 : file === 6 || file === 2 ? 32 : 0;
        break;
    }
    total += black ? value : -value;
    file++;
  }
  return total;
}

function staticValue(move) {
  const side = move.color === "b" ? 1 : -1;
  if (move.san.endsWith("#")) return side * mate;
  return score(move.after) + (move.san.endsWith("+") ? side * 10 : 0);
}

function ordered(board) {
  return board
    .moves({ verbose: true })
    .map((move) => ({ move, value: staticValue(move) }))
    .sort((a, b) => (board.turn() === "b" ? b.value - a.value : a.value - b.value));
}

// Search on copies so hypothetical moves never change the game's history or
// repetition counters. Finish a whole depth before replacing a prior choice.
export function chooseBlack(fen, budgetMs = 130) {
  const end = performance.now() + budgetMs;
  const board = new Chess(fen);
  const moves = ordered(board);
  if (board.turn() !== "b" || !moves.length) throw Error("No Black reply");
  if (moves.length === 1) return moves[0].move.san;
  const timedOut = Symbol();

  function search({ move, value }, depth, alpha, beta) {
    if (Math.abs(value) === mate) return value;
    if (!depth) return value;
    if (performance.now() >= end) throw timedOut;
    const next = new Chess(move.after);
    const replies = ordered(next);
    if (!replies.length || next.isInsufficientMaterial() || next.isDrawByFiftyMoves()) return 0;
    const maximize = next.turn() === "b";
    let best = maximize ? -Infinity : Infinity;
    for (const reply of replies) {
      const v = search(reply, depth - 1, alpha, beta);
      if (maximize) {
        best = Math.max(best, v);
        alpha = Math.max(alpha, v);
      } else {
        best = Math.min(best, v);
        beta = Math.min(beta, v);
      }
      if (alpha >= beta) break;
    }
    return best;
  }

  for (let depth = 1; depth <= 2; depth++) {
    const evaluated = [];
    let best = -Infinity;
    try {
      for (const entry of moves) {
        // Require strict improvement to prune a tie, retaining an unbiased
        // choice between genuinely equal replies.
        const value = search(entry, depth, best - 1, Infinity);
        evaluated.push({ move: entry.move, value });
        best = Math.max(best, value);
        if (best === mate) return entry.move.san;
      }
    } catch (error) {
      if (error !== timedOut) throw error;
      break;
    }
    moves.splice(0, moves.length, ...evaluated.sort((a, b) => b.value - a.value));
  }
  const ties = moves.filter((m) => m.value === moves[0].value);
  return ties[randomInt(ties.length)].move.san;
}
