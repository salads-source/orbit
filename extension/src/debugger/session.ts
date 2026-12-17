import { PAGE_FUNCTION } from "./functions.js";
import {
  origin,
  record,
  step,
  type Learning,
  type Recording,
  type Step,
  type Action,
  type Answer,
  type Binding,
  type Command,
  type SelectionMode,
  type Fault,
  type RawView,
  type Rect,
  type Site,
  type Surface,
} from "../messaging/protocol.js";

type Frame = {
  id: string;
  url: string;
  urlFragment?: string;
  loaderId: string;
  parentId?: string;
  unreachableUrl?: string;
};
// CDP frame trees split the fragment off, while navigatedWithinDocument sends
// the full address. Compare one representation or a user-authorized resume
// after a hash change would constantly invalidate itself.
const frameAddress = (frame: Frame) => frame.url + (frame.urlFragment ?? "");
type FrameTree = { frame: Frame; childFrames?: FrameTree[] };
type CDPMethod =
  | "Page.getFrameTree"
  | "Page.createIsolatedWorld"
  | "Page.enable"
  | "Runtime.callFunctionOn"
  | "Runtime.releaseObjectGroup"
  | "Accessibility.getPartialAXTree"
  | "Runtime.addBinding"
  | "Runtime.enable"
  | "Target.getTargetInfo"
  | "Overlay.enable"
  | "Overlay.highlightRect"
  | "Overlay.hideHighlight"
  | "DOM.enable"
  | "Page.captureScreenshot"
  | "Page.getLayoutMetrics";
type Observed = Surface & { framed: boolean; ax?: string[] };
type Invocation = {
  action?: Action;
  generation?: number;
  fingerprint?: string;
  monitor?: boolean;
  rearm?: boolean;
  inspectAX?: boolean;
  axRoles?: Record<string, string>;
  probe?: string;
};
type Effect = {
  verified?: true;
  accepted?: true;
  highlight?: Rect;
  ticket?: string;
  navigation?: string;
};
type Probe = {
  fingerprint: string;
  element?: string;
  removed?: string;
  awaitingControl?: true;
};
type Epoch = {
  deadline: number;
  epoch: number;
  guard?: () => void;
  verification?: { generation: number; destination?: string };
};
const delay = (ms: number) =>
  new Promise<void>((resolve) => setTimeout(resolve, ms));
const verified = {
  verified: "VERIFIED",
  detail: "Checked the assigned tab.",
} as const;
class ScopeError extends Error {
  constructor(readonly code: Fault["code"]) {
    super(code);
  }
}
export function imageScale(
  png: string,
  width: number,
  height: number,
): number | null {
  if (
    !png.startsWith("iVBORw0KGgo") ||
    png.length > 1_000_000 ||
    png.length < 32
  )
    return null;
  const bytes = Uint8Array.from(atob(png.slice(0, 32)), (c) => c.charCodeAt(0));
  const meta = new DataView(bytes.buffer);
  const scale = meta.getUint32(16) / width;
  return scale > 0 &&
    scale <= 16 &&
    Math.abs(meta.getUint32(20) - scale * height) <= 2
    ? scale
    : null;
}

