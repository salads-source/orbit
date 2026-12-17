"use strict";

const panel = document.getElementById("panel");
const report = document.getElementById("report");
let airborne = false;

panel.addEventListener("click", async (event) => {
  const heading = event.target.closest("button");
  if (airborne || !heading || !panel.contains(heading)) return;
  airborne = true;
  try {
    const response = await fetch("/play", {
      method: "POST",
      credentials: "omit",
      redirect: "error",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ choice: heading.value }),
    });
    if (!response.ok) throw new Error();
    const update = await response.json();
    const template = document.createElement("template");
    template.innerHTML = update.panel;
    panel.replaceChildren(template.content);
    report.textContent = update.report;
    airborne = false;
  } catch {
    document.getElementById("failure").hidden = false;
  }
});
