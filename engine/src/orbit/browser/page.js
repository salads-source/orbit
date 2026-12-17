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
    location.password
  )
    return { code: "lost" };
  // A newly committed document can still be parsing its head. Retry a
  // read-only probe there, never a write or a document that finished empty.
  if (!document.body)
    return {
      code:
        document.readyState === "loading" &&
        !command.action &&
        !command.downloadURL
          ? "stale"
          : "lost",
    };

  // This is a read-only visibility predicate in the renderer. Repeat it
  // synchronously in the dispatch turn. A hidden hint in the AX tree, or
  // a stale screenshot, cannot start or restart an activity.
  function permitsCue(started) {
    const body = document.body;
    if (document.hidden || document.getElementsByTagName("*").length > 1500)
      return false;
    const text = body.innerText;
    if (
      text.length > 24000 ||
      /\b(?:game over|press .{1,20} to (?:restart|resume)|play again|try again)\b/i.test(
        text,
      )
    )
      return false;
    if (started) return true;
    const hint =
      /^(?:press|use|hit|tap) (?:any |an? |one |the |your )?(?:directional |keyboard )?arrow(?: keys?|s)? to (?:start|begin|play)(?: the game)?[.!]?$/i;
    function painted(element, box) {
      const style = getComputedStyle(element);
      const color =
        element instanceof SVGElement
          ? style.fill
          : style.webkitTextFillColor || style.color;
      if (
        !color.startsWith("rgb(") ||
        parseFloat(style.fontSize) < 8 ||
        (element instanceof SVGElement && Number(style.fillOpacity) < 0.65) ||
        box.width < 2 ||
        box.height < 8 ||
        box.x < 0 ||
        box.y < 0 ||
        box.right > innerWidth + 1 ||
        box.bottom > innerHeight + 1
      )
        return false;
      let opacity = 1;
      for (let p = element; p; p = p.parentElement) {
        const layer = getComputedStyle(p);
        opacity *= Number(layer.opacity);
        if (
          opacity < 0.65 ||
          layer.filter !== "none" ||
          layer.maskImage !== "none"
        )
          return false;
        if (layer.backgroundColor.startsWith("rgb(")) {
          if (layer.backgroundColor === color) return false;
          break;
        }
      }
      for (const ratio of [0.15, 0.5, 0.85]) {
        const hit = document.elementFromPoint(
          box.left + box.width * ratio,
          box.top + box.height / 2,
        );
        if (!hit || !element.contains(hit)) return false;
      }
      // A painted overlay with pointer events disabled is absent from hit
      // testing. Withhold ambiguous text even when it is visible to AX.
      for (const other of body.querySelectorAll("*")) {
        if (other.contains(element) || element.contains(other)) continue;
        const layer = getComputedStyle(other);
        if (
          layer.pointerEvents !== "none" ||
          (layer.backgroundColor === "rgba(0, 0, 0, 0)" &&
            layer.backgroundImage === "none" &&
            layer.backdropFilter === "none" &&
            !other.matches(
              "img,canvas,iframe,video,object,embed,svg rect,svg image",
            ))
        )
          continue;
        const r = other.getBoundingClientRect();
        if (
          r.left < box.right &&
          r.right > box.left &&
          r.top < box.bottom &&
          r.bottom > box.top
        )
          return false;
      }
      return true;
    }
    let found = null;
    for (const element of body.querySelectorAll("*")) {
      if (
        !(element instanceof HTMLElement) ||
        !element.checkVisibility({
          opacityProperty: true,
          visibilityProperty: true,
        })
      )
        continue;
      const label = element.innerText.trim().replace(/\s+/g, " ");
      if (!hint.test(label) || element.querySelector("svg")) continue;
      const range = document.createRange();
      const walker = document.createTreeWalker(element, NodeFilter.SHOW_TEXT);
      let joined = "";
      let visible = true;
      for (let node = walker.nextNode(); node; node = walker.nextNode()) {
        joined += node.textContent;
        if (!node.textContent.trim()) continue;
        range.selectNodeContents(node);
        if (
          !node.parentElement.checkVisibility({
            opacityProperty: true,
            visibilityProperty: true,
          }) ||
          !painted(node.parentElement, range.getBoundingClientRect())
        ) {
          visible = false;
          break;
        }
      }
      if (!visible || !hint.test(joined.trim().replace(/\s+/g, " "))) continue;
      if (found && !found.contains(element)) return false;
      found = element;
    }
    // SVG keyboard hints frequently use one centered text node per line,
    // with an inaccessible extra line for touch input. Only join adjacent
    // painted lines from the same drawing, in reading order.
    for (const drawing of body.querySelectorAll("svg")) {
      const lines = Array.from(drawing.querySelectorAll("text")).filter(
        (n) =>
          n.ownerSVGElement === drawing &&
          n.checkVisibility({
            opacityProperty: true,
            visibilityProperty: true,
          }),
      );
      if (lines.length > 32) return false;
      for (const [i, first] of lines.entries()) {
        const line = first.textContent.trim().replace(/\s+/g, " ");
        const box = first.getBoundingClientRect();
        if (!hint.test(line)) {
          const next = lines[i + 1];
          if (!next || !hint.test(line + " " + next.textContent.trim()))
            continue;
          const b = next.getBoundingClientRect();
          if (
            b.top < box.bottom - 2 ||
            b.top > box.bottom + box.height ||
            b.right < box.left ||
            b.left > box.right ||
            !painted(next, b)
          )
            continue;
        }
        if (!painted(first, box)) continue;
        if (found) return false;
        found = first;
      }
    }
    return found !== null;
  }
  if (command.cueProbe) return { canStart: permitsCue(false) };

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
  if (
    command.rearm &&
    command.monitor &&
    command.keep &&
    scope.orbitState?.interrupted
  ) {
    if (scope.orbitState.signal !== command.signal || expired())
      return { code: "lost" };
    scope.orbitState.listener.abort();
    delete scope.orbitState;
  }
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
      keep: command.keep === true,
      nodes: new WeakMap(),
      sequence: 0,
      interrupted: false,
      nonce: Array.from(crypto.getRandomValues(new Uint32Array(4))).join("-"),
    };
    scope.orbitState = state;
    const interrupt = (event) => {
      if (!event.isTrusted || state.interrupted || state.stopRecording) return;
      // A shortcut used to switch apps can deliver just the modifier to the
      // old tab. Never forward a key code, character or entered text.
      if (
        state.keep &&
        event.type === "keydown" &&
        /^(?:Meta|Control|Alt|Shift)(?:Left|Right)$/.test(event.code)
      )
        return;
      state.interrupted = true;
      delete state.pending;
      state.listener.abort();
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
  // Only a follow-up probe of this particular dispatch may use the baseline.
  // A normal observation, another action or a disposed world ends the check.
  if (!command.probe) delete state.pending;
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
  const concealed =
    '[hidden],[inert],[aria-hidden="true" i],script,style,template,noscript,option';
  const editing = '[contenteditable]:not([contenteditable="false" i])';
  const boundary =
    'a,area,label,button,form,input,select,textarea,summary,[role="link"],[role="button"]';
  const embedded = "iframe,frame,embed,object,portal,fencedframe,foreignObject";
  const svgRoles = new Set([
    "button",
    "checkbox",
    "switch",
    "radio",
    "tab",
    "option",
    "menuitem",
    "menuitemcheckbox",
    "menuitemradio",
    "treeitem",
  ]);
  const widget =
    boundary +
    ",[tabindex],[onclick]," +
    Array.from(svgRoles, (name) => "[role=" + name + "]").join(",");
  function visible(el) {
    return (
      !el.closest(concealed) &&
      !el.parentElement?.closest(editing) &&
      el.checkVisibility({ visibilityProperty: true, opacityProperty: true })
    );
  }
  function safeHost(host) {
    // A shadow child cannot use closest() to discover an enclosing form,
    // label or link outside its tree. Do not cross such a boundary.
    return (
      !host.closest(concealed + "," + boundary + "," + editing) &&
      !host.assignedSlot &&
      !host.closest("[disabled],[aria-disabled=true i]")
    );
  }
  function ancestry(el) {
    const hosts = [];
    let root = el.getRootNode();
    while (root instanceof ShadowRoot) {
      if (root.mode !== "open" || hosts.length >= 6 || !safeHost(root.host))
        return null;
      hosts.push(root.host);
      root = root.host.getRootNode();
    }
    return root === document ? hosts : null;
  }

  // A matching rectangle in a shadow tree is insufficient. Check that the
  // same host is topmost in each enclosing tree at the point being used.
  function hit(el, x, y) {
    const hosts = ancestry(el);
    if (!hosts) return false;
    for (const host of hosts)
      if (host.getRootNode().elementFromPoint(x, y) !== host) return false;
    const top = el.getRootNode().elementFromPoint(x, y);
    return !!top && el.contains(top);
  }

  // A wrapped inline link's bounding box can be centered between lines.
  // Only accept a real gap between rows of one plain anchor. Never search
  // for a free point around an obstruction, clip or nested control.
  function wrappedLink(el, x, y) {
    if (
      !(el instanceof HTMLAnchorElement) ||
      !el.hasAttribute("href") ||
      el.getRootNode() !== document ||
      el.childElementCount ||
      el.isContentEditable ||
      el.matches("[role]:not([role=link])") ||
      !el.parentElement ||
      el.parentElement.closest(widget + "," + editing) ||
      document.elementFromPoint(x, y) !== el.parentElement ||
      getComputedStyle(el).display !== "inline"
    )
      return;
    const lines = el.getClientRects();
    if (lines.length < 2 || lines.length > 16) return;
    let depth = 0;
    for (let node = el; node; node = node.parentElement)
      if (++depth > 128 || ambiguousPaint(getComputedStyle(node))) return;
    const clip = clipFor(el);
    let bottom = 0;
    for (const line of lines) {
      if (
        line.top < bottom ||
        (y >= line.top && y <= line.bottom) ||
        line.width < 3 ||
        line.height < 3 ||
        !within(line, clip) ||
        !within(line, viewport)
      )
        return;
      bottom = line.bottom;
      // Require the anchor itself at the center and near all four edges
      // of every line, even though dispatch uses the original DOM handle.
      for (const px of [line.left + 1, line.x + line.width / 2, line.right - 1])
        for (const py of [line.top + 1, line.y + line.height / 2, bottom - 1])
          if (document.elementFromPoint(px, py) !== el) return;
    }
    if (y > lines[0].bottom && y < lines[lines.length - 1].top) return lines[0];
  }

  function serialOf(el) {
    if (!state.nodes.has(el)) state.nodes.set(el, ++state.sequence);
    return state.nodes.get(el);
  }

  // A row inside overflow:auto may be entirely inside the window yet
  // outside its panel. Work in viewport points, memoising each ancestor's
  // clip once per scan. Never walk from a component into a projected slot.
  const root = document.scrollingElement;
  const pageStyle = getComputedStyle(document.documentElement);
  const bodyPropagates = pageStyle.overflowY === "visible";
  const rootOverflow = bodyPropagates
    ? getComputedStyle(document.body).overflowY
    : pageStyle.overflowY;
  const viewport = { left: 0, top: 0, right: width, bottom: height };
  const clips = new WeakMap();
  function parentOf(el) {
    return el.parentElement || el.getRootNode().host;
  }
  function clipFor(el) {
    let node = parentOf(el);
    const owners = [];
    while (
      node &&
      node !== document.documentElement &&
      node !== root &&
      !(node === document.body && bodyPropagates) &&
      !clips.has(node)
    ) {
      if (owners.length >= 128) return null;
      owners.push(node);
      node = parentOf(node);
    }
    let clip = clips.get(node) || viewport;
    for (const owner of owners.reverse()) {
      if (owner instanceof HTMLElement) {
        const s = getComputedStyle(owner);
        const x = s.overflowX !== "visible",
          y = s.overflowY !== "visible";
        if ((x || y) && s.display !== "contents" && s.display !== "inline") {
          const r = owner.getBoundingClientRect();
          const sx = r.width / (owner.offsetWidth || 1);
          const sy = r.height / (owner.offsetHeight || 1);
          const left = r.x + owner.clientLeft * sx;
          const top = r.y + owner.clientTop * sy;
          clip = {
            left: x ? Math.max(clip.left, left) : clip.left,
            top: y ? Math.max(clip.top, top) : clip.top,
            right: x
              ? Math.min(clip.right, left + owner.clientWidth * sx)
              : clip.right,
            bottom: y
              ? Math.min(clip.bottom, top + owner.clientHeight * sy)
              : clip.bottom,
          };
        }
      }
      clips.set(owner, clip);
    }
    return clip;
  }
  function within(r, box) {
    return (
      box &&
      r.left >= box.left &&
      r.top >= box.top &&
      r.right <= box.right &&
      r.bottom <= box.bottom
    );
  }

  // Resolve only identifiers, never a page-provided selector. Duplicate
  // references cannot name an element across observations or components.
  function unique(root, id) {
    if (!id || id.length > 128 || /[\u0000-\u0020]/.test(id)) return null;
    const found = root.querySelectorAll("#" + CSS.escape(id));
    return found.length === 1 && found[0].id === id ? found[0] : null;
  }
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
    if (!el?.isConnected || !eligible(el) || !ancestry(el) || !visible(el))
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
  // Keep previously usable references stable. Long decimal runs in a hash
  // can look like a payment card and suppress a perfectly ordinary control.
  // Rekey only those references locally. Never exempt any identifier from
  // the engine's privacy checks, including custom rules and protected text.
  function referenceDigest(value) {
    let hex = digest(value);
    for (let i = 0; i < 8 && /\d{13}/.test(hex); i++)
      hex = digest("ref:" + i + ":" + value);
    return hex;
  }
  function roleOf(el) {
    const explicit = el.getAttribute("role");
    // Calendar semantics are limited to a visible, non-editable date.
    // A page's ARIA role alone never supplies these semantics. Do not
    // copy the machine-readable value into the observation.
    if (
      el instanceof HTMLTimeElement &&
      (!explicit || explicit === "time") &&
      !el.childElementCount &&
      !el.isContentEditable &&
      !el.closest(
        "form,a,button,[tabindex],[onclick],[aria-label],[aria-labelledby],[title],[contenteditable]",
      ) &&
      /^(?:19|20)\d{2}-\d{2}-\d{2}$/.test(el.dateTime)
    ) {
      const date = new Date(el.dateTime + "T00:00:00Z");
      const printed = compact(el.textContent);
      if (
        Number.isFinite(date.valueOf()) &&
        date.toISOString().slice(0, 10) === el.dateTime &&
        (printed === el.dateTime ||
          printed ===
            date.toLocaleDateString("en-GB", {
              timeZone: "UTC",
              year: "numeric",
              month: "long",
              day: "numeric",
            }))
      )
        return "time";
    }
    if (explicit === "time") return "text";
    if (el instanceof SVGElement) {
      if (svgRoles.has(explicit)) return explicit;
      return el.matches("text,tspan") ? "text" : "image";
    }
    if (explicit && /^[a-z-]{1,32}$/.test(explicit)) return explicit;
    const tags = {
      A: "link",
      BUTTON: "button",
      TEXTAREA: "textbox",
      SELECT: "combobox",
      TABLE: "table",
      TH: ["row", "rowgroup"].includes(
        el.getAttribute("scope")?.trim().toLowerCase(),
      )
        ? "rowheader"
        : "columnheader",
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
    if (el.matches("input[type=password],input[type=file],input[type=hidden]"))
      return true;
    if (getComputedStyle(el).webkitTextSecurity !== "none") return true;
    const field =
      el instanceof HTMLInputElement ||
      el instanceof HTMLTextAreaElement ||
      el instanceof HTMLSelectElement ||
      el.isContentEditable;
    if (!field) return false;
    const credential =
      /password|passcode|passphrase|secret|private[-_ ]?key|cc-|credit|card.number|cvv|otp|one-time-code|auth[-_ ]?(token|code)|api[-_ ]?key|cvc|pin[-_ ]?code/i;
    const attributes = [
      "type",
      "autocomplete",
      "name",
      "id",
      "aria-label",
      "aria-labelledby",
      "placeholder",
    ];
    if (credential.test(attributes.map((x) => el.getAttribute(x)).join(" ")))
      return true;
    // A slider's visible number or a checkbox state is independent of any
    // hidden accessible name. These controls cannot hold a typed credential.
    if (
      el instanceof HTMLInputElement &&
      [
        "range",
        "checkbox",
        "radio",
        "button",
        "submit",
        "reset",
        "image",
        "color",
      ].includes(el.type)
    )
      return false;
    // An untyped credential field may be identified entirely by a separate
    // HTML label. Use labels only to withhold such fields, never to copy a
    // possibly masked sibling into another element's name.
    const labels = el.labels;
    if (labels?.length) {
      if (command.learning || labels.length > 4) return true;
      for (const label of labels) {
        if (
          !visible(label) ||
          label.getRootNode() !== el.getRootNode() ||
          label.textContent.length > 450 ||
          credential.test(label.textContent)
        )
          return true;
      }
    }
    const references = el.getAttribute("aria-labelledby");
    if (!references) return false;
    if (command.learning || references.length > 450) return true;
    const ids = references.trim().split(/\s+/);
    return (
      ids.length > 4 ||
      ids.some((id) => {
        const label = unique(el.getRootNode(), id);
        return (
          !label ||
          !label.matches("span,label,div,p,strong") ||
          label.childElementCount ||
          !visible(label) ||
          label.isContentEditable ||
          label.textContent.length > 450 ||
          credential.test(label.textContent)
        );
      })
    );
  }
  function directText(el) {
    return compact(
      Array.from(el.childNodes)
        .filter((n) => n.nodeType === Node.TEXT_NODE)
        .map((n) => n.nodeValue)
        .join(" "),
    );
  }
  function labelOf(el, role, protect) {
    if (protect) return "";
    // A tooltip may contain an absolute timestamp even when the page
    // only prints a relative age. Report just what is actually printed.
    if (el instanceof HTMLTimeElement && !el.isContentEditable)
      return directText(el);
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
      // A composite editor may contain hidden spans or unrelated controls.
      // Keep only its direct text, just like ordinary HTML containers.
      let value = el.isContentEditable ? directText(el) : el.value;
      if (role === "checkbox" || role === "radio")
        value = el.checked ? "checked" : "unchecked";
      if (el instanceof HTMLSelectElement)
        value = el.selectedOptions[0]?.label || "";
      return [label, compact(value)].filter(Boolean).join(": ");
    }
    if (label) return label;
    return directText(el);
  }
  function inside(el, child) {
    if (
      !el.contains(child) ||
      child.closest("pre") ||
      !visible(child) ||
      sensitive(child) ||
      child.closest(editing) ||
      child.shadowRoot ||
      child.assignedSlot
    )
      return false;
    // A child label inside a different button belongs to that button,
    // even when an outer container references it by ID.
    const nested = child.closest(widget);
    if (nested && nested !== el && el.contains(nested)) return false;
    const owner = el.getBoundingClientRect();
    const r = child.getBoundingClientRect();
    return (
      r.width > 0 &&
      r.height > 0 &&
      within(r, clipFor(child)) &&
      r.left >= Math.max(0, owner.left) &&
      r.top >= Math.max(0, owner.top) &&
      r.right <= Math.min(width, owner.right) &&
      r.bottom <= Math.min(height, owner.bottom) &&
      hit(child, r.x + r.width / 2, r.y + r.height / 2)
    );
  }
  function containedName(el) {
    // Never copy arbitrary AX names or textContent. A separate labelledby
    // sibling can be independently masked. Every character we reuse must
    // belong to this same visible control and its single protected box.
    const single = el.childElementCount === 1 && el.firstElementChild;
    const graphic = el instanceof SVGElement ? el : single;
    const source = el.getAttribute("aria-labelledby");
    if (source && source.length > 450) return "";
    const references = compact(source);
    if (references) {
      const ids = references.split(" ");
      if (ids.length > 4 || new Set(ids).size !== ids.length) return "";
      const labels = [];
      for (const id of ids) {
        const label = unique(el.getRootNode(), id);
        if (label instanceof SVGTitleElement)
          return ids.length === 1 ? graphicTitle(el, graphic, label) : "";
        if (
          !label ||
          label === el ||
          label.childElementCount ||
          !label.matches("span,strong,b,em,small,text,tspan") ||
          label.closest("input,textarea,select," + editing) ||
          !inside(el, label)
        )
          return "";
        const text = directText(label);
        if (!text) return "";
        labels.push(text);
      }
      return compact(labels.join(" "));
    }
    if (
      single &&
      single.matches("span,strong,b,em,small") &&
      !single.childElementCount &&
      inside(el, single)
    )
      return directText(single);
    if (graphic === el && !el.querySelector(":scope > title")) {
      const captions = el.querySelectorAll(":scope > text");
      if (
        captions.length === 1 &&
        !captions[0].childElementCount &&
        inside(el, captions[0])
      )
        return directText(captions[0]);
    }
    return graphicTitle(el, graphic);
  }
  const cells = new Set(["columnheader", "rowheader", "cell", "gridcell"]);
  function plainFragments(owner) {
    // A short label can be split across formatting spans or accompanied
    // by a decorative icon. Reject composite widgets and partial names.
    let visited = 0;
    const fragments = [];
    function append(node, depth) {
      if (depth > 4) return false;
      const separated = /flex|grid/.test(getComputedStyle(node).display);
      for (const child of node.childNodes) {
        if (++visited > 20) return false;
        if (child.nodeType === Node.TEXT_NODE) {
          if (child.length > 450) return false;
          fragments.push(child.nodeValue);
        } else if (child instanceof Element) {
          if (child.matches('[hidden],[aria-hidden="true" i]')) continue;
          if (
            !child.matches(
              "span,strong,b,em,small,i,u,mark,abbr,code,time,div",
            ) ||
            child.matches(
              "[role],[tabindex],[onclick],[aria-label],[aria-labelledby]",
            ) ||
            !inside(owner, child)
          )
            return false;
          // Adjacent inline spans often split a single word or number.
          const gap = separated || getComputedStyle(child).display === "block";
          if (gap) fragments.push(" ");
          if (!append(child, depth + 1)) return false;
          if (gap) fragments.push(" ");
        }
      }
      return true;
    }
    if (!append(owner, 0)) return "";
    const name = fragments.join("").replace(/\s+/g, " ").trim();
    return name.length <= 450 ? name : "";
  }
  function graphicTitle(el, graphic, reference) {
    if (
      !(graphic instanceof SVGElement) ||
      graphic.querySelector("a,use,image,foreignObject") ||
      (graphic !== el &&
        (!(graphic instanceof SVGSVGElement) || !inside(el, graphic)))
    )
      return "";
    // SVG title is non-rendering metadata. Only accept a single plain title
    // of the visible graphic itself. Other descendants are never flattened.
    const titles = graphic.querySelectorAll(":scope > title");
    if (titles.length !== 1 || (reference && titles[0] !== reference))
      return "";
    const title = titles[0];
    return !title.childElementCount &&
      !title.matches("[hidden],[inert],[aria-hidden],[style],[class]")
      ? directText(title)
      : "";
  }
  function checkedState(el, item) {
    if (
      el instanceof HTMLInputElement ||
      !item.text ||
      ![
        "checkbox",
        "radio",
        "switch",
        "menuitemcheckbox",
        "menuitemradio",
      ].includes(item.role)
    )
      return "";
    switch (el.getAttribute("aria-checked")) {
      case "true":
        return "checked";
      case "false":
        return "unchecked";
      case "mixed":
        return "mixed";
      default:
        return "";
    }
  }
  function refFor(el, role, label, protect, hosts = ancestry(el)) {
    if (!hosts) return "";
    if (
      command.fixture &&
      !hosts.length &&
      el instanceof HTMLElement &&
      /^[a-zA-Z][\w-]{0,60}$/.test(el.id)
    )
      return el.id;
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
    if (hosts.length || el instanceof SVGElement) {
      // The same ID may legitimately occur in every web component instance.
      // A missing or duplicate scoped ID is only a temporary node reference.
      for (const node of [el, ...hosts]) {
        if (unique(node.getRootNode(), node.id) !== node) return "";
      }
      for (const host of hosts)
        anchors.push(["#shadow", host.tagName, host.id]);
    }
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
      referenceDigest(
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
  // Addresses stay local to the fingerprint and controller. Never attach
  // them to a row, model observation or receipt.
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
  const incompleteBoxes = new WeakSet();
  const panels = [];
  let clipped = false;
  let framed = false;
  let walked = 0;
  let components = 0;
  // A single preformatted block can contain an entire page. Keep the
  // geometry of each visible line rather than giving every line one box.
  // These volatile fragments never enter the actionable controls map.
  const textGroups = [];
  let lineBudget = 160;
  // A range can have a nonzero layout box even while CSS hides its ink.
  // Nonrectangular clipping and compositing cannot be audited as text boxes.
  function ambiguousPaint(style) {
    return (
      style.clip !== "auto" ||
      style.clipPath !== "none" ||
      style.maskImage !== "none" ||
      style.filter !== "none" ||
      style.mixBlendMode !== "normal" ||
      style.transform !== "none"
    );
  }
  const transparent = (color) => /(?:^rgba\(.*?, | \/ )0\)$/.test(color);
  function documentLines(el, clip) {
    // Never approve a visible prefix while leaking a clipped or scrolled
    // suffix. clipFor(el) accounts for ancestors, not this box's own edges.
    const rect = el.getBoundingClientRect();
    if (
      !lineBudget ||
      !within(rect, clip) ||
      el.scrollWidth > el.clientWidth ||
      el.scrollHeight > el.clientHeight ||
      el.scrollLeft ||
      el.scrollTop
    )
      return;
    let backdrop,
      ancestors = 0;
    for (let parent = el.parentElement; parent; parent = parent.parentElement) {
      if (++ancestors > 128) return;
      const style = getComputedStyle(parent);
      if (ambiguousPaint(style)) return;
      if (!backdrop && !transparent(style.backgroundColor))
        backdrop = style.backgroundColor;
    }
    const pieces = [];
    const range = document.createRange();
    let remaining = 16384,
      visited = 0;
    const group = referenceDigest(state.nonce + ":pre:" + serialOf(el));
    function append(owner, child) {
      if ((remaining -= child.length) < 0) return false;
      for (const match of child.data.matchAll(/[^\r\n]+/g)) {
        const value = match[0].trim();
        if (!value) continue;
        // Keep each block within the local cross-fragment matcher limit.
        if (value.length > 450 || pieces.length >= 64 || !lineBudget)
          return false;
        lineBudget--;
        const start = match.index + match[0].indexOf(value);
        range.setStart(child, start);
        range.setEnd(child, start + value.length);
        const boxes = range.getClientRects();
        // Require the text's own topmost inline box, not just a hit
        // somewhere in the block (e.g. a different overlaid span).
        const box = boxes[0];
        if (
          boxes.length !== 1 ||
          box.width <= 0 ||
          box.height <= 0 ||
          !within(box, rect)
        )
          return false;
        // Hit testing rounds subpixels at adjacent inline boundaries.
        const inset = Math.min(2, box.width / 2);
        if (
          ![inset, box.width / 2, box.width - inset].every(
            (dx) =>
              document.elementFromPoint(box.x + dx, box.y + box.height / 2) ===
              owner,
          )
        )
          return false;
        const x = Math.floor(box.left),
          y = Math.floor(box.top);
        pieces.push({
          id: "volatile_pre_" + group + "_" + pieces.length,
          role: "text",
          text: compact(value),
          sensitive: false,
          bounds: {
            x,
            y,
            width: Math.ceil(box.right) - x,
            height: Math.ceil(box.bottom) - y,
          },
        });
      }
      return true;
    }
    // Walk inline formatting and link *words* in DOM order. Expose no
    // href, title, accessible alias or independently actionable descendant.
    // A split credential must reach the same local matcher in one group.
    function collect(node, depth, background) {
      const style = getComputedStyle(node);
      if (!transparent(style.backgroundColor))
        background = style.backgroundColor;
      if (
        depth > 8 ||
        node.shadowRoot ||
        node.assignedSlot ||
        !visible(node) ||
        sensitive(node) ||
        style.whiteSpace !== "pre" ||
        style.writingMode !== "horizontal-tb" ||
        ambiguousPaint(style) ||
        transparent(style.webkitTextFillColor) ||
        style.webkitTextFillColor === background ||
        ["::before", "::after"].some(
          (pseudo) =>
            !["none", "normal", '""'].includes(
              getComputedStyle(node, pseudo).content,
            ),
        ) ||
        (node !== el &&
          (style.display !== "inline" ||
            style.position !== "static" ||
            node.matches("[role],[tabindex],[onclick],[contenteditable]")))
      )
        return false;
      for (const child of node.childNodes) {
        if (++visited > 256 || ++walked > 12000) return false;
        if (child.nodeType === Node.COMMENT_NODE) continue;
        if (child.nodeType === Node.TEXT_NODE) {
          if (!append(node, child)) return false;
          continue;
        }
        if (
          !(child instanceof HTMLElement) ||
          !child.matches(
            "span,a,strong,b,em,i,u,s,small,mark,abbr,time,code,samp,kbd,var,br",
          )
        )
          return false;
        if (getComputedStyle(child).display === "none") continue;
        if (!collect(child, depth + 1, background)) return false;
      }
      return true;
    }
    if (collect(el, 0, backdrop) && pieces.length)
      textGroups.push({ at: rows.length, pieces });
  }
  function* scan(root, depth = 0) {
    // The body and every reachable open root share a single traversal
    // budget. Never walk both light children and their projected copies.
    if (root.querySelector(embedded)) framed = true;
    for (let el = root.firstElementChild; el;) {
      if (rows.length >= 280 || ++walked > 12000) {
        framed = true;
        return;
      }
      if (el instanceof HTMLPreElement) {
        // Reserve the complete subtree even when capture later fails.
        // Its links/labels cannot reappear through the ordinary scan.
        framed = true;
        if (!command.learning) yield el;
      } else if (el.shadowRoot) {
        if (depth >= 6 || ++components > 64 || !safeHost(el)) framed = true;
        else yield* scan(el.shadowRoot, depth + 1);
      } else if (el instanceof HTMLSlotElement || el.matches(embedded)) {
        // No cross-tree slot association and no capture of embedded scopes.
        framed = true;
      } else {
        // A custom leaf with no accessible tree may be painting a closed
        // implementation. Do not send its pixels or try to pierce that root.
        if (
          el instanceof HTMLElement &&
          el.localName.includes("-") &&
          !el.firstElementChild
        )
          framed = true;
        yield el;
        if (el.firstElementChild) {
          el = el.firstElementChild;
          continue;
        }
      }
      while (el && el !== root && !el.nextElementSibling) el = el.parentElement;
      el = el && el !== root ? el.nextElementSibling : null;
    }
  }
  function visualNode(el) {
    if (
      !(el instanceof SVGElement) ||
      !(
        el instanceof SVGSVGElement ||
        el instanceof SVGGElement ||
        el instanceof SVGGeometryElement ||
        el.matches("text,tspan")
      ) ||
      el.closest(
        "a,button,defs,mask,pattern,clipPath,symbol,marker,foreignObject,filter",
      ) ||
      el.parentElement?.closest("[role=button],[role=link]")
    )
      return false;
    const role = el.getAttribute("role");
    if (svgRoles.has(role))
      return !el.querySelector(
        "a,use,image,foreignObject,[role=button],[role=link]",
      );
    return (
      el.matches("text,tspan") ||
      (el instanceof SVGSVGElement &&
        (role === "img" ||
          el.hasAttribute("aria-label") ||
          el.querySelector(":scope > title")))
    );
  }
  for (const el of scan(document.body)) {
    if ((!(el instanceof HTMLElement) && !visualNode(el)) || el.assignedSlot)
      continue;
    const rect = el.getBoundingClientRect();
    if (
      rect.width <= 0 ||
      rect.height <= 0 ||
      rect.right <= 0 ||
      rect.bottom <= 0 ||
      rect.top >= height ||
      rect.left >= width ||
      !visible(el)
    )
      continue;
    const hosts = ancestry(el);
    if (!hosts) continue;
    const clip = clipFor(el);
    if (!clip) {
      framed = true;
      continue;
    }
    const role = roleOf(el);
    const nestedClip =
      (clip !== viewport || cells.has(role)) && !within(rect, clip);
    if (nestedClip) {
      clipped = true;
      if (
        rect.right <= clip.left ||
        rect.bottom <= clip.top ||
        rect.left >= clip.right ||
        rect.top >= clip.bottom ||
        clip.right <= clip.left ||
        clip.bottom <= clip.top
      ) {
        // Out-of-flow descendants can escape a containing block. Withhold
        // pixels if a protected field's rendered extent is uncertain.
        if (sensitive(el)) framed = true;
        continue;
      }
      incompleteBoxes.add(el);
    }
    if (
      el instanceof HTMLElement &&
      el !== root &&
      ["auto", "scroll"].includes(getComputedStyle(el).overflowY) &&
      el.clientHeight > 0 &&
      el.scrollHeight > el.clientHeight
    )
      panels.push(el);
    if (
      (el instanceof SVGElement || hosts.length) &&
      !hit(el, rect.x + rect.width / 2, rect.y + rect.height / 2)
    ) {
      // A covered field can still have visible pixels around the occluder.
      // Exclude its text while retaining a sensitive field's entire region.
      if (!sensitive(el)) continue;
    }
    const protect = sensitive(el);
    if (el instanceof HTMLPreElement) {
      if (
        !protect &&
        role === "text" &&
        !el.isContentEditable &&
        !hosts.length &&
        !el.closest(
          widget +
            ",[role]:not([role=main],[role=article],[role=document]),[aria-label],[aria-labelledby],[title],table",
        )
      )
        documentLines(el, clip);
      continue;
    }
    // Recording never samples field contents, page labels or keyboard data.
    const text =
      command.learning || nestedClip ? "" : labelOf(el, role, protect);
    if (
      !text &&
      !protect &&
      role === "text" &&
      !(command.learning && el.id) &&
      !el.matches("a,button,input,select,textarea,[tabindex]")
    )
      continue;
    const ref = refFor(el, role, text, protect, hosts);
    counts.set(ref, (counts.get(ref) || 0) + 1);
    const serial = serialOf(el);
    const edge = protect ? viewport : clip;
    const x = Math.floor(Math.max(edge.left, rect.left)),
      y = Math.floor(Math.max(edge.top, rect.top));
    const bounds = {
      x,
      y,
      width: Math.ceil(Math.min(edge.right, rect.right)) - x,
      height: Math.ceil(Math.min(edge.bottom, rect.bottom)) - y,
    };
    rows.push({
      el,
      serial,
      hostPath: hosts.map(serialOf),
      item: { id: ref, role, text, bounds, sensitive: protect },
    });
  }
  const revision = [document.baseURI, baseTarget, framed, clipped];
  for (const { el, serial, hostPath, item } of rows) {
    if (!item.id || counts.get(item.id) !== 1) {
      // Never persist an ambiguous identity across page loads or node reuse.
      item.id =
        "tmp_" + referenceDigest(state.nonce + [serial, ...hostPath].join(":"));
    }
    // Keep the original opaque references for existing HTML controls. Names
    // discovered here still participate in stale-plan fingerprint checks.
    if (
      !command.learning &&
      !item.sensitive &&
      !incompleteBoxes.has(el) &&
      !item.text &&
      (el instanceof SVGElement ||
        el.matches("button,a[href]") ||
        svgRoles.has(item.role) ||
        cells.has(item.role))
    )
      item.text = containedName(el);
    if (
      !command.learning &&
      !incompleteBoxes.has(el) &&
      !item.sensitive &&
      el instanceof HTMLElement &&
      el.childElementCount &&
      !el.isContentEditable &&
      !el.matches(
        "input,textarea,select,[aria-label],[aria-labelledby],[title],[alt]",
      ) &&
      (el.matches("button,a[href]") ||
        svgRoles.has(item.role) ||
        cells.has(item.role))
    )
      item.text = plainFragments(el) || item.text;
    if (hostPath.length || el instanceof SVGElement) {
      const status = checkedState(el, item);
      if (status) item.text += ": " + status;
    }
    const destination = destinations(el).scope;
    const restriction = writeRestriction(destination);
    if (restriction) item.write_restriction = restriction;
    revision.push([
      serial,
      hostPath,
      incompleteBoxes.has(el),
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
      el.getAttribute("aria-controls"),
    ]);
    controls.set(item.id, el);
  }
  // Offer evidence for one narrowly typed, local paging control. This is
  // never a permission. Include it in the very same fingerprint checked
  // synchronously by the click path. No selectors or URLs leave this world.
  if (
    !framed &&
    !clipped &&
    !panels.length &&
    !command.learning &&
    !command.fixture
  ) {
    const directions =
      /^(?:show )?(?:next|previous) (?:page|slide|image|photo|result|item|chapter|section|panel|step)$/i;
    const risky =
      /delete|remove|install|payment|checkout|purchase|transfer|order|submit|confirm|send|share|publish|download|upload|authorize|sign[-_ ]?in|password|billing|account|subscribe|donate|manage|private|confidential|credential|reset|accept|approve|register|modify|pay\b|buy\b/i;
    const candidates = rows.filter(
      ({ el, item, hostPath }) =>
        !hostPath.length &&
        el instanceof HTMLButtonElement &&
        el.getAttribute("type") === "button" &&
        el.hasAttribute("aria-controls") &&
        item.role === "button" &&
        directions.test(item.text),
    );
    if (
      candidates.length &&
      candidates.length <= 8 &&
      !document.querySelector('dialog[open],[aria-modal="true" i]') &&
      !rows.some(
        ({ item }) =>
          item.sensitive ||
          ["alert", "alertdialog", "dialog", "progressbar"].includes(
            item.role,
          ) ||
          risky.test(item.text),
      )
    ) {
      const byNode = new Map(rows.map(({ el, item }) => [el, item]));
      for (const { el, serial, item } of candidates) {
        const panel = unique(document, el.getAttribute("aria-controls"));
        const region = byNode.get(panel);
        if (
          el.form ||
          !el.parentElement ||
          (el.hasAttribute("role") && el.getAttribute("role") !== "button") ||
          el.parentElement.closest(boundary + "," + editing) ||
          el.childElementCount ||
          el.labels?.length ||
          el.closest(
            "dialog,[role=dialog],[aria-busy=true i],[aria-haspopup],[onclick],[jsaction],[data-action]",
          ) ||
          item.write_restriction ||
          !item.id.startsWith("e_") ||
          unique(document, el.id) !== el ||
          rows.some(
            (other) =>
              other.el !== el &&
              other.item.role === item.role &&
              other.item.text.toLowerCase() === item.text.toLowerCase(),
          ) ||
          directText(el) !== item.text ||
          Array.from(el.attributes).some(
            ({ name, value }) =>
              ![
                "id",
                "class",
                "role",
                "type",
                "aria-controls",
                "aria-label",
                "title",
                "disabled",
                "aria-disabled",
              ].includes(name) ||
              value.length > 128 ||
              risky.test(value) ||
              (["aria-label", "title"].includes(name) && value !== item.text),
          ) ||
          !(panel instanceof HTMLElement) ||
          !region?.id.startsWith("e_") ||
          !panel.matches("div,section,article,ul,ol") ||
          !["region", "group", "list", "tabpanel"].includes(region.role) ||
          panel.contains(el) ||
          panel.closest(
            boundary + "," + editing + ",dialog,[aria-busy=true i]",
          ) ||
          panel.querySelector(
            boundary +
              "," +
              editing +
              ",[tabindex],[onclick],[jsaction],[data-action],time,progress,meter,[role=timer],[role=progressbar],[aria-busy=true i]",
          ) ||
          !hit(
            el,
            item.bounds.x + item.bounds.width / 2,
            item.bounds.y + item.bounds.height / 2,
          )
        )
          continue;
        const content = rows.filter(
          ({ el: node, item: row, hostPath }) =>
            !hostPath.length &&
            panel.contains(node) &&
            row.text &&
            [
              "text",
              "heading",
              "paragraph",
              "listitem",
              "region",
              "group",
              "tabpanel",
            ].includes(row.role) &&
            row.text === directText(node) &&
            hit(
              node,
              row.bounds.x + row.bounds.width / 2,
              row.bounds.y + row.bounds.height / 2,
            ),
        );
        if (
          !content.length ||
          content.length > 32 ||
          content.some(({ item: row }) => !row.id.startsWith("e_"))
        )
          continue;
        item.navigation = {
          binding: digest(
            JSON.stringify([
              state.nonce,
              location.href,
              serial,
              serialOf(panel),
              serialOf(el.parentElement),
              Array.from(el.attributes, ({ name, value }) => [
                name,
                value,
              ]).filter(
                ([name]) => !["disabled", "aria-disabled"].includes(name),
              ),
              region.id,
              region.role,
            ]),
          ),
          panel: region.id,
          content: content.map(({ item: row }) => row.id),
          enabled:
            !el.matches(":disabled") && !el.closest("[aria-disabled=true i]"),
        };
      }
    }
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
      if (
        !(event.target instanceof HTMLElement) ||
        event.composedPath()[0]?.getRootNode() !== document
      )
        return;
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
  // Preserve individual boxes and IDs (including those used by masks).
  // Keep the cells of a simple table contiguous for consumers validating
  // column alignment. Never flatten nested tables, controls or edited rows.
  function tableOrder() {
    if (framed) return rows;
    const output = [];
    for (let i = 0; i < rows.length; i++) {
      const owner = rows[i];
      output.push(owner);
      if (
        !["table", "grid"].includes(owner.item.role) ||
        owner.el.isContentEditable
      )
        continue;
      let end = i + 1;
      while (end < rows.length && owner.el.contains(rows[end].el)) end++;
      const body = rows.slice(i + 1, end);
      const data = body.filter(({ item }) => cells.has(item.role));
      const cols = data.findIndex(({ item }) => item.role !== "columnheader");
      if (
        cols < 2 ||
        cols > 16 ||
        data.length % cols ||
        data.slice(cols).some(({ item }) => item.role === "columnheader") ||
        body.some(
          ({ el, item }) =>
            item.sensitive ||
            item.write_restriction ||
            incompleteBoxes.has(el) ||
            !within(el.getBoundingClientRect(), viewport) ||
            el.matches(
              boundary +
                "," +
                editing +
                ",[onclick],[tabindex],[rowspan],[colspan],[aria-rowspan],[aria-colspan]",
            ) ||
            (cells.has(item.role)
              ? !item.text
              : ["row", "rowgroup"].includes(item.role)
                ? !!item.text
                : item.role !== "text" ||
                  !item.text ||
                  !data.some(
                    (cell) =>
                      cell.el.contains(el) &&
                      cell.item.text.includes(item.text),
                  )),
        )
      )
        continue;
      output.push(...data, ...body.filter(({ item }) => !cells.has(item.role)));
      i = end - 1;
    }
    return output;
  }
  const elements = tableOrder().map((row) => row.item);
  for (const { at, pieces } of textGroups.reverse()) {
    if (elements.length + pieces.length <= 280)
      elements.splice(at, 0, ...pieces);
  }
  // Scrolling has no element target. The document always takes precedence,
  // even at its edge. A fixed shell may have a single main viewport instead.
  // Do not guess between widgets, editors, embedded scopes or split panes.
  const pageHeight = Math.min(height, root?.clientHeight || height);
  const pageRange = Math.max(0, (root?.scrollHeight || 0) - pageHeight);
  function scrollViewport() {
    if (!root) return null;
    if (pageRange || scrollY)
      return ["clip", "hidden"].includes(rootOverflow) ? null : root;
    if (
      framed ||
      panels.length !== 1 ||
      document.querySelector('dialog[open],[aria-modal="true" i]') ||
      document.querySelectorAll('main,[role="main"]').length !== 1
    )
      return null;
    const pane = panels[0];
    if (
      pane.getRootNode() !== document ||
      !pane.matches('main:not([role]),[role="main"]') ||
      pane.closest(
        boundary +
          "," +
          editing +
          ",dialog,[role=dialog],[disabled],[aria-disabled=true i]",
      ) ||
      pane.clientHeight < height / 2 ||
      pane.clientWidth < width / 2 ||
      !within(pane.getBoundingClientRect(), clipFor(pane)) ||
      !hit(pane, width / 2, height / 2)
    )
      return null;
    const style = getComputedStyle(pane);
    return style.writingMode === "horizontal-tb" &&
      style.flexDirection !== "column-reverse"
      ? pane
      : null;
  }
  const pane = scrollViewport();
  // Do not silently switch scroll owners between steps in the same document.
  const scrollable =
    !!pane && (!state.scroller || state.scroller.deref() === pane);
  const scrollHeight = pane && pane !== root ? pane.clientHeight : pageHeight;
  const range =
    pane && pane !== root ? pane.scrollHeight - scrollHeight : pageRange;
  revision.push([
    rootOverflow,
    pageRange,
    scrollable,
    pane && serialOf(pane),
    scrollHeight,
    range,
    pane?.scrollLeft,
    pane?.scrollTop,
    pane?.clientWidth,
    pane && pane !== root ? pane.getBoundingClientRect().toJSON() : null,
  ]);
  // Recognise a simple, visibly stroked chevron, without reading a label,
  // CSS class, hidden state or application-specific metadata. Only the
  // direction of a control which *responded* to our gesture can contribute
  // to a subsequent local fingerprint. Animated decorations are irrelevant.
  function chevron(path) {
    // This is a visual check for a direct, unmasked user gesture. A page
    // may omit a painted icon from its accessibility tree. Never expose
    // the icon, its text, or its neighbours as semantic observation rows.
    if (
      !(path instanceof SVGPathElement) ||
      !path.isConnected ||
      path.closest(
        "[hidden],[inert],defs,mask,symbol,pattern,clipPath,foreignObject,template," +
          editing +
          "," +
          boundary,
      ) ||
      !path.checkVisibility({ visibilityProperty: true, opacityProperty: true })
    )
      return null;
    const box = path.getBoundingClientRect();
    if (
      Math.min(box.width, box.height) < 6 ||
      Math.max(box.width, box.height) > 180 ||
      !within(box, viewport) ||
      !within(box, clipFor(path))
    )
      return null;
    const style = getComputedStyle(path);
    if (
      style.fill !== "none" ||
      !/^rgb\(/.test(style.stroke) ||
      parseFloat(style.strokeWidth) < 1 ||
      Number(style.strokeOpacity) < 0.9 ||
      style.strokeDasharray !== "none" ||
      path.getAttribute("d")?.length > 512
    )
      return null;
    const matrix = path.getScreenCTM();
    if (!matrix) return null;
    let length;
    try {
      length = path.getTotalLength();
    } catch {
      return null;
    }
    if (!Number.isFinite(length) || length <= 0) return null;
    const points = [0.08, 0.29, 0.5, 0.71, 0.92].map((part) =>
      path.getPointAtLength(length * part).matrixTransform(matrix),
    );
    if (!points.every((p) => hit(path, p.x, p.y))) return null;
    const [a, ab, tip, bc, c] = points;
    // Two straight, similarly sized arms with a shared tip. Reject shallow
    // bends, curves and diagonals rather than guessing at the direction.
    const middle = (p, q, r) =>
      Math.hypot(q.x - (p.x + r.x) / 2, q.y - (p.y + r.y) / 2) < 1.2;
    if (!middle(a, ab, tip) || !middle(tip, bc, c)) return null;
    const dx = tip.x - (a.x + c.x) / 2;
    const dy = tip.y - (a.y + c.y) / 2;
    const half = Math.hypot(c.x - a.x, c.y - a.y) / 2;
    const depth = Math.hypot(dx, dy);
    if (half < 4 || depth < half * 0.55 || depth > half * 1.6) return null;
    if (Math.abs(dy) <= 1 && Math.abs(a.x - c.x) <= 1)
      return dx > 0 ? "ArrowRight" : "ArrowLeft";
    if (Math.abs(dx) <= 1 && Math.abs(a.y - c.y) <= 1)
      return dy > 0 ? "ArrowDown" : "ArrowUp";
    return null;
  }
  const indicator = state.indicator?.deref();
  const direction = indicator ? chevron(indicator) : null;
  const unavailable = ":disabled,[aria-disabled=true i]";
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
      direction,
    ]),
  );
  if (command.fingerprint && command.fingerprint !== fingerprint)
    return { code: "stale" };
  if (command.indicatorProbe && !command.action)
    return { fingerprint, direction };
  if (command.probe) {
    const pending = state.pending;
    // Navigation is verified separately by the controller against the actual
    // frame generation. Never use an old baseline in a new document.
    if (!pending || pending.ticket !== command.probe) return { fingerprint };
    const sample = resultRows(pending);
    const result = { fingerprint };
    // A handler can lock its own button while displaying a provisional
    // response. Wait for that exact node to be available again. Do not
    // mistake a replacement button or a lingering progress row for proof.
    const pressed = pending.click && pending.target.deref();
    if (pressed?.isConnected && pressed.closest(unavailable)) {
      pending.previous = undefined;
      pending.provisional ??= new Set();
      for (const row of sample ?? []) {
        if (pending.provisional.size >= 512) break;
        pending.provisional.add(row.value);
      }
      return { fingerprint, awaitingControl: true };
    }
    if (
      pending.provisional &&
      (pending.provisional.size >= 512 ||
        !pressed?.isConnected ||
        !rows.some(({ el, item }) => el === pressed && !item.sensitive))
    ) {
      pending.previous = undefined;
      return result;
    }
    if (sample && fingerprint !== pending.before) {
      const change = sample.find(({ serial, value, box }) => {
        if (pending.provisional?.has(value)) return false;
        const old = pending.rows.get(serial);
        return (
          (old && (old.value !== value || (old.moved && old.box !== box))) ||
          (!old && !pending.values.has(value))
        );
      });
      if (change) {
        result.element = change.id;
        result.sample = digest(
          change.id + change.value + change.box + change.reportNode,
        );
      } else if (
        !pending.provisional &&
        pending.removed &&
        !controls.has(pending.removed)
      ) {
        result.removed = pending.removed;
        result.sample = digest("removed:" + pending.removed);
      }
    }
    // Require two consecutive reads of the same local effect. Background page
    // timers can be throttled, so the caller schedules checks outside the page.
    if (result.sample && result.sample === pending.previous) {
      delete state.pending;
      return result;
    }
    pending.previous = result.sample;
    return { fingerprint };
  }
  if (!command.action) {
    const result = { width, height, elements, fingerprint, framed, scrollable };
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
  function searchForm(form) {
    // Only the private Playwright controller requests this evidence. Never
    // construct FormData: that would dispatch a page-controlled formdata event.
    if (!form || document.characterSet !== "UTF-8") return;
    const attr = (key) => Element.prototype.getAttribute.call(form, key);
    if (
      attr("method")?.toLowerCase() !== "get" ||
      !attr("action") ||
      !scoped(attr("action")) ||
      (attr("target") || baseTarget || "_self").toLowerCase() !== "_self" ||
      (attr("enctype") || "application/x-www-form-urlencoded").toLowerCase() !==
        "application/x-www-form-urlencoded" ||
      (attr("accept-charset") || "utf-8").toLowerCase() !== "utf-8"
    )
      return;
    const endpoint = new URL(attr("action"), document.baseURI).href;
    if (/[?#]/.test(endpoint) || endpoint.length > 2048) return;
    // form.elements omits image submitters. A second possible submission
    // control makes the form ambiguous even when that control is hidden.
    if (
      Element.prototype.querySelector.call(form, 'input[type="image" i]') ||
      Array.from(document.querySelectorAll('input[type="image" i][form]')).some(
        (image) => image.form === form,
      )
    )
      return;
    // Read the native collection even if a named control shadows form.elements.
    const controls = Reflect.get(HTMLFormElement.prototype, "elements", form);
    if (controls.length > 6) return;
    const fields = Array.from(controls).filter(
      (node) => !(node instanceof HTMLFieldSetElement),
    );
    const [input, submit] = fields;
    const safeName = /^[A-Za-z][A-Za-z0-9_-]{0,63}$/;
    if (
      fields.length > 2 ||
      !(input instanceof HTMLInputElement) ||
      !safeName.test(input.name) ||
      !(
        input.type === "search" ||
        (input.type === "text" &&
          (input.getAttribute("role") === "searchbox" ||
            input.closest('search,form[role="search"]') ||
            /\bsearch\b/i.test(
              input.placeholder || input.getAttribute("aria-label") || "",
            )))
      ) ||
      input.hasAttribute("dirname") ||
      input.readOnly ||
      (submit &&
        (!(
          submit instanceof HTMLButtonElement ||
          submit instanceof HTMLInputElement
        ) ||
          submit.type !== "submit" ||
          (submit.name &&
            (!(submit instanceof HTMLButtonElement) ||
              submit.value !== "" ||
              !safeName.test(submit.name) ||
              submit.name === input.name))))
    )
      return;
    const ids = [];
    for (const field of fields) {
      const row = rows.find(({ el }) => el === field);
      if (
        !row ||
        row.hostPath.length ||
        row.item.sensitive ||
        row.item.write_restriction ||
        incompleteBoxes.has(field) ||
        field.closest("form") !== form ||
        field.matches(
          "[form],[formaction],[formmethod],[formtarget],[formenctype],[formnovalidate],:disabled,[aria-disabled=true i]",
        )
      )
        return;
      const box = row.item.bounds;
      if (!hit(field, box.x + box.width / 2, box.y + box.height / 2)) return;
      ids.push(row.item.id);
    }
    // The nonce binds the exact value and nodes without giving the controller
    // the field contents. Only a previously verified type can issue a binding.
    const binding = digest(
      JSON.stringify([
        state.nonce,
        serialOf(form),
        fields.map(serialOf),
        endpoint,
        input.name,
        input.value,
        submit?.name,
        ids,
      ]),
    );
    return {
      binding,
      endpoint,
      name: input.name,
      submit: submit?.name || "",
      field: ids[0],
      button: ids[1] || "",
    };
  }

  function replacementHeading(scope, region, target) {
    // A button can asynchronously exchange its entire panel for a nested
    // report. Never admit independent subpanels while the controls survive,
    // or infer an effect just from removal or a page-level announcement.
    const old = scope.panel;
    if (
      !old ||
      target?.isConnected ||
      controls.has(old.button) ||
      !region?.isConnected ||
      region.parentElement !== old.parent.deref() ||
      region.childElementCount !== 1 ||
      old.children.some((ref) => ref.deref()?.isConnected)
    )
      return;
    const report = region.firstElementChild;
    if (
      !report.matches("section,article") ||
      report.matches("[role],[aria-live]") ||
      report.closest(widget + "," + editing + ",[aria-busy=true i]") ||
      report.childElementCount < 2 ||
      report.childElementCount > 16
    )
      return;
    // Only a fresh static report with a peer heading and visible paragraphs.
    // The heading's own ID, never the parent, must survive privacy filtering.
    const heading = report.firstElementChild;
    for (const node of report.children) {
      const row = rows.find((entry) => entry.el === node);
      if (
        node.tagName !== (node === heading ? old.tag : "P") ||
        node.childElementCount ||
        node.matches(
          widget + "," + editing + ",[role],[aria-live],[aria-busy=true i]",
        ) ||
        !row ||
        row.serial <= old.sequence ||
        row.item.sensitive ||
        !row.item.text ||
        row.item.text !== directText(node) ||
        (node === heading &&
          digest(row.item.text.toLowerCase()) === old.caption) ||
        incompleteBoxes.has(node) ||
        !within(node.getBoundingClientRect(), viewport)
      )
        return;
      const bounds = row.item.bounds;
      if (!hit(node, bounds.x + bounds.width / 2, bounds.y + bounds.height / 2))
        return;
    }
    return heading;
  }

  function resultRows(scope) {
    const target = scope.target.deref();
    const region = scope.region?.deref();
    const tree = scope.tree.deref();
    if (!tree || (tree instanceof ShadowRoot && !tree.host.isConnected))
      return null;
    if (
      target?.closest('[aria-busy="true"]') ||
      region?.closest('[aria-busy="true"]')
    )
      return null;
    const linked = scope.linked.map((ref) => ref.deref());
    const replacement = replacementHeading(scope, region, target);
    const output = [];
    for (const { el: node, serial, item } of rows) {
      if (
        node.getRootNode() !== tree ||
        item.sensitive ||
        node.closest(
          'time,progress,meter,[role="timer"],[role="progressbar"],[aria-busy="true"]',
        )
      )
        continue;
      const direct = target === node || target?.contains(node);
      // A handler can write to a page-level status region synchronously.
      // A later change to that same region is insufficient on its own.
      const notice =
        !scope.explicit && node.matches("output,[role=status],[role=alert]");
      if (
        !direct &&
        node !== replacement &&
        !(notice && (!scope.notices || scope.notices.has(serial))) &&
        !(scope.explicit
          ? linked.some((el) => el?.contains(node))
          : region?.contains(node) &&
            node.closest(scope.selector) === (scope.owner?.deref() ?? null))
      )
        continue;
      // Focus, viewport, style and unrelated node replacement do not establish
      // an asynchronous outcome. Keep only digests and local references.
      const value = digest(
        JSON.stringify([
          item.role,
          item.text,
          node.hasAttribute("open"),
          node.getAttribute("aria-checked"),
          node.getAttribute("aria-pressed"),
          node.getAttribute("aria-expanded"),
          node.getAttribute("aria-selected"),
        ]),
      );
      output.push({
        id: item.id,
        serial,
        value,
        notice,
        reportNode: node === replacement ? serial : "",
        box: JSON.stringify(item.bounds),
      });
    }
    return output;
  }

  function dispatchOnce(send) {
    const tree = el.getRootNode();
    const selector =
      "section,article,aside,dialog,details,fieldset,li,tr,[role=region],[role=group],[role=dialog],[role=listitem],[role=row]";
    const owner = el.closest(selector);
    const root =
      owner ||
      form?.parentElement ||
      el.parentElement ||
      (tree instanceof ShadowRoot ? tree : null);
    const names = (el.getAttribute("aria-controls") || "")
      .trim()
      .split(/\s+/)
      .filter(Boolean);
    const linked = names
      .slice(0, 8)
      .map((id) => unique(tree, id))
      .filter(Boolean)
      .map((node) => new WeakRef(node));
    const pending = {
      ticket: digest(
        state.nonce + ":" + (state.dispatch = (state.dispatch || 0) + 1),
      ),
      target: new WeakRef(el),
      click: action === "click" || action === "double_click",
      tree: new WeakRef(tree),
      selector,
      region: root && new WeakRef(root),
      owner: owner && new WeakRef(owner),
      explicit: names.length > 0,
      linked,
      before: fingerprint,
    };
    const initial = resultRows(pending);
    if (!initial) return { code: "denied" };
    pending.rows = new Map(initial.map((x) => [x.serial, x]));
    pending.values = new Set(initial.map((x) => x.value));
    pending.notices = new Set();
    if (
      action === "click" &&
      el instanceof HTMLButtonElement &&
      !form &&
      !pending.explicit &&
      tree === document &&
      owner?.matches("section,article") &&
      owner.parentElement &&
      owner.childElementCount <= 32
    ) {
      const titles = rows.filter(
        (row) =>
          row.item.role === "heading" &&
          row.item.text &&
          row.el.closest(selector) === owner &&
          pending.rows.has(row.serial),
      );
      if (titles.length === 1 && /^H[1-6]$/.test(titles[0].el.tagName))
        pending.panel = {
          tag: titles[0].el.tagName,
          caption: digest(titles[0].item.text.toLowerCase()),
          button: target.id,
          sequence: state.sequence,
          parent: new WeakRef(owner.parentElement),
          children: Array.from(owner.children, (child) => new WeakRef(child)),
        };
    }
    // A geometry-only effect is meaningful only for an element whose style
    // or class the handler itself touched synchronously. Do not observe later
    // animation, or leave an observer active between CDP calls.
    const mutations = new MutationObserver(() => {});
    const effect = { accepted: true, ticket: pending.ticket };
    try {
      for (const row of initial)
        mutations.observe(controls.get(row.id), {
          attributeFilter: ["class", "style"],
          childList: row.notice,
          characterData: row.notice,
          subtree: row.notice,
        });
      // writeRestriction has already checked origin, credentials, download
      // and effective target. Capture only a plain anchor's destination before
      // its handlers run. A button's scripted navigation is never evidence.
      if (
        action === "click" &&
        el instanceof HTMLAnchorElement &&
        typeof destination.href === "string"
      ) {
        const link = new URL(destination.href, document.baseURI);
        if (!/[?#]/.test(link.href)) effect.navigation = link.href;
      }
      if (expired()) return { code: "lost" };
      send();
      // The handler may also have detached its disabled control synchronously.
      if (pending.click && el.closest(unavailable))
        pending.provisional = new Set();
      for (const change of mutations.takeRecords()) {
        if (change.type === "attributes") {
          const row = pending.rows.get(state.nodes.get(change.target));
          if (row) row.moved = true;
        } else {
          const notice =
            change.target.nodeType === Node.ELEMENT_NODE
              ? change.target
              : change.target.parentElement;
          if (notice) pending.notices.add(state.nodes.get(notice));
        }
      }
      pending.removed = initial.find(
        (row) => !controls.get(row.id).isConnected,
      )?.id;
    } finally {
      mutations.disconnect();
    }
    state.pending = pending;
    return effect;
  }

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
    if (target || !["up", "down"].includes(value)) return denied;
    const uncertain = { code: "uncertain" };
    if (!scrollable) return uncertain;
    const direction = value === "down" ? 1 : -1;
    const initial = pane.scrollTop;
    if (direction > 0 ? initial >= range : initial <= 0) return uncertain;
    state.scroller = new WeakRef(pane);
    (pane === root ? window : pane).scrollBy({
      top: direction * Math.max(1, Math.floor(scrollHeight * 0.65)),
      behavior: "instant",
    });
    return pane.isConnected && (pane.scrollTop - initial) * direction > 0
      ? ok
      : uncertain;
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
  // An explicit one-turn direction for an isolated document. Never redirect
  // to the active field or the OS. No modifier, selection or default scroll.
  if (action === "press" && target == null) {
    const arrows = {
      ArrowLeft: 37,
      ArrowUp: 38,
      ArrowRight: 39,
      ArrowDown: 40,
    };
    if (
      command.isolatedArrow !== true ||
      (command.cueInput && !permitsCue(command.cueStarted)) ||
      !Object.hasOwn(arrows, value) ||
      ![document.body, document.documentElement].includes(
        document.activeElement,
      ) ||
      document.body.isContentEditable ||
      document.designMode === "on" ||
      document.querySelector(
        "dialog[open],[role=dialog],[role=alertdialog],[aria-modal=true i]",
      ) ||
      expired()
    )
      return denied;
    const send = (type) =>
      document.dispatchEvent(
        new KeyboardEvent(type, {
          key: value,
          code: value,
          keyCode: arrows[value],
          which: arrows[value],
          composed: true,
          bubbles: true,
          cancelable: true,
        }),
      );
    const before = [];
    const paths = document.getElementsByTagNameNS(
      "http://www.w3.org/2000/svg",
      "path",
    );
    if (paths.length <= 96) {
      for (const path of paths) {
        const old = chevron(path);
        if (old && old !== value) before.push(path);
      }
    }
    if (expired()) return denied;
    const handled = !send("keydown");
    send("keyup");
    if (handled && before.length) {
      // Only synchronous changes to the same visible path count. Never
      // match a later animation, a replacement node or an unchanged icon.
      const matches = before.filter((path) => chevron(path) === value);
      if (matches.length === 1) {
        state.indicator = new WeakRef(matches[0]);
        return { pageKey: true, changedIndicator: true };
      }
    }
    // The browser consuming keydown is only one signal. The engine must
    // independently establish a visible change on the same document.
    return handled ? { pageKey: true } : { code: "uncertain" };
  }
  if (!el) return denied;
  if (action === "highlight")
    return { highlight: elements.find((e) => e.id === target.id).bounds };
  if (
    incompleteBoxes.has(el) ||
    el.matches("[readonly]") ||
    el.closest(unavailable)
  )
    return denied;
  if (
    el instanceof SVGElement &&
    (action !== "click" ||
      !svgRoles.has(el.getAttribute("role")) ||
      !visualNode(el))
  )
    return denied;
  const {
    x,
    y,
    width: w,
    height: h,
  } = elements.find((e) => e.id === target.id).bounds;
  let clientX = x + w / 2,
    clientY = y + h / 2;
  if (!hit(el, clientX, clientY)) {
    const line = action === "click" && wrappedLink(el, clientX, clientY);
    if (!line) return { code: "stale" };
    clientX = line.x + line.width / 2;
    clientY = line.y + line.height / 2;
  }
  const inner = el
    .getRootNode()
    .elementFromPoint(clientX, clientY)
    ?.closest(widget);
  if (inner && inner !== el && el.contains(inner)) return denied;
  const owner = el.parentElement?.closest(
    "a[href],button,label,[role=button],[role=link]",
  );
  if (owner && incompleteBoxes.has(owner)) return denied;
  const { form, scope: destination } = destinations(el);
  if (writeRestriction(destination)) return denied;
  const labelled = el.closest("label")?.control;
  if (labelled && sensitive(labelled)) return denied;
  if (typeof command.search === "string") {
    const proof = searchForm(form);
    if (
      !proof ||
      proof.binding !== command.search ||
      !(
        (action === "click" && target.id === proof.button) ||
        (action === "press" && value === "Enter" && target.id === proof.field)
      )
    )
      return denied;
  }

  if (expired()) return { code: "lost" };
  switch (action) {
    case "click":
      if (el instanceof SVGElement)
        return dispatchOnce(() =>
          el.dispatchEvent(
            new MouseEvent("click", {
              bubbles: true,
              cancelable: true,
              composed: true,
              detail: 1,
              clientX,
              clientY,
            }),
          ),
        );
      return dispatchOnce(() => el.click());
    case "double_click":
      return dispatchOnce(() =>
        el.dispatchEvent(
          new MouseEvent("dblclick", {
            bubbles: true,
            cancelable: true,
            detail: 2,
          }),
        ),
      );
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
      // Seal the typed field before page handlers can swap its form or
      // destination. Keep the proof only on verified input.
      const proof =
        command.search === true && value.trim() ? searchForm(form) : null;
      el.dispatchEvent(
        new InputEvent("input", {
          bubbles: true,
          inputType: "insertText",
          data: value,
        }),
      );
      el.dispatchEvent(new Event("change", { bubbles: true }));
      if (
        (el.isContentEditable ? el.textContent : el.value) !== value ||
        !el.isConnected
      )
        return { code: "uncertain" };
      if (proof?.field === target.id) return { ...ok, search: proof };
      return ok;
    }
    case "select": {
      if (
        !(el instanceof HTMLSelectElement) ||
        el.multiple ||
        typeof value !== "string"
      )
        return denied;
      // A value is not a unique option identifier. Match before filtering
      // disabled options so an ambiguous request never picks the other row.
      const options = [...el.options].filter(
        (o) => o.value === value || o.label === value,
      );
      if (options.length !== 1) return denied;
      const chosen = options[0];
      if (
        chosen.closest(
          ":disabled,[hidden],[aria-hidden=true i],[aria-disabled=true i]",
        )
      )
        return denied;
      el.selectedIndex = chosen.index;
      el.dispatchEvent(new Event("input", { bubbles: true }));
      el.dispatchEvent(new Event("change", { bubbles: true }));
      return el.isConnected &&
        el.selectedOptions[0] === chosen &&
        (chosen.value === value || chosen.label === value)
        ? ok
        : { code: "uncertain" };
    }
    case "press": {
      if (value === "Enter" && form && el instanceof HTMLInputElement)
        return dispatchOnce(() => form.requestSubmit());
      const keys = {
        Enter: 13,
        Escape: 27,
        ArrowLeft: 37,
        ArrowUp: 38,
        ArrowRight: 39,
        ArrowDown: 40,
      };
      if (!Object.hasOwn(keys, value)) return denied;
      // Older input handlers read which/keyCode. Supply these on the same
      // synthetic event. Never replay it or send a physical fallback key.
      return dispatchOnce(() => {
        for (const type of ["keydown", "keyup"]) {
          el.dispatchEvent(
            new KeyboardEvent(type, {
              key: value,
              code: value,
              keyCode: keys[value],
              which: keys[value],
              composed: true,
              bubbles: true,
              cancelable: true,
            }),
          );
        }
      });
    }
    default:
      return denied;
  }
}