// The root session is Chrome's tabId. A separate UUID distinguishes subsequent
// attach/detach lifetimes on the same tab. Child target sessions are ignored.
export class Session {
  readonly id = crypto.randomUUID();
  readonly sessionID = crypto.randomUUID();
  private readonly signal = "orbit_" + this.id.replaceAll("-", "");
  private readonly world = "orbit-" + this.sessionID;
  private readonly debuggee: Readonly<{ tabId: number }>;
  private attached = false;
  private alive = true;
  private epoch = 0;
  private generation = 0;
  private frame?: Frame;
  private targetID = "";
  private running = false;
  private executing = false;
  private issued = false;
  private selected?: {
    id: string;
    epoch: number;
    generation: number;
    expires: number;
  };
  interventionId?: string;
  private permission?: Learning;
  private events?: Step[];
  private monitorContext?: number;
  private recordingContext?: number;
  private recordingExpiry = 0;
  get idle(): boolean {
    return (
      !this.running &&
      !this.owner &&
      !this.events &&
      !this.recordingContext &&
      !this.interventionId
    );
  }
  get inUse(): boolean {
    return (
      this.running || !!this.owner || !!this.recordingContext || this.mayRecord
    );
  }
  async requestDownload(url: string): Promise<void> {
    if (!this.idle || origin(url) !== this.site.origin)
      throw new ScopeError("denied");
    this.running = true;
    try {
      const token = { deadline: Date.now() + 4500, epoch: this.epoch };
      const { frame } = await this.current(token);
      const { executionContextId } = await this.cdp<{
        executionContextId: number;
      }>(token, "Page.createIsolatedWorld", {
        frameId: frame.id,
        worldName: this.world,
      });
      const answer = await this.cdp<{
        result: { value?: { requested?: boolean } };
      }>(token, "Runtime.callFunctionOn", {
        executionContextId,
        functionDeclaration: PAGE_FUNCTION,
        returnByValue: true,
        arguments: [
          {
            value: {
              origin: this.site.origin,
              downloadURL: url,
              deadline: Math.min(token.deadline, Date.now() + 1000),
            },
          },
        ],
      });
      if (!answer.result?.value?.requested) throw new ScopeError("denied");
    } finally {
      this.running = false;
    }
  }
  get mayRecord(): boolean {
    return (
      !!this.permission &&
      this.permission.expires_ms > Date.now() &&
      !this.owner &&
      !this.running
    );
  }
  get recording(): boolean {
    return this.events !== undefined;
  }
  private owner?: string;
  private seen?: { generation: number; fingerprint: string };
  published = false;
  constructor(
    readonly site: Site,
    private readonly browserID: string,
    readonly keep = false,
    readonly automatic?: SelectionMode,
  ) {
    this.debuggee = Object.freeze({ tabId: site.tabId });
  }
  get binding(): Binding {
    return {
      id: this.id,
      browser_id: this.browserID,
      tab_id: this.site.tabId,
      window_id: this.site.windowId,
      origin: this.site.origin,
      session_id: this.sessionID,
      cdp_target_id: this.targetID,
      generation: this.generation,
    };
  }
  private check(token: Epoch): void {
    token.guard?.();
    if (!this.alive || !this.attached || token.deadline <= Date.now())
      throw new ScopeError("lost");
    if (this.epoch !== token.epoch) throw new ScopeError("stale");
  }
  private async cdp<T extends object>(
    token: Epoch,
    method: CDPMethod,
    params?: object,
  ): Promise<T> {
    this.check(token);
    const value = await chrome.debugger.sendCommand<object, T>(
      this.debuggee,
      method,
      params,
    );
    this.check(token);
    return value ?? ({} as T);
  }
  private async validateTab(): Promise<void> {
    const tab = await chrome.tabs.get(this.site.tabId);
    if (
      tab.id !== this.site.tabId ||
      tab.windowId !== this.site.windowId ||
      tab.incognito ||
      tab.discarded ||
      (tab.url && origin(tab.url) !== this.site.origin)
    )
      throw new ScopeError("lost");
    if (tab.status === "loading" || tab.pendingUrl)
      throw new ScopeError("stale");
  }
  private update(frame: Frame): void {
    if (
      !frame.id ||
      frame.unreachableUrl ||
      origin(frame.url) !== this.site.origin ||
      (this.frame && this.frame.id !== frame.id)
    )
      throw new ScopeError("lost");
    const address = frameAddress(frame);
    if (
      !this.frame ||
      this.frame.loaderId !== frame.loaderId ||
      this.frame.url !== address
    ) {
      this.generation++;
      this.seen = undefined;
    }
    this.frame = { ...frame, url: address, urlFragment: undefined };
  }
  private async current(token: Epoch): Promise<FrameTree> {
    await this.validateTab();
    const { frameTree } = await this.cdp<{ frameTree: FrameTree }>(
      token,
      "Page.getFrameTree",
    );
    // A navigation can commit before its event is delivered. Do not refresh
    // an owned retained session's view from the new page in that interval.
    if (
      this.watchNavigation &&
      this.frame &&
      (this.frame.loaderId !== frameTree.frame.loaderId ||
        this.frame.url !== frameAddress(frameTree.frame))
    )
      throw new ScopeError("stale");
    this.update(frameTree.frame);
    const verify = token.verification;
    if (
      verify &&
      this.generation !== verify.generation &&
      (this.generation !== verify.generation + 1 ||
        !verify.destination ||
        this.frame?.url !== verify.destination)
    )
      throw new ScopeError("uncertain");
    return frameTree;
  }

