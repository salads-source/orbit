import { Session } from "../debugger/session.js";
import { Connection } from "../messaging/native.js";
import {
  isPopup,
  origin,
  type Command,
  type Popup,
  type Site,
  type Status,
} from "../messaging/protocol.js";

const byTab = new Map<number, Session>();
const byBinding = new Map<string, Session>();
const connecting = new Set<number>();
const closing = new Map<number, Promise<unknown>>();
const handled = new Set<string>();
let connectionEpoch = 0;
const connection = new Connection(
  (command) => void dispatch(command),
  () => {
    connectionEpoch++;
    for (const session of byTab.values()) void revoke(session);
    notifyPopup();
  },
);
let message = "";
let browserID = "";
let persist = Promise.resolve();

// chrome.storage.session persists during a browser run only. The port and the
// debugger usually keep the worker alive. A lost worker cannot prove continuity,
// so it cleans up prior bindings and requires a fresh assignment.
const boot = (async () => {
  const data = await chrome.storage.session.get(["browserID", "bindings"]);
  browserID =
    typeof data.browserID === "string" ? data.browserID : crypto.randomUUID();
  if (Array.isArray(data.bindings)) {
    for (const prior of data.bindings) {
      if (!Number.isInteger(prior.tab_id)) continue;
      await chrome.debugger
        .detach({ tabId: prior.tab_id })
        .catch(() => undefined);
      await badge(prior.tab_id, false);
    }
  }
  await chrome.storage.session.set({ browserID, bindings: [] });
})();

function save(): void {
  persist = persist
    .then(() => chrome.storage.session.set({ bindings: status().bindings }))
    .catch(() => undefined);
}
function notifyPopup(): void {
  // A closed popup has no listener. Never broadcast target or page data.
  void chrome.runtime
    .sendMessage({ type: "orbitChanged" })
    .catch(() => undefined);
}
function status(): Status {
  return {
    connected: connection.ready,
    message,
    ready: [...byBinding.values()].filter((s) => s.mayRecord).map((s) => s.id),
    learning: [...byBinding.values()]
      .filter((s) => s.recording)
      .map((s) => s.id),
    bindings: [...byBinding.values()]
      .filter((s) => s.published)
      .map((s) => s.binding),
  };
}
async function badge(tabId: number, active: boolean): Promise<void> {
  try {
    await chrome.action.setBadgeBackgroundColor({ tabId, color: "#3056A5" });
    await chrome.action.setBadgeText({ tabId, text: active ? "ON" : "" });
    await chrome.action.setTitle({
      tabId,
      title: active
        ? "Orbit assigned · Click to take over"
        : "Assign this tab to Orbit",
    });
  } catch {
    /* A closed tab has no badge. */
  }
}
async function revoke(session: Session): Promise<void> {
  const { tabId } = session.site;
  if (byTab.get(tabId) !== session) return;
  byTab.delete(tabId);
  byBinding.delete(session.id);
  const pending = Promise.all([session.close(), badge(tabId, false)]);
  closing.set(tabId, pending);
  if (session.published)
    connection.send({ type: "released", binding_id: session.id });
  save();
  notifyPopup();
  try {
    await pending;
  } finally {
    closing.delete(tabId);
  }
}
function revokeTab(tabId?: number): void {
  if (tabId === undefined) return;
  const session = byTab.get(tabId);
  if (session) void revoke(session);
}

async function assign(site: Site): Promise<void> {
  if (byTab.has(site.tabId) || connecting.has(site.tabId) || byTab.size >= 16)
    throw new Error("Tab unavailable");
  connecting.add(site.tabId);
  const epoch = connectionEpoch;
  try {
    await Promise.all([connection.connect(browserID), closing.get(site.tabId)]);
    if (!connection.ready || epoch !== connectionEpoch || byTab.size >= 16)
      throw new Error("Attachment cancelled");
    const session = new Session(site, browserID);
    byTab.set(site.tabId, session);
    byBinding.set(session.id, session);
    try {
      await session.attach();
      if (byTab.get(site.tabId) !== session || !connection.ready)
        throw new Error("Attachment lost");
      session.published = true;
      if (!connection.send({ type: "assigned", binding: session.binding }))
        throw new Error("Bridge offline");
      save();
      await badge(site.tabId, true);
      if (byTab.get(site.tabId) !== session) {
        await badge(site.tabId, false);
        throw new Error("Attachment cancelled");
      }
    } catch {
      await revoke(session);
      throw new Error("Tab not available");
    }
  } finally {
    connecting.delete(site.tabId);
  }
}

