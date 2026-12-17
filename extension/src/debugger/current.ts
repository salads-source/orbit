import {
  openingSites,
  origin,
  type SelectionError,
  type Site,
} from "../messaging/protocol.js";

export class SelectionFailure extends Error {
  constructor(readonly code: SelectionError) {
    super(code);
  }
}

export async function checkOrigin(value: string, allowed: readonly string[]) {
  if (!allowed.length) return;
  const hash = await crypto.subtle.digest(
    "SHA-256",
    new TextEncoder().encode(value),
  );
  const id = Array.from(new Uint8Array(hash), (byte) =>
    byte.toString(16).padStart(2, "0"),
  ).join("");
  if (!allowed.includes(id)) throw new SelectionFailure("restricted");
}

// Volatile evidence only. No URL, title, tab identity or event log is retained.
// A fresh worker, native port or grant can prove nothing about an earlier turn.
export class FocusHistory {
  private enabled = false;
  private lease = 0;
  private revision = 0;
  private windowId?: number;
  private wall = 0;
  private ticks = 0;
  private notBefore = 0;
  private pending = 0;

  constructor(
    private readonly now = () => Date.now(),
    private readonly monotonic = () => performance.now(),
  ) {}

  setEnabled(enabled: boolean) {
    if (enabled === this.enabled) return;
    this.enabled = enabled;
    this.lease++;
    this.windowId = undefined;
    this.pending = 0;
    this.change();
    if (!enabled) {
      chrome.windows.onFocusChanged.removeListener(this.focus);
      chrome.tabs.onActivated.removeListener(this.activated);
      chrome.tabs.onUpdated.removeListener(this.updated);
      chrome.tabs.onReplaced.removeListener(this.replaced);
      return;
    }
    chrome.windows.onFocusChanged.addListener(this.focus);
    chrome.tabs.onActivated.addListener(this.activated);
    chrome.tabs.onUpdated.addListener(this.updated);
    chrome.tabs.onReplaced.addListener(this.replaced);
    const revision = this.revision;
    // One initial window ID only, without populating tabs. Later updates
    // come exclusively from Chrome events. An intervening focus change wins.
    void chrome.windows
      .getLastFocused({ populate: false })
      .then((window) => {
        if (revision === this.revision && window.focused && window.id)
          this.focus(window.id);
      })
      .catch(() => undefined);
  }

  private change() {
    const wall = this.now();
    const ticks = this.monotonic();
    // A backward clock correction immediately before a switch must not
    // make an old utterance appear newer than that switch. Preserve the
    // later boundary until any pre-correction turn would have expired.
    const priorClock = this.wall + (ticks - this.ticks);
    this.notBefore = Math.min(
      wall + 90_000,
      Math.max(wall, priorClock, this.notBefore),
    );
    this.revision++;
    this.wall = wall;
    this.ticks = ticks;
  }

  private focus = (id: number) => {
    this.windowId = Number.isSafeInteger(id) && id > 0 ? id : undefined;
    this.change();
  };

  private activated = ({ windowId }: chrome.tabs.OnActivatedInfo) => {
    if (windowId === this.windowId) this.change();
  };

  private updated = (
    _: number,
    change: chrome.tabs.OnUpdatedInfo,
    tab: chrome.tabs.Tab,
  ) => {
    // Status transitions also cover same-document history updates when
    // Chrome omits the URL. Ignore load activity outside the focused tab.
    if (
      tab.active &&
      tab.windowId === this.windowId &&
      (change.status !== undefined ||
        change.url !== undefined ||
        change.discarded)
    )
      this.change();
  };

  private replaced = (id: number) => {
    // Replacement events, including prerender swaps, lack window and
    // active flags. Never accept a gesture until Chrome resolves them.
    const revision = this.revision;
    const lease = this.lease;
    this.pending++;
    void chrome.tabs
      .get(id)
      .then(
        (tab) => {
          if (
            revision === this.revision &&
            tab.active &&
            tab.windowId === this.windowId
          )
            this.change();
        },
        () => {
          if (revision === this.revision) this.change();
        },
      )
      .finally(() => {
        if (this.lease === lease) this.pending--;
      });
  };

  private covers(start: number) {
    if (!this.enabled || !this.windowId || this.pending !== 0) return false;
    const now = this.now();
    const elapsed = this.monotonic() - this.ticks;
    if (
      !Number.isSafeInteger(now) ||
      !Number.isFinite(elapsed) ||
      elapsed < 0 ||
      now < this.wall ||
      Math.abs(now - this.wall - elapsed) > 25
    ) {
      this.change();
      return false;
    }
    return (
      Number.isSafeInteger(start) &&
      start > this.notBefore &&
      start <= now &&
      now - start <= 90_000
    );
  }