  async attach(selection?: {
    guard: () => void;
    deadline: number;
  }): Promise<void> {
    this.attached = !!selection;
    selection?.guard();
    const tab = await chrome.tabs.get(this.site.tabId);
    selection?.guard();
    if (
      tab.active !== (this.automatic !== "openSites") ||
      !this.alive ||
      tab.status === "loading" ||
      tab.incognito ||
      tab.windowId !== this.site.windowId ||
      (tab.url && origin(tab.url) !== this.site.origin)
    )
      throw new ScopeError("lost");
    if (!selection) await chrome.debugger.attach(this.debuggee, "1.3");
    this.attached = true;
    const token = {
      deadline: Math.min(Date.now() + 5500, selection?.deadline ?? Infinity),
      epoch: this.epoch,
      guard: selection?.guard,
    };
    try {
      await this.current(token);
      const { targetInfo } = await this.cdp<{
        targetInfo: { targetId: string; type: string };
      }>(token, "Target.getTargetInfo");
      if (!targetInfo.targetId || targetInfo.type !== "page")
        throw new ScopeError("lost");
      this.targetID = targetInfo.targetId;
      await this.cdp(token, "Page.enable");
      await this.cdp(token, "Runtime.enable");
      await this.cdp(token, "Runtime.addBinding", {
        name: this.signal,
        executionContextName: this.world,
      });
      await this.current(token);
      // Arm takeover on assignment, before any model or observation exists.
      const monitor = await this.invoke<Effect>(token, { monitor: true });
      if (!monitor.verified) throw new ScopeError("lost");
    } catch {
      await this.close();
      throw new ScopeError("lost");
    }
  }

  async pinSelection(
    id: string | undefined,
    guard: () => void,
    deadline: number,
  ) {
    this.selected = undefined;
    if (!id) return;
    if (this.inUse) throw new ScopeError("lost");
    // A previously interrupted or navigated tab can have a dormant monitor.
    // Re-arm the listener without observing the page, then tie this one
    // gesture to the exact state that may be read when the task starts.
    if (this.published) {
      this.running = true;
      try {
        const armed = await this.invoke<Effect>(
          { epoch: this.epoch, guard, deadline },
          { monitor: true, rearm: true },
        );
        if (!armed.verified) throw new ScopeError("lost");
      } finally {
        this.running = false;
      }
    }
    guard();
    this.selected = {
      id,
      generation: this.generation,
      epoch: this.epoch,
      expires: Date.now() + 120_000,
    };
  }

  private get watchNavigation(): boolean {
    return this.keep && this.published && !!this.owner && !this.issued;
  }

  private interrupt(): "interrupted" {
    this.epoch++;
    this.seen = undefined;
    this.interventionId = crypto.randomUUID();
    return "interrupted";
  }

