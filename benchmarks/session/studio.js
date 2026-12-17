"use strict";

const panel = document.getElementById("panel");
const statusLine = document.getElementById("status");
let pending = false;

panel.addEventListener("click", async (event) => {
  const control = event.target.closest("button");
  if (pending || !control || !panel.contains(control)) return;
  pending = true;
  try {
    // Leave the document still until a complete update arrives. A spinner,
    // disabled button or unrelated clock must not serve as success evidence.
    const response = await fetch(location.pathname, {
      method: "POST",
      credentials: "omit",
      redirect: "error",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        control: control.value,
        text: panel.querySelector("input")?.value ?? "",
      }),
    });
    if (!response.ok) throw new Error();
    const result = await response.json();
    const next = document.createElement("template");
    next.innerHTML = result.panel;
    panel.replaceChildren(next.content);
    statusLine.textContent = result.status;
    pending = false;
  } catch {
    // Never repeat an ambiguous commitment.
    document.getElementById("problem").hidden = false;
  }
});