  witness(start: number) {
    const windowId = this.windowId;
    if (!windowId || !this.covers(start)) return undefined;
    const revision = this.revision;
    return {
      windowId,
      valid: () => this.revision === revision && this.covers(start),
    };
  }
}

// This short-lived guard exists only for a user-initiated command. It cannot
// choose a replacement target, even if focus switches away and back.
export class Foreground {
  private changed = false;
  private tabId?: number;
  private recentNavigations = new Set<number>();
  private invalidate = () => {
    this.changed = true;
  };
  private activated = ({ windowId }: chrome.tabs.OnActivatedInfo) => {
    if (this.expectedWindow === undefined || this.expectedWindow === windowId)
      this.invalidate();
  };
  private navigated = (id: number, change: chrome.tabs.OnUpdatedInfo) => {
    if (!change.url && change.status !== "loading") return;
    if (this.tabId === undefined) {
      // Before query resolves we only have IDs. Never keep URLs or titles.
      if (this.recentNavigations.size >= 128) this.invalidate();
      else this.recentNavigations.add(id);
    } else if (id === this.tabId) this.invalidate();
  };

  constructor(
    private readonly valid: () => boolean,
    private readonly expectedWindow?: number,
  ) {
    chrome.tabs.onActivated.addListener(this.activated);
    chrome.windows.onFocusChanged.addListener(this.invalidate);
    chrome.tabs.onUpdated.addListener(this.navigated);
  }
  dispose() {
    chrome.tabs.onActivated.removeListener(this.activated);
    chrome.windows.onFocusChanged.removeListener(this.invalidate);
    chrome.tabs.onUpdated.removeListener(this.navigated);
  }
  check() {
    if (this.changed || !this.valid()) throw new SelectionFailure("changed");
  }
  async locate() {
    this.check();
    const tabs = await chrome.tabs.query({
      active: true,
      lastFocusedWindow: true,
      windowType: "normal",
    });
    const tab = tabs[0];
    if (tabs.length !== 1 || !tab?.id || !tab.windowId)
      throw new SelectionFailure("unavailable");
    this.tabId = tab.id;
    if (this.recentNavigations.has(tab.id)) this.invalidate();
    this.recentNavigations.clear();
    await this.validate(tab.id, tab.windowId);
    return { tabId: tab.id, windowId: tab.windowId };
  }
  async validate(tabId: number, windowId: number) {
    this.check();
    if (this.expectedWindow !== undefined && this.expectedWindow !== windowId)
      throw new SelectionFailure("changed");
    const [tab, window] = await Promise.all([
      chrome.tabs.get(tabId),
      chrome.windows.get(windowId),
    ]);
    this.check();
    if (tab.incognito || window.incognito || (tab.url && !origin(tab.url)))
      throw new SelectionFailure("restricted");
    if (
      !window.focused ||
      window.type !== "normal" ||
      !tab.active ||
      tab.discarded ||
      tab.status !== "complete" ||
      tab.pendingUrl ||
      tab.windowId !== windowId ||
      tab.id !== tabId
    )
      throw new SelectionFailure("changed");
  }
}

// A desktop request may open one inactive tab. It never needs the identity,
// origin or contents of the foreground tab. Leave the new tab with the user
// on failure: closing or reopening it would be another browser write.
export class NewTab {
  private tabId?: number;
  private sites: readonly string[] = [];
  private changed = false;
  private started = false;
  private loaded = false;
  private earlyChanges = new Set<number>();
  private changedTab = (id: number) => {
    // Chrome can emit events before tabs.create resolves with the new ID.
    if (this.tabId === undefined) {
      if (this.earlyChanges.size >= 128) this.changed = true;
      else this.earlyChanges.add(id);
    } else if (id === this.tabId) this.changed = true;
  };
  private activated = ({ tabId }: chrome.tabs.OnActivatedInfo) =>
    this.changedTab(tabId);
  private navigated = (id: number, change: chrome.tabs.OnUpdatedInfo) => {
    if (
      this.loaded &&
      id === this.tabId &&
      (change.url || change.status === "loading")
    )
      this.changed = true;
  };

