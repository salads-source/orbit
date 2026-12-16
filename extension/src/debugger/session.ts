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
  type Fault,
  type RawView,
  type Rect,
  type Site,
  type Surface,
} from "../messaging/protocol.js";

type Frame = {
  id: string;
  url: string;
  loaderId: string;
  parentId?: string;
  unreachableUrl?: string;
};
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
  inspectAX?: boolean;
  axRoles?: Record<string, string>;
};
type Effect = { verified?: true; accepted?: true; highlight?: Rect };
type Epoch = { deadline: number; epoch: number };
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
  private permission?: Learning;
  private events?: Step[];
  private monitorContext?: number;
  private recordingContext?: number;
  private recordingExpiry = 0;
  get idle(): boolean {
    return (
      !this.running && !this.owner && !this.events && !this.recordingContext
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
  }
  private update(frame: Frame): void {
    if (
      !frame.id ||
      frame.unreachableUrl ||
      origin(frame.url) !== this.site.origin ||
      (this.frame && this.frame.id !== frame.id)
    )
      throw new ScopeError("lost");
    if (
      !this.frame ||
      this.frame.loaderId !== frame.loaderId ||
      this.frame.url !== frame.url
    ) {
      this.generation++;
      this.seen = undefined;
    }
    this.frame = frame;
  }
  private async current(token: Epoch): Promise<FrameTree> {
    await this.validateTab();
    const { frameTree } = await this.cdp<{ frameTree: FrameTree }>(
      token,
      "Page.getFrameTree",
    );
    this.update(frameTree.frame);
    return frameTree;
  }

  async attach(): Promise<void> {
    const tab = await chrome.tabs.get(this.site.tabId);
    if (
      !tab.active ||
      !this.alive ||
      tab.status === "loading" ||
      tab.incognito ||
      tab.windowId !== this.site.windowId ||
      (tab.url && origin(tab.url) !== this.site.origin)
    )
      throw new ScopeError("lost");
    await chrome.debugger.attach(this.debuggee, "1.3");
    this.attached = true;
    const token = { deadline: Date.now() + 5500, epoch: this.epoch };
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

  event(method: string, params?: Record<string, unknown>): boolean {
    if (!this.alive) return false;
    if (method === "Runtime.bindingCalled" && params?.name === this.signal) {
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
    const value = {
      origin: this.site.origin,
      ...options,
      fixture: false,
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
      return verified;
    }
    if (effect.verified) return verified;
    if (effect.accepted) {
      for (let attempt = 0; attempt < 10; attempt++) {
        await delay(80);
        try {
          const after = await this.observe(token, false, false);
          if (action.action === "navigate") {
            if (
              after.generation > generation &&
              this.frame?.url === new URL(action.value!).href
            )
              return verified;
          } else if (
            after.generation !== generation ||
            after.fingerprint !== fingerprint
          )
            return verified;
        } catch (error) {
          if (!(error instanceof ScopeError && error.code === "stale"))
            throw error;
        }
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
    if (this.running) return { code: "stale" };
    if (command.op === "learn") {
      if (this.owner || !command.learning) return { code: "denied" };
      this.permission = command.learning;
      return verified;
    }
    this.permission = undefined;
    this.running = true;
    this.owner = command.task_id;
    const token = { deadline: command.deadline_ms, epoch: this.epoch };
    try {
      if (command.op === "observe") {
        for (let attempt = 0; attempt < 3; attempt++) {
          try {
            const view = await this.observe(token, command.capture_image);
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
