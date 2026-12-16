// A fixed CDP function declaration. Parameters arrive as JSON values. This runs
// only in a Chrome isolated world and never exposes an API to the page.
function orbitPage(command) {
  "use strict";
  if (window !== window.top || location.origin !== command.origin ||
      location.username || location.password || !document.body) return { code: "lost" };

  const scope = globalThis;
  if (!scope.orbitState) {
    const state = {
      nodes: new WeakMap(),
      sequence: 0,
      interrupted: false,
      nonce: Array.from(crypto.getRandomValues(new Uint32Array(4))).join("-")
    };
    scope.orbitState = state;
    const interrupt = (event) => {
      if (!event.isTrusted || state.interrupted) return;
      state.interrupted = true;
      // Never read or record individual keys or entered text.
      const notify = scope[command.signal];
      if (typeof notify === "function") notify("intervention");
    };
    for (const type of ["pointerdown", "keydown", "beforeinput", "wheel", "paste", "touchstart"])
      document.addEventListener(type, interrupt, { capture: true, passive: true });
  }
  const state = scope.orbitState;
  if (state.interrupted) return { code: "lost" };
  if (document.readyState === "loading") return { code: "stale" };

  const width = innerWidth, height = innerHeight;
  if (!width || !height) return { code: "lost" };
  const compact = text => String(text || "").replace(/\s+/g, " ").trim().slice(0, 450);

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
    return lanes.map(n => (n >>> 0).toString(16).padStart(8, "0")).join("");
  }
  function roleOf(el) {
    const explicit = el.getAttribute("role");
    if (explicit && /^[a-z-]{1,32}$/.test(explicit)) return explicit;
    const tags = {
      A: "link", BUTTON: "button", TEXTAREA: "textbox", SELECT: "combobox",
      TABLE: "table", TH: "columnheader", TD: "cell", IMG: "image", LABEL: "label"
    };
    if (el instanceof HTMLInputElement) {
      if (["button","submit","reset","image"].includes(el.type)) return "button";
      if (["radio","checkbox","range"].includes(el.type)) return el.type;
      return "textbox";
    }
    if (el.isContentEditable) return "textbox";
    if (/^H[1-6]$/.test(el.tagName)) return "heading";
    return tags[el.tagName] || "text";
  }
  function sensitive(el) {
    const field = el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement ||
                  el instanceof HTMLSelectElement || el.isContentEditable;
    if (!field) return false;
    const attributes = ["type", "autocomplete", "name", "id", "aria-label", "placeholder"];
    return /password|passcode|passphrase|secret|private[-_ ]?key|cc-|credit|card.number|cvv|otp|one-time-code|auth[-_ ]?(token|code)|api[-_ ]?key|cvc|pin[-_ ]?code/i
      .test(attributes.map(x => el.getAttribute(x)).join(" ")) ||
      getComputedStyle(el).webkitTextSecurity !== "none";
  }
  function labelOf(el, role, protect) {
    if (protect) return "";
    const label = compact(el.getAttribute("aria-label") || el.getAttribute("alt") ||
                          el.getAttribute("title") || el.getAttribute("placeholder"));
    const editable = el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement ||
                     el instanceof HTMLSelectElement || el.isContentEditable;
    if (editable) {
      let value = el.isContentEditable ? el.textContent : el.value;
      if (role === "checkbox" || role === "radio") value = el.checked ? "checked" : "unchecked";
      if (el instanceof HTMLSelectElement) value = el.selectedOptions[0]?.text || "";
      return [label, compact(value)].filter(Boolean).join(": ");
    }
    if (label) return label;
    return compact(Array.from(el.childNodes).filter(n => n.nodeType === Node.TEXT_NODE)
      .map(n => n.nodeValue).join(" "));
  }
  function refFor(el, role, label, protect) {
    if (command.fixture && /^[a-zA-Z][\w-]{0,60}$/.test(el.id)) return el.id;
    const attributes = ["id","name","data-testid","aria-label","type","autocomplete"];
    const signature = attributes.map(a => el.getAttribute(a) || "");
    const anchors = [];
    for (let node = el.parentElement; node && anchors.length < 4; node = node.parentElement) {
      const anchor = node.id || node.getAttribute("data-testid") || node.getAttribute("role");
      if (anchor) anchors.push([node.tagName, anchor]);
    }
    const stable = !!(el.id || el.getAttribute("data-testid") || el.getAttribute("name"));
    const hint = role === "textbox" || role === "combobox" || protect || stable ? "" : label;
    return "e_" + digest(JSON.stringify([location.origin,el.tagName,role,signature,anchors,hint]));
  }
  const rows = [], counts = new Map(), controls = new Map();
  const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_ELEMENT);
  let walked = 0;
  for (let node = walker.nextNode(); node && rows.length < 280 && walked++ < 12000; node = walker.nextNode()) {
    const el = node;
    if (!(el instanceof HTMLElement) || el.matches("script,style,template,noscript,option") ||
        el.closest('[hidden],[inert],[aria-hidden=true]') ||
        el.parentElement?.closest('[contenteditable=true]')) continue;
    const rect = el.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0 || rect.right <= 0 || rect.bottom <= 0 ||
        rect.top >= height || rect.left >= width) continue;
    if (!el.checkVisibility({visibilityProperty: true, opacityProperty: true})) continue;
    const role = roleOf(el);
    const protect = sensitive(el);
    const text = labelOf(el, role, protect);
    if (!text && !protect && role === "text" && !el.matches("a,button,input,select,textarea,[tabindex]"))
      continue;
    const ref = refFor(el, role, text, protect);
    counts.set(ref,(counts.get(ref) || 0) + 1);
    if (!state.nodes.has(el)) state.nodes.set(el,++state.sequence);
    const serial = state.nodes.get(el);
    const x = Math.max(0,Math.floor(rect.x)), y = Math.max(0,Math.floor(rect.y));
    const bounds = { x, y, width: Math.min(width,Math.ceil(rect.right)) - x,
                    height: Math.min(height,Math.ceil(rect.bottom)) - y };
    rows.push({el, serial, item:{id:ref,role,text,bounds,sensitive:protect}});
  }
  const revision = [];
  for (const {el,serial,item} of rows) {
    if (counts.get(item.id) !== 1) {
      // Never persist an ambiguous identity across page loads or node reuse.
      item.id = "tmp_" + digest(state.nonce + serial);
    }
    revision.push([serial,el.href,el.form?.action,el.disabled,el.readOnly,
                   el.getAttribute("aria-disabled"), el.getAttribute("aria-checked"),
                   el.getAttribute("aria-expanded"), el.getAttribute("aria-pressed")]);
    controls.set(item.id,el);
  }
  const elements = rows.map(row => row.item);
  const fingerprint = digest(JSON.stringify([
    state.nonce, location.href, width, height, scrollX, scrollY, revision, elements
  ]));
  if (command.fingerprint && command.fingerprint !== fingerprint) return {code:"stale"};
  if (!command.action) {
    const framed = !!document.querySelector("iframe,frame,embed,object,portal,fencedframe");
    return {width,height,elements,fingerprint,framed};
  }

  // Validate and act synchronously in this single JS turn. No untrusted
  // selector or document script is ever evaluated from a model response.
  const { action, target, value } = command.action;
  const denied = {code:"denied"};
  const changed = {accepted:true};
  const ok = {verified:true};
  const el = controls.get(target?.id);
  if (target && (target.type !== "element" || !el || sensitive(el))) return denied;
  if (action === "read" || action === "extract" || action === "wait")
    return elements.length ? ok : denied;
  if (action === "scroll") {
    if (!["up","down"].includes(value)) return denied;
    const initial = scrollY;
    scrollBy({top:Math.floor(height * (value === "down" ? 0.65 : -0.65)),behavior:"instant"});
    return scrollY !== initial ? ok : {code:"uncertain"};
  }
  if (action === "navigate") {
    const url = new URL(value);
    if (url.origin !== command.origin || url.username || url.password ||
        !["https:","http:"].includes(url.protocol)) return denied;
    location.assign(url.href);
    return changed;
  }
  if (!el) return denied;
  if (action === "highlight") return {highlight:elements.find(e=>e.id === target.id).bounds};
  if (el.matches(":disabled,[readonly],[aria-disabled=true]")) return denied;
  const {x,y,width:w,height:h} = elements.find(e=>e.id === target.id).bounds;
  const topElement = document.elementFromPoint(x + w / 2, y + h / 2);
  if (!topElement || !el.contains(topElement)) return {code:"stale"};
  const link = el.closest("a[href]");
  const form = el.form || el.closest("form");
  const scoped = (href) => {
    const url = new URL(href, location.href);
    return url.origin === command.origin && !url.username && !url.password &&
           ["http:", "https:"].includes(url.protocol);
  };
  if (link && (!scoped(link.href) || link.download || link.hasAttribute("download") ||
      (link.target && link.target !== "_self"))) return denied;
  if (form && (!scoped(el.getAttribute("formaction") || form.action) ||
      (form.target && form.target !== "_self") || el.getAttribute("formtarget"))) return denied;
  if (el.matches('input[type=file],input[type=hidden],input[type=password]') ||
      el.closest('label')?.control?.matches('input[type=file],input[type=password]')) return denied;

  switch (action) {
    case "click":
      el.click();
      return changed;
    case "double_click":
      el.dispatchEvent(new MouseEvent("dblclick",{bubbles:true,cancelable:true,detail:2}));
      return changed;
    case "type": {
      if (typeof value !== "string") return denied;
      if (el instanceof HTMLTextAreaElement || (el instanceof HTMLInputElement &&
          ["text","search","email","url","tel","number"].includes(el.type))) {
        el.value = value;
      } else if (el.isContentEditable && !el.children.length) {
        el.textContent = value;
      } else return denied;
      el.dispatchEvent(new InputEvent("input",{bubbles:true,inputType:"insertText",data:value}));
      el.dispatchEvent(new Event("change",{bubbles:true}));
      return (el.isContentEditable ? el.textContent : el.value) === value && el.isConnected
        ? ok : {code:"uncertain"};
    }
    case "select": {
      if (!(el instanceof HTMLSelectElement)) return denied;
      const options = [...el.options].filter(o => !o.disabled && (o.value === value || o.text === value));
      if (options.length !== 1) return denied;
      el.value = options[0].value;
      el.dispatchEvent(new Event("input",{bubbles:true}));
      el.dispatchEvent(new Event("change",{bubbles:true}));
      return options[0].selected && el.isConnected ? ok : {code:"uncertain"};
    }
    case "press":
      if (value === "Enter" && form && el instanceof HTMLInputElement) {
        form.requestSubmit();
      } else if (["Enter","Escape","ArrowDown","ArrowUp","ArrowLeft","ArrowRight"].includes(value)) {
        for (const type of ["keydown","keyup"]) {
          el.dispatchEvent(new KeyboardEvent(type,{key:value,bubbles:true,cancelable:true}));
        }
      } else return denied;
      return changed;
    default:
      return denied;
  }
}
