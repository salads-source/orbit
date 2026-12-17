// Browser-only transport. No method in this protocol accepts script text or CDP method names.
export const HOST = "org.orbit.tabs";
export interface Binding {
  id: string;
  browser_id: string;
  tab_id: number;
  window_id: number;
  session_id: string;
  cdp_target_id: string;
  generation: number;
  origin: string;
}
export interface Site {
  tabId: number;
  windowId: number;
  origin: string;
}
export interface Learning {
  expires_ms: number;
  masks: Rect[];
  hidden_ids: string[];
}
export interface Step {
  action: "click" | "type" | "select";
  role: string;
  id: string;
  bounds: Rect;
  parameter?: string;
}
export interface Recording {
  version: 1;
  origin: string;
  steps: Step[];
}
export interface Status {
  connected: boolean;
  current?: boolean;
  openSites?: boolean;
  unconfirmed?: SelectionMode[];
  bindings: Binding[];
  message: string;
  ready?: string[];
  learning?: string[];
  kept?: string[];
  paused?: string[];
  review?: Recording;
}
export type SelectionMode = "current" | "openSites";
export type Popup =
  | { type: "status" | "connect" | "disconnect" }
  | { type: SelectionMode; enabled: boolean }
  | { type: "release" | "record" | "review"; id: string }
  | { type: "assign"; site: Site; keep?: boolean }
  | { type: "open" | "download"; id: string; url: string };
export type ElementRef = { type: "element"; id: string };
const VERBS = [
  "click",
  "double_click",
  "type",
  "press",
  "scroll",
  "select",
  "navigate",
  "read",
  "extract",
  "wait",
  "highlight",
] as const;
export type Verb = (typeof VERBS)[number];
export interface Action {
  action: Verb;
  observation_id: string;
  expected_result: string;
  target?: ElementRef;
  value?: string;
}
export interface Command {
  version: 1;
  type: "command";
  request_id: string;
  binding_id: string;
  task_id: string;
  op: "observe" | "execute" | "release" | "revoke" | "learn" | "forget";
  learning?: Learning;
  deadline_ms: number;
  capture_image: boolean;
  selection_id?: string;
  intervention_id?: string;
  action?: Action;
  generation?: number;
  fingerprint?: string;
}
export interface Current {
  version: 1;
  type: "current";
  request_id: string;
  deadline_ms: number;
  origin_digests: string[];
  selection_id?: string;
  open_url?: string;
  unchanged_since_ms?: number;
}
export interface CancelCurrent {
  version: 1;
  type: "cancel_current";
  request_id: string;
}
export type Incoming = Command | Current | CancelCurrent;
export type SelectionError =
  "disabled" | "unavailable" | "changed" | "restricted";
type Selected = { type: "selected"; request_id: string } & (
  | { binding: Binding; selection_id?: string; unchanged_since_ms?: number }
  | { binding_id: string; selection_id?: string; unchanged_since_ms?: number }
  | { error: SelectionError }
);
export interface Rect {
  x: number;
  y: number;
  width: number;
  height: number;
}
interface Element {
  id: string;
  role: string;
  bounds: Rect;
  text: string;
  sensitive: boolean;
  write_restriction?:
    "external_link" | "new_context" | "download" | "unsafe_form";
  navigation?: {
    binding: string;
    panel: string;
    content: string[];
    enabled: boolean;
  };
}
export interface Surface {
  width: number;
  height: number;
  scrollable?: boolean;
  elements: Element[];
  fingerprint: string;
}
export interface RawView extends Surface {
  source: "chrome";
  target: string;
  generation: number;
  origin: string;
  scale: number;
  image?: string;
}
export type Fault = { code: "lost" | "denied" | "uncertain" | "stale" };
export type Receipt = {
  verified: "VERIFIED" | "FAILED" | "INCONCLUSIVE";
  detail: string;
};
export type BrowserReceipt = Receipt & {
  verified: "VERIFIED";
  generation: number;
  fingerprint: string;
  element?: string;
  removed?: boolean;
};
export type Answer = RawView | Receipt | BrowserReceipt | Fault;
export type Outgoing =
  | Selected
  | { type: "access"; current: boolean; open_sites: boolean }
  | { type: "assigned"; binding: Binding }
  | { type: "released"; binding_id: string }
  | { type: "interrupted"; binding_id: string; intervention_id: string }
  | { type: "result"; binding_id: string; request_id: string; answer: Answer };

export const record = (v: unknown): v is Record<string, unknown> =>
  !!v && typeof v === "object" && !Array.isArray(v);
const exact = (v: Record<string, unknown>, allowed: string[]) =>
  Object.keys(v).every((key) => allowed.includes(key));
const uuid = (v: unknown) =>
  typeof v === "string" &&
  /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(v);
const bounded = (v: unknown, n = 512) =>
  typeof v === "string" && v.length > 0 && v.length <= n;
