"use strict";

const sheet = document.getElementById("sheet");
const statusLine = document.getElementById("notice");
let pending = false;

async function change(button) {
  if (pending || !button || !sheet.contains(button)) return;
  pending = true;
  try {
    const response = await fetch("change", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        control: button.id,
        text: sheet.querySelector("input")?.value ?? "",
      }),
    });
    if (!response.ok) throw Error();
    const update = await response.json();
    const template = document.createElement("template");
    template.innerHTML = update.content;
    sheet.replaceChildren(template.content);
    statusLine.textContent = update.notice;
    pending = false;
  } catch {
    const error = document.getElementById("problem");
    error.textContent = "The view could not be refreshed. Reload to see current changes.";
    error.hidden = false;
  }
}

sheet.addEventListener("click", (event) => {
  const button = event.target.closest('button[type="button"]');
  if (button) change(button);
});

sheet.addEventListener("submit", (event) => {
  event.preventDefault();
  change(event.submitter);
});
