"use strict";

const article = document.querySelector("article");
let pending = false;
article.addEventListener("click", async (event) => {
  const button = event.target.closest("button");
  if (pending || !button || !article.contains(button)) return;
  pending = true;
  try {
    const response = await fetch(location.pathname, {
      method: "POST",
      headers: { "Content-Type": "text/plain" },
      body: button.value,
      credentials: "omit",
      redirect: "error",
    });
    if (!response.ok) throw new Error();
    const result = await response.json();
    const fragment = document.createElement("template");
    fragment.innerHTML = result.panel;
    article.replaceChildren(fragment.content);
    pending = false;
  } catch {
    document.querySelector("[role=alert]").hidden = false;
  }
});
