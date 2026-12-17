import assert from "node:assert/strict";
import { test } from "node:test";
import { readFile } from "node:fs/promises";
import { createHash, randomUUID } from "node:crypto";
import { isCommand, isPopup, origin } from "../dist/messaging/protocol.js";
import { imageScale, Session } from "../dist/debugger/session.js";
import { PAGE_FUNCTION } from "../dist/debugger/functions.js";

const site = { tabId: 17, windowId: 4, origin: "https://allowed.test" };
const now = 1_720_000_000_000;
const command = {
  type: "command",
  version: 1,
  op: "observe",
  task_id: "alpha",
  request_id: randomUUID(),
  binding_id: randomUUID(),
  capture_image: false,
  deadline_ms: now + 1000,
};
const action = {
  action: "type",
  target: { type: "element", id: "e_001" },
  value: "Kyoto",
  observation_id: "obs_1",
  expected_result: "Search field contains Kyoto",
};
const execute = {
  ...command,
  op: "execute",
  action,
  generation: 1,
  fingerprint: "doc",
};

test("protocol rejects expired, misdirected and untyped messages", () => {
  assert.equal(isCommand(command, now), true);
  assert.equal(isCommand(execute, now), true);
  for (const patch of [
    { version: 2 },
    { op: "Runtime.evaluate" },
    { request_id: 1 },
    { task_id: "" },
    { binding_id: "chrome:active" },
    { activeTab: true },
    { deadline_ms: now - 1 },
    { deadline_ms: now + 9000 },
    { generation: 0 },
    { fingerprint: "" },
    { capture_image: true },
  ]) {
    assert.equal(isCommand({ ...execute, ...patch }, now), false);
  }
  assert.equal(isCommand({ ...command, action }, now), false);
  assert.equal(isCommand("string", now), false);
});
test("only allowlisted complete structured actions", () => {
  for (const patch of [
    { action: "shell" },
    { expression: "1" },
    { value: undefined },
    { target: null },
    { target: { type: "point", x: 3, y: 4 } },
    { target: { type: "element", id: "", css: "*" } },
    { action: "scroll", value: "left" },
    { action: "click", target: undefined },
  ]) {
    assert.equal(
      isCommand({ ...execute, action: { ...action, ...patch } }, now),
      false,
    );
  }
});
test("popup assignment has an exact HTTP origin and numeric identifiers", () => {
  assert.ok(isPopup({ type: "assign", site }));
  assert.ok(isPopup({ type: "release", id: command.binding_id }));
  assert.ok(
    !isPopup({
      type: "assign",
      site: { ...site, origin: site.origin + "/private" },
    }),
  );
  assert.ok(!isPopup({ type: "assign", site: { ...site, windowId: 0 } }));
  assert.ok(!isPopup({ type: "assign", site: { ...site, tabId: "17" } }));
  assert.ok(!isPopup({ type: "assign", site, extra: true }));
  assert.ok(!isPopup({ type: "execute", site }));
});
test("origin parser rejects opaque, privileged and misleading URLs", () => {
  assert.equal(origin("https://ALLOWED.test:443/?private=1"), site.origin);
  for (const url of [
    "file:///Downloads/test",
    "chrome://settings",
    "https://chromewebstore.google.com/",
    "javascript:1",
    "data:text/plain,test",
    "https://allowed.test@other.test",
    "https://allowed.test\\other.test",
    "https://allowed.test/a b",
  ])
    assert.equal(origin(url), null);
});
test("session refuses unassigned commands and rejects foreign root navigation", async () => {
  const session = new Session(site, randomUUID());
  assert.deepEqual(await session.run(command), { code: "lost" });
  assert.equal(
    session.event("Page.frameNavigated", {
      frame: { id: "first", loaderId: "doc", url: site.origin + "/" },
    }),
    true,
  );
  const generation = session.binding.generation;
  assert.equal(
    session.event("Page.navigatedWithinDocument", {
      frameId: "first",
      url: site.origin + "/#changed",
    }),
    true,
  );
  assert.ok(session.binding.generation > generation);
  assert.equal(
    session.event("Page.frameNavigated", {
      frame: { id: "first", loaderId: "next", url: "https://other.test/" },
    }),
    false,
  );
  assert.equal(session.event("Page.javascriptDialogOpening"), false);
  assert.equal(session.event("Page.windowOpen"), false);
});
test("screenshot alignment suppresses distorted or over-budget imagery", () => {
  const header = Buffer.alloc(24);
  Buffer.from("89504e470d0a1a0a", "hex").copy(header);
  header.writeUInt32BE(1920, 16);
  header.writeUInt32BE(1080, 20);
  assert.equal(imageScale(header.toString("base64"), 960, 540), 2);
  assert.equal(imageScale(header.toString("base64"), 960, 500), null);
  assert.equal(imageScale("bad", 1, 1), null);
});
test("shipped manifest uses the pinned origin and least privileges", async () => {
  const manifest = JSON.parse(await readFile("dist/manifest.json", "utf8"));
  const digest = createHash("sha256")
    .update(Buffer.from(manifest.key, "base64"))
    .digest("hex");
  const id = Array.from(digest.slice(0, 32), (digit) =>
    String.fromCharCode(97 + Number.parseInt(digit, 16)),
  ).join("");
  assert.equal(id, "gjndhnmmmfogpdkpleoclhfimfakojdj");
  assert.deepEqual(manifest.permissions, [
    "activeTab",
    "debugger",
    "nativeMessaging",
    "storage",
  ]);
  assert.equal(manifest.host_permissions, undefined);
  assert.equal(manifest.content_scripts, undefined);
  assert.equal(manifest.externally_connectable, undefined);
  assert.equal(
    PAGE_FUNCTION,
    await readFile("../engine/src/orbit/browser/page.js", "utf8"),
  );
});

