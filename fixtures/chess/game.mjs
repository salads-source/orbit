import { Chess } from "chess.js";
import { chooseBlack } from "./opponent.mjs";

export const startLabel = "Start 10 minute game";
const initialMs = 600_000;

export class Game {
  #board;
  #now;
  #reply;
  #since;
  #white = initialMs;
  #black = initialMs;
  #started = false;
  #result = "*";
  #reason = "";
  #choices = [startLabel];
  #moves = [];

  constructor({ now = () => performance.now(), reply = chooseBlack, fen } = {}) {
    this.#now = now;
    this.#reply = reply;
    this.#board = new Chess(fen);
    this.#board.setHeader("Event", "Local practice");
    this.#board.setHeader("Site", "Loopback");
    this.#board.setHeader("Date", new Date().toISOString().slice(0, 10).replaceAll("-", "."));
    this.#board.setHeader("White", "White");
    this.#board.setHeader("Black", "Local opponent");
    this.#board.setHeader("TimeControl", "600+0");
  }

  get over() {
    return this.#result !== "*";
  }
  get turn() {
    return this.#started ? this.#board.moveNumber() : 0;
  }
  get state() {
    return {
      turn: this.turn,
      fen: this.#board.fen(),
      choices: [...this.#choices],
      moves: [...this.#moves],
      over: this.over,
      result: this.#result,
      reason: this.#reason,
      whiteMs: Math.ceil(this.#white),
      blackMs: Math.ceil(this.#black),
    };
  }

  pgn() {
    if (!this.over) throw Error("Game in progress");
    return this.#board.pgn({ maxWidth: 80 }) + "\n";
  }

  #end(result, reason, termination = "normal") {
    this.#result = result;
    this.#reason = reason;
    this.#choices = [];
    this.#board.setHeader("Result", result);
    this.#board.setHeader("Termination", termination);
  }

  #flag(color) {
    const winner = color === "w" ? "b" : "w";
    const bareKing = !this.#board
      .board()
      .flat()
      .some((p) => p?.color === winner && p.type !== "k");
    const reason = (color === "w" ? "White" : "Black") + " ran out of time";
    this.#end(
      bareKing ? "1/2-1/2" : color === "w" ? "0-1" : "1-0",
      bareKing ? reason + " against a lone king" : reason,
      "time forfeit",
    );
  }

  #play(san) {
    const move = this.#board.move(san, { strict: true });
    this.#moves.push(move.san);
    if (this.#board.isCheckmate()) this.#end(move.color === "w" ? "1-0" : "0-1", "Checkmate");
    else if (this.#board.isStalemate()) this.#end("1/2-1/2", "Stalemate");
    else if (this.#board.isInsufficientMaterial()) this.#end("1/2-1/2", "Insufficient material");
    else if (this.#board.isThreefoldRepetition()) this.#end("1/2-1/2", "Threefold repetition");
    else if (this.#board.isDrawByFiftyMoves()) this.#end("1/2-1/2", "Fifty-move rule");
  }

  // Between requests only White's clock runs. Audit snapshots are fixed at
  // turn boundaries, even when a client reloads the board.
  expire(at = this.#now()) {
    if (!this.#started || this.over || at - this.#since < this.#white) return false;
    this.#white = 0;
    this.#flag("w");
    return true;
  }

  submit(turn, san) {
    const at = this.#now();
    if (this.expire(at)) return "expired";
    if (turn !== this.turn || !this.#choices.includes(san)) return "rejected";
    if (!this.#started) {
      this.#started = true;
    } else {
      this.#white -= at - this.#since;
      this.#play(san);
      if (this.over) return "accepted";
      const blackStart = this.#now();
      const answer = this.#reply(this.#board.fen(), Math.min(130, this.#black));
      this.#black = Math.max(0, this.#black - (this.#now() - blackStart));
      if (this.#black === 0) this.#flag("b");
      else this.#play(answer);
    }
    if (!this.over) {
      this.#choices = this.#board.moves().sort();
      this.#since = this.#now();
    }
    return "accepted";
  }
}
