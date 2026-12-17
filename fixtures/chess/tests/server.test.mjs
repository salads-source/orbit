import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import {
  chmodSync,
  existsSync,
  lstatSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  rmSync,
  symlinkSync,
} from "node:fs";
import { request } from "node:http";
import { join } from "node:path";
import { test } from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import { Chess } from "chess.js";
import { Game, startLabel } from "../game.mjs";
import { serve } from "../server.mjs";

function directory(t) {
  const root = "/private/tmp/orbit-chess-" + randomUUID();
  mkdirSync(root, { mode: 0o700 });
  t.after(() => rmSync(root, { recursive: true, force: true }));
  return root;
}

async function local(t, game) {
  const root = directory(t);
  const { url, stop } = await serve(root, game);
  t.after(stop);
  const origin = new URL(url).origin;
  const read = (name) => readFileSync(join(root, name), "utf8");
  const state = () => JSON.parse(read("state.json"));
  const post = async (input, headers = {}, endpoint = "move") =>
    fetch(url + endpoint, {
      method: "POST",
      headers: { "Content-Type": "application/json", Origin: origin, ...headers },
      body: typeof input === "string" ? input : JSON.stringify(input),
    });
  return { url, root, read, post, state, origin };
}

const start = { turn: 0, san: startLabel };

test("only an owner-only, fresh, nonsymlink game directory is accepted", async (t) => {
  const root = directory(t);
  chmodSync(root, 0o750);
  await assert.rejects(serve(root), /owner-only/);
  chmodSync(root, 0o700);
  const link = "/private/tmp/orbit-chess-" + randomUUID();
  symlinkSync(root, link);
  t.after(() => rmSync(link));
  await assert.rejects(serve(link), /Invalid root/);
  const { stop } = await serve(root);
  t.after(stop);
  await assert.rejects(serve(root), /owner-only/);
});

test("only exact bearer routes, own origin, loopback Host and bounded JSON can change a game", async (t) => {
  const { url, origin, root, read, state, post } = await local(t);
  assert.match(url, /^http:\/\/127\.0\.0\.1:\d+\/[a-f0-9]{32}\/$/);
  assert.equal(read("ready"), url);
  assert.deepEqual(readdirSync(root).sort(), ["ready", "state.json"]);
  for (const name of readdirSync(root))
    assert.equal(lstatSync(join(root, name)).mode & 0o777, 0o600);
  const page = await fetch(url);
  assert.equal(page.status, 200);
  assert.match(page.headers.get("content-security-policy"), /frame-ancestors 'none'/);
  assert.equal(page.headers.get("cache-control"), "no-store");
  assert.equal(page.headers.get("access-control-allow-origin"), null);
  assert.equal(page.headers.get("referrer-policy"), "same-origin");
  const fixed = state();
  assert.deepEqual(fixed.choices, [startLabel]);
  assert.equal(fixed.turn, 0);
  assert.deepEqual(await (await fetch(url + "state")).json(), fixed);
  for (const path of [
    origin + "/",
    origin + "/move",
    url + "?extra=1",
    url + "state.json",
    url + "ready",
    url + "game.pgn",
    url + "../server.mjs",
    url + "%2Fetc",
    url + "package.json",
    url + "move",
    url + "state/",
  ]) {
    assert.equal((await fetch(path)).status, 404);
  }
  const mismatch = await new Promise((resolve, reject) =>
    request(url, { headers: { Host: "other.invalid" } }, (res) => {
      res.resume();
      resolve(res.statusCode);
    })
      .on("error", reject)
      .end(),
  );
  assert.equal(mismatch, 404);
  assert.equal(
    (await fetch(url + "state", { headers: { Origin: "https://other.invalid" } })).status,
    404,
  );
  assert.equal((await post(start, { Origin: "https://other.invalid" })).status, 404);
  assert.equal((await post(start, { Origin: "null" })).status, 404);
  assert.equal((await post(start, { "Sec-Fetch-Site": "cross-site" })).status, 403);
  assert.equal(
    (await fetch(url + "move", { method: "POST", body: JSON.stringify(start) })).status,
    403,
  );
  assert.equal((await post(start, { "Content-Type": "text/plain" })).status, 400);
  assert.equal((await post(start, {}, "state")).status, 404);
  for (const malformed of [
    "{",
    " ".repeat(200),
    "null",
    {},
    { ...start, extra: true },
    { turn: "0", san: start.san },
  ])
    assert.equal((await post(malformed)).status, 400);
  assert.equal((await post({ turn: 0, san: "e4" })).status, 409);
  assert.deepEqual(state(), fixed);
});

test("simultaneous duplicate clicks apply once, publish one complete turn and write a terminal PGN", async (t) => {
  const replies = ["e5", "Qh4#"];
  const { state, root, read, post } = await local(t, new Game({ reply: () => replies.shift() }));
  const started = await post(start);
  assert.equal(started.status, 200);
  assert.equal(state().turn, 1);
  assert.deepEqual(await started.json(), state());
  assert.equal((await post(start)).status, 409);
  const duplicate = () => post({ turn: 1, san: "f3" });
  const both = await Promise.all([duplicate(), duplicate()]);
  assert.deepEqual(both.map((r) => r.status).sort(), [200, 409]);
  assert.deepEqual(state().moves, ["f3", "e5"]);
  assert.equal(state().turn, 2);
  assert.deepEqual(await both.find((r) => r.ok).json(), state());
  assert.equal((await post({ turn: 1, san: "g4" })).status, 409);
  assert.equal(existsSync(join(root, "game.pgn")), false);
  const last = await post({ turn: 2, san: "g4" });
  assert.equal(last.status, 200);
  const end = state();
  assert.deepEqual(await last.json(), end);
  assert.deepEqual(end.choices, []);
  assert.equal(end.result, "0-1");
  assert.equal(end.turn, 3);
  const replay = new Chess();
  replay.loadPgn(read("game.pgn"), { strict: true });
  assert.equal(replay.fen(), end.fen);
  assert.equal(replay.isCheckmate(), true);
  assert.deepEqual(replay.history(), end.moves);
  assert.equal((await post(start)).status, 409);
  assert.deepEqual(state(), end);
  assert.deepEqual(readdirSync(root).sort(), ["game.pgn", "ready", "state.json"]);
});

test("inactivity publishes one time forfeit, even without an open page", async (t) => {
  let now = 0;
  const { state, root, post, read } = await local(t, new Game({ now: () => now }));
  assert.equal((await post(start)).status, 200);
  const atStart = read("state.json");
  const file = join(root, "state.json");
  const before = lstatSync(file).mtimeMs;
  now = 599_999;
  await delay(180);
  assert.equal(read("state.json"), atStart);
  assert.equal(lstatSync(file).mtimeMs, before);
  now++;
  for (let i = 0; i < 20 && !state().over; i++) await delay(50);
  assert.equal(state().whiteMs, 0);
  assert.equal(state().result, "0-1");
  assert.equal(state().over, true);
  assert.deepEqual(state().moves, []);
  assert.match(read("game.pgn"), /0-1\s*$/);
  const published = lstatSync(file).mtimeMs;
  await delay(180);
  assert.equal(lstatSync(file).mtimeMs, published);
});