const positive = (v: unknown) =>
  typeof v === "number" && Number.isSafeInteger(v) && v > 0;
export function origin(url: string): string | null {
  try {
    if (/[\\\s\u0000-\u001f\u007f]/.test(url)) return null;
    const u = new URL(url);
    if (
      u.username ||
      u.password ||
      !["http:", "https:"].includes(u.protocol) ||
      u.hostname === "chromewebstore.google.com" ||
      (u.hostname === "chrome.google.com" && u.pathname.startsWith("/webstore"))
    )
      return null;
    return u.origin;
  } catch {
    return null;
  }
}

// The desktop supplies a literal destination for this one request. Do not let
// URL normalization silently change its authority, port, path or credentials.
export function openingOrigin(value: unknown): string | null {
  if (
    typeof value !== "string" ||
    value.length > 2048 ||
    /[^\x21-\x7e]|[?#\\]/.test(value)
  )
    return null;
  const site = origin(value);
  if (!site) return null;
  const url = new URL(value);
  if (
    (value !== site && value !== url.href) ||
    url.port === "0" ||
    (url.protocol !== "https:" &&
      !(url.hostname === "127.0.0.1" && url.port)) ||
    (!url.hostname.startsWith("[") &&
      (url.hostname.length > 253 ||
        url.hostname
          .split(".")
          .some(
            (label) => !/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label),
          ))) ||
    !/^(?:[a-zA-Z0-9._~!$&'()*+,;=:@/-]|%[0-9a-fA-F]{2})*$/.test(url.pathname)
  )
    return null;
  try {
    if (/[\\\x00-\x1f\x7f]/.test(decodeURIComponent(url.pathname))) return null;
  } catch {
    return null;
  }
  return site;
}

// A second digest is opt-in only for the www landing page of a literal,
// two-label HTTPS root. Never infer a parent domain or strip arbitrary labels.
export function openingSites(value: unknown, count: number): string[] {
  const site = openingOrigin(value);
  if (!site) return [];
  if (count === 1) return [site];
  if (
    count !== 2 ||
    (value !== site && value !== site + "/") ||
    site.startsWith("https://www.") ||
    !/^https:\/\/[a-z0-9-]+\.[a-z]{2,63}$/.test(site)
  )
    return [];
  return [site, "https://www." + new URL(site).hostname];
}
function action(v: unknown): v is Action {
  if (
    !record(v) ||
    !exact(v, [
      "action",
      "observation_id",
      "target",
      "value",
      "expected_result",
    ]) ||
    typeof v.action !== "string" ||
    !VERBS.some((verb) => verb === v.action) ||
    !bounded(v.observation_id) ||
    !bounded(v.expected_result, 1024)
  )
    return false;
  if (
    v.target !== undefined &&
    (!record(v.target) ||
      !exact(v.target, ["type", "id"]) ||
      v.target.type !== "element" ||
      !bounded(v.target.id))
  )
    return false;
  if (
    ["click", "double_click", "type", "select", "highlight", "press"].includes(
      v.action,
    ) &&
    !v.target
  )
    return false;
  if (
    v.value !== undefined &&
    (typeof v.value !== "string" || v.value.length > 4096)
  )
    return false;
  if (
    ["type", "select", "press", "scroll", "navigate"].includes(v.action) &&
    v.value === undefined
  )
    return false;
  return v.action !== "scroll" || v.value === "up" || v.value === "down";
}
export function isCommand(v: unknown, now = Date.now()): v is Command {
  if (
    !record(v) ||
    !exact(v, [
      "version",
      "type",
      "request_id",
      "binding_id",
      "task_id",
      "op",
      "deadline_ms",
      "capture_image",
      "selection_id",
      "intervention_id",
      "learning",
      "action",
      "generation",
      "fingerprint",
    ]) ||
    v.version !== 1 ||
    v.type !== "command" ||
    !uuid(v.request_id) ||
    !uuid(v.binding_id) ||
    (v.selection_id !== undefined &&
      (v.op !== "observe" || !uuid(v.selection_id))) ||
    (v.intervention_id !== undefined &&
      (v.op !== "observe" || !uuid(v.intervention_id))) ||
    !bounded(v.task_id) ||
    typeof v.op !== "string" ||
    !["observe", "execute", "release", "revoke", "learn", "forget"].includes(
      v.op,
    ) ||
    typeof v.deadline_ms !== "number" ||
    !positive(v.deadline_ms) ||
    v.deadline_ms <= now ||
    v.deadline_ms > now + 8000 ||
    typeof v.capture_image !== "boolean"
  )
    return false;
  if (v.op === "learn") {
    const data = v.learning;
    if (
      !record(data) ||
      !exact(data, ["expires_ms", "masks", "hidden_ids"]) ||
      typeof data.expires_ms !== "number" ||
      data.expires_ms <= now ||
      data.expires_ms > now + 301_000 ||
      !Array.isArray(data.hidden_ids) ||
      data.hidden_ids.length > 256 ||
      !data.hidden_ids.every(
        (id) => typeof id === "string" && /^e_[0-9a-f]{32}$/.test(id),
      ) ||
      !Array.isArray(data.masks) ||
      data.masks.length > 128 ||
      !data.masks.every(rectangle)
    )
      return false;
  } else if (v.learning !== undefined) return false;
  if (v.op === "execute")
    return (
      !v.capture_image &&
      action(v.action) &&
      positive(v.generation) &&
      bounded(v.fingerprint)
    );
  return (
    (v.op === "observe" || !v.capture_image) &&
    v.action === undefined &&
    v.generation === undefined &&
    v.fingerprint === undefined
  );
}
export function isCurrent(v: unknown, now = Date.now()): v is Current {
  return (
    record(v) &&
    exact(v, [
      "version",
      "type",
      "request_id",
      "deadline_ms",
      "origin_digests",
      "selection_id",
      "open_url",
      "unchanged_since_ms",
    ]) &&
    v.version === 1 &&
    v.type === "current" &&
    uuid(v.request_id) &&
    (v.selection_id === undefined || uuid(v.selection_id)) &&
    typeof v.deadline_ms === "number" &&
    positive(v.deadline_ms) &&
    (v.unchanged_since_ms === undefined ||
      (v.open_url === undefined &&
        uuid(v.selection_id) &&
        typeof v.unchanged_since_ms === "number" &&
        positive(v.unchanged_since_ms) &&
        v.unchanged_since_ms < v.deadline_ms)) &&
    v.deadline_ms > now &&
    v.deadline_ms <= now + (v.open_url === undefined ? 8000 : 10000) &&
    Array.isArray(v.origin_digests) &&
    (v.open_url === undefined ||
      openingSites(v.open_url, v.origin_digests.length).length > 0) &&
    v.origin_digests.length <= 256 &&
    v.origin_digests.every(
      (digest) => typeof digest === "string" && /^[0-9a-f]{64}$/.test(digest),
    )
  );
}
export function isCancelCurrent(v: unknown): v is CancelCurrent {
  return (
    record(v) &&
    exact(v, ["version", "type", "request_id"]) &&
    v.version === 1 &&
    v.type === "cancel_current" &&
    uuid(v.request_id)
  );
}
export function isPopup(v: unknown): v is Popup {
  if (!record(v)) return false;
  switch (v.type) {
    case "connect":
    case "disconnect":
    case "status":
      return exact(v, ["type"]);
    case "current":
    case "openSites":
      return exact(v, ["type", "enabled"]) && typeof v.enabled === "boolean";
    case "record":
    case "review":
    case "release":
      return exact(v, ["type", "id"]) && uuid(v.id);
    case "assign":
      return (
        exact(v, ["type", "site", "keep"]) &&
        (v.keep === undefined || typeof v.keep === "boolean") &&
        record(v.site) &&
        exact(v.site, ["tabId", "windowId", "origin"]) &&
        positive(v.site.tabId) &&
        positive(v.site.windowId) &&
        typeof v.site.origin === "string" &&
        origin(v.site.origin) === v.site.origin
      );
    case "open":
    case "download":
      return (
        exact(v, ["type", "id", "url"]) &&
        uuid(v.id) &&
        typeof v.url === "string" &&
        v.url.length <= 2048 &&
        !!origin(v.url)
      );
    default:
      return false;
  }
}

function rectangle(v: unknown): v is Rect {
  return (
    record(v) &&
    exact(v, ["x", "y", "width", "height"]) &&
    [v.x, v.y, v.width, v.height].every(
      (n) => typeof n === "number" && Number.isFinite(n) && n >= 0,
    ) &&
    typeof v.width === "number" &&
    v.width > 0 &&
    typeof v.height === "number" &&
    v.height > 0
  );
}
export function step(raw: unknown): Step | null {
  if (
    !record(raw) ||
    !exact(raw, ["action", "id", "bounds", "role"]) ||
    typeof raw.id !== "string" ||
    !/^e_[0-9a-f]{32}$/.test(raw.id) ||
    !rectangle(raw.bounds) ||
    raw.bounds.x + raw.bounds.width > 1.00001 ||
    raw.bounds.y + raw.bounds.height > 1.00001 ||
    typeof raw.role !== "string"
  )
    return null;
  if (
    (raw.action === "click" &&
      ["button", "checkbox", "radio"].includes(raw.role)) ||
    (raw.action === "type" && raw.role === "textbox") ||
    (raw.action === "select" && raw.role === "combobox")
  ) {
    return {
      action: raw.action,
      role: raw.role,
      id: raw.id,
      bounds: raw.bounds,
    };
  }
  return null;
}
