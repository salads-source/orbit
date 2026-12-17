import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { test } from "node:test";
import { Session } from "../dist/debugger/session.js";

// Exercise real worker scheduling and grant checks with a deterministic
// clock. The Chromium integration tests exercise the renderer independently.
for (const { label, waiting, ttl, finish, expected, ceiling } of [
  {
    label: "ordinary",
    waiting: false,
    ttl: 5500,
    finish: 3400,
    expected: false,
    ceiling: 3200,
  },
  {
    label: "reenabled",
    waiting: true,
    ttl: 5500,
    finish: 3400,
    expected: true,
    ceiling: 4500,
  },
  {
    label: "permanently disabled",
    waiting: true,
    ttl: 5500,
    finish: Infinity,
    expected: false,
    ceiling: 4500,
  },
  {
    label: "short command",
    waiting: true,
    ttl: 1950,
    finish: 1500,
    expected: false,
    ceiling: 1450,
  },
]) {
  test(`read-only verification window for ${label} controls`, async (t) => {
    let elapsed = 0;
    let writes = 0;
    let probes = 0;
    const site = { tabId: 4, windowId: 7, origin: "https://test.invalid" };
    const frame = { id: "page", loaderId: "doc", url: site.origin + "/" };
    t.mock.method(Date, "now", () => 1_720_000_000_000 + elapsed);
    t.mock.method(performance, "now", () => elapsed);
    t.mock.method(globalThis, "setTimeout", (callback, delay) => {
      elapsed += delay;
      queueMicrotask(callback);
    });
    globalThis.chrome = {
      tabs: {
        get: async () => ({
          id: site.tabId,
          windowId: site.windowId,
          active: true,
        }),
      },
      debugger: {
        attach: async () => {},
        detach: async () => {},
        sendCommand: async (_, method, params) => {
          if (method === "Page.getFrameTree") return { frameTree: { frame } };
          if (method === "Page.createIsolatedWorld")
            return { executionContextId: 1 };
          if (method === "Target.getTargetInfo")
            return { targetInfo: { type: "page", targetId: "owned" } };
          if (method !== "Runtime.callFunctionOn") return {};
          const input = params.arguments[0].value;
          const response = (value) => ({ result: { value } });
          if (input.monitor || input.dispose)
            return response({ verified: true });
          if (input.action) {
            writes++;
            return response({ ticket: "once", accepted: true });
          }
          if (input.probe === "once") {
            probes++;
            return response(
              elapsed >= finish
                ? { fingerprint: "after", element: "result" }
                : { fingerprint: "interim", awaitingControl: waiting },
            );
          }
          return response({
            width: 400,
            height: 600,
            elements: [],
            fingerprint: "before",
          });
        },
      },
    };
    const session = new Session(site, randomUUID());
    t.after(async () => {
      await session.close();
      delete globalThis.chrome;
    });
    await session.attach();
    session.published = true;
    const command = {
      version: 1,
      type: "command",
      binding_id: session.id,
      task_id: "alpha",
      capture_image: false,
      deadline_ms: Date.now() + ttl,
    };
    const view = await session.run({
      ...command,
      request_id: randomUUID(),
      op: "observe",
    });
    const answer = await session.run({
      ...command,
      request_id: randomUUID(),
      op: "execute",
      generation: view.generation,
      fingerprint: view.fingerprint,
      action: {
        action: "click",
        target: { type: "element", id: "refresh" },
        observation_id: "old",
        expected_result: "Review result",
      },
    });
    assert.equal(writes, 1);
    assert.ok(probes > 1 && elapsed < ceiling);
    if (expected) {
      assert.equal(answer.verified, "VERIFIED");
      assert.equal(answer.element, "result");
      assert.ok(elapsed >= finish);
    } else {
      assert.deepEqual(answer, { code: "uncertain" });
      assert.ok(elapsed >= ceiling - 230);
    }
  });
}