  event(
    method: string,
    params?: Record<string, unknown>,
  ): boolean | "interrupted" {
    if (!this.alive) return false;
    if (method === "Runtime.bindingCalled" && params?.name === this.signal) {
      if (
        params.payload === "intervention" &&
        this.keep &&
        this.published &&
        !this.executing &&
        !this.permission &&
        !this.recording &&
        !this.recordingContext &&
        this.monitorContext &&
        params.executionContextId === this.monitorContext
      )
        return this.interrupt();
      if (
        !this.events ||
        Date.now() >= this.recordingExpiry ||
        this.events.length >= 32 ||
        typeof params.payload !== "string" ||
        params.payload.length > 800 ||
        params.executionContextId !== this.recordingContext
      )
        return false;
      try {
        const item = step(JSON.parse(params.payload));
        if (!item) return false;
        this.events.push(item);
        return true;
      } catch {
        return false;
      }
    }
    if (
      this.recording &&
      (method === "Page.frameNavigated" ||
        method === "Page.navigatedWithinDocument")
    )
      return false;
    if (
      [
        "Page.javascriptDialogOpening",
        "Page.windowOpen",
        "Page.fileChooserOpened",
        "Inspector.targetCrashed",
        "Inspector.detached",
      ].includes(method)
    )
      return false;
    const prior = this.generation;
    if (
      method === "Page.frameStartedLoading" &&
      this.frame &&
      params?.frameId === this.frame.id &&
      this.watchNavigation
    )
      return this.interrupt();
    try {
      if (
        method === "Page.frameNavigated" &&
        record(params?.frame) &&
        !params.frame.parentId
      )
        this.update(params.frame as Frame);
      if (
        method === "Page.navigatedWithinDocument" &&
        this.frame &&
        this.frame.id === params?.frameId &&
        typeof params.url === "string"
      )
        this.update({ ...this.frame, url: params.url });
    } catch {
      return false;
    }
    // Address-bar and history changes bypass the document input monitor.
    // A retained tab may navigate freely while idle. An active task needs
    // a fresh user instruction or Resume before seeing the new document.
    if (this.watchNavigation && prior !== this.generation)
      return this.interrupt();
    return true;
  }

  private async invoke<T extends object>(
    token: Epoch,
    options: Invocation = {},
  ): Promise<T> {
    const { generation, action } = options;
    const { frame } = await this.current(token);
    if (generation !== undefined && generation !== this.generation)
      throw new ScopeError("stale");
    const { executionContextId } = await this.cdp<{
      executionContextId: number;
    }>(token, "Page.createIsolatedWorld", {
      frameId: frame.id,
      worldName: this.world,
    });
    this.monitorContext = executionContextId;
    if (action) {
      this.check(token);
      if (generation !== this.generation) throw new ScopeError("stale");
      this.issued = true;
    }
    const value = {
      origin: this.site.origin,
      ...options,
      fixture: false,
      keep: this.keep,
      signal: this.signal,
      deadline: Math.min(token.deadline, Date.now() + 1000),
    };
    const result = await this.cdp<{
      result: { value: unknown };
      exceptionDetails?: unknown;
    }>(token, "Runtime.callFunctionOn", {
      executionContextId,
      functionDeclaration: PAGE_FUNCTION,
      arguments: [{ value }],
      returnByValue: true,
      awaitPromise: false,
    });
    const response = result.result?.value;
    if (result.exceptionDetails || !record(response))
      throw new ScopeError(action ? "uncertain" : "stale");
    if (
      response.code === "lost" ||
      response.code === "stale" ||
      response.code === "denied" ||
      response.code === "uncertain"
    )
      throw new ScopeError(response.code);
    return response as T;
  }

