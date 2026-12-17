import {
  HOST,
  isCancelCurrent,
  isCommand,
  isCurrent,
  record,
  type Incoming,
  type Outgoing,
} from "./protocol.js";

export class Connection {
  private port?: chrome.runtime.Port;
  private connecting?: Promise<void>;
  private cancelOpening?: () => void;
  ready = false;
  constructor(
    private readonly dispatch: (command: Incoming) => void,
    private readonly lost: () => void,
    private readonly connected?: () => void,
  ) {}

  async connect(browserID: string) {
    if (this.ready) return;
    if (this.connecting) return this.connecting;
    const opening = this.open(browserID);
    this.connecting = opening;
    try {
      await opening;
    } finally {
      if (this.connecting === opening) this.connecting = undefined;
    }
  }

  private open(browserID: string): Promise<void> {
    const port = chrome.runtime.connectNative(HOST);
    this.port = port;
    return new Promise((resolve, reject) => {
      this.cancelOpening = () => {
        clearTimeout(timer);
        reject(new Error("The Orbit native host is unavailable."));
      };
      const fail = () => {
        if (this.port === port) this.disconnect();
      };
      const timer = setTimeout(fail, 4500);
      port.onDisconnect.addListener(() => {
        void chrome.runtime.lastError;
        fail();
      });
      port.onMessage.addListener((raw: unknown) => {
        if (this.port !== port) return;
        if (!this.ready) {
          if (
            !record(raw) ||
            raw.type !== "ready" ||
            raw.version !== 1 ||
            Object.keys(raw).length !== 2
          )
            return fail();
          this.ready = true;
          this.cancelOpening = undefined;
          clearTimeout(timer);
          this.connected?.();
          resolve();
        } else if (isCommand(raw) || isCurrent(raw) || isCancelCurrent(raw)) {
          this.dispatch(raw);
        } else fail();
      });
      try {
        port.postMessage({
          version: 1,
          type: "hello",
          browser_id: browserID,
          extension_version: chrome.runtime.getManifest().version,
        });
      } catch {
        fail();
      }
    });
  }

  send(payload: Outgoing): boolean {
    if (!this.port || !this.ready) return false;
    try {
      this.port.postMessage({ version: 1, ...payload });
      return true;
    } catch {
      this.disconnect();
      return false;
    }
  }

  disconnect() {
    const old = this.port;
    this.port = undefined;
    this.ready = false;
    this.cancelOpening?.();
    this.cancelOpening = undefined;
    this.connecting = undefined;
    if (old) {
      this.lost();
      old.disconnect();
    }
  }
}