async function dispatch(command: Command): Promise<void> {
  if (handled.has(command.request_id)) return;
  handled.add(command.request_id);
  if (handled.size > 512) handled.delete(handled.values().next().value!);
  const session = byBinding.get(command.binding_id);
  if (!session) {
    connection.send({ type: "released", binding_id: command.binding_id });
    return;
  }
  if (command.op === "revoke") return revoke(session);
  if (command.op === "forget") {
    if (!session.forget()) await revoke(session);
    else notifyPopup();
    return;
  }
  if (command.op === "release") return session.release(command.task_id);
  const answer = await session.run(command);
  if (byBinding.get(command.binding_id) !== session) return;
  if ("code" in answer && answer.code === "lost") return revoke(session);
  connection.send({
    type: "result",
    binding_id: session.id,
    request_id: command.request_id,
    answer,
  });
  if (command.op === "learn") notifyPopup();
  save();
}

async function popup(request: Popup): Promise<Status> {
  await boot;
  message = "";
  try {
    switch (request.type) {
      case "connect":
        await connection.connect(browserID);
        break;
      case "disconnect":
        connection.disconnect();
        break;
      case "assign":
        await assign(request.site);
        break;
      case "record":
      case "review": {
        const session = byBinding.get(request.id);
        if (!session || !connection.ready || !session.published)
          throw new Error("No assignment");
        const tabId = session.site.tabId;
        if (request.type === "record") {
          await session.beginRecording();
          await chrome.action.setBadgeBackgroundColor({
            tabId,
            color: "#AC352E",
          });
          await chrome.action.setBadgeText({ tabId, text: "REC" });
          await chrome.action.setTitle({
            tabId,
            title: "Orbit is learning · Click to finish",
          });
        } else {
          try {
            const review = await session.finishRecording();
            await badge(tabId, true);
            return { ...status(), review };
          } catch (error) {
            await revoke(session);
            throw error;
          }
        }
        break;
      }
      case "release": {
        const session = byBinding.get(request.id);
        if (session) await revoke(session);
        break;
      }
      case "open":
      case "download": {
        const session = byBinding.get(request.id);
        if (
          !session ||
          !session.published ||
          !session.idle ||
          session.site.origin !== origin(request.url)
        )
          throw new Error("Out of scope");
        const tab = await chrome.tabs.get(session.site.tabId);
        if (
          !tab.active ||
          tab.windowId !== session.site.windowId ||
          !connection.ready ||
          byBinding.get(request.id) !== session
        )
          throw new Error("Target changed");
        if (request.type === "open") {
          await chrome.tabs.create({
            windowId: session.site.windowId,
            url: request.url,
            active: false,
          });
          message = "Opened in a separate, unassigned tab.";
        } else {
          await session.requestDownload(request.url);
          message = "Request sent. Check Downloads in Chrome.";
        }
        break;
      }
      case "status":
        break;
    }
  } catch {
    message = !connection.ready
      ? "Start Orbit and check native host registration."
      : "Could not complete that request. Choose a loaded web page in this window.";
  }
  return status();
}

chrome.runtime.onMessage.addListener((raw: unknown, sender, reply) => {
  if (
    sender.id !== chrome.runtime.id ||
    sender.url !== chrome.runtime.getURL("popup.html") ||
    !isPopup(raw)
  )
    return false;
  void popup(raw)
    .then(reply)
    .catch(() =>
      reply({
        connected: false,
        bindings: [],
        message: "Orbit is unavailable.",
      }),
    );
  return true;
});
chrome.debugger.onDetach.addListener((source) => revokeTab(source.tabId));
chrome.debugger.onEvent.addListener((source, method, params) => {
  if (source.tabId === undefined || source.sessionId) return;
  const session = byTab.get(source.tabId);
  if (session && !session.event(method, params)) void revoke(session);
  else if (
    session &&
    (method === "Page.frameNavigated" ||
      method === "Page.navigatedWithinDocument")
  )
    save();
});
chrome.tabs.onRemoved.addListener((tabId) => revokeTab(tabId));
chrome.tabs.onDetached.addListener((tabId) => revokeTab(tabId));
chrome.tabs.onReplaced.addListener((_, oldID) => revokeTab(oldID));
chrome.tabs.onUpdated.addListener((tabId, change, tab) => {
  const session = byTab.get(tabId);
  if (
    session &&
    (tab.discarded ||
      tab.windowId !== session.site.windowId ||
      (change.url && origin(change.url) !== session.site.origin))
  )
    void revoke(session);
});