  private async computedRoles(
    token: Epoch,
    raw: Observed,
  ): Promise<Record<string, string>> {
    const executionContextId = this.monitorContext;
    const roles: Record<string, string> = Object.create(null);
    if (!executionContextId || !raw.ax?.length) return roles;
    const objectGroup = this.world + "-ax";
    const until = Math.min(token.deadline - 250, Date.now() + 150);
    try {
      for (const id of raw.ax.slice(0, 4)) {
        if (Date.now() >= until) break;
        const { result } = await this.cdp<{
          result?: { subtype?: string; objectId?: string };
        }>(token, "Runtime.callFunctionOn", {
          executionContextId,
          functionDeclaration: PAGE_FUNCTION,
          arguments: [
            {
              value: {
                origin: this.site.origin,
                axNode: id,
                fingerprint: raw.fingerprint,
              },
            },
          ],
          objectGroup,
          returnByValue: false,
        });
        if (result?.subtype !== "node" || !result.objectId) continue;
        // Discard AX names, descriptions, values and related references in this
        // worker. Never attach a raw result to a status message or observation.
        const { nodes } = await this.cdp<{
          nodes?: { ignored: boolean; role?: { value?: string } }[];
        }>(token, "Accessibility.getPartialAXTree", {
          objectId: result.objectId,
          fetchRelatives: false,
        });
        const role = nodes?.[0]?.role?.value;
        if (
          nodes?.length === 1 &&
          !nodes[0]?.ignored &&
          role &&
          [
            "slider",
            "meter",
            "progressbar",
            "listbox",
            "DisclosureTriangle",
            "button",
          ].includes(role)
        )
          roles[id] = role;
      }
    } catch (error) {
      // Unsupported AX domains can keep the original visible DOM semantics.
      if (error instanceof ScopeError) throw error;
    } finally {
      await this.cdp(token, "Runtime.releaseObjectGroup", {
        objectGroup,
      }).catch(() => undefined);
    }
    return roles;
  }
  private async observe(
    token: Epoch,
    image = false,
    inspectAX = true,
  ): Promise<RawView> {
    const raw = await this.invoke<Observed>(token, { inspectAX });
    const generation = this.generation;
    const axRoles = raw.ax?.length
      ? await this.computedRoles(token, raw)
      : undefined;
    const view: RawView = {
      source: "chrome",
      target: "chrome:" + this.id,
      origin: this.site.origin,
      generation,
      width: raw.width,
      height: raw.height,
      scrollable: raw.scrollable,
      scale: 1,
      elements: raw.elements,
      fingerprint: raw.fingerprint,
    };
    if (
      image &&
      !raw.framed &&
      !(await this.current(token)).childFrames?.length
    ) {
      const metrics = await this.cdp<{
        cssVisualViewport: { pageX: number; pageY: number; scale: number };
      }>(token, "Page.getLayoutMetrics");
      const viewport = metrics.cssVisualViewport;
      // The debugger warning bar can change the compositor size independently
      // of the CSS viewport. Pin the clip and revalidate before returning it.
      if (viewport.scale === 1 && view.width * view.height <= 12_000_000) {
        const shot = await this.cdp<{ data: string }>(
          token,
          "Page.captureScreenshot",
          {
            format: "png",
            fromSurface: true,
            captureBeyondViewport: true,
            clip: {
              x: viewport.pageX,
              y: viewport.pageY,
              width: view.width,
              height: view.height,
              scale: 1,
            },
          },
        );
        const scale = imageScale(shot.data, view.width, view.height);
        if (scale !== null) {
          view.scale = scale;
          view.image = shot.data;
        }
      }
    }
    if (axRoles || view.image) {
      const after = await this.invoke<Observed>(token, {
        generation,
        fingerprint: raw.fingerprint,
        axRoles,
      });
      if (after.framed && view.image) throw new ScopeError("stale");
      view.elements = after.elements;
    }
    if (generation !== this.generation) throw new ScopeError("stale");
    return view;
  }

