import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { test } from "node:test";
import { FocusHistory } from "../dist/debugger/current.js";
import { isCurrent } from "../dist/messaging/protocol.js";

const start = 1_800_000_000_000;

test("a speech interval is valid only on a pinned lookup, not a new tab", () => {
  const packet = {
    type: "current",
    version: 1,
    request_id: randomUUID(),
    selection_id: randomUUID(),
    deadline_ms: start + 4000,
    origin_digests: ["0".repeat(64)],
    unchanged_since_ms: start - 2200,
  };
  assert.ok(isCurrent(packet, start));
  for (const invalid of [
    { open_url: "https://example.test/" },
    { selection_id: undefined },
    { tab_id: 42 },
    ...[
      false,
      null,
      "1",
      -1,
      0,
      1.25,
      Infinity,
      2 ** 53,
      packet.deadline_ms,
    ].map((unchanged_since_ms) => ({ unchanged_since_ms })),
  ])
    assert.ok(!isCurrent({ ...packet, ...invalid }, start));
});

function signal() {
  const callbacks = new Set();
  return {
    addListener: (f) => callbacks.add(f),
    removeListener: (f) => callbacks.delete(f),
    emit: (...args) => callbacks.forEach((f) => f(...args)),
    count: () => callbacks.size,
  };
}

const settle = () => new Promise((resolve) => setImmediate(resolve));

function setup(t) {
  let wall = start,
    elapsed = 0,
    queries = 0;
  const focus = signal(),
    update = signal(),
    activate = signal(),
    replace = signal();
  const history = new FocusHistory(
    () => wall,
    () => elapsed,
  );
  globalThis.chrome = {
    windows: {
      onFocusChanged: focus,
      getLastFocused: async (options) => {
        assert.deepEqual(options, { populate: false });
        queries++;
        return { focused: true, id: 17 };
      },
    },
    tabs: { onUpdated: update, onActivated: activate, onReplaced: replace },
  };
  t.after(() => {
    history.setEnabled(false);
    for (const event of [focus, update, activate, replace])
      assert.equal(event.count(), 0);
    delete globalThis.chrome;
  });
  return {
    history,
    focus,
    update,
    activate,
    replace,
    advance: (ms = 100, extra = 0) => {
      elapsed += ms;
      wall += ms + extra;
      return wall;
    },
    queries: () => queries,
  };
}

test("restart, grant withdrawal, window ambiguity and same-ms switches fail closed", async (t) => {
  const { history, advance, focus, activate, queries } = setup(t);
  assert.equal(queries(), 0);
  history.setEnabled(true);
  assert.equal(history.witness(start - 1), undefined);
  await settle();
  assert.equal(history.witness(start), undefined);
  const since = advance();
  const old = history.witness(since);
  assert.ok(old.valid());
  activate.emit({ windowId: 17 });
  assert.equal(old.valid(), false);
  assert.equal(history.witness(since), undefined);
  focus.emit(-1);
  assert.equal(history.witness(advance()), undefined);
  focus.emit(17);
  const second = advance();
  const active = history.witness(second);
  assert.ok(active.valid());
  history.setEnabled(false);
  history.setEnabled(true);
  await settle();
  assert.equal(active.valid(), false);
  assert.equal(history.witness(second), undefined);
  assert.ok(history.witness(advance()).valid());
  assert.equal(queries(), 2);
});

test("navigation of only the front tab invalidates the original witness", async (t) => {
  const { history, advance, update, activate, focus, queries } = setup(t);
  history.setEnabled(true);
  await settle();
  const since = advance();
  const proof = history.witness(since);
  const front = { windowId: 17, active: true };
  advance();
  update.emit(2, { status: "loading" }, { ...front, active: false });
  update.emit(3, { status: "loading" }, { ...front, windowId: 18 });
  activate.emit({ windowId: 18 });
  update.emit(1, { audible: true }, front);
  assert.ok(proof.valid());
  update.emit(1, { status: "loading" }, front);
  assert.equal(proof.valid(), false);
  const second = advance();
  focus.emit(18);
  focus.emit(17);
  assert.equal(history.witness(second), undefined);
  assert.equal(queries(), 1);
});

test("an unresolved replacement cannot authenticate a gesture or corrupt a new grant", async (t) => {
  const { history, advance, replace } = setup(t);
  history.setEnabled(true);
  await settle();
  const since = advance();
  let resolveTab;
  chrome.tabs.get = () =>
    new Promise((resolve) => {
      resolveTab = resolve;
    });
  replace.emit(42);
  assert.equal(history.witness(since), undefined);
  history.setEnabled(false);
  history.setEnabled(true);
  await settle();
  const next = advance();
  resolveTab({ active: true, windowId: 17 });
  await settle();
  assert.ok(history.witness(next).valid());
  chrome.tabs.get = async () => ({ active: true, windowId: 17 });
  replace.emit(43);
  await settle();
  assert.equal(history.witness(next), undefined);
});

test("clock skew, expired utterances and future starts cannot yield evidence", async (t) => {
  const { history, advance } = setup(t);
  history.setEnabled(true);
  await settle();
  const since = advance();
  const before = history.witness(since);
  assert.equal(history.witness(since + 10), undefined);
  advance(10, 1000);
  assert.equal(before.valid(), false);
  assert.equal(history.witness(since), undefined);
  const current = advance();
  const proof = history.witness(current);
  advance(90_001);
  assert.equal(proof.valid(), false);
  const last = history.witness(advance());
  advance(25, -3000);
  assert.equal(last.valid(), false);
});

test("a focus event after a wall-clock correction cannot mask an earlier switch", async (t) => {
  const { history, advance, activate } = setup(t);
  history.setEnabled(true);
  await settle();
  const since = advance();
  advance(100, -800);
  activate.emit({ windowId: 17 });
  advance(1000);
  assert.equal(history.witness(since), undefined);
  assert.ok(history.witness(advance()).valid());
});
