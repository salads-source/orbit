import {
  origin,
  type Binding,
  type Popup,
  type Site,
  type Status,
  type Recording,
} from "../messaging/protocol.js";

const node = (id: string) => document.getElementById(id)!;
const button = (id: string) => node(id) as HTMLButtonElement;
const field = node("destination") as HTMLInputElement;
let site: Site | undefined;
let current: Binding | undefined;
let pending = 0;

async function request(message: Popup): Promise<void> {
  pending++;
  button("assign").disabled = true;
  try {
    const result: Status = await chrome.runtime.sendMessage(message);
    draw(result);
  } catch {
    node("feedback").textContent =
      "Reopen the extension to check the connection.";
  } finally {
    pending--;
  }
}
function draw(result: Status) {
  const connection = node("connection");
  connection.textContent = result.connected ? "Connected" : "Offline";
  connection.dataset.live = String(result.connected);
  button("connect").hidden = result.connected;
  button("disconnect").hidden = !result.connected;
  current = result.bindings.find(
    (b) => b.tab_id === site?.tabId && b.window_id === site?.windowId,
  );
  node("headline").textContent = current ? "Assigned to Orbit" : "Use this tab";
  node("origin").textContent =
    site?.origin ?? "Choose a web page to get started.";
  node("help").textContent = current
    ? "Keep using other tabs. Click or type on this page to take over, or release it here."
    : "Allow Orbit to read and act here on this website. You can release this tab at any time.";
  button("assign").textContent = current
    ? "Take over this tab"
    : "Assign this tab";
  button("assign").dataset.active = String(!!current);
  button("assign").disabled = !site;
  const recording = current && result.learning?.includes(current.id);
  const authorised = current && result.ready?.includes(current.id);
  node("tools").hidden = !current || !!recording;
  node("lesson").hidden = !current || !!result.review;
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
  else if (site) void request({ type: "assign", site });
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

// The assignment UI is the sole reader of the active tab. The worker uses
// only the captured tab and window IDs after this one explicit selection.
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