  private async execute(
    token: Epoch,
    action: Action,
    generation: number,
    fingerprint: string,
  ): Promise<Answer> {
    if (
      !this.seen ||
      this.seen.generation !== generation ||
      this.seen.fingerprint !== fingerprint
    )
      throw new ScopeError("stale");
    this.seen = undefined;
    if (
      action.action === "navigate" &&
      origin(action.value ?? "") !== this.site.origin
    )
      throw new ScopeError("denied");
    const effect = await this.invoke<Effect>(token, {
      action,
      generation,
      fingerprint,
    });
    if (effect.highlight) {
      await this.cdp(token, "DOM.enable");
      await this.cdp(token, "Overlay.enable");
      await this.cdp(token, "Overlay.highlightRect", {
        ...effect.highlight,
        color: { r: 54, g: 122, b: 210, a: 0.2 },
        outlineColor: { r: 54, g: 122, b: 210, a: 1 },
      });
      await delay(650);
      await this.cdp(token, "Overlay.hideHighlight");
      return generation === this.generation ? verified : { code: "uncertain" };
    }
    if (effect.verified)
      return generation === this.generation ? verified : { code: "uncertain" };
    if (effect.accepted) {
      let destination: string | undefined;
      if (action.action === "navigate" && action.value)
        destination = new URL(action.value).href;
      else if (
        action.action === "click" &&
        effect.navigation &&
        !/[?#]/.test(effect.navigation) &&
        origin(effect.navigation) === this.site.origin &&
        new URL(effect.navigation).href === effect.navigation
      )
        destination = effect.navigation;
      // Local and ephemeral. Never attach the URL to the returned evidence.
      token.verification = { generation, destination };
      return this.verifyEffect(token, action, generation, effect.ticket);
    }
    return { code: "uncertain" };
  }

  private async verifyEffect(
    token: Epoch,
    action: Action,
    generation: number,
    ticket?: string,
  ): Promise<Answer> {
    if (action.action !== "navigate" && !ticket) return { code: "uncertain" };
    // The page's timers can be throttled even while the worker is responsive.
    // Leave time for the native reply. These probes never carry an action.
    const start = performance.now();
    const replyBy = start + token.deadline - Date.now() - 500;
    let until = Math.min(start + 3200, replyBy);
    for (let attempt = 0; attempt < 24; attempt++) {
      const pause = Math.min(70 + 40 * attempt, 230);
      if (performance.now() + pause >= until) break;
      await delay(pause);
      if (performance.now() >= until) break;
      try {
        const sample = await this.invoke<Probe>(token, {
          probe: ticket ?? "navigation",
        });
        if (performance.now() >= until) break;
        const evidence = {
          ...verified,
          generation: this.generation,
          fingerprint: sample.fingerprint,
        };
        if (this.generation > generation) {
          if (
            this.generation === generation + 1 &&
            token.verification?.destination &&
            this.frame?.url === token.verification.destination
          )
            return evidence;
          return { code: "uncertain" };
        } else if (sample.awaitingControl === true) {
          // A clicked control disabled itself while updating. Extend only
          // read-only probes, never the original deadline or the action.
          if (
            ticket &&
            !token.verification?.destination &&
            (action.action === "click" || action.action === "double_click")
          )
            until = Math.min(start + 4500, replyBy);
        } else if (ticket && (sample.element || sample.removed)) {
          return {
            ...evidence,
            element: sample.element ?? sample.removed,
            removed: !!sample.removed,
          };
        }
      } catch (error) {
        // A stale post-dispatch read must never turn into a pre-dispatch
        // "stale" result. The engine may replan a pre-dispatch failure.
        if (!(error instanceof ScopeError && error.code === "stale"))
          throw error;
        if (this.epoch !== token.epoch) break;
      }
    }
    return { code: "uncertain" };
  }

  forget(): boolean {
    this.permission = undefined;
    return !this.recording && !this.recordingContext;
  }
  async beginRecording(): Promise<void> {
    const permission = this.permission;
    if (!permission || !this.mayRecord || this.recording || !this.published)
      throw new ScopeError("denied");
    this.permission = undefined;
    this.events = [];
    this.recordingExpiry = Math.min(
      permission.expires_ms,
      Date.now() + 180_000,
    );
    try {
      const token = { deadline: Date.now() + 5000, epoch: this.epoch };
      if (!(await chrome.tabs.get(this.site.tabId)).active)
        throw new ScopeError("denied");
      const { frame } = await this.current(token);
      const { executionContextId } = await this.cdp<{
        executionContextId: number;
      }>(token, "Page.createIsolatedWorld", {
        frameId: frame.id,
        worldName: this.world,
      });
      this.recordingContext = executionContextId;
      const result = await this.cdp<{
        result: { value?: { verified?: boolean } };
      }>(token, "Runtime.callFunctionOn", {
        executionContextId,
        functionDeclaration: PAGE_FUNCTION,
        arguments: [
          {
            value: {
              origin: this.site.origin,
              signal: this.signal,
              learning: { ...permission, expires_ms: this.recordingExpiry },
            },
          },
        ],
        returnByValue: true,
      });
      if (result.result?.value?.verified !== true)
        throw new ScopeError("denied");
    } catch (error) {
      this.events = undefined;
      await this.removeRecorder().catch(() => undefined);
      throw error;
    }
  }
  private async removeRecorder(): Promise<boolean> {
    const executionContextId = this.recordingContext;
    this.recordingContext = undefined;
    if (!executionContextId) return false;
    const result = await chrome.debugger.sendCommand<
      object,
      { result: { value?: { verified?: boolean } } }
    >(this.debuggee, "Runtime.callFunctionOn", {
      executionContextId,
      functionDeclaration: PAGE_FUNCTION,
      arguments: [{ value: { origin: this.site.origin, stopRecording: true } }],
      returnByValue: true,
    });
    return result?.result?.value?.verified === true;
  }
  async finishRecording(): Promise<Recording> {
    const events = this.events;
    if (
      !events ||
      !(await this.removeRecorder()) ||
      !this.alive ||
      Date.now() >= this.recordingExpiry
    )
      throw new ScopeError("lost");
    this.events = undefined;
    let next = 0;
    return {
      version: 1,
      origin: this.site.origin,
      steps: events.map((item) =>
        item.action === "click"
          ? item
          : { ...item, parameter: "input_" + ++next },
      ),
    };
  }
  async run(command: Command): Promise<Answer> {
    if (
      !this.published ||
      !this.alive ||
      command.binding_id !== this.id ||
      (this.owner && this.owner !== command.task_id)
    )
      return { code: "lost" };
    if (this.recording || this.recordingContext) return { code: "lost" };
    if (command.op === "observe") {
      const grant = this.selected;
      this.selected = undefined;
      if (
        command.selection_id &&
        (!grant ||
          this.owner ||
          this.running ||
          grant.id !== command.selection_id ||
          grant.epoch !== this.epoch ||
          grant.generation !== this.generation ||
          Date.now() >= grant.expires)
      )
        return { code: "lost" };
    }
    if (this.running) return { code: "stale" };
    if (command.intervention_id !== this.interventionId)
      return { code: "stale" };
    if (command.op === "learn") {
      if (this.owner || !command.learning) return { code: "denied" };
      this.permission = command.learning;
      return verified;
    }
    this.permission = undefined;
    this.running = true;
    this.executing = command.op === "execute";
    this.owner = command.task_id;
    const token = { deadline: command.deadline_ms, epoch: this.epoch };
    try {
      if (command.op === "observe") {
        if (command.intervention_id) {
          // Only a user-authorized read can reopen the interrupted world.
          const armed = await this.invoke<Effect>(token, {
            monitor: true,
            rearm: true,
          });
          if (!armed.verified) return { code: "lost" };
        }
        for (let attempt = 0; attempt < 3; attempt++) {
          try {
            const view = await this.observe(token, command.capture_image);
            this.check(token);
            this.interventionId = undefined;
            this.seen = {
              generation: view.generation,
              fingerprint: view.fingerprint,
            };
            return view;
          } catch (error) {
            if (!(error instanceof ScopeError && error.code === "stale"))
              throw error;
            await delay(65);
          }
        }
        return { code: "stale" };
      }
      if (
        command.op === "execute" &&
        command.action &&
        command.fingerprint &&
        command.generation
      )
        return await this.execute(
          token,
          command.action,
          command.generation,
          command.fingerprint,
        );
      return { code: "denied" };
    } catch (error) {
      return { code: error instanceof ScopeError ? error.code : "lost" };
    } finally {
      this.running = false;
      this.executing = false;
      this.issued = false;
    }
  }
  release(task: string): void {
    if (this.owner === task) {
      this.epoch++;
      this.owner = undefined;
      this.seen = undefined;
    }
  }
  async close(): Promise<void> {
    this.alive = false;
    this.epoch++;
    this.permission = undefined;
    this.events = undefined;
    if (this.attached) {
      this.attached = false;
      const executionContextId = this.recordingContext ?? this.monitorContext;
      this.monitorContext = undefined;
      this.recordingContext = undefined;
      if (executionContextId) {
        // Unregister our isolated event listeners. A wedged renderer must
        // never hold up debugger detachment or retain an authorised session.
        const cleanup = chrome.debugger
          .sendCommand(this.debuggee, "Runtime.callFunctionOn", {
            executionContextId,
            functionDeclaration: PAGE_FUNCTION,
            arguments: [
              {
                value: {
                  origin: this.site.origin,
                  signal: this.signal,
                  dispose: true,
                },
              },
            ],
            returnByValue: true,
          })
          .catch(() => undefined);
        await Promise.race([cleanup, delay(80)]);
      }
      await chrome.debugger.detach(this.debuggee).catch(() => undefined);
    }
  }
}