test("recording requires an expiring grant without custom strings", async () => {
  const { step } = await import("../dist/messaging/protocol.js");
  const learning = {
    expires_ms: now + 30000,
    masks: [{ x: 0, y: 0, width: 40, height: 80 }],
    hidden_ids: [],
  };
  assert.equal(isCommand({ ...command, op: "learn", learning }, now), true);
  assert.equal(
    isCommand(
      { ...command, op: "learn", learning: { ...learning, expires_ms: now } },
      now,
    ),
    false,
  );
  assert.equal(
    isCommand(
      {
        ...command,
        op: "learn",
        learning: { ...learning, patterns: ["secret"] },
      },
      now,
    ),
    false,
  );
  const accepted = {
    action: "type",
    id: "e_" + "c".repeat(32),
    role: "textbox",
    bounds: { x: 0, y: 0, width: 0.2, height: 0.1 },
  };
  assert.deepEqual(step(accepted), accepted);
  assert.equal(step({ ...accepted, value: "do not store" }), null);
  assert.equal(step({ ...accepted, role: "password" }), null);
  assert.equal(step({ ...accepted, id: "email@example.invalid" }), null);
  assert.equal(
    step({ ...accepted, bounds: { ...accepted.bounds, x: 0.9 } }),
    null,
  );
});

test("disconnect interrupts handshakes and ignores late events from the prior port", async () => {
  const { Connection } = await import("../dist/messaging/native.js");
  const ports = [];
  let lost = 0;
  globalThis.chrome = {
    runtime: {
      getManifest: () => ({ version: "0.1.2" }),
      connectNative: () => {
        const port = {
          onMessage: {
            addListener: (listener) => {
              port.answer = listener;
            },
          },
          onDisconnect: {
            addListener: (listener) => {
              port.end = listener;
            },
          },
          postMessage() {},
          disconnect() {},
        };
        ports.push(port);
        return port;
      },
    },
  };
  try {
    const link = new Connection(
      () => assert.fail("unexpected command"),
      () => lost++,
    );
    const id = randomUUID();
    const first = link.connect(id);
    link.disconnect();
    const next = link.connect(id);
    ports[0].answer({ version: 1, type: "ready" });
    await assert.rejects(first);
    assert.equal(link.ready, false);
    ports[1].answer({ version: 1, type: "ready" });
    await next;
    ports[0].end();
    assert.equal(link.ready, true);
    assert.equal(lost, 1);
    ports[1].end();
    assert.equal(lost, 2);
    assert.equal(link.ready, false);
  } finally {
    delete globalThis.chrome;
  }
});
