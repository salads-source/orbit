import { Session } from "../debugger/session.js";
import {
  FocusHistory,
  Foreground,
  NewTab,
  SelectionFailure,
  attachSelection,
  checkOrigin,
} from "../debugger/current.js";
import { Connection } from "../messaging/native.js";
import {
  isPopup,
  origin,
  type Current,
  type Incoming,
  type Popup,
  type SelectionMode,
  type Site,
  type Status,
} from "../messaging/protocol.js";

const byTab = new Map<number, Session>();
const byBinding = new Map<string, Session>();
const connecting = new Set<number>();
const closing = new Map<number, Promise<unknown>>();
const handled = new Set<string>();
const openings = new Map<string, number>();
let connectionEpoch = 0;
const modes = ["current", "openSites"] as const;
const consent = {
  current: { key: "useCurrent", enabled: false, epoch: 0, unconfirmed: false },
  openSites: { key: "openSites", enabled: false, epoch: 0, unconfirmed: false },
};
let writes = Promise.resolve();
const autoConnect = () => consent.current.enabled || consent.openSites.enabled;
let selection:
  { id: string; mode: SelectionMode; cancel: () => void } | undefined;
let reconnecting = false;
const idleTimers = new Map<Session, ReturnType<typeof setTimeout>>();
const focusHistory = new FocusHistory();
const connection = new Connection(
  (command) => void dispatch(command),
  () => {
    connectionEpoch++;
    focusHistory.setEnabled(false);
    selection?.cancel();
    for (const session of byTab.values()) void revoke(session);
    notifyPopup();
    if (autoConnect()) void reconnect();
  },
  reportAccess,
);

// Display-only metadata. Never enumerate tabs or send URLs to populate the
// desktop setup pane. Selection always rechecks the live in-memory consent.
function reportAccess() {
  focusHistory.setEnabled(connection.ready && consent.current.enabled);
  if (connection.ready)
    connection.send({
      type: "access",
      current: consent.current.enabled,
      open_sites: consent.openSites.enabled,
    });
}
let message = "";
let browserID = "";
let persist = Promise.resolve();

// chrome.storage.session persists during a browser run only. The port and the
// debugger usually keep the worker alive. A lost worker cannot prove continuity,
// so it cleans up prior bindings and requires a fresh assignment.
const boot = (async () => {
  const data = await chrome.storage.session.get([
    "browserID",
    "bindings",
    "block_useCurrent",
    "block_openSites",
  ]);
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
  const settings = await chrome.storage.local.get(["useCurrent", "openSites"]);
  for (const grant of Object.values(consent)) {
    if (data["block_" + grant.key] === true)
      grant.unconfirmed = (await saveConsent(grant.key, false)) === "unknown";
    else grant.enabled = settings[grant.key] === true;
  }
  if (autoConnect()) void reconnect();
})();

// A developer update or a short app restart only needs to reconnect the
// local transport. An earlier target or instruction is never restored.
async function reconnect() {
  if (reconnecting) return;
  reconnecting = true;
  try {
    for (const wait of [0, 1000, 2500, 5000, 10000, 20000, 30000]) {
      if (wait) await new Promise((done) => setTimeout(done, wait));
      if (!autoConnect() || connection.ready) return;
      try {
        await connection.connect(browserID);
        notifyPopup();
        return;
      } catch {
        /* A stopped Orbit app has no socket. */
      }
    }
  } finally {
    reconnecting = false;
  }
}
chrome.runtime.onStartup.addListener(() => void boot);

async function saveConsent(
  key: string,
  enabled: boolean,
): Promise<"on" | "off" | "unknown"> {
  const marker = "block_" + key;
  // A session marker survives worker restarts while durable storage is faulty.
  // Never rely on it as proof that a grant is disabled across browser restarts.
  if (!enabled)
    await chrome.storage.session.set({ [marker]: true }).catch(() => undefined);
  try {
    await chrome.storage.local.set({ [key]: enabled });
    if ((await chrome.storage.local.get(key))[key] === enabled) {
      await chrome.storage.session.remove(marker);
      return enabled ? "on" : "off";
    }
  } catch {
    // Removal can still succeed, e.g. when the write quota is exhausted.
  }
  try {
    await chrome.storage.local.remove(key);
    if ((await chrome.storage.local.get(key))[key] === undefined) {
      await chrome.storage.session.remove(marker).catch(() => undefined);
      return "off";
    }
  } catch {
    // The popup must explicitly show that durable revocation is unconfirmed.
  }
  await chrome.storage.session.set({ [marker]: true }).catch(() => undefined);
  return "unknown";
}