  constructor(
    private readonly url: string,
    private readonly allowed: readonly string[],
    private readonly valid: () => boolean,
  ) {}
  dispose() {
    chrome.tabs.onActivated.removeListener(this.activated);
    chrome.tabs.onDetached.removeListener(this.changedTab);
    chrome.tabs.onRemoved.removeListener(this.changedTab);
    chrome.tabs.onUpdated.removeListener(this.navigated);
    this.changed = true;
  }
  check() {
    if (this.changed || !this.valid()) throw new SelectionFailure("changed");
  }
  async locate() {
    this.check();
    if (this.started) throw new SelectionFailure("changed");
    this.started = true;
    const sites = openingSites(this.url, this.allowed.length);
    if (!sites.length) throw new SelectionFailure("restricted");
    // Equal cardinality plus a digest for every exact site excludes arbitrary
    // pairs, duplicates and the use of an alias with a single-site grant.
    for (const site of sites) await checkOrigin(site, this.allowed);
    this.sites = sites;
    this.check();
    const window = await chrome.windows.getLastFocused({
      windowTypes: ["normal"],
      populate: false,
    });
    this.check();
    if (
      !window.id ||
      window.id < 0 ||
      window.type !== "normal" ||
      window.incognito
    )
      throw new SelectionFailure("unavailable");
    chrome.tabs.onActivated.addListener(this.activated);
    chrome.tabs.onDetached.addListener(this.changedTab);
    chrome.tabs.onRemoved.addListener(this.changedTab);
    chrome.tabs.onUpdated.addListener(this.navigated);
    const windowId = window.id;
    const tab = await chrome.tabs.create({
      windowId,
      url: this.url,
      active: false,
    });
    if (!tab.id || tab.id < 0) throw new SelectionFailure("unavailable");
    this.tabId = tab.id;
    if (this.earlyChanges.has(tab.id)) this.changed = true;
    this.earlyChanges.clear();
    this.checkTab(tab, windowId);
    // Query only the new ID. The supplied deadline and both connection and
    // setting epochs are checked on either side of every async boundary.
    while (!(await this.ready(tab.id, windowId))) {
      await new Promise((done) => setTimeout(done, 80));
    }
    this.loaded = true;
    return { tabId: tab.id, windowId };
  }
  private checkTab(tab: chrome.tabs.Tab, windowId: number) {
    this.check();
    if (
      tab.id !== this.tabId ||
      tab.windowId !== windowId ||
      tab.active ||
      tab.incognito ||
      tab.discarded
    )
      throw new SelectionFailure("changed");
  }
  private async ready(tabId: number, windowId: number) {
    this.check();
    const tab = await chrome.tabs.get(tabId);
    this.checkTab(tab, windowId);
    if (tab.status !== "complete" || tab.pendingUrl) return false;
    if (tab.url && !this.allowsLanding(tab.url))
      throw new SelectionFailure("restricted");
    return true;
  }
  allowsLanding(value: string) {
    const site = origin(value);
    if (!site || !this.sites.includes(site)) return false;
    return site === this.sites[0] || value === site || value === site + "/";
  }
  async validate(tabId: number, windowId: number) {
    if (!(await this.ready(tabId, windowId)))
      throw new SelectionFailure("changed");
  }
}

export async function attachSelection(
  guard: Foreground | NewTab,
  tabId: number,
  windowId: number,
  allowed: readonly string[],
): Promise<Site> {
  // No tabs/history permission, getTargets enumeration, injected scripts,
  // or extension-wide site access. Inspect only the selected root frame.
  guard.check();
  const target = { tabId };
  await chrome.debugger.attach(target, "1.3");
  try {
    guard.check();
    const result = await chrome.debugger.sendCommand<
      object,
      {
        frameTree: {
          frame: { url: string; urlFragment?: string; unreachableUrl?: string };
        };
      }
    >(target, "Page.getFrameTree");
    if (!result?.frameTree?.frame?.url)
      throw new SelectionFailure("unavailable");
    const { frameTree } = result;
    const site = origin(frameTree.frame.url);
    if (
      !site ||
      frameTree.frame.unreachableUrl ||
      (guard instanceof NewTab &&
        !guard.allowsLanding(
          frameTree.frame.url + (frameTree.frame.urlFragment ?? ""),
        ))
    )
      throw new SelectionFailure("restricted");
    await checkOrigin(site, allowed);
    await guard.validate(tabId, windowId);
    // Only the actual root origin survives selection. Session must never
    // inherit the optional second origin for future reads or actions.
    return { tabId, windowId, origin: site };
  } catch (error) {
    await chrome.debugger.detach(target).catch(() => undefined);
    throw error;
  }
}
