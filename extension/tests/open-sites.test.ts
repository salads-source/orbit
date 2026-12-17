import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { test } from "node:test";
import { attachSelection, NewTab } from "../dist/debugger/current.js";
import { Session } from "../dist/debugger/session.js";
import {
  isCancelCurrent,
  isCommand,
  isCurrent,
  isPopup,
  openingOrigin,
  openingSites,
} from "../dist/messaging/protocol.js";

const site = "https://allowed.test";
const url = site + "/work";
const digest = createHash("sha256").update(site).digest("hex");
const www = "https://www.allowed.test";
const alias = createHash("sha256").update(www).digest("hex");
const now = 1_720_000_000_000;
const current = {
  version: 1,
  type: "current",
  request_id: randomUUID(),
  deadline_ms: now + 5500,
  origin_digests: [],
};
const opening = {
  ...current,
  deadline_ms: now + 10000,
  open_url: url,
  origin_digests: [digest],
};

test("a selection UUID applies only to the initial observation", () => {
  const selection_id = randomUUID();
  assert.ok(isCurrent({ ...opening, selection_id }, now));
  const read = {
    version: 1,
    type: "command",
    op: "observe",
    request_id: randomUUID(),
    task_id: "a",
    binding_id: randomUUID(),
    capture_image: false,
    deadline_ms: now + 500,
    selection_id,
  };
  assert.ok(isCommand(read, now));
  for (const invalid of [null, 1, "", "forged"]) {
    assert.ok(!isCurrent({ ...opening, selection_id: invalid }, now));
    assert.ok(!isCommand({ ...read, selection_id: invalid }, now));
  }
  for (const op of ["release", "revoke", "forget", "execute"])
    assert.ok(!isCommand({ ...read, op }, now));
});

test("a delayed task cannot revive an expired first-observation grant", async (t) => {
  let clock = now;
  t.mock.method(Date, "now", () => clock);
  const session = new Session(
    { tabId: 24, windowId: 42, origin: site },
    randomUUID(),
    true,
    "openSites",
  );
  const selection_id = randomUUID();
  await session.pinSelection(selection_id, () => {}, now + 5000);
  session.published = true;
  clock += 120000;
  const command = {
    op: "observe",
    binding_id: session.id,
    task_id: "initial",
    selection_id,
    capture_image: false,
    deadline_ms: clock + 1000,
  };
  assert.deepEqual(await session.run(command), { code: "lost" });
  assert.equal(session.inUse, false);
  clock = now;
  assert.deepEqual(await session.run(command), { code: "lost" });
  assert.equal(session.inUse, false);
});

test("a worker restart cannot revive a grant whose removal still needs confirmation", async (t) => {
  let blocked = true;
  const durable = { openSites: true };
  const session = { block_openSites: true };
  const area = (data) => ({
    get: async () => ({ ...data }),
    set: async (values) => {
      if (blocked && data === durable) throw Error("Storage blocked");
      Object.assign(data, values);
    },
    remove: async (key) => {
      if (blocked && data === durable) throw Error("Storage blocked");
      delete data[key];
    },
  });
  let rpc;
  let connections = 0;
  const event = { addListener() {} };
  globalThis.chrome = {
    runtime: {
      id: "local",
      onMessage: {
        addListener: (listener) => {
          rpc = listener;
        },
      },
      onStartup: event,
      getURL: (path) => path,
      connectNative: () => {
        connections++;
        throw Error("Unexpected reconnect");
      },
    },
    storage: { local: area(durable), session: area(session) },
    debugger: { onDetach: event, onEvent: event },
    tabs: {
      onRemoved: event,
      onUpdated: event,
      onReplaced: event,
      onDetached: event,
    },
  };
  t.after(() => {
    delete globalThis.chrome;
  });
  await import("../dist/background/service.js");
  const send = (packet) =>
    new Promise((resolve) =>
      rpc(packet, { id: "local", url: "popup.html" }, resolve),
    );
  const initial = await send({ type: "status" });
  assert.equal(initial.openSites, false);
  assert.deepEqual(initial.unconfirmed, ["openSites"]);
  assert.equal(connections, 0);
  blocked = false;
  const retry = await send({ type: "openSites", enabled: false });
  assert.equal(retry.openSites, false);
  assert.deepEqual(retry.unconfirmed, []);
  assert.equal(durable.openSites, false);
  assert.equal(session.block_openSites, undefined);
  assert.equal(connections, 0);
});

test("the stop packet contains only the original selector ID", () => {
  const stop = {
    version: 1,
    type: "cancel_current",
    request_id: opening.request_id,
  };
  assert.ok(isCancelCurrent(stop));
  for (const patch of [
    { version: 2 },
    { type: "current" },
    { open_url: url },
    { request_id: "unknown" },
    { enabled: true },
    { binding_id: randomUUID() },
  ])
    assert.ok(!isCancelCurrent({ ...stop, ...patch }));
});

