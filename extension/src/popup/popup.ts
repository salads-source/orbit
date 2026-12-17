import {
  origin,
  type Binding,
  type Popup,
  type SelectionMode,
  type Site,
  type Status,
  type Recording,
} from "../messaging/protocol.js";

const node = (id: string) => document.getElementById(id)!;
const button = (id: string) => node(id) as HTMLButtonElement;
const field = node("destination") as HTMLInputElement;
const keep = node("keep") as HTMLInputElement;
const useCurrent = node("current") as HTMLInputElement;
const openSites = node("openSites") as HTMLInputElement;
const options = { current: useCurrent, openSites };
const unconfirmed = new Set<SelectionMode>();
for (const type of ["current", "openSites"] as const) {
  const option = options[type];
  option.disabled = true;
  option.onchange = () =>
    void request({ type, enabled: !unconfirmed.has(type) && option.checked });
}
function displayConsent(type: SelectionMode, checked?: boolean) {
  const option = options[type];
  option.disabled = false;
  option.indeterminate = checked === undefined;
  option.checked = !!checked;
  if (option.indeterminate) unconfirmed.add(type);
  else unconfirmed.delete(type);
}
let site: Site | undefined;
let current: Binding | undefined;
let pending = 0;
let revision = 0;

async function request(message: Popup): Promise<void> {
  pending++;
  const id = ++revision;
  button("assign").disabled = true;
  try {
    const result: Status = await chrome.runtime.sendMessage(message);
    if (id === revision) draw(result);
  } catch {
    if (id !== revision) return;
    displayConsent("current");
    displayConsent("openSites");
    node("feedback").textContent =
      "Chrome has not confirmed these permissions. Reopen to check or click a marked setting to turn it off.";
  } finally {
    pending--;
  }
}
function draw(result: Status) {
  for (const type of ["current", "openSites"] as const)
    displayConsent(
      type,
      result.unconfirmed?.includes(type) ? undefined : result[type],
    );
  const connection = node("connection");
  connection.textContent = result.connected ? "Connected" : "Offline";
  connection.dataset.live = String(result.connected);
  button("connect").hidden = result.connected;
  button("disconnect").hidden = !result.connected;
  current = result.bindings.find(
    (b) => b.tab_id === site?.tabId && b.window_id === site?.windowId,
  );
  node("headline").textContent = current
    ? "Assigned to Orbit"
    : "Choose this tab manually";
  node("origin").textContent =
    site?.origin ?? "Choose a web page to get started.";
  node("persistence").hidden = !!current || !site;
  const paused = current && result.paused?.includes(current.id);
  node("help").textContent = paused
    ? "You have control. Resume in Orbit or start a new task when ready."
    : current
      ? result.kept?.includes(current.id)
        ? "Using this page pauses Orbit. A change already in progress may end access."
        : "Keep using other tabs. Clicking, typing or scrolling here releases this tab."
      : "Allow Orbit to work on this tab and website. Release it here at any time.";
  button("assign").textContent = current
    ? "Take over this tab"
    : "Assign this tab";
  button("assign").dataset.active = String(!!current);
  button("assign").disabled = !site;
  const recording = current && result.learning?.includes(current.id);
  const authorised = current && result.ready?.includes(current.id);
  node("tools").hidden = !current || !!recording || !!paused;
  node("lesson").hidden = !current || !!result.review || !!paused;
  button("record").hidden = !authorised && !recording;
  button("record").textContent = recording
    ? "Finish and review"
    : "Record demonstration";
  button("record").onclick = () => {
    if (current)
      void request({ type: recording ? "review" : "record", id: current.id });
  };
  node("lessonHelp").textContent = recording
    ? "Learning on this page for up to three minutes. Reopen this popup to finish."
    : authorised
      ? "Save clicks and edits to supported controls on this page. Input values and individual keys stay out of the recording."
      : "Allow a demonstration in the Orbit app, then reopen this popup.";
  if (recording) {
    node("help").textContent =
      "You control this page. Keep this tab open until you finish reviewing.";
    button("assign").textContent = "Discard and release";
  }
  node("review").hidden = !result.review;
  button("export").onclick = null;
  node("steps").replaceChildren();
  if (result.review) review(result.review);
  node("feedback").textContent = result.message;
  node("list").hidden = result.bindings.length === 0;
  const list = node("bindings");
  list.replaceChildren();
  for (const binding of result.bindings) {
    const item = document.createElement("li");
    const label = document.createElement("span");
    label.textContent = binding.origin + " · Tab " + binding.tab_id;
    const release = document.createElement("button");
    release.textContent = "Release";
    release.setAttribute(
      "aria-label",
      "Release tab " + binding.tab_id + " on " + binding.origin,
    );
    release.onclick = () => void request({ type: "release", id: binding.id });
    item.append(label, release);
    list.append(item);
  }
}
function review(documentation: Recording) {
  const list = node("steps");
  list.replaceChildren();
  const selected = documentation.steps;
  button("export").disabled = selected.length === 0;
  if (!selected.length) list.textContent = "No supported steps to save.";
  for (const [index, step] of selected.entries()) {
    const row = document.createElement("li");
    const label = document.createElement("span");
    const placement =
      Math.round(step.bounds.x * 100) +
      "%, " +
      Math.round(step.bounds.y * 100) +
      "%";
    label.textContent =
      index +
      1 +
      ". " +
      step.action +
      " · " +
      step.role +
      " (" +
      placement +
      ")";
    const remove = document.createElement("button");
    remove.textContent = "Remove";
    remove.setAttribute("aria-label", "Remove step " + (index + 1));
    remove.onclick = () => {
      selected.splice(index, 1);
      review(documentation);
    };
    row.append(label, remove);
    list.append(row);
  }
  button("export").onclick = () => {
    const url = URL.createObjectURL(
      new Blob([JSON.stringify(documentation, null, 2)], {
        type: "application/json",
      }),
    );
    const anchor = document.createElement("a");
    anchor.href = url;
    anchor.download = "Orbit-workflow.json";
    anchor.click();
    setTimeout(() => URL.revokeObjectURL(url), 1000);
  };
}
button("connect").onclick = () => void request({ type: "connect" });
button("disconnect").onclick = () => void request({ type: "disconnect" });
button("assign").onclick = () => {
  if (current) void request({ type: "release", id: current.id });
  else if (site) void request({ type: "assign", site, keep: keep.checked });
};
async function websiteTool(type: "open" | "download") {
  const url = field.value;
  if (!current || origin(url) !== current.origin) {
    node("feedback").textContent =
      "Enter a complete URL on the assigned website.";
    return;
  }
  await request({ type, id: current.id, url });
}
button("open").onclick = () => void websiteTool("open");
button("download").onclick = () => void websiteTool("download");

// Capture the manual assignment target once when the popup opens. A new-site
// command has a separate opt-in and never uses this tab or its identity.
chrome.runtime.onMessage.addListener((message, sender) => {
  if (
    sender.id === chrome.runtime.id &&
    !sender.tab &&
    message?.type === "orbitChanged" &&
    !pending &&
    node("review").hidden
  )
    void request({ type: "status" });
  return false;
});
const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
const selected = tab?.url && origin(tab.url);
if (tab?.id && !tab.incognito && selected) {
  site = { tabId: tab.id, windowId: tab.windowId, origin: selected };
  field.placeholder = selected + "/";
}
await request({ type: "status" });
