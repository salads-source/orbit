// A fixed CDP function declaration. Parameters arrive as JSON values. This runs
// only in a Chrome isolated world and never exposes an API to the page.
function orbitPage(command) {
  "use strict";
  // A busy background renderer can receive a CDP call long after issuance.
  // Fail inside the target as well as at the dispatcher before mutating.
  const expired = () =>
    !Number.isSafeInteger(command.deadline) || Date.now() >= command.deadline;
  if (
    ((command.action || command.downloadURL) && expired()) ||
    window !== window.top ||
    location.origin !== command.origin ||
    location.username ||
    location.password ||
    !document.body
  )
    return { code: "lost" };

  // A distinct popup-only action with user-supplied URL. Never expose the
  // downloads API or pass a browser userGesture override.
  if (command.downloadURL) {
    const url = new URL(command.downloadURL);
    if (
      url.origin !== location.origin ||
      url.username ||
      url.password ||
      !["http:", "https:"].includes(url.protocol)
    )
      return { code: "denied" };
    for (const anchor of document.querySelectorAll("a[download][href]")) {
      if (
        !(anchor instanceof HTMLAnchorElement) ||
        anchor.href !== url.href ||
        !anchor.checkVisibility({
          visibilityProperty: true,
          opacityProperty: true,
        })
      )
        continue;
      const rect = anchor.getBoundingClientRect();
      if (
        rect.width <= 0 ||
        rect.height <= 0 ||
        rect.x < 0 ||
        rect.y < 0 ||
        rect.right > innerWidth ||
        rect.bottom > innerHeight ||
        !anchor.contains(
          document.elementFromPoint(
            rect.x + rect.width / 2,
            rect.y + rect.height / 2,
          ),
        )
      )
        continue;
      const file = document.createElement("a");
      file.href = url.href;
      file.download = "";
      file.rel = "noreferrer noopener";
      if (expired()) return { code: "lost" };
      file.click();
      return { requested: true };
    }
    return { code: "denied" };
  }

  const scope = globalThis;
  if (command.dispose) {
    const state = scope.orbitState;
    if (!state || state.signal !== command.signal) return { code: "lost" };
    state.stopRecording?.();
    state.listener.abort();
    delete scope.orbitState;
    return { verified: true };
  }
  if (!scope.orbitState) {
    const state = {
      signal: command.signal,
      listener: new AbortController(),
      nodes: new WeakMap(),
      sequence: 0,
      interrupted: false,
      nonce: Array.from(crypto.getRandomValues(new Uint32Array(4))).join("-"),
    };
    scope.orbitState = state;
    const interrupt = (event) => {
      if (!event.isTrusted || state.interrupted || state.stopRecording) return;
      state.interrupted = true;
      state.listener.abort();
      // Never read or record individual keys or entered text.
      const notify = scope[state.signal];
      if (typeof notify === "function") notify("intervention");
    };
    for (const type of [
      "pointerdown",
      "keydown",
      "beforeinput",
      "wheel",
      "paste",
      "touchstart",
    ])
      document.addEventListener(type, interrupt, {
        capture: true,
        passive: true,
        signal: state.listener.signal,
      });
  }
  const state = scope.orbitState;
  if (command.stopRecording) {
    if (!state.stopRecording) return { code: "lost" };
    state.stopRecording();
    return { verified: true };
  }
  if (state.interrupted || state.stopRecording) return { code: "lost" };
  if (command.monitor) return { verified: true };
  if (document.readyState === "loading") return { code: "stale" };

  const width = innerWidth,
    height = innerHeight;
  if (!width || !height) return { code: "lost" };
  // Resolve at most four weak handles from the immediately preceding DOM
  // scan. The controller cannot pass selectors or inspect other AX nodes.
  function eligible(el) {
    return (
      el.matches("input[type=range],meter,progress,summary,select[multiple]") &&
      !el.hasAttribute("role") &&
      !sensitive(el)
    );
  }
  if (command.axNode) {
    const held = state.ax;
    if (!held || held.fingerprint !== command.fingerprint) return null;
    const el = held.nodes.get(command.axNode)?.deref();
    held.nodes.delete(command.axNode);
    if (
      !el?.isConnected ||
      !eligible(el) ||
      el.closest("[hidden],[inert],[aria-hidden=true]") ||
      !el.checkVisibility({ visibilityProperty: true, opacityProperty: true })
    )
      return null;
    const box = el.getBoundingClientRect();
    if (
      box.width <= 0 ||
      box.height <= 0 ||
      box.right <= 0 ||
      box.bottom <= 0 ||
      box.top >= height ||
      box.left >= width
    )
      return null;
    return el;
  }
  state.ax = undefined;
  const compact = (text) =>
    String(text || "")
      .replace(/\s+/g, " ")
      .trim()
      .slice(0, 450);

  // Opaque refs avoid copying page labels into an element ID. Four independent
  // accumulators make accidental collisions unlikely. Identity is additionally
  // validated with a per-document node nonce before each mutation.
  function digest(value) {
    const lanes = [2166136261, 33295837, 2435622831, 377312193];
    for (let i = 0; i < value.length; i++) {
      const n = value.charCodeAt(i);
      lanes[0] = Math.imul(lanes[0] ^ n, 16777619);
      lanes[1] = Math.imul(lanes[1] ^ n, 2246822507);
      lanes[2] = Math.imul(lanes[2] + n, 3266489909);
      lanes[3] = Math.imul(lanes[3] + n, 668265263);
    }
    return lanes.map((n) => (n >>> 0).toString(16).padStart(8, "0")).join("");
  }
  function roleOf(el) {
    const explicit = el.getAttribute("role");
    if (explicit && /^[a-z-]{1,32}$/.test(explicit)) return explicit;
    const tags = {
      A: "link",
      BUTTON: "button",
      TEXTAREA: "textbox",
      SELECT: "combobox",
      TABLE: "table",
      TH: "columnheader",
      TD: "cell",
      IMG: "image",
      LABEL: "label",
    };
    if (el instanceof HTMLInputElement) {
      if (["button", "submit", "reset", "image"].includes(el.type))
        return "button";
      if (["radio", "checkbox", "range"].includes(el.type)) return el.type;
      return "textbox";
    }
    if (el.isContentEditable) return "textbox";
    if (/^H[1-6]$/.test(el.tagName)) return "heading";
    return tags[el.tagName] || "text";
  }
  function sensitive(el) {
    const field =
      el instanceof HTMLInputElement ||
      el instanceof HTMLTextAreaElement ||
      el instanceof HTMLSelectElement ||
      el.isContentEditable;
    if (!field) return false;
    const attributes = [
      "type",
      "autocomplete",
      "name",
      "id",
      "aria-label",
      "placeholder",
    ];
    return (
      /password|passcode|passphrase|secret|private[-_ ]?key|cc-|credit|card.number|cvv|otp|one-time-code|auth[-_ ]?(token|code)|api[-_ ]?key|cvc|pin[-_ ]?code/i.test(
        attributes.map((x) => el.getAttribute(x)).join(" "),
      ) || getComputedStyle(el).webkitTextSecurity !== "none"
    );
  }
  function labelOf(el, role, protect) {
    if (protect) return "";
    const label = compact(
      el.getAttribute("aria-label") ||
        el.getAttribute("alt") ||
        el.getAttribute("title") ||
        el.getAttribute("placeholder"),
    );
    const editable =
      el instanceof HTMLInputElement ||
      el instanceof HTMLTextAreaElement ||
      el instanceof HTMLSelectElement ||
      el.isContentEditable;
    if (editable) {
      let value = el.isContentEditable ? el.textContent : el.value;
      if (role === "checkbox" || role === "radio")
        value = el.checked ? "checked" : "unchecked";
      if (el instanceof HTMLSelectElement)
        value = el.selectedOptions[0]?.text || "";
      return [label, compact(value)].filter(Boolean).join(": ");
    }
    if (label) return label;
    return compact(
      Array.from(el.childNodes)
        .filter((n) => n.nodeType === Node.TEXT_NODE)
        .map((n) => n.nodeValue)
        .join(" "),
    );
  }
  function refFor(el, role, label, protect) {
    if (command.fixture && /^[a-zA-Z][\w-]{0,60}$/.test(el.id)) return el.id;
    const attributes = [
      "id",
      "name",
      "data-testid",
      "aria-label",
      "type",
      "autocomplete",
    ];
    const signature = attributes.map((a) => el.getAttribute(a) || "");
    const anchors = [];
    for (
      let node = el.parentElement;
      node && anchors.length < 4;
      node = node.parentElement
    ) {
      const anchor =
        node.id ||
        node.getAttribute("data-testid") ||
        node.getAttribute("role");
      if (anchor) anchors.push([node.tagName, anchor]);
    }
    const stable = !!(
      el.id ||
      el.getAttribute("data-testid") ||
      el.getAttribute("name")
    );
    const hint =
      role === "textbox" || role === "combobox" || protect || stable
        ? ""
        : label;
    return (
      "e_" +
      digest(
        JSON.stringify([
          location.origin,
          el.tagName,
          role,
          signature,
          anchors,
          hint,
        ]),
      )
    );
  }
  const baseTarget =
    document.querySelector("base[target]")?.getAttribute("target") || "";
  const scoped = (address) => {
    try {
      const url = new URL(address, document.baseURI);
      return (
        url.origin === command.origin &&
        !url.username &&
        !url.password &&
        ["http:", "https:"].includes(url.protocol)
      );
    } catch {
      return false;
    }
  };
  // Account for clicks on descendants of links, submit buttons and labels.
  // Addresses are local fingerprint inputs only. Never attach them to a row.
  function destinations(el) {
    const link = el.closest("a[href],area[href]");
    const control =
      el.closest("button,input,select,textarea") ||
      el.closest("label")?.control ||
      el;
    const form =
      control.form instanceof HTMLFormElement
        ? control.form
        : el.closest("form");
    const attr = (name) => Element.prototype.getAttribute.call(form, name);
    return {
      form,
      scope: {
        href: link?.getAttribute("href"),
        download: link?.hasAttribute("download"),
        target: link && (link.getAttribute("target") || baseTarget),
        // Enter can submit the form without a submitter. Both possible
        // destinations must stay in scope, including for associated controls.
        action: form && (attr("action") || location.href),
        override: form && control.getAttribute("formaction"),
        formTarget: form && (attr("target") || baseTarget),
        submitTarget: form && control.getAttribute("formtarget"),
      },
    };
  }
  function writeRestriction(destination) {
    const {
      href,
      download,
      target,
      action,
      override,
      formTarget,
      submitTarget,
    } = destination;
    if (href != null) {
      if (!scoped(href)) return "external_link";
      if (download) return "download";
      if (target && target.toLowerCase() !== "_self") return "new_context";
    }
    if (
      action &&
      (!scoped(action) ||
        (override && !scoped(override)) ||
        (formTarget && formTarget.toLowerCase() !== "_self") ||
        submitTarget)
    )
      return "unsafe_form";
  }
  const rows = [],
    counts = new Map(),
    controls = new Map();
  const walker = document.createTreeWalker(
    document.body,
    NodeFilter.SHOW_ELEMENT,
  );
  let walked = 0;
  for (
    let node = walker.nextNode();
    node && rows.length < 280 && walked++ < 12000;
    node = walker.nextNode()
  ) {
    const el = node;
    if (
      !(el instanceof HTMLElement) ||
      el.matches("script,style,template,noscript,option") ||
      el.closest("[hidden],[inert],[aria-hidden=true]") ||
      el.parentElement?.closest("[contenteditable=true]")
    )
      continue;
    const rect = el.getBoundingClientRect();
    if (
      rect.width <= 0 ||
      rect.height <= 0 ||
      rect.right <= 0 ||
      rect.bottom <= 0 ||
      rect.top >= height ||
      rect.left >= width
    )
      continue;
    if (
      !el.checkVisibility({ visibilityProperty: true, opacityProperty: true })
    )
      continue;
    const role = roleOf(el);
    const protect = sensitive(el);
    // Recording never samples field contents, page labels or keyboard data.
    const text = command.learning ? "" : labelOf(el, role, protect);
    if (
      !text &&
      !protect &&
      role === "text" &&
      !(command.learning && el.id) &&
      !el.matches("a,button,input,select,textarea,[tabindex]")
    )
      continue;
    const ref = refFor(el, role, text, protect);
    counts.set(ref, (counts.get(ref) || 0) + 1);
    if (!state.nodes.has(el)) state.nodes.set(el, ++state.sequence);
    const serial = state.nodes.get(el);
    const x = Math.max(0, Math.floor(rect.x)),
      y = Math.max(0, Math.floor(rect.y));
    const bounds = {
      x,
      y,
      width: Math.min(width, Math.ceil(rect.right)) - x,
      height: Math.min(height, Math.ceil(rect.bottom)) - y,
    };
    rows.push({
      el,
      serial,
      item: { id: ref, role, text, bounds, sensitive: protect },
    });
  }
  const revision = [document.baseURI, baseTarget];
  for (const { el, serial, item } of rows) {
    if (counts.get(item.id) !== 1) {
      // Never persist an ambiguous identity across page loads or node reuse.
      item.id = "tmp_" + digest(state.nonce + serial);
    }
    const destination = destinations(el).scope;
    const restriction = writeRestriction(destination);
    if (restriction) item.write_restriction = restriction;
    revision.push([
      serial,
      el.tagName,
      el.getAttribute("type"),
      el.hasAttribute("multiple"),
      el.hasAttribute("open"),
      destination,
      el.disabled,
      el.readOnly,
      el.getAttribute("aria-disabled"),
      el.getAttribute("aria-checked"),
      el.getAttribute("aria-expanded"),
      el.getAttribute("aria-pressed"),
    ]);
    controls.set(item.id, el);
  }
  if (command.learning) {
    const { masks, hidden_ids, expires_ms } = command.learning;
    const notify = scope[command.signal];
    const originalURL = location.href;
    if (typeof notify !== "function" || expires_ms <= Date.now())
      return { code: "denied" };
    const initial = new Map(rows.map(({ el, item }) => [el, item]));
    const valid = (el) => {
      const item = initial.get(el);
      return (
        !!item &&
        item.id.startsWith("e_") &&
        el.isConnected &&
        !!el.id &&
        document.getElementById(el.id) === el &&
        el.checkVisibility({
          visibilityProperty: true,
          opacityProperty: true,
        }) &&
        roleOf(el) === item.role &&
        refFor(el, item.role, "", sensitive(el)) === item.id
      );
    };
    const hidden = hidden_ids.map((id) => controls.get(id));
    if (!hidden.every(valid)) return { code: "denied" };
    const controller = new AbortController();
    const timeout = setTimeout(
      invalidate,
      Math.max(0, expires_ms - Date.now()),
    );
    state.stopRecording = () => {
      controller.abort();
      clearTimeout(timeout);
      delete state.stopRecording;
    };
    function invalidate() {
      if (!state.stopRecording) return;
      state.stopRecording();
      notify("intervention");
    }
    const intersects = (a, b) =>
      a.x < b.x + b.width &&
      a.y < b.y + b.height &&
      b.x < a.x + a.width &&
      b.y < a.y + a.height;
    let previous = "";
    let count = 0;
    function demonstration(event) {
      if (!event.isTrusted || !state.stopRecording) return;
      if (
        expires_ms <= Date.now() ||
        location.href !== originalURL ||
        !hidden.every(valid)
      )
        return invalidate();
      if (!(event.target instanceof HTMLElement)) return;
      const el = event.target.closest("button,input,select,textarea");
      if (
        !el ||
        !valid(el) ||
        sensitive(el) ||
        el.matches(":disabled,[readonly]")
      )
        return;
      const { id, role } = initial.get(el);
      let action;
      if (
        event.type === "click" &&
        ["button", "checkbox", "radio"].includes(role)
      )
        action = "click";
      else if (
        event.type === "input" &&
        role === "textbox" &&
        el.matches(
          'textarea,input[type="text"],input[type="search"],input:not([type])',
        )
      )
        action = "type";
      else if (event.type === "change" && role === "combobox")
        action = "select";
      else return;
      const rect = el.getBoundingClientRect();
      if (
        rect.width <= 0 ||
        rect.height <= 0 ||
        rect.top < 0 ||
        rect.left < 0 ||
        rect.right > innerWidth ||
        rect.bottom > innerHeight ||
        hidden.some((node) => intersects(rect, node.getBoundingClientRect())) ||
        masks.some((mask) => intersects(rect, mask))
      )
        return;
      // Collapse per-character input events inside the page. Never transmit
      // the field length, value, key identity, or individual keystroke timing.
      if (action === "type" && previous === id) return;
      previous = id;
      if (++count > 32) return invalidate();
      notify(
        JSON.stringify({
          action,
          id,
          role,
          bounds: {
            x: rect.x / innerWidth,
            y: rect.y / innerHeight,
            width: rect.width / innerWidth,
            height: rect.height / innerHeight,
          },
        }),
      );
    }
    for (const type of ["click", "input", "change"])
      document.addEventListener(type, demonstration, {
        capture: true,
        passive: true,
        signal: controller.signal,
      });
    window.addEventListener("pagehide", invalidate, {
      once: true,
      signal: controller.signal,
    });
    return { verified: true };
  }
  const elements = rows.map((row) => row.item);
  const fingerprint = digest(
    JSON.stringify([
      state.nonce,
      location.href,
      width,
      height,
      devicePixelRatio,
      visualViewport?.scale,
      visualViewport?.pageLeft,
      visualViewport?.pageTop,
      scrollX,
      scrollY,
      revision,
      elements,
    ]),
  );
  if (command.fingerprint && command.fingerprint !== fingerprint)
    return { code: "stale" };
  if (!command.action) {
    const framed = !!document.querySelector(
      "iframe,frame,embed,object,portal,fencedframe",
    );
    const result = { width, height, elements, fingerprint, framed };
    const candidates =
      command.inspectAX || command.axRoles
        ? rows.filter(({ el }) => eligible(el)).slice(0, 4)
        : [];
    if (candidates.length && !command.fingerprint && command.inspectAX) {
      state.ax = {
        fingerprint,
        nodes: new Map(
          candidates.map(({ item, el }) => [item.id, new WeakRef(el)]),
        ),
      };
      result.ax = [...state.ax.nodes.keys()];
    }
    if (command.axRoles && command.fingerprint === fingerprint) {
      // No accessibility names, descriptions, values or additional entries.
      for (const { item, el } of candidates) {
        const role = command.axRoles[item.id];
        if (el.tagName === "INPUT" && role === "slider") item.role = "slider";
        if (el.tagName === "METER" && role === "meter") item.role = "meter";
        if (el.tagName === "PROGRESS" && role === "progressbar")
          item.role = "progressbar";
        if (el.tagName === "SELECT" && role === "listbox")
          item.role = "listbox";
        if (
          el.tagName === "SUMMARY" &&
          ["DisclosureTriangle", "button"].includes(role)
        )
          item.role = "button";
      }
    }
    return result;
  }

  // Validate and act synchronously in this single JS turn. No untrusted
  // selector or document script is ever evaluated from a model response.
  if (expired()) return { code: "lost" };
  const { action, target, value } = command.action;
  const denied = { code: "denied" };
  const changed = { accepted: true };
  const ok = { verified: true };
  const el = controls.get(target?.id);
  if (target && (target.type !== "element" || !el || sensitive(el)))
    return denied;
  if (action === "read" || action === "extract" || action === "wait")
    return elements.length ? ok : denied;
  if (action === "scroll") {
    if (!["up", "down"].includes(value)) return denied;
    const initial = scrollY;
    scrollBy({
      top: Math.floor(height * (value === "down" ? 0.65 : -0.65)),
      behavior: "instant",
    });
    return scrollY !== initial ? ok : { code: "uncertain" };
  }
  if (action === "navigate") {
    const url = new URL(value);
    if (
      url.origin !== command.origin ||
      url.username ||
      url.password ||
      !["https:", "http:"].includes(url.protocol)
    )
      return denied;
    location.assign(url.href);
    return changed;
  }
  if (!el) return denied;
  if (action === "highlight")
    return { highlight: elements.find((e) => e.id === target.id).bounds };
  if (el.matches(":disabled,[readonly],[aria-disabled=true]")) return denied;
  const {
    x,
    y,
    width: w,
    height: h,
  } = elements.find((e) => e.id === target.id).bounds;
  const topElement = document.elementFromPoint(x + w / 2, y + h / 2);
  if (!topElement || !el.contains(topElement)) return { code: "stale" };
  const { form, scope: destination } = destinations(el);
  if (writeRestriction(destination)) return denied;
  if (
    el.matches("input[type=file],input[type=hidden],input[type=password]") ||
    el
      .closest("label")
      ?.control?.matches("input[type=file],input[type=password]")
  )
    return denied;

  if (expired()) return { code: "lost" };
  switch (action) {
    case "click":
      el.click();
      return changed;
    case "double_click":
      el.dispatchEvent(
        new MouseEvent("dblclick", {
          bubbles: true,
          cancelable: true,
          detail: 2,
        }),
      );
      return changed;
    case "type": {
      if (typeof value !== "string") return denied;
      if (
        el instanceof HTMLTextAreaElement ||
        (el instanceof HTMLInputElement &&
          ["text", "search", "email", "url", "tel", "number"].includes(el.type))
      ) {
        el.value = value;
      } else if (el.isContentEditable && !el.children.length) {
        el.textContent = value;
      } else return denied;
      el.dispatchEvent(
        new InputEvent("input", {
          bubbles: true,
          inputType: "insertText",
          data: value,
        }),
      );
      el.dispatchEvent(new Event("change", { bubbles: true }));
      return (el.isContentEditable ? el.textContent : el.value) === value &&
        el.isConnected
        ? ok
        : { code: "uncertain" };
    }
    case "select": {
      if (!(el instanceof HTMLSelectElement)) return denied;
      const options = [...el.options].filter(
        (o) => !o.disabled && (o.value === value || o.text === value),
      );
      if (options.length !== 1) return denied;
      el.value = options[0].value;
      el.dispatchEvent(new Event("input", { bubbles: true }));
      el.dispatchEvent(new Event("change", { bubbles: true }));
      return options[0].selected && el.isConnected ? ok : { code: "uncertain" };
    }
    case "press":
      if (value === "Enter" && form && el instanceof HTMLInputElement) {
        form.requestSubmit();
      } else if (
        [
          "Enter",
          "Escape",
          "ArrowDown",
          "ArrowUp",
          "ArrowLeft",
          "ArrowRight",
        ].includes(value)
      ) {
        for (const type of ["keydown", "keyup"]) {
          el.dispatchEvent(
            new KeyboardEvent(type, {
              key: value,
              bubbles: true,
              cancelable: true,
            }),
          );
        }
      } else return denied;
      return changed;
    default:
      return denied;
  }
}