test("the popup grants two independent permissions but cannot supply a destination", () => {
  for (const type of ["openSites", "current"]) {
    assert.ok(isPopup({ type, enabled: true }));
    assert.ok(isPopup({ type, enabled: false }));
    assert.ok(!isPopup({ type, enabled: "true" }));
    assert.ok(!isPopup({ type, enabled: true, open_url: url }));
  }
  assert.ok(isCurrent(current, now));
  assert.ok(isCurrent(opening, now));
  for (const patch of [
    { version: 2 },
    { request_id: "" },
    { active: true },
    { windowId: 10 },
    { deadline_ms: now },
    { deadline_ms: now + 10001 },
    { origin_digests: [] },
    { origin_digests: [digest.toUpperCase()] },
    { origin_digests: [digest, digest] },
  ])
    assert.ok(!isCurrent({ ...opening, ...patch }, now));
});

test("openings require canonical destinations and a narrowly scoped local fixture exception", () => {
  for (const valid of [
    site,
    url,
    site + "/",
    site + "/files/a%20b%2F",
    "https://[::1]/",
    "https://allowed.test:8443/",
    "http://127.0.0.1:8080/fixture",
  ])
    assert.equal(openingOrigin(valid), new URL(valid).origin);
  for (const open_url of [
    "",
    null,
    false,
    "https://@allowed.test/",
    "https://user@allowed.test/",
    "https://a:b@allowed.test/",
    "https://allowed.test:443/",
    "https://allowed.test:0/",
    "https://ALLOWED.test/",
    "https://%61llowed.test/",
    "https://allowed.test./",
    "https://127.1/",
    "https://allowed..test/",
    "https://chromewebstore.google.com/",
    "http://127.0.0.1/",
    "http://127.0.0.1:80/",
    "http://localhost:8080/",
    "http://allowed.test/",
    "file:///tmp/synthetic",
    "chrome://settings",
    "javascript:void(0)",
    url + "?",
    url + "#",
    url + "%ff",
    url + "/%2e%2E/path",
    url + "/../path",
    url + "/\\path",
    url + "/\n",
    url + "/%0A",
    url + "/%5c",
    url + "/%7F",
    url + "/%1",
    url + "/ space",
    url + "/ü",
    url + "a".repeat(2048),
  ]) {
    assert.equal(openingOrigin(open_url), null);
    assert.ok(!isCurrent({ ...opening, open_url }, now));
  }
});

test("a missing or wrong scope fails before accessing any Chrome API", async () => {
  for (const scope of [[], [digest, digest], ["a".repeat(64)]]) {
    const guard = new NewTab(url, scope, () => true);
    await assert.rejects(guard.locate(), { code: "restricted" });
  }
  const expired = new NewTab(url, [digest], () => false);
  await assert.rejects(expired.locate(), { code: "changed" });
});

test("only a two-label HTTPS root can request its explicit www alternate", () => {
  for (const open_url of [site, site + "/", "https://a1-b.example"]) {
    assert.ok(
      isCurrent({ ...opening, open_url, origin_digests: [alias, digest] }, now),
    );
    assert.equal(openingSites(open_url, 2).length, 2);
  }
  assert.deepEqual(openingSites(site, 1), [site]);
  assert.deepEqual(openingSites(site, 2), [site, www]);
  for (const open_url of [
    url,
    www,
    "https://www.test",
    "https://one",
    "https://one.t",
    "https://alpha.beta.test",
    "https://alpha.t2",
    "https://one.test:8443",
    "https://one.test:443/",
    "https://one.test//",
    "https://user@one.test/",
    "https://ONE.test",
    "https://127.0.0.1/",
    "http://127.0.0.1:8080/",
  ]) {
    assert.deepEqual(openingSites(open_url, 2), []);
    assert.ok(
      !isCurrent(
        { ...opening, open_url, origin_digests: [digest, alias] },
        now,
      ),
    );
  }
});

test("both independent origin hashes must match before opening any tab", async () => {
  for (const scope of [
    [alias],
    [digest, digest],
    [alias, alias],
    [digest, "f".repeat(64)],
    ["f".repeat(64), alias],
    [digest, alias, digest],
  ]) {
    const guard = new NewTab(site, scope, () => true);
    await assert.rejects(guard.locate(), { code: "restricted" });
  }
});

function listeners() {
  const all = new Set();
  return {
    addListener: (listener) => all.add(listener),
    removeListener: (listener) => all.delete(listener),
    emit: (...args) => all.forEach((listener) => listener(...args)),
    count: () => all.size,
  };
}

