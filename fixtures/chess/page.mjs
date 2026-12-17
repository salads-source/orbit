const get = (id) => document.getElementById(id);
let current;
let busy = false;
let timer;
const svgNS = "http://www.w3.org/2000/svg";

function board(fen) {
  const squares = document.createDocumentFragment();
  for (const [y, rank] of fen.split(" ")[0].split("/").entries()) {
    const row = rank.replace(/[1-8]/g, (n) => ".".repeat(Number(n)));
    for (const [x, piece] of [...row].entries()) {
      const square = document.createElement("div");
      square.className = (x + y) % 2 ? "dark" : "light";
      if (!x) square.dataset.rank = String(8 - y);
      if (y === 7) square.dataset.file = "abcdefgh"[x];
      if (piece !== ".") {
        const icon = document.createElementNS(svgNS, "svg");
        icon.setAttribute("viewBox", "0 0 64 64");
        icon.setAttribute("class", piece === piece.toUpperCase() ? "white" : "black");
        const shape = document.createElementNS(svgNS, "use");
        shape.setAttribute("href", "#" + piece.toLowerCase());
        icon.append(shape);
        square.append(icon);
      }
      squares.append(square);
    }
  }
  return squares;
}

function clock(ms) {
  const sec = Math.ceil(ms / 1000);
  return [Math.floor(sec / 60), sec % 60].map((n) => String(n).padStart(2, "0")).join(":");
}

function render(next) {
  if (current && (current.over || (next.turn <= current.turn && !next.over))) return;
  const { turn, fen, choices, moves, over, result, reason } = next;
  const previous = moves.slice(-2);
  const last = previous.length ? "Last moves · " + previous.join("   ") : "No moves played";
  const squares = board(fen);
  const buttons = document.createDocumentFragment();
  for (const [index, san] of choices.entries()) {
    const button = document.createElement("button");
    button.id = "move-" + turn + "-" + index;
    button.type = "button";
    button.textContent = san;
    button.setAttribute("aria-controls", "status");
    button.addEventListener("click", () => submit(turn, san));
    buttons.append(button);
  }
  let title, status, detail;
  if (over) {
    title = "Game over";
    const outcome = result === "1-0" ? "White wins" : result === "0-1" ? "Black wins" : "Draw";
    status = outcome + " · " + reason + " · " + result;
    detail = "Move " + turn + " · " + last;
    document.title = "Game over · Daybreak";
    get("time-label").textContent = "Final clocks";
    clearInterval(timer);
  } else if (!turn) {
    title = "Play White";
    status = "Ten minutes each. No increment.";
    detail = "Choose a legal move in standard notation. The local computer plays Black.";
  } else {
    title = "White to move";
    status = "Move " + turn + " · " + last;
    detail = choices.length + (choices.length === 1 ? " legal move" : " legal moves");
  }
  get("white").textContent = "White " + clock(next.whiteMs);
  get("black").textContent = "Black " + clock(next.blackMs);
  get("title").textContent = title;
  get("status").textContent = status;
  get("detail").textContent = detail;
  get("board").replaceChildren(squares);
  get("fen").textContent = "FEN " + fen;
  get("controls").className = !turn
    ? "start"
    : choices.length > 56
      ? "compact"
      : choices.length > 36
        ? "dense"
        : "moves";
  get("controls").replaceChildren(buttons);
  get("error").hidden = true;
  current = next;
}

async function refresh() {
  const response = await fetch("state");
  if (!response.ok) throw Error();
  render(await response.json());
}

function offline() {
  clearInterval(timer);
  get("error").textContent = "Connection lost. Reload to check the current position.";
  get("error").hidden = false;
  get("controls").replaceChildren();
}

async function submit(turn, san) {
  if (busy || current.turn !== turn || current.over) return;
  busy = true;
  try {
    const response = await fetch("move", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ turn, san }),
    });
    if (response.status === 409) await refresh();
    else if (response.ok) render(await response.json());
    else throw Error();
  } catch {
    offline();
  } finally {
    busy = false;
  }
}

try {
  await refresh();
  if (!current.over) {
    // An idle board can only change at a turn boundary or time forfeit.
    timer = setInterval(() => {
      if (!busy) refresh().catch(offline);
    }, 2000);
  }
} catch {
  offline();
}