async function setConsent(mode: SelectionMode, enabled: boolean) {
  const grant = consent[mode];
  if (grant.unconfirmed && enabled) return;
  if (mode === "current") focusHistory.setEnabled(false);
  const epoch = ++grant.epoch;
  if (!enabled) {
    grant.enabled = false;
    reportAccess();
    if (selection?.mode === mode) selection.cancel();
    for (const session of byBinding.values())
      if (session.automatic === mode) void revoke(session);
  }
  const writing = writes.then(() => saveConsent(grant.key, enabled));
  writes = writing.then(
    () => undefined,
    () => undefined,
  );
  const result = await writing;
  if (grant.epoch !== epoch) return;
  grant.unconfirmed = result === "unknown";
  grant.enabled = result === "on";
  if (grant.enabled) {
    if (connection.ready) reportAccess();
    else await connection.connect(browserID);
  } else if (enabled)
    message = "Chrome could not save this permission. It remains off.";
}

function expireIdle(session: Session) {
  if (!session.automatic) return;
  clearTimeout(idleTimers.get(session));
  idleTimers.set(
    session,
    setTimeout(() => {
      if (session.inUse) expireIdle(session);
      else void revoke(session);
    }, 600_000),
  );
}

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
  const unconfirmed = modes.filter((mode) => consent[mode].unconfirmed);
  return {
    connected: connection.ready,
    current: consent.current.enabled,
    openSites: consent.openSites.enabled,
    unconfirmed,
    message: unconfirmed.length
      ? "Chrome could not save the change. Orbit blocked access for now. Click the marked setting to turn it off again, or disable this extension before restarting Chrome."
      : message,
    kept: [...byBinding.values()].filter((s) => s.keep).map((s) => s.id),
    paused: [...byBinding.values()]
      .filter((s) => s.interventionId)
      .map((s) => s.id),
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
  clearTimeout(idleTimers.get(session));
  idleTimers.delete(session);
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

async function assign(site: Site, keep = false): Promise<void> {
  if (byTab.has(site.tabId) || connecting.has(site.tabId) || byTab.size >= 16)
    throw new Error("Tab unavailable");
  connecting.add(site.tabId);
  const epoch = connectionEpoch;
  try {
    await Promise.all([connection.connect(browserID), closing.get(site.tabId)]);
    if (!connection.ready || epoch !== connectionEpoch || byTab.size >= 16)
      throw new Error("Attachment cancelled");
    const session = new Session(site, browserID, keep);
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

async function selectCurrent(command: Current) {
  const request = { type: "selected", request_id: command.request_id } as const;
  const mode = command.open_url === undefined ? "current" : "openSites";
  const grant = consent[mode];
  if (!grant.enabled || selection) {
    connection.send({
      ...request,
      error: grant.enabled ? "unavailable" : "disabled",
    });
    return;
  }
  const start = command.unchanged_since_ms;
  const proof = start === undefined ? undefined : focusHistory.witness(start);
  if (start !== undefined && !proof) {
    connection.send({ ...request, error: "changed" });
    return;
  }
  // Return only the timestamp supplied by Orbit, never a Chrome event time.
  const selected = {
    ...request,
    ...(command.selection_id ? { selection_id: command.selection_id } : {}),
    ...(proof ? { unchanged_since_ms: start } : {}),
  };
  // Always keep new-tab IDs until expiry, even if unrelated high-volume
  // reads roll over the general deduplication buffer.
  if (command.open_url !== undefined) {
    const now = Date.now();
    for (const [id, expires] of openings)
      if (expires <= now) openings.delete(id);
    if (openings.has(command.request_id)) return;
    if (openings.size >= 512 || byTab.size >= 16) {
      connection.send({ ...request, error: "unavailable" });
      return;
    }
    openings.set(command.request_id, command.deadline_ms);
  }
  const epoch = connectionEpoch;
  const consentEpoch = grant.epoch;
  let candidate: Session | undefined;
  let pending: number | undefined;
  const attempt = {
    id: command.request_id,
    mode,
    cancel() {
      if (selection !== attempt) return;
      selection = undefined;
      if (candidate && !candidate.published) void revoke(candidate);
    },
  } as const;
  const valid = () =>
    selection === attempt &&
    connection.ready &&
    grant.enabled &&
    grant.epoch === consentEpoch &&
    connectionEpoch === epoch &&
    (!proof || proof.valid()) &&
    Date.now() < command.deadline_ms - 150;
  const guard =
    command.open_url === undefined
      ? new Foreground(valid, proof?.windowId)
      : new NewTab(command.open_url, command.origin_digests, valid);
  selection = attempt;
  const expires = setTimeout(attempt.cancel, command.deadline_ms - Date.now());
  try {
    const { tabId, windowId } = await guard.locate();
    const active = byTab.get(tabId);
    if (connecting.has(tabId) || closing.has(tabId))
      throw new SelectionFailure("unavailable");
    if (active) {
      if (
        mode === "openSites" ||
        !active.published ||
        active.site.windowId !== windowId ||
        active.recording ||
        active.mayRecord
      )
        throw new SelectionFailure("unavailable");
      await checkOrigin(active.site.origin, command.origin_digests);
      await active.pinSelection(
        command.selection_id,
        () => guard.check(),
        command.deadline_ms,
      );
      await guard.validate(tabId, windowId);
      if (byTab.get(tabId) !== active) throw new SelectionFailure("changed");
      guard.check();
      connection.send({ ...selected, binding_id: active.id });
      expireIdle(active);
      return;
    }
    if (byTab.size >= 16) throw new SelectionFailure("unavailable");
    connecting.add(tabId);
    pending = tabId;
    const site = await attachSelection(
      guard,
      tabId,
      windowId,
      command.origin_digests,
    );
    candidate = new Session(site, browserID, true, mode);
    byTab.set(tabId, candidate);
    byBinding.set(candidate.id, candidate);
    await candidate.attach({
      guard: () => guard.check(),
      deadline: command.deadline_ms,
    });
    await candidate.pinSelection(
      command.selection_id,
      () => guard.check(),
      command.deadline_ms,
    );
    await guard.validate(tabId, windowId);
    guard.check();
    if (
      byTab.get(tabId) !== candidate ||
      !connection.send({ ...selected, binding: candidate.binding })
    )
      throw new SelectionFailure("changed");
    candidate.published = true;
    expireIdle(candidate);
    save();
    notifyPopup();
    void badge(tabId, true);
  } catch (error) {
    if (candidate) await revoke(candidate);
    if (epoch === connectionEpoch)
      connection.send({
        ...request,
        error:
          proof && !proof.valid()
            ? "changed"
            : error instanceof SelectionFailure
              ? error.code
              : "unavailable",
      });
  } finally {
    clearTimeout(expires);
    guard.dispose();
    if (pending !== undefined) connecting.delete(pending);
    if (selection === attempt) selection = undefined;
  }
}

async function dispatch(command: Incoming): Promise<void> {
  // A stop deliberately carries the original request ID. It must interrupt a
  // pending request even when an asynchronous Chrome operation has yet to return.
  if (command.type === "cancel_current") {
    if (selection?.id === command.request_id) selection.cancel();
    return;
  }
  if (handled.has(command.request_id)) return;
  handled.add(command.request_id);
  if (handled.size > 512) handled.delete(handled.values().next().value!);
  if (command.type === "current") return selectCurrent(command);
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
  if (command.op === "release") {
    session.release(command.task_id);
    expireIdle(session);
    return;
  }
  const answer = await session.run(command);
  if (byBinding.get(command.binding_id) !== session) return;
  if ("code" in answer && answer.code === "lost") return revoke(session);
  connection.send({
    type: "result",
    binding_id: session.id,
    request_id: command.request_id,
    answer,
  });
  if (command.op === "learn" || command.intervention_id) notifyPopup();
  save();
}

async function popup(request: Popup): Promise<Status> {
  await boot;
  message = "";
  try {
    switch (request.type) {
      case "current":
      case "openSites":
        await setConsent(request.type, request.enabled);
        break;
      case "connect":
        await connection.connect(browserID);
        break;
      case "disconnect": {
        const disable = Promise.all([
          setConsent("current", false),
          setConsent("openSites", false),
        ]);
        connection.disconnect();
        await disable;
        break;
      }
      case "assign":
        await assign(request.site, request.keep);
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
  if (!session) return;
  const event = session.event(method, params);
  if (!event) void revoke(session);
  else if (event === "interrupted") {
    if (
      !session.interventionId ||
      !connection.send({
        type: "interrupted",
        binding_id: session.id,
        intervention_id: session.interventionId,
      })
    )
      void revoke(session);
    notifyPopup();
  } else if (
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