function browser(t, destination = url, grants = [digest]) {
  const window = { id: 42, type: "normal", incognito: false, focused: false };
  const tab = {
    id: 24,
    windowId: 42,
    active: false,
    status: "complete",
    incognito: false,
    discarded: false,
  };
  const state = { valid: true, frame: { url }, created: 0, detached: 0 };
  const tabs = {
    onActivated: listeners(),
    onUpdated: listeners(),
    onDetached: listeners(),
    onRemoved: listeners(),
    create: async (args) => {
      state.created++;
      assert.deepEqual(args, { active: false, windowId: 42, url: destination });
      state.duringCreate?.();
      return { ...tab, status: "loading" };
    },
    get: async (id) => {
      assert.equal(id, 24);
      return tab;
    },
  };
  globalThis.chrome = {
    windows: {
      getLastFocused: async (settings) => {
        assert.deepEqual(settings, {
          windowTypes: ["normal"],
          populate: false,
        });
        return window;
      },
    },
    tabs,
    debugger: {
      attach: async (target) => assert.deepEqual(target, { tabId: 24 }),
      detach: async () => state.detached++,
      sendCommand: async (target, method) => {
        assert.deepEqual(target, { tabId: 24 });
        assert.equal(method, "Page.getFrameTree");
        return { frameTree: { frame: state.frame } };
      },
    },
  };
  const guard = new NewTab(destination, grants, () => state.valid);
  t.after(() => {
    guard.dispose();
    delete globalThis.chrome;
    for (const event of [
      tabs.onActivated,
      tabs.onUpdated,
      tabs.onDetached,
      tabs.onRemoved,
    ])
      assert.equal(event.count(), 0);
  });
  return { tab, tabs, window, state, guard };
}

test("unfocused Chrome can create once without discovering the selected page", async (t) => {
  const { tabs, guard, state } = browser(t);
  state.duringCreate = () => tabs.onActivated.emit({ tabId: 25 });
  const position = await guard.locate();
  assert.deepEqual(position, { tabId: 24, windowId: 42 });
  assert.deepEqual(await attachSelection(guard, 24, 42, [digest]), {
    ...position,
    origin: site,
  });
  await assert.rejects(guard.locate(), { code: "changed" });
  assert.equal(state.created, 1);
  assert.equal(state.detached, 0);
});

test("an incognito window cannot receive a tab", async (t) => {
  const { guard, window, state } = browser(t);
  window.incognito = true;
  await assert.rejects(guard.locate(), { code: "unavailable" });
  assert.equal(state.created, 0);
});

test("an activation before create returns invalidates the new target", async (t) => {
  const { tabs, guard, state } = browser(t);
  state.duringCreate = () => tabs.onActivated.emit({ tabId: 24 });
  await assert.rejects(guard.locate(), { code: "changed" });
  assert.equal(state.created, 1);
});

test("deadline expiry while loading prevents publication or retry", async (t) => {
  const { guard, tab, state } = browser(t);
  tab.status = "loading";
  state.duringCreate = () => setTimeout(() => (state.valid = false), 5);
  await assert.rejects(guard.locate(), { code: "changed" });
  await assert.rejects(guard.locate(), { code: "changed" });
  assert.equal(state.created, 1);
});

test("a redirect outside the requested origin detaches without closing", async (t) => {
  const { guard, state } = browser(t);
  await guard.locate();
  state.frame.url = "https://unauthorized.test/";
  await assert.rejects(attachSelection(guard, 24, 42, [digest]), {
    code: "restricted",
  });
  assert.equal(state.created, 1);
  assert.equal(state.detached, 1);
});

for (const [landing, grants, rejected] of [
  [site, [digest, alias], www],
  [www, [alias, digest], site],
]) {
  test("an authorized first landing pins only " + landing, async (t) => {
    const { guard, state } = browser(t, site, grants);
    await guard.locate();
    state.frame.url = landing + "/";
    const selected = await attachSelection(guard, 24, 42, grants);
    assert.deepEqual(selected, { tabId: 24, windowId: 42, origin: landing });
    const session = new Session(selected, randomUUID(), true, "openSites");
    assert.equal(session.binding.origin, landing);
    assert.equal(
      session.event("Page.frameNavigated", {
        frame: { id: "root", loaderId: "initial", url: landing + "/work" },
      }),
      true,
    );
    assert.equal(
      session.event("Page.frameNavigated", {
        frame: { id: "root", loaderId: "later", url: rejected + "/" },
      }),
      false,
    );
  });
}

test("the alternate can only land at the exact authorized HTTPS root", async (t) => {
  const grants = [digest, alias];
  const { guard, state } = browser(t, site + "/", grants);
  await guard.locate();
  for (const frame of [
    { url: www + "/secret" },
    { url: www + "/?query" },
    { url: www + "/#fragment" },
    { url: www + "/", urlFragment: "#fragment" },
    { url: www + ":8443/" },
    { url: "https://other.allowed.test/" },
    { url: "https://example@www.allowed.test/" },
    { url: "http://www.allowed.test/" },
  ]) {
    state.frame = frame;
    await assert.rejects(attachSelection(guard, 24, 42, grants), {
      code: "restricted",
    });
  }
  assert.equal(state.created, 1);
  assert.equal(state.detached, 8);
});
