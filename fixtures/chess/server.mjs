import { randomBytes } from "node:crypto";
import {
  existsSync,
  lstatSync,
  readFileSync,
  realpathSync,
  renameSync,
  writeFileSync,
} from "node:fs";
import { createServer } from "node:http";
import { join } from "node:path";
import { Game } from "./game.mjs";

const files = new Map(
  [
    ["", ["page.html", "text/html"]],
    ["page.css", ["page.css", "text/css"]],
    ["page.mjs", ["page.mjs", "text/javascript"]],
  ].map(([name, [file, type]]) => [name, [readFileSync(new URL(file, import.meta.url)), type]]),
);

function prepare(root) {
  const privatePath =
    /^\/(?:private\/)?tmp\/orbit-chess-[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;
  if (typeof root !== "string" || !privatePath.test(root))
    throw Error("Expected private chess directory");
  const canonical = realpathSync(root);
  if (!privatePath.test(canonical) || lstatSync(root).isSymbolicLink()) throw Error("Invalid root");
  const { dev, ino } = lstatSync(canonical);
  function trusted() {
    const dir = lstatSync(canonical);
    return (
      dir.dev === dev &&
      dir.ino === ino &&
      dir.isDirectory() &&
      dir.uid === process.getuid() &&
      (dir.mode & 0o777) === 0o700
    );
  }
  if (
    !trusted() ||
    ["state.json", "ready", "game.pgn", "finish"].some((name) => existsSync(join(canonical, name)))
  )
    throw Error("Expected an unused owner-only directory");
  const atomic = (name, text) => {
    if (!trusted()) throw Error("Directory changed");
    const temp = join(canonical, ".new-" + randomBytes(12).toString("hex"));
    writeFileSync(temp, text, { mode: 0o600, flag: "wx" });
    renameSync(temp, join(canonical, name));
  };
  return { atomic, done: () => !trusted() || existsSync(join(canonical, "finish")) };
}

async function body(req) {
  const type = req.headers["content-type"]?.toLowerCase();
  const length = Number(req.headers["content-length"]);
  if (type !== "application/json" || !Number.isInteger(length) || length < 2 || length > 160)
    return;
  let text = "";
  req.setEncoding("utf8");
  for await (const chunk of req) {
    text += chunk;
    if (text.length > 160) return;
  }
  try {
    const input = JSON.parse(text);
    if (
      input &&
      Number.isSafeInteger(input.turn) &&
      typeof input.san === "string" &&
      Object.keys(input).length === 2
    )
      return input;
  } catch {
    // Invalid input is never echoed, persisted or applied.
  }
}

export async function serve(root, game = new Game()) {
  const { atomic, done } = prepare(root);
  const prefix = "/" + randomBytes(16).toString("hex") + "/";
  const end = performance.now() + 23 * 60_000;
  let origin;
  let timer;
  let stopped = false;
  function snapshot() {
    if (game.over) atomic("game.pgn", game.pgn());
    atomic("state.json", JSON.stringify(game.state));
  }
  function active() {
    return !stopped && performance.now() < end && !done();
  }
  function stop() {
    if (stopped) return;
    stopped = true;
    clearInterval(timer);
    server.close();
    server.closeAllConnections();
  }
  function fail() {
    stop();
    process.exitCode = 1;
    console.error("Local chess fixture stopped");
  }
  async function respond(req, res) {
    function send(code, content = "", type = "text/plain") {
      res.writeHead(code, {
        "Content-Type": type + "; charset=utf-8",
        "Cache-Control": "no-store",
        "Content-Security-Policy":
          "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
        "X-Frame-Options": "DENY",
        "Cross-Origin-Resource-Policy": "same-origin",
        "X-Content-Type-Options": "nosniff",
        "Referrer-Policy": "same-origin",
      });
      res.end(content);
    }
    const sameOrigin = req.headers.origin === origin;
    if (
      !active() ||
      req.headers.host !== origin.slice(7) ||
      !req.url.startsWith(prefix) ||
      (req.headers.origin !== undefined && !sameOrigin)
    )
      return send(404);
    const file = req.url.slice(prefix.length);
    const site = req.headers["sec-fetch-site"];
    if (file && site && site !== "same-origin") return send(403);
    if (req.method === "GET" && files.has(file)) {
      const [content, type] = files.get(file);
      return send(200, content, type);
    }
    if (file === "state" && req.method === "GET") {
      if (game.expire()) snapshot();
    } else if (file === "move" && req.method === "POST") {
      if (!sameOrigin) return send(403);
      const input = await body(req);
      if (!input || !active()) return send(400);
      const status = game.submit(input.turn, input.san);
      if (status !== "rejected") snapshot();
      if (status !== "accepted") return send(409);
    } else return send(404);
    return send(200, JSON.stringify(game.state), "application/json");
  }

  const server = createServer(
    { requestTimeout: 5000, headersTimeout: 5000, maxHeaderSize: 8192 },
    (req, res) => {
      respond(req, res).catch(() => {
        if (!req.aborted) fail();
        res.destroy();
      });
    },
  );
  server.maxConnections = 16;
  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolve);
  });
  try {
    origin = "http://127.0.0.1:" + server.address().port;
    const url = origin + prefix;
    snapshot();
    atomic("ready", url);
    timer = setInterval(() => {
      try {
        if (!active()) stop();
        else if (game.expire()) snapshot();
      } catch {
        fail();
      }
    }, 100);
    return { url, stop };
  } catch (error) {
    stop();
    throw error;
  }
}

if (import.meta.main) {
  try {
    const { stop } = await serve(process.argv[2]);
    process.once("SIGINT", stop);
    process.once("SIGTERM", stop);
  } catch {
    console.error("Could not start a private local chess game");
    process.exitCode = 1;
  }
}
