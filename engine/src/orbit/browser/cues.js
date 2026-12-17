// Read-only in an isolated Chromium world. Return only viewport geometry and
// directions inferred from the paint geometry of simple, visible chevrons.
function visibleDirections() {
  const body = document.body;
  if (
    !body ||
    document.hidden ||
    body.isContentEditable ||
    document.designMode === "on" ||
    ![body, document.documentElement].includes(document.activeElement) ||
    document.querySelector(
      "dialog[open],[role=dialog],[role=alertdialog],[aria-modal=true i]",
    )
  )
    return null;
  const items = document.getElementsByTagName("*");
  if (items.length > 1500) return null;
  const paths = document.querySelectorAll("svg path,svg polyline");
  if (paths.length > 128) return null;

  // Pointer-transparent overlays can conceal a mark without changing the
  // result of elementFromPoint. Reject intersecting painted layers, too.
  const covers = [];
  const shown = (e) =>
    e.checkVisibility({ visibilityProperty: true, opacityProperty: true });
  for (const el of items) {
    const style = getComputedStyle(el);
    if (style.pointerEvents !== "none" || !shown(el)) continue;
    if (
      style.backgroundColor !== "rgba(0, 0, 0, 0)" ||
      style.backgroundImage !== "none" ||
      style.backdropFilter !== "none" ||
      el.matches("img,canvas,iframe,video,object,embed,svg rect,svg image")
    )
      covers.push([el, el.getBoundingClientRect()]);
  }
  const glyphs = [];
  for (const path of paths) {
    if (
      !shown(path) ||
      path.closest(
        "defs,clipPath,mask,pattern,symbol,foreignObject,[hidden],[inert],button,a,input,[contenteditable],[role=button]",
      )
    )
      continue;
    const box = path.getBoundingClientRect();
    const size = Math.max(box.width, box.height);
    if (
      Math.min(box.width, box.height) < 5 ||
      size > Math.min(innerWidth, innerHeight) / 3 ||
      box.left < 0 ||
      box.right > innerWidth ||
      box.top < 0 ||
      box.bottom > innerHeight
    )
      continue;
    const s = getComputedStyle(path);
    if (
      s.fill !== "none" ||
      !s.stroke.startsWith("rgb(") ||
      Number(s.strokeOpacity) < 0.9 ||
      s.strokeDasharray !== "none" ||
      parseFloat(s.strokeWidth) < 1 ||
      (path.getAttribute("d") || path.getAttribute("points") || "").length > 512
    )
      continue;
    const transform = path.getScreenCTM();
    const length = path.getTotalLength();
    if (!transform || !Number.isFinite(length) || length <= 0) continue;
    const { a: xx, b: xy, c: yx, d: yy } = transform;
    const scale =
      Math.abs(xx * yy - xy * yx) /
      Math.max(Math.hypot(xx, xy), Math.hypot(yx, yy));
    if (
      !Number.isFinite(scale) ||
      (s.vectorEffect !== "non-scaling-stroke" &&
        parseFloat(s.strokeWidth) * scale < 0.9)
    )
      continue;
    // The midpoint must be a tip between two straight, equal-length arms.
    const points = Array.from({ length: 9 }, (_, i) =>
      path
        .getPointAtLength(length * (0.04 + 0.115 * i))
        .matrixTransform(transform),
    );
    const a = points[0],
      tip = points[4],
      b = points[8];
    const dx = tip.x - (a.x + b.x) / 2,
      dy = tip.y - (a.y + b.y) / 2;
    const depth = Math.hypot(dx, dy),
      half = Math.hypot(a.x - b.x, a.y - b.y) / 2;
    if (half < 3 || depth < half * 0.55 || depth > half * 1.6) continue;
    const tolerance = Math.min(1.1, size * 0.035);
    if (
      points.some((p, i) => {
        const base = i < 4 ? a : b,
          t = Math.abs(i - 4) / 4;
        return (
          Math.hypot(
            p.x - tip.x - (base.x - tip.x) * t,
            p.y - tip.y - (base.y - tip.y) * t,
          ) > tolerance
        );
      })
    )
      continue;
    let heading;
    if (Math.abs(dy) <= tolerance && Math.abs(a.x - b.x) <= tolerance)
      heading = dx > 0 ? "right" : "left";
    else if (Math.abs(dx) <= tolerance && Math.abs(a.y - b.y) <= tolerance)
      heading = dy > 0 ? "down" : "up";
    else continue;

    // Ignore a decorative stroke behind the actual foreground mark.
    if (points.some((p) => document.elementFromPoint(p.x, p.y) !== path))
      continue;
    if (
      covers.some(
        ([e, r]) =>
          !e.contains(path) &&
          r.left < box.right &&
          r.right > box.left &&
          r.top < box.bottom &&
          r.bottom > box.top,
      )
    )
      return null;
    let depthCount = 0,
      background = null,
      opacity = Number(s.strokeOpacity);
    for (let node = path; node; node = node.parentElement) {
      const layer = getComputedStyle(node);
      opacity *= Number(layer.opacity);
      if (!background && layer.backgroundColor.startsWith("rgb("))
        background = layer.backgroundColor;
      if (
        ++depthCount > 64 ||
        opacity < 0.85 ||
        layer.maskImage !== "none" ||
        layer.clipPath !== "none" ||
        layer.filter !== "none" ||
        layer.mixBlendMode !== "normal"
      )
        return null;
    }
    // Hit testing also accepts strokes indistinguishable from a solid backing.
    const channels = (color) => color.match(/\d+/g)?.map(Number);
    const ink = channels(s.stroke);
    const backing = channels(background || "rgb(255, 255, 255)");
    if (!ink || !backing || ink.every((v, i) => Math.abs(v - backing[i]) < 24))
      continue;
    glyphs.push([
      heading,
      box.left + box.width / 2,
      box.top + box.height / 2,
      size,
    ]);
    if (glyphs.length > 20) return null;
  }
  return {
    viewport: [innerWidth, innerHeight, scrollX, scrollY, visualViewport.scale],
    glyphs,
  };
}
