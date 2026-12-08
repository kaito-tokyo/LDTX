// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

// Display list capture for a web widget frame. It runs in an isolated content world of every
// frame, so the page cannot see or replace it, and encodes the frame's DOM into the wire format
// described in LDTXWebWidgetWire.h. The world's globals are its own, so the script declares its
// helpers at top level. They are all lexical: if the script were evaluated again in the same
// world, the redeclarations would stop it before it runs, leaving the first definitions.
const px = v => parseFloat(v) || 0;
const finite = v => (Number.isFinite(v) ? v : 0);
// Text is captured by grapheme cluster, so emoji sequences (modifiers, variation selectors,
// flags, ZWJ sequences) and combining marks are drawn as one cluster. A cluster longer than the
// wire format's 255 UTF-16 units is split into code points.
const graphemes = new Intl.Segmenter(undefined, { granularity: 'grapheme' });
const clusters = text => {
  const out = [];
  for (const { segment } of graphemes.segment(text)) {
    if (segment.length <= 255) out.push(segment);
    else for (const ch of segment) out.push(ch);
  }
  return out;
};
// How `text-transform` changes case for an element, or null where it leaves the text as is.
// WebKit maps case by the element's language. Other transforms (full-width, full-size-kana) are
// not applied and their text is still read a cluster at a time.
const caseMapping = (cs, el) => {
  const kind = cs.textTransform;
  if (kind !== 'uppercase' && kind !== 'lowercase' && kind !== 'capitalize') return null;
  let lang = el.closest('[lang]')?.lang || undefined;
  try { 'a'.toLocaleUpperCase(lang); } catch { lang = undefined; }
  return { kind, lang, key: `${kind}|${lang ?? ''}` };
};
const words = new Intl.Segmenter(undefined, { granularity: 'word' });
// The character capitalize continues a word from at the start of text node `n`, as WebKit picks
// it (docs/web-widget-display-list.md, H31): the last character of the text before it, passing
// back through inline elements, out-of-flow boxes and collapsed white space, or a space where
// an in-flow block, an atomic inline or a replaced element comes first.
const replaced = new Set(['img', 'video', 'canvas', 'iframe', 'embed', 'object', 'input', 'textarea',
  'select', 'button', 'svg', 'audio', 'br']);
const capitalizeContext = n => {
  const walker = document.createTreeWalker(document.documentElement, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT,
    node => node.nodeType === 1 && getComputedStyle(node).display === 'none'
      ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT);
  walker.currentNode = n;
  for (let p = walker.previousNode(); p; p = walker.previousNode()) {
    if (p.nodeType === 3) {
      if (!p.data) continue;
      if (!p.data.trim()) {
        const range = document.createRange();
        range.selectNodeContents(p);
        if (!range.getClientRects().length) continue;
      }
      return [...p.data.slice(-2)].at(-1);
    }
    const cs = getComputedStyle(p);
    if (cs.position === 'absolute' || cs.position === 'fixed' || cs.float !== 'none') continue;
    if ((cs.display === 'inline' || cs.display === 'contents') && !replaced.has(p.localName)) continue;
    return ' ';
  }
  return ' ';
};
// The clusters of `text` with their offsets and the text WebKit shows for each. Upper- and
// lowercase map the whole text where that keeps its length, so context such as a final sigma
// is kept, and each cluster on its own otherwise (ß becomes SS). Capitalize uppercases the
// first cluster of each word.
const textClusters = (text, mapping) => {
  const parts = [];
  let offset = 0;
  for (const c of clusters(text)) { parts.push({ c, offset, shown: c }); offset += c.length; }
  if (!mapping) return parts;
  const upper = c => c.toLocaleUpperCase(mapping.lang);
  if (mapping.kind === 'capitalize') {
    const context = mapping.context ?? ' ', starts = new Set();
    for (const w of words.segment(context + text)) if (w.isWordLike) starts.add(w.index - context.length);
    for (const p of parts) if (starts.has(p.offset)) p.shown = upper(p.c);
  } else {
    const map = mapping.kind === 'uppercase' ? upper : c => c.toLocaleLowerCase(mapping.lang);
    const whole = map(text);
    for (const p of parts) {
      p.shown = whole.length === text.length ? whole.slice(p.offset, p.offset + p.c.length) : map(p.c);
    }
  }
  for (const p of parts) if (p.shown.length > 255) p.shown = p.c;
  return parts;
};
const multiply = (p, q) => [
  p[0] * q[0] + p[2] * q[1], p[1] * q[0] + p[3] * q[1],
  p[0] * q[2] + p[2] * q[3], p[1] * q[2] + p[3] * q[3],
  p[0] * q[4] + p[2] * q[5] + p[4], p[1] * q[4] + p[3] * q[5] + p[5]];

// Elements are walked with a TreeWalker rather than NodeLists or HTML collections: it allocates
// one object per walk, and each step is one call. No filter is passed, as a filter calls back into
// script for every node.
const elements = root => document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT);

// Moves `walker` past its current element's subtree and returns the element there, or null.
const skipSubtree = walker => {
  while (!walker.nextSibling()) if (!walker.parentNode()) return null;
  return walker.currentNode;
};

// Calls `body` with every iframe element in `root`, `root` included, in document order.
const forEachIframe = (root, body) => {
  if (!root) return;
  const walker = elements(root);
  for (let el = root; el; el = walker.nextNode()) if (el.localName === 'iframe') body(el);
};

const hiddenFrame = { m: [1, 0, 0, 1, 0, 0], x: 0, y: 0, w: 0, h: 0, opacity: 0, visible: false };

// Positions are read without taking transforms off. Every API that returns a position gives the
// bounding box of the transformed geometry, so each element's untransformed layout position is
// rebuilt from its bounding box, its size and the transforms that map it (see
// docs/web-widget-display-list.md, H2 to H2g). Sizes come from computed styles, with padding
// truncated to 1/64 px as layout does. Percentages in transform origins and translations resolve
// against the border box snapped to device pixels, as WebKit builds a layer's transform.
const identity = [1, 0, 0, 1, 0, 0];
const truncate64 = v => Math.floor(v * 64) / 64;
const snap = v => Math.round(v * devicePixelRatio) / devicePixelRatio;
const length = (v, reference) => (v.endsWith('%') ? (parseFloat(v) / 100) * reference : px(v));
const affine = d => [d.a, d.b, d.c, d.d, d.e, d.f];
// `local` about the point (x, y): T(x, y) local T(-x, -y).
const placed = (local, x, y) => multiply(multiply([1, 0, 0, 1, x, y], local), [1, 0, 0, 1, -x, -y]);
const apply = (m, x, y) => [m[0] * x + m[2] * y + m[4], m[1] * x + m[3] * y + m[5]];
// A map without rotation or skew maps rects to rects, so any rect inverts exactly.
const axisAligned = m => Math.abs(m[1]) < 1e-9 && Math.abs(m[2]) < 1e-9;

const hasTransform = cs =>
  cs.transform !== 'none' || cs.translate !== 'none' || cs.rotate !== 'none' || cs.scale !== 'none';
// Transforms with depth cannot be undone from 2D bounding boxes; such elements are still measured
// with their transforms taken off.
const hasDepth = cs => {
  if (cs.transform.startsWith('matrix3d')) return true;
  if (cs.translate.split(' ').length > 2 || cs.scale.split(' ').length > 2) return true;
  const rotate = cs.rotate.split(' ');
  return rotate.length === 2 ? rotate[0] !== 'z' : rotate.length === 4 && (rotate[0] !== '0' || rotate[1] !== '0');
};

const originKeywords = { left: '0%', center: '50%', right: '100%', top: '0%', bottom: '100%' };
// The `transform` property from Typed OM as a matrix, with percentages in translations resolved
// against the W × H reference box. Null where Typed OM gives no transform value.
const transformMatrix = (value, W, H) => {
  if (!(value instanceof CSSTransformValue)) return null;
  try {
    return value.toMatrix();
  } catch {
    // toMatrix() throws for percentages; only then are the parts resolved one by one.
  }
  const resolve = (v, size) => {
    if (!(v instanceof CSSUnitValue)) throw new TypeError('unresolved length');
    return v.unit === 'percent' ? (v.value / 100) * size : v.to('px').value;
  };
  const m = new DOMMatrix();
  for (const part of value) {
    if (part instanceof CSSTranslate) m.translateSelf(resolve(part.x, W), resolve(part.y, H), resolve(part.z, 0));
    else m.multiplySelf(part.toMatrix());
  }
  return m;
};

// The element's transform origin and `transform` property in its local space, where the border
// box's top left is the origin and (W, H) its size snapped to device pixels.
const originAndTransform = (el, cs, W, H) => {
  let origin = null, transform = null;
  try {
    const map = el.computedStyleMap();
    origin = String(map.get('transform-origin')).split(' ');
    transform = transformMatrix(map.get('transform'), W, H);
  } catch {
    transform = null;
  }
  // Typed OM has no transform value for calc() mixing percentages and lengths; the computed
  // matrix, resolved against the unsnapped box, is used instead.
  if (!transform) transform = new DOMMatrix(cs.transform === 'none' ? undefined : cs.transform);
  if (!origin || origin.length < 2) origin = cs.transformOrigin.split(' ');
  const ox = length(originKeywords[origin[0]] ?? origin[0], W);
  const oy = length(originKeywords[origin[1]] ?? origin[1], H);
  return [ox, oy, transform];
};

// The element's own transform about its origin, in its local space: translate, rotate, scale,
// then transform. A 2D transform is composed in script as an affine array, which costs fewer
// calls into WebKit than DOMMatrix methods.
const angleUnits = { deg: Math.PI / 180, rad: 1, grad: Math.PI / 200, turn: 2 * Math.PI };
const ownAffine = (el, cs, w, h) => {
  const W = snap(w), H = snap(h);
  const [ox, oy, transform] = originAndTransform(el, cs, W, H);
  let m = [1, 0, 0, 1, ox, oy];
  if (cs.translate !== 'none') {
    const [x, y = '0px'] = cs.translate.split(' ');
    m = multiply(m, [1, 0, 0, 1, length(x, W), length(y, H)]);
  }
  if (cs.rotate !== 'none') {
    // Without depth, the axis is z or (0, 0, ±1).
    const r = cs.rotate.split(' ');
    const angle = r[r.length - 1];
    const sign = r.length === 4 ? Math.sign(parseFloat(r[2])) : 1;
    const a = sign * parseFloat(angle) * (angleUnits[angle.match(/[a-z]+$/)?.[0]] ?? 0);
    m = multiply(m, [Math.cos(a), Math.sin(a), -Math.sin(a), Math.cos(a), 0, 0]);
  }
  if (cs.scale !== 'none') {
    const [sx, sy = sx] = cs.scale.split(' ').map(parseFloat);
    m = multiply(m, [sx, 0, 0, sy, 0, 0]);
  }
  return multiply(multiply(m, affine(transform)), [1, 0, 0, 1, -ox, -oy]);
};

// The same for a transform with depth, as a DOMMatrix flattened by the caller.
const ownMatrix = (el, cs, w, h) => {
  const W = snap(w), H = snap(h);
  const [ox, oy, transform] = originAndTransform(el, cs, W, H);
  const m = new DOMMatrix().translateSelf(ox, oy);
  if (cs.translate !== 'none') {
    const [x, y = '0px', z = '0px'] = cs.translate.split(' ');
    m.translateSelf(length(x, W), length(y, H), px(z));
  }
  if (cs.rotate !== 'none') {
    const r = cs.rotate.split(' ');
    const angle = r[r.length - 1];
    const axis = r.length === 1 ? 'z' : r.length === 2 ? r[0] : null;
    const rotation = axis ? `rotate${axis.toUpperCase()}(${angle})` : `rotate3d(${r.slice(0, 3).join(',')}, ${angle})`;
    m.multiplySelf(new DOMMatrix(rotation));
  }
  if (cs.scale !== 'none') {
    const [sx, sy = sx, sz = '1'] = cs.scale.split(' ');
    m.scaleSelf(parseFloat(sx), parseFloat(sy), parseFloat(sz));
  }
  return m.multiplySelf(transform).translateSelf(-ox, -oy);
};

// The top left (x, y) of a w × h box whose corners, offset by `local` and mapped by `parent`,
// have the bounding box `r`. Linear in (x, y) once the extreme corners are known.
const boxPosition = (parent, local, w, h, r) => {
  let minX = Infinity, minY = Infinity;
  for (const [cx, cy] of [[0, 0], [w, 0], [0, h], [w, h]]) {
    const [lx, ly] = apply(local, cx, cy);
    const [qx, qy] = apply(parent, lx, ly);
    if (qx < minX) minX = qx;
    if (qy < minY) minY = qy;
  }
  const rx = r.left - minX, ry = r.top - minY;
  const det = parent[0] * parent[3] - parent[2] * parent[1];
  return [(parent[3] * rx - parent[2] * ry) / det, (-parent[1] * rx + parent[0] * ry) / det];
};

// The untransformed rect whose image under `m` has the bounding box `r`. With rotation or skew
// the size is solved from the box's extents, which needs `knownHeight` where the extents alone
// are ill-conditioned (near 45°); without it, the result there is approximate.
const invertRect = (m, r, knownHeight) => {
  const [a, b, c, d, e, f] = m;
  let w, h;
  if (axisAligned(m)) {
    w = r.width / Math.abs(a);
    h = r.height / Math.abs(d);
  } else if (knownHeight !== undefined) {
    h = knownHeight;
    w = Math.abs(a) >= Math.abs(b)
      ? (r.width - Math.abs(c) * h) / Math.abs(a)
      : (r.height - Math.abs(d) * h) / Math.abs(b);
  } else {
    const det = Math.abs(a) * Math.abs(d) - Math.abs(c) * Math.abs(b);
    w = (Math.abs(d) * r.width - Math.abs(c) * r.height) / det;
    h = (-Math.abs(b) * r.width + Math.abs(a) * r.height) / det;
  }
  const rx = r.left - e - Math.min(0, a) * w - Math.min(0, c) * h;
  const ry = r.top - f - Math.min(0, b) * w - Math.min(0, d) * h;
  const det = a * d - c * b;
  return { x: (d * rx - c * ry) / det, y: (-b * rx + a * ry) / det, w, h };
};

// Under rotation or skew, a text rect's extents do not determine its height near 45°. A caret
// is a zero-width rect of the text's height whose extents give that height at any angle. Returns
// undefined for text without a visible character or a caret.
const caretHeight = (node, m) => {
  const start = node.data.search(/\S/);
  if (start < 0) return undefined;
  const range = document.createRange();
  range.setStart(node, start);
  range.setEnd(node, start);
  const caret = range.getClientRects()[0];
  return caret ? (caret.width + caret.height) / (Math.abs(m[2]) + Math.abs(m[3])) : undefined;
};

// Padding and borders on both sides, with padding truncated to 1/64 px as layout does.
const horizontalInsets = cs =>
  truncate64(px(cs.paddingLeft)) + truncate64(px(cs.paddingRight)) + px(cs.borderLeftWidth) + px(cs.borderRightWidth);
const verticalInsets = cs =>
  truncate64(px(cs.paddingTop)) + truncate64(px(cs.paddingBottom)) + px(cs.borderTopWidth) + px(cs.borderBottomWidth);

const shadowPattern = /(rgba?\([^)]*\))\s+(-?[\d.]+)px\s+(-?[\d.]+)px\s+(-?[\d.]+)px(?:\s+(-?[\d.]+)px)?(\s+inset)?/g;

// An element's outer box shadows as [index, blurred, ...values], the last listed first, when
// each can be sent: those without blur as [color, x, y, spread] (hardShadows) and blurred ones
// as [color, x, y, blur, spread] (blurredShadows), mixed in their order (H119); empty otherwise.
const outerShadows = (cs, w, h) => {
  if (cs.boxShadow === 'none') return [];
  const hard = hardShadows(cs), blurred = blurredShadows(cs, w, h);
  let outer = 0, count = 0;
  for (const match of cs.boxShadow.matchAll(shadowPattern)) {
    count++;
    if (!match[6]) outer++;
  }
  if (!hard || !blurred || count !== cs.boxShadow.split(/,(?![^(]*\))/).length
    || hard.length + blurred.length !== outer) return [];
  return [...hard.map(([i, ...v]) => [i, false, ...v]), ...blurred.map(([i, ...v]) => [i, true, ...v])]
    .sort((a, b) => b[0] - a[0]);
};

// An element's outer box shadows without blur as [index, color, x, y, spread], when its
// background and borders are opaque, so that each is a box painted under it, or its corners
// are square, so that each is the part of that box outside the border box (H79, H88); null
// when one can't be sent.
const hardShadows = cs => {
  const sides = ['Top', 'Right', 'Bottom', 'Left'];
  const covers = /^rgb\(/.test(cs.backgroundColor)
    && sides.every(s => px(cs[`border${s}Width`]) === 0 || /^rgb\(/.test(cs[`border${s}Color`]));
  // Under a box that doesn't cover them, shadows are sent around a square box only (H88).
  const square = ['TopLeft', 'TopRight', 'BottomRight', 'BottomLeft'].every(c => px(cs[`border${c}Radius`]) === 0);
  const radius = px(cs.borderTopLeftRadius);
  const shadows = [];
  let index = 0;
  for (const match of cs.boxShadow.matchAll(shadowPattern)) {
    index++;
    if (match[6] || parseFloat(match[4]) !== 0) continue;
    const spread = parseFloat(match[5] || '0');
    // A radius smaller than the spread grows by less than the spread (CSS Backgrounds 3).
    if ((!covers && !square) || (radius > 0 && radius < spread)) return null;
    shadows.push([index, match[1], parseFloat(match[2]), parseFloat(match[3]), spread]);
  }
  return shadows;
};

// An element's blurred outer box shadows as [index, color, x, y, blur, spread], each sent as a
// shadow item that LDTX blurs as WebKit does (H114), when its corners are circular and fit the
// box, w × h (H118), or all one ellipse that fits it (H212); null when one can't be sent.
const blurredShadows = (cs, w, h) => {
  const corners = ['TopLeft', 'TopRight', 'BottomRight', 'BottomLeft'].map(c => cs[`border${c}Radius`]);
  const [tl, tr, br, bl] = corners.map(px);
  const ellipse = /^([\d.]+)px ([\d.]+)px$/.exec(corners[0]);
  const fits = corners.every(c => /^[\d.]+px$/.test(c))
    ? tl + tr <= w && bl + br <= w && tl + bl <= h && tr + br <= h
    : !!ellipse && corners.every(c => c === corners[0])
      && 2 * parseFloat(ellipse[1]) <= w && 2 * parseFloat(ellipse[2]) <= h;
  const shadows = [];
  let index = 0;
  for (const match of cs.boxShadow.matchAll(shadowPattern)) {
    index++;
    const blur = parseFloat(match[4]);
    if (match[6] || !(blur > 0)) continue;
    if (!fits) return null;
    shadows.push([index, match[1], parseFloat(match[2]), parseFloat(match[3]), blur, parseFloat(match[5] || '0')]);
  }
  return shadows;
};

// An element's inset box shadows as [color, x, y, spread, blur] (H89, H152); empty otherwise.
// A rounded one's corners must be circular, its borders alike, and its shadows blurred (H216).
const insetShadows = cs => {
  if (!/inset/.test(cs.boxShadow)) return [];
  const rounded = !['TopLeft', 'TopRight', 'BottomRight', 'BottomLeft'].every(c => px(cs[`border${c}Radius`]) === 0);
  if (rounded && insetRadii(cs) === null) return [];
  const shadows = [];
  const pattern = /(rgba?\([^)]*\))\s+(-?[\d.]+)px\s+(-?[\d.]+)px\s+(-?[\d.]+)px(?:\s+(-?[\d.]+)px)?\s+inset/g;
  for (const match of cs.boxShadow.matchAll(pattern)) {
    const blur = parseFloat(match[4]);
    if (!(blur >= 0) || (rounded && !(blur > 0))) return [];
    shadows.push([match[1], parseFloat(match[2]), parseFloat(match[3]), parseFloat(match[5] || '0'), blur]);
  }
  return shadows;
};

// A rounded element's padding box corner radii, top left first, as WebKit's inner border shape
// shrinks them: each circular corner less the border width, which all sides share; null when
// a corner isn't circular in pixels or the sides' widths differ (H216).
const insetRadii = cs => {
  const widths = ['Top', 'Right', 'Bottom', 'Left'].map(s => px(cs[`border${s}Width`]));
  if (widths.some(v => v !== widths[0])) return null;
  const radii = [];
  for (const c of ['TopLeft', 'TopRight', 'BottomRight', 'BottomLeft']) {
    if (!/^[\d.]+px$/.test(cs[`border${c}Radius`])) return null;
    radii.push(Math.max(0, px(cs[`border${c}Radius`]) - widths[0]));
  }
  return radii;
};

// The parts of rect a outside rect b, as up to four rects: the bands above and below b, then
// those left and right of it between them (H88).
const rectMinus = ([ax, ay, aw, ah], [bx, by, bw, bh]) => {
  const ar = ax + aw, ab = ay + ah, br = bx + bw, bb = by + bh;
  if (br <= ax || bx >= ar || bb <= ay || by >= ab) return [[ax, ay, aw, ah]];
  const parts = [], top = Math.max(ay, by), bottom = Math.min(ab, bb);
  if (by > ay) parts.push([ax, ay, aw, by - ay]);
  if (bb < ab) parts.push([ax, bb, aw, ab - bb]);
  if (bx > ax) parts.push([ax, top, bx - ax, bottom - top]);
  if (br < ar) parts.push([br, top, ar - br, bottom - top]);
  return parts;
};

// An element's text shadows as [color, x, y, blur] (H86). Blurred ones are sent only under a
// translation, where the renderer blurs them as WebKit does (H139); otherwise none are.
const textShadows = (cs, m) => {
  if (cs.textShadow === 'none') return [];
  const shadows = [];
  const translated = m[0] === 1 && m[1] === 0 && m[2] === 0 && m[3] === 1;
  const pattern = /(rgba?\([^)]*\))\s+(-?[\d.]+)px\s+(-?[\d.]+)px\s+(-?[\d.]+)px/g;
  for (const match of cs.textShadow.matchAll(pattern)) {
    const blur = parseFloat(match[4]);
    if (blur !== 0 && (!translated || !(blur > 0 && blur <= 1000))) return [];
    shadows.push([match[1], parseFloat(match[2]), parseFloat(match[3]), blur]);
  }
  return shadows.length === cs.textShadow.split(/,(?![^(]*\))/).length ? shadows : [];
};

// The solid, double, dotted and dashed decorations an element's text draws, from it and the inline ancestors that
// propagate theirs to it, up to the nearest block, as { line, color, top, thickness } with `top`
// below the text box's top less the ascent for an underline (H98), or below the box top for an
// overline and a line-through (H100). Their geometry follows WebKit: an auto thickness is the
// decorating box's font size / 16 and an auto underline offset max(1, ⌈font size / 32⌉); an
// overline sits that auto thickness less its own below the top, and a line-through 2/3 of the
// ascent below it, moved down by half the auto thickness less half its own. A double line has a
// second one two thicknesses below the first (H101). A dotted line is squares a thickness wide a
// thickness apart and a dashed one dashes two thicknesses long two apart, from the line's start
// and cut at its end (H102). Other positions, styles and thicknesses send none.
const decorationLines = (el, ascent) => {
  const found = [];
  for (let e = el; e; e = e.parentElement) {
    const cs = getComputedStyle(e);
    const kinds = cs.textDecorationLine.split(' ').filter(k => k !== 'none');
    if (kinds.length) {
      const size = px(cs.fontSize), thickness = cs.textDecorationThickness, offset = cs.textUnderlineOffset;
      // A wavy line is drawn only as an underline (H155).
      const wavy = cs.textDecorationStyle === 'wavy';
      if (!/^(solid|double|dotted|dashed|wavy)$/.test(cs.textDecorationStyle) || !kinds.every(k => /^(underline|overline|line-through)$/.test(k))
        || (wavy && kinds.some(k => k !== 'underline'))) return [];
      if (thickness !== 'auto' && !/px$/.test(thickness)) return [];
      const auto = size / 16, width = thickness === 'auto' ? auto : px(thickness);
      for (const line of kinds) {
        let top;
        if (line === 'underline') {
          if (cs.textUnderlinePosition !== 'auto' || (offset !== 'auto' && !/px$/.test(offset))) return [];
          top = ascent + (offset === 'auto' ? Math.max(1, Math.ceil(size / 32)) : px(offset));
        } else if (line === 'overline') top = auto - width;
        else top = 2 / 3 * ascent + auto / 2 - width / 2;
        found.push({ line, color: cs.textDecorationColor, top, thickness: width, style: cs.textDecorationStyle, size });
      }
    }
    if (cs.display !== 'inline') break;
  }
  return found;
};

const WAVE_OFFSET = 1;

// Characters whose glyphs may reach below the baseline, where skipped ink would split an
// underline (H98), or above the ascent, where it would split an overline (H100): lines holding
// any are left without one.
const descending = /[^A-PR-Za-fhik-or-xz0-9\s.,'"!?:&%#*+=<>~-]/;
const ascending = /[^\x20-\x7e]/;

// Whether an element's borders are all double, of one width and one color (H87).
const doubleBorder = cs => {
  const sides = ['Top', 'Right', 'Bottom', 'Left'];
  return sides.every(s => cs[`border${s}Style`] === 'double' && cs[`border${s}Width`] === cs.borderTopWidth
    && cs[`border${s}Color`] === cs.borderTopColor) && px(cs.borderTopWidth) >= 3;
};

// The insets (left, top, right, bottom) of an element's background clipped to its padding or
// content box, when its corners are square or the insets are all equal; null otherwise (H90).
const clippedBackground = cs => {
  const clip = cs.backgroundClip;
  if (clip !== 'padding-box' && clip !== 'content-box') return null;
  const sides = ['Left', 'Top', 'Right', 'Bottom'];
  const insets = sides.map(s => (cs[`border${s}Style`] === 'none' ? 0 : px(cs[`border${s}Width`]))
    + (clip === 'content-box' ? px(cs[`padding${s}`]) : 0));
  const square = ['TopLeft', 'TopRight', 'BottomRight', 'BottomLeft'].every(c => px(cs[`border${c}Radius`]) === 0);
  return square || insets.every(i => i === insets[0]) ? insets : null;
};

// An element's square dashed or dotted border as { style, width, color, visible, colors }, its
// visible sides (top, right, bottom, left) all of that style, one width and one opaque color, and
// the others absent (H92, H93, H220); or all four visible, each opaque and of another color than
// both its neighbors, with `colors` each side's (H226). Null otherwise.
const dashedBorder = cs => {
  const sides = ['Top', 'Right', 'Bottom', 'Left'];
  const visible = sides.map(s => cs[`border${s}Style`] !== 'none' && cs[`border${s}Style`] !== 'hidden'
    && px(cs[`border${s}Width`]) > 0);
  const first = sides.find((s, i) => visible[i]);
  if (!first) return null;
  const style = cs[`border${first}Style`], width = cs[`border${first}Width`], color = cs[`border${first}Color`];
  if ((style !== 'dashed' && style !== 'dotted') || !/^rgb\(/.test(color)) return null;
  if (!['TopLeft', 'TopRight', 'BottomRight', 'BottomLeft'].every(c => px(cs[`border${c}Radius`]) === 0)) return null;
  if (!sides.every((s, i) => !visible[i] || (cs[`border${s}Style`] === style && cs[`border${s}Width`] === width)))
    return null;
  if (sides.every((s, i) => !visible[i] || cs[`border${s}Color`] === color)) {
    return { style, width: px(width), color, visible };
  }
  const colors = sides.map(s => cs[`border${s}Color`]);
  if (visible.every(v => v) && colors.every(c => /^rgb\(/.test(c))
    && colors.every((c, i) => c !== colors[(i + 1) % 4])) {
    return { style, width: px(width), color, visible, colors };
  }
  return null;
};

// The radius of an element's dashed or dotted border, when every side is dashed, or every side
// dotted (H209), in one width and one opaque
// color and every corner has one circular radius in pixels wider than the border, so the inner
// edge arcs too; null otherwise (H208).
const roundedDashedRadius = cs => {
  const sides = ['Top', 'Right', 'Bottom', 'Left'];
  const style = cs.borderTopStyle;
  if (style !== 'dashed' && style !== 'dotted') return null;
  if (!sides.every(s => cs[`border${s}Style`] === style && cs[`border${s}Width`] === cs.borderTopWidth
    && cs[`border${s}Color`] === cs.borderTopColor) || !/^rgb\(/.test(cs.borderTopColor)) return null;
  const radius = cs.borderTopLeftRadius;
  if (!/^[\d.]+px$/.test(radius)
    || !['TopRight', 'BottomRight', 'BottomLeft'].every(c => cs[`border${c}Radius`] === radius)) return null;
  const width = px(cs.borderTopWidth);
  return width > 0 && px(radius) > width ? px(radius) : null;
};

// A polygon clipped to a convex one, both lists of [x, y] in either winding (Sutherland–Hodgman).
const clipToConvex = (points, clip) => {
  const area = clip.reduce((a, [x0, y0], i) => { const [x1, y1] = clip[(i + 1) % clip.length]; return a + x0 * y1 - x1 * y0; }, 0);
  let out = points;
  for (let i = 0; i < clip.length && out.length; i++) {
    const [ax, ay] = clip[i], [bx, by] = clip[(i + 1) % clip.length];
    const side = ([px0, py0]) => Math.sign(area) * ((bx - ax) * (py0 - ay) - (by - ay) * (px0 - ax));
    const next = [];
    for (let j = 0; j < out.length; j++) {
      const p = out[j], q = out[(j + 1) % out.length], sp = side(p), sq = side(q);
      if (sp >= 0) next.push(p);
      if ((sp > 0 && sq < 0) || (sp < 0 && sq > 0)) {
        const k = sp / (sp - sq);
        next.push([p[0] + k * (q[0] - p[0]), p[1] + k * (q[1] - p[1])]);
      }
    }
    out = next;
  }
  return out;
};

// The rectangles of a dashed border of width t around (x, y, w, h), as WebKit draws each side as a
// line: a square of min(2t, max(t, length / 3)) at each end, then dashes and gaps of
// min(3t, max(t, rest / 3)) over the rest, with the pattern's phase balancing it between the
// ends (H92). A dotted one has squares, dots and gaps of t (H93).
const dashedSides = (x, y, w, h, t, dotted, visible = [true, true, true, true]) => {
  const rects = [];
  const side = (length, at) => {
    const corner = dotted ? t : Math.min(2 * t, Math.max(t, length / 3));
    const rest = length - 2 * corner;
    if (rest <= 0) {
      at(0, length);
      return;
    }
    at(0, corner);
    at(length - corner, corner);
    const pattern = dotted ? t : Math.min(3 * t, Math.max(t, rest / 3));
    const segments = Math.floor(rest / pattern), remainder = rest - segments * pattern;
    let offset = pattern;
    if (segments % 2 && remainder) offset -= remainder / 2;
    else if (!(segments % 2)) offset += remainder ? offset - (pattern + remainder) / 2 : pattern / 2;
    let phase = offset % (2 * pattern);
    for (let s = 0; s < rest;) {
      const on = phase < pattern;
      const run = Math.min((on ? pattern : 2 * pattern) - phase, rest - s);
      if (on && run > 0) at(corner + s, run);
      s += run;
      phase = (phase + run) % (2 * pattern);
    }
  };
  // Only the visible sides, each a line its full length (H220).
  // Each rect carries its side's index (top, right, bottom, left) after it.
  if (visible[0]) side(w, (s, l) => rects.push([x + s, y, l, t, 0]));
  if (visible[2]) side(w, (s, l) => rects.push([x + s, y + h - t, l, t, 2]));
  if (visible[3]) side(h, (s, l) => rects.push([x, y + s, t, l, 3]));
  if (visible[1]) side(h, (s, l) => rects.push([x + w - t, y + s, t, l, 1]));
  return rects;
};

// A lone opaque box masked by one linear gradient, as the gradient of its color that the mask's
// alpha gives, which H113 draws (H183): each stop takes the box's color at the stop's alpha.
// Null for other elements and masks; the mask must be sized, placed and repeated by default.
const maskedGradient = (el, cs, x, y, w, h, own = false) => {
  const mask = cs.maskImage ?? cs.webkitMaskImage;
  if (!mask || !mask.startsWith('linear-gradient(')) return null;
  if (!/^rgb\(/.test(cs.backgroundColor) || cs.backgroundImage !== 'none' || cs.boxShadow !== 'none'
    || cs.filter !== 'none' || cs.mixBlendMode !== 'normal') return null;
  if (!/^(auto|auto auto)$/.test(cs.maskSize ?? 'auto') || !/^(repeat|repeat repeat)$/.test(cs.maskRepeat ?? 'repeat')
    || !/^(0% 0%|0px 0px)$/.test(cs.maskPosition ?? '0% 0%') || (cs.maskClip ?? 'border-box') !== 'border-box'
    || (cs.maskOrigin ?? 'border-box') !== 'border-box' || (cs.maskComposite ?? 'add') !== 'add'
    || !/^(match-source|alpha)$/.test(cs.maskMode ?? 'match-source')) return null;
  if (['Top', 'Right', 'Bottom', 'Left'].some(s => cs[`border${s}Style`] !== 'none' && px(cs[`border${s}Width`]) > 0)) {
    return null;
  }
  if (!['TopLeft', 'TopRight', 'BottomRight', 'BottomLeft'].every(c => px(cs[`border${c}Radius`]) === 0)) return null;
  if (el.firstElementChild || el.textContent.trim()) return null;
  if (!['::before', '::after'].every(p => getComputedStyle(el, p).content === 'none')) return null;
  // The mask's own gradient, for the renderer to composite into the box destination in (H199).
  if (own) {
    if (/color\(|hsl|oklab|oklch|lab\(|lch\(/.test(mask)) return null;
    const gradient = smoothGradient(styleWith(cs, { backgroundImage: mask }), x, y, w, h);
    return gradient && !gradient.radial && !gradient.conic ? gradient : null;
  }
  const [r, g, b] = cs.backgroundColor.match(/[\d.]+/g).slice(0, 3);
  let failed = false;
  // Each stop's color becomes the box's at the stop's alpha.
  const image = mask.replace(/rgba?\(([^)]*)\)/g, (_, inner) => {
    const parts = inner.split(',').map(s => s.trim());
    if (parts.length !== 3 && parts.length !== 4) failed = true;
    const alpha = parts.length === 4 ? parseFloat(parts[3]) : 1;
    return alpha >= 1 ? `rgb(${r}, ${g}, ${b})` : `rgba(${r}, ${g}, ${b}, ${alpha})`;
  });
  if (failed || /color\(|hsl|oklab|oklch|lab\(|lch\(/.test(image)) return null;
  const view = new Proxy(cs, { get: (target, key) => key === 'backgroundImage' ? image
    : typeof target[key] === 'function' ? target[key].bind(target) : target[key] });
  return smoothGradient(view, x, y, w, h);
};

// The emphasis marks over horizontal `line`, as text items, when the element's emphasis is a
// filled or open dot or circle over the text (H195); empty otherwise. WebKit draws each mark in
// the text's font at half its size (FontCascade::drawEmphasisMarks), the middle of the mark's
// glyph bounds over the middle of its cluster's glyph's, which LDTX reads from Core Text: each
// item is placed at its cluster's start and carries the cluster. The marks' baseline lies the
// text font's ascent and the mark font's whole descent above the text's, which Core Graphics
// moves down to a device pixel. Spaces and punctuation take no mark.
const emphasisMarks = (cs, line, font, typeset) => {
  const style = cs.textEmphasisStyle ?? cs.webkitTextEmphasisStyle;
  const marks = { 'filled dot': '\u2022', dot: '\u2022', 'open dot': '\u25E6', 'filled circle': '\u25CF',
    circle: '\u25CF', 'open circle': '\u25CB' };
  const mark = marks[style];
  const position = cs.textEmphasisPosition ?? cs.webkitTextEmphasisPosition ?? 'over right';
  if (!mark || !position.startsWith('over') || cs.writingMode !== 'horizontal-tb' || !line.glyphs.length
    || font.letterSpacing || font.wordSpacing) return [];
  const color = cs.textEmphasisColor ?? cs.webkitTextEmphasisColor;
  if (!/^rgba?\(/.test(color)) return [];
  generatedContext ??= new OffscreenCanvas(1, 1).getContext('2d');
  const shape = size => `${font.italic ? 'italic' : 'normal'} ${font.weight} ${size}px ${font.family}`;
  generatedContext.font = shape(font.size);
  const text = generatedContext.measureText(line.glyphs.map(g => g.c).join(''));
  // The line's height is the font's ascent and descent in floats, where the canvas rounds them.
  const baseline = line.y + line.h - text.fontBoundingBoxDescent;
  const ascent = line.h - text.fontBoundingBoxDescent;
  const markSize = font.size / 2;
  generatedContext.font = shape(markSize);
  const m = generatedContext.measureText(mark);
  const markAscent = m.fontBoundingBoxAscent, markDescent = m.fontBoundingBoxDescent;
  // WebKit adds the offset to the text's baseline, already on the nearest device pixel, and Core
  // Graphics floors the sum in its bottom-up context: down the page, the next device pixel.
  const dpr = devicePixelRatio;
  const markBaseline = Math.ceil(Math.round(baseline * dpr) - (ascent + Math.round(markDescent)) * dpr - 1e-6) / dpr;
  const items = [];
  let before = '';
  generatedContext.font = shape(font.size);
  for (const glyph of line.glyphs) {
    // A typeset line's clusters start where the text before them ends.
    const start = typeset ? line.x + generatedContext.measureText(before).width : glyph.x;
    before += glyph.c;
    if (/^[\s\p{P}]+$/u.test(glyph.c)) continue;
    items.push({ kind: 2, x: start, y: markBaseline - markAscent, w: generatedContext.measureText(glyph.c).width,
      h: markAscent + markDescent, glyphs: [{ c: mark, x: start }], marks: glyph.c,
      font: { ...font, size: markSize, smallCaps: undefined }, fill: color, typeset: true });
  }
  return items;
};

// Whether `line` of an element in vertical writing is one cluster that WebKit sets upright under
// the default text orientation: a kana or a Han ideograph, whose vertical forms are the glyphs
// themselves (H187). Punctuation, which takes vertical forms, and other scripts, set sideways,
// are not.
const uprightCluster = (cs, line) => /^vertical-(rl|lr)$/.test(cs.writingMode) && cs.textOrientation === 'mixed'
  && line.glyphs.length === 1 && /^[\u3041-\u3096\u30A1-\u30FA\u3400-\u4DBF\u4E00-\u9FFF\uF900-\uFAFF]$/.test(line.glyphs[0].c);

// An SVG circle or rectangle filled with one opaque color, without a transform, a view box or a
// filter on it or the SVG elements around it, as a box: a circle's radius is half its side
// (H184), a rectangle's its corners' when they are circular (H185). A solid opaque stroke centered
// on its outline grows the box by half its width and becomes the box's border (H191). A filled
// ellipse is a circle of its horizontal radius under a vertical scale (H193). Its fill, width and
// height, radius, border and vertical scale, or null for other elements.
const svgShape = (el, cs) => {
  if (!(el instanceof SVGCircleElement || el instanceof SVGRectElement || el instanceof SVGEllipseElement)) return null;
  if (!/^rgb\(/.test(cs.fill) || parseFloat(cs.fillOpacity) !== 1) return null;
  const stroked = cs.stroke !== 'none';
  if (stroked && (!/^rgb\(/.test(cs.stroke) || parseFloat(cs.strokeOpacity) !== 1 || cs.strokeDasharray !== 'none'
    || !cs.strokeWidth.endsWith('px') || cs.strokeLinejoin !== 'miter' || cs.vectorEffect !== 'none')) return null;
  const stroke = stroked ? px(cs.strokeWidth) : 0;
  if (!(stroke >= 0)) return null;
  const grown = (size, radius) => ({ fill: cs.fill, w: size[0] + stroke, h: size[1] + stroke,
    radius: radius > 0 ? radius + stroke / 2 : 0, borderWidth: stroke, border: stroked ? cs.stroke : cs.fill });
  for (let e = el; e instanceof SVGElement; e = e.parentElement) {
    const s = getComputedStyle(e);
    if (s.transform !== 'none' || s.filter !== 'none' || s.clipPath !== 'none' || s.maskImage !== 'none') return null;
    if (e.hasAttribute('transform') || (e.localName === 'svg' && e.hasAttribute('viewBox'))) return null;
    if (e.localName === 'svg') break;
  }
  if (el instanceof SVGEllipseElement) {
    const rx = el.rx.baseVal.value, ry = el.ry.baseVal.value;
    if (!(rx > 0 && ry > 0) || stroked) return null;
    return { ...grown([2 * rx, 2 * rx], rx), scaleY: ry / rx };
  }
  if (el instanceof SVGCircleElement) {
    const r = el.r.baseVal.value;
    return r > 0 && stroke < 2 * r ? grown([2 * r, 2 * r], r) : null;
  }
  // A rectangle's corner radii as SVG resolves them: either one stands for both when the other is
  // auto, and each is clamped to half its side.
  const w = el.width.baseVal.value, h = el.height.baseVal.value;
  if (!(w > 0 && h > 0)) return null;
  let rx = cs.rx === 'auto' ? null : px(cs.rx), ry = cs.ry === 'auto' ? null : px(cs.ry);
  rx ??= ry ?? 0;
  ry ??= rx;
  rx = Math.min(rx, w / 2);
  ry = Math.min(ry, h / 2);
  // A stroke as wide as the smaller side would leave no inside, which a border can't draw.
  return rx === ry && stroke < Math.min(w, h) ? grown([w, h], rx) : null;
};

// An element's background image as its URL and tiles, [x, y, w, h] each, when it is one `url()`
// image repeated at a size in pixels from the padding box's corner, over a square box without a
// border, whose tiles cover it exactly (H181); null otherwise.
const backgroundTiles = (cs, x, y, w, h) => {
  const url = /^url\("([^"]*)"\)$/.exec(cs.backgroundImage);
  const size = /^([\d.]+)px ([\d.]+)px$/.exec(cs.backgroundSize);
  if (!url || !size || cs.backgroundRepeat !== 'repeat' || !/^0(%|px) 0(%|px)$/.test(cs.backgroundPosition)
    || cs.backgroundOrigin !== 'padding-box' || cs.backgroundClip !== 'border-box'
    || cs.backgroundAttachment !== 'scroll') return null;
  if (!['TopLeft', 'TopRight', 'BottomRight', 'BottomLeft'].every(c => px(cs[`border${c}Radius`]) === 0)) return null;
  if (['Top', 'Right', 'Bottom', 'Left'].some(s => cs[`border${s}Style`] !== 'none' && px(cs[`border${s}Width`]) > 0)) {
    return null;
  }
  const [tw, th] = [parseFloat(size[1]), parseFloat(size[2])];
  if (!(tw > 0 && th > 0) || !Number.isInteger(w / tw) || !Number.isInteger(h / th) || w / tw * (h / th) > 256) return null;
  const tiles = [];
  for (let ty = 0; ty < h; ty += th) for (let tx = 0; tx < w; tx += tw) tiles.push([x + tx, y + ty, tw, th]);
  return { url: url[1], tiles };
};

// The one tile of a background image sized in pixels and not repeated, as [x, y, w, h], placed at
// pixels or percentages from the padding box's corner over a square box without a border, when
// the tile lies inside the box; null otherwise (H205).
const placedTile = (cs, x, y, w, h) => {
  const size = /^([\d.]+)px ([\d.]+)px$/.exec(cs.backgroundSize);
  const position = /^(-?[\d.]+)(%|px) (-?[\d.]+)(%|px)$/.exec(cs.backgroundPosition);
  if (!size || !position || cs.backgroundRepeat !== 'no-repeat' || cs.backgroundOrigin !== 'padding-box'
    || cs.backgroundClip !== 'border-box' || cs.backgroundAttachment !== 'scroll') return null;
  if (!['TopLeft', 'TopRight', 'BottomRight', 'BottomLeft'].every(c => px(cs[`border${c}Radius`]) === 0)) return null;
  if (['Top', 'Right', 'Bottom', 'Left'].some(s => cs[`border${s}Style`] !== 'none' && px(cs[`border${s}Width`]) > 0)) {
    return null;
  }
  const [tw, th] = [parseFloat(size[1]), parseFloat(size[2])];
  const at = (value, unit, room) => (unit === '%' ? room * parseFloat(value) / 100 : parseFloat(value));
  const [tx, ty] = [at(position[1], position[2], w - tw), at(position[3], position[4], h - th)];
  if (!(tw > 0 && th > 0) || tx < 0 || ty < 0 || tx + tw > w || ty + th > h) return null;
  return [x + tx, y + ty, tw, th];
};

// The constant segments of an element's background image as [x, y, w, h, color] rectangles, when
// it is one linear gradient along an axis whose stops all have positions and whose colors change
// only where two stops meet, over a square padding box with default sizing and no translucent
// border it would repeat under; empty otherwise (H95).
const hardGradient = (cs, x, y, w, h) => {
  const image = cs.backgroundImage;
  if (!image.startsWith('linear-gradient(') || !image.endsWith(')')) return [];
  if (!['TopLeft', 'TopRight', 'BottomRight', 'BottomLeft'].every(c => px(cs[`border${c}Radius`]) === 0)) return [];
  if (!/^(auto|auto auto)$/.test(cs.backgroundSize) || cs.backgroundRepeat !== 'repeat'
    || !/^0(%|px) 0(%|px)$/.test(cs.backgroundPosition) || cs.backgroundClip !== 'border-box'
    || cs.backgroundOrigin !== 'padding-box') return [];
  const sides = ['Left', 'Top', 'Right', 'Bottom'];
  const widths = sides.map(s => (cs[`border${s}Style`] === 'none' ? 0 : px(cs[`border${s}Width`])));
  if (widths.some((v, i) => v > 0 && !/^rgb\(/.test(cs[`border${sides[i]}Color`]))) return [];
  const args = image.slice('linear-gradient('.length, -1).split(/,(?![^(]*\))/).map(a => a.trim());
  const directions = { '90deg': 'right', 'to right': 'right', '270deg': 'left', 'to left': 'left',
    '180deg': 'bottom', 'to bottom': 'bottom', '0deg': 'top', 'to top': 'top' };
  let direction = 'bottom';
  if (!/^(rgb|color\()/.test(args[0])) {
    direction = directions[args.shift()];
    if (!direction) return [];
  }
  const [px0, py0] = [x + widths[0], y + widths[1]];
  const [pw, ph] = [w - widths[0] - widths[2], h - widths[1] - widths[3]];
  const length = direction === 'right' || direction === 'left' ? pw : ph;
  const stops = [];
  for (const arg of args) {
    const match = /^(rgba?\([^)]*\))\s+(-?[\d.]+)(px|%)$/.exec(arg);
    if (!match) return [];
    const at = match[3] === '%' ? (parseFloat(match[2]) / 100) * length : parseFloat(match[2]);
    stops.push([match[1], Math.max(at, stops.length ? stops[stops.length - 1][1] : -Infinity)]);
  }
  if (stops.length < 2) return [];
  const segments = [[stops[0][0], -Infinity, stops[0][1]]];
  for (let i = 0; i + 1 < stops.length; i++) {
    const [[c0, p0], [c1, p1]] = [stops[i], stops[i + 1]];
    if (p1 === p0) continue;
    if (c0 !== c1) return [];
    segments.push([c0, p0, p1]);
  }
  segments.push([stops[stops.length - 1][0], stops[stops.length - 1][1], Infinity]);
  // A translucent segment is left to the smooth gradient, which Core Graphics dithers (H167).
  if (segments.some(([color]) => color.startsWith('rgba(') && color !== 'rgba(0, 0, 0, 0)')) return [];
  const rects = [];
  for (const [color, from, to] of segments) {
    const a = Math.max(0, from), b = Math.min(length, to);
    if (b <= a || color === 'rgba(0, 0, 0, 0)') continue;
    if (direction === 'right') rects.push([px0 + a, py0, b - a, ph, color]);
    else if (direction === 'left') rects.push([px0 + length - b, py0, b - a, ph, color]);
    else if (direction === 'bottom') rects.push([px0, py0 + a, pw, b - a, color]);
    else rects.push([px0, py0 + length - b, pw, b - a, color]);
  }
  return rects;
};

// The stops of a repeating linear gradient as WebKit's StyleGradient spreads them over the line:
// copies before the first stop back past 0 and after the last on past 1, a copy of the last
// stop where the first begins and of the first where the last ends. A radial gradient's go on
// past `extent`, the farthest corner over its radius (H128). A period too short or too many
// stops sends nothing.
const repeatStops = (stops, extent = 1) => {
  const n = stops.length, f = Math.fround, at = stops.map(([, t]) => f(t));
  if (n < 2 || !(f(f(at[n - 1] - at[0]) / extent) >= 1 / (2 << 15))) return null;
  const before = [], after = [];
  for (let t = at[0], k = n - 1; at[0] > 0 && before.length <= 1024; k = (k + n - 1) % n) {
    before.push([stops[k][0], t]);
    if (t < 0) break;
    if (k) t = f(t - f(at[k] - at[k - 1]));
  }
  for (let t = at[n - 1], k = 0; at[n - 1] < extent && after.length <= 1024; k = (k + 1) % n) {
    after.push([stops[k][0], t]);
    if (t > extent) break;
    if (k < n - 1) t = f(t + f(at[k + 1] - at[k]));
  }
  if (before.length + after.length > 1024) return null;
  return [...before.reverse(), ...stops.map(([c], i) => [c, at[i]]), ...after];
};

// An element's background image as a gradient item's fields, when it is one linear gradient at an
// angle or toward a side, under the conditions hardGradient sets, with stops of opaque or
// translucent colors at positions, or none: {x, y, w, h} its padding box, `line` the gradient
// line's start and end in the same pixels, and `stops` "color location" pairs along it, joined by
// ";", the locations from 0 to 1 (H113). A radial gradient of an ellipse or circle sends `line`
// as its center and its horizontal and vertical radii, with `radial` set, and its stops along the
// horizontal radius, as WebKit sizes and fills it (H124). A repeating linear gradient sends its
// stops repeated past both ends of the line (H127). Null otherwise.
// An element's corner radii, top left first, when each is circular and they fit its w × h box
// without CSS scaling them down; null otherwise (H135).
const circularCorners = (cs, w, h) => {
  const corners = ['TopLeft', 'TopRight', 'BottomRight', 'BottomLeft'].map(c => {
    const [a, b = a] = cs[`border${c}Radius`].split(' ');
    return /px$/.test(a) && a === b ? px(a) : NaN;
  });
  if (!corners.every(v => v >= 0)) return null;
  const [tl, tr, br, bl] = corners;
  return tl + tr <= w && bl + br <= w && tl + bl <= h && tr + br <= h ? corners : null;
};

const smoothGradient = (cs, x, y, w, h) => {
  const image = cs.backgroundImage;
  const repeating = image.startsWith('repeating-'), name = repeating ? image.slice(10) : image;
  const radial = name.startsWith('radial-gradient('), conic = name.startsWith('conic-gradient(');
  if (!(radial || conic || name.startsWith('linear-gradient(')) || !image.endsWith(')')) return null;
  const corners = circularCorners(cs, w, h);
  if (!corners) return null;
  if (!/^(auto|auto auto)$/.test(cs.backgroundSize) || cs.backgroundRepeat !== 'repeat'
    || !/^0(%|px) 0(%|px)$/.test(cs.backgroundPosition) || cs.backgroundClip !== 'border-box'
    || cs.backgroundOrigin !== 'padding-box') return null;
  const sides = ['Left', 'Top', 'Right', 'Bottom'];
  const widths = sides.map(s => (cs[`border${s}Style`] === 'none' ? 0 : px(cs[`border${s}Width`])));
  if (widths.some((v, i) => v > 0 && !/^rgb\(/.test(cs[`border${sides[i]}Color`]))) return null;
  // Rounded corners only without a border, where the background fills the rounded box (H135).
  if (corners.some(v => v > 0) && widths.some(v => v > 0)) return null;
  const args = image.slice(image.indexOf('(') + 1, -1).split(/,(?![^(]*\))/).map(a => a.trim());
  if (radial) return radialGradient(args, x + widths[0], y + widths[1], w - widths[0] - widths[2], h - widths[1] - widths[3], repeating);
  if (conic) return conicGradient(args, x + widths[0], y + widths[1], w - widths[0] - widths[2], h - widths[1] - widths[3], repeating);
  const sideAngles = { 'to top': 0, 'to right': 90, 'to bottom': 180, 'to left': 270 };
  let angle = 180;
  if (!/^(rgb|color\()/.test(args[0])) {
    const first = args.shift();
    const unit = /^(-?[\d.]+)(deg|turn|rad|grad)$/.exec(first);
    if (first in sideAngles) angle = sideAngles[first];
    else if (unit) angle = parseFloat(unit[1]) * { deg: 1, turn: 360, rad: 180 / Math.PI, grad: 0.9 }[unit[2]];
    else return null;
  }
  const [px0, py0] = [x + widths[0], y + widths[1]];
  const [pw, ph] = [w - widths[0] - widths[2], h - widths[1] - widths[3]];
  if (!(pw > 0 && ph > 0)) return null;
  // The gradient line passes through the box's center, as long as the box's corners need.
  const radians = angle * Math.PI / 180, dx = Math.sin(radians), dy = -Math.cos(radians);
  const length = Math.abs(pw * dx) + Math.abs(ph * dy);
  const [cx, cy] = [px0 + pw / 2, py0 + ph / 2];
  const line = [cx - dx * length / 2, cy - dy * length / 2, cx + dx * length / 2, cy + dy * length / 2];
  // Stops without positions are spread evenly between those with them, the first at 0 and the
  // last at the line's end, and no stop comes before the one ahead of it.
  const stops = gradientStops(args, length);
  if (!stops) return null;
  // WebKit's StyleGradient repeats a repeating gradient's stops, in floats, out past both ends
  // of the line, and the line is then lengthened to them like any other (H127).
  const spread = repeating ? repeatStops(stops) : stops;
  if (!spread) return null;
  return { x: px0, y: py0, w: pw, h: ph, line, stops: spread.map(([c, at]) => `${c} ${at}`).join(';'), radius: 0 };
};

// A box snapped to device pixels, its edges rounded to the nearest, as WebKit snaps a
// background's painting area and lays its gradient out over it (H196, H197).
const snapBox = (x, y, w, h) => {
  const snap = v => Math.round(v * devicePixelRatio) / devicePixelRatio;
  const [sx, sy] = [snap(x), snap(y)];
  return [sx, sy, snap(x + w) - sx, snap(y + h) - sy];
};

// An element's background layers as views of its style with one layer each, the bottom one
// first, when it has more than one and every one is a gradient; null otherwise (H215).
const backgroundLayers = cs => {
  const split = v => v.split(/,(?![^(]*\))/).map(s => s.trim());
  // A gradient's own commas lie inside its parentheses, which may nest one level.
  const images = [];
  let depth = 0, start = 0;
  const image = cs.backgroundImage;
  for (let i = 0; i < image.length; i++) {
    if (image[i] === '(') depth++;
    else if (image[i] === ')') depth--;
    else if (image[i] === ',' && depth === 0) { images.push(image.slice(start, i).trim()); start = i + 1; }
  }
  images.push(image.slice(start).trim());
  if (images.length < 2 || !images.every(v => /^(repeating-)?(linear|radial|conic)-gradient\(/.test(v))) return null;
  const lists = ['backgroundSize', 'backgroundRepeat', 'backgroundPosition', 'backgroundOrigin', 'backgroundClip']
    .map(p => [p, split(cs[p])]);
  return images.map((v, i) => styleWith(cs, Object.fromEntries([['backgroundImage', v],
    ...lists.map(([p, values]) => [p, values[i % values.length]])]))).reverse();
};

// A view of computed style `cs` with some properties replaced.
const styleWith = (cs, overrides) => new Proxy(cs, { get: (target, key) => key in overrides ? overrides[key]
  : typeof target[key] === 'function' ? target[key].bind(target) : target[key] });

// A border image of one linear gradient along an axis, sliced at a number with no fill,
// stretched over the border widths without outset, as a gradient item for each of the eight
// regions it paints (H194): each region stretches its slice of the image, the gradient over the
// border box, by an axis-aligned map, which keeps a gradient along an axis linear. Null for other
// border images and for boxes with a background image.
const borderImageGradients = (cs, x, y, w, h) => {
  const source = cs.borderImageSource;
  if (!source?.startsWith('linear-gradient(') || cs.backgroundImage !== 'none') return null;
  const slice = /^([\d.]+)$/.exec(cs.borderImageSlice);
  if (!slice || cs.borderImageWidth !== '1' || !/^0(px)?$/.test(cs.borderImageOutset)
    || cs.borderImageRepeat !== 'stretch') return null;
  const s = parseFloat(slice[1]);
  const [L, T, R, B] = ['Left', 'Top', 'Right', 'Bottom'].map(side =>
    cs[`border${side}Style`] === 'none' ? 0 : px(cs[`border${side}Width`]));
  if (!(s > 0 && 2 * s < w && 2 * s < h)) return null;
  const image = smoothGradient(styleWith(cs, { backgroundImage: source, backgroundSize: 'auto',
    backgroundRepeat: 'repeat', backgroundPosition: '0% 0%', backgroundClip: 'border-box',
    backgroundOrigin: 'padding-box', borderTopStyle: 'none', borderRightStyle: 'none', borderBottomStyle: 'none',
    borderLeftStyle: 'none', borderTopLeftRadius: '0px', borderTopRightRadius: '0px',
    borderBottomRightRadius: '0px', borderBottomLeftRadius: '0px' }), 0, 0, w, h);
  if (!image || image.radial || image.conic) return null;
  const [x0, y0, x1, y1] = image.line;
  if (Math.abs(x0 - x1) > 1e-9 && Math.abs(y0 - y1) > 1e-9) return null;
  // Each axis's three spans, in the image and on the box.
  const across = [[0, s, x, L], [s, w - 2 * s, x + L, w - L - R], [w - s, s, x + w - R, R]];
  const down = [[0, s, y, T], [s, h - 2 * s, y + T, h - T - B], [h - s, s, y + h - B, B]];
  const regions = [];
  for (const [ix, iw, dx, dw] of across) {
    for (const [iy, ih, dy, dh] of down) {
      if (iw === w - 2 * s && ih === h - 2 * s) continue;
      if (!(dw > 0 && dh > 0)) continue;
      const mapX = v => dx + (v - ix) * dw / iw, mapY = v => dy + (v - iy) * dh / ih;
      regions.push({ x: dx, y: dy, w: dw, h: dh, line: [mapX(x0), mapY(y0), mapX(x1), mapY(y1)],
        stops: image.stops, radius: 0 });
    }
  }
  return regions;
};

// A gradient's stops as [color, location] along a line of `length` pixels, unplaced ones spread
// between placed ones and none before the one ahead of it, or null (H113). A color hint between
// two opaque rgb() stops becomes the nine stops WebKit's StyleGradient puts in its place (H214).
const gradientStops = (args, length) => {
  const stops = [];
  for (const arg of args) {
    const hint = /^(-?[\d.]+)(px|%)$/.exec(arg);
    const match = hint ? [arg, null, hint[1], hint[2]] : /^(rgba?\([^)]*\))(?:\s+(-?[\d.]+)(px|%))?$/.exec(arg);
    if (!match) return null;
    stops.push([match[1], match[2] === undefined ? null
      : match[3] === '%' ? parseFloat(match[2]) / 100 : parseFloat(match[2]) / length]);
  }
  if (stops.length < 2 || !(length > 0)) return null;
  // A hint lies between two colors, neither of them a hint.
  if (stops.some(([c], i) => c === null && (i === 0 || i === stops.length - 1 || stops[i - 1][0] === null
    || stops[i + 1][0] === null))) return null;
  if (stops[0][1] === null) stops[0][1] = 0;
  if (stops[stops.length - 1][1] === null) stops[stops.length - 1][1] = 1;
  for (let i = 1; i < stops.length; i++) {
    if (stops[i][1] !== null) stops[i][1] = Math.max(stops[i][1], stops[i - 1][1]);
    else {
      let j = i;
      while (stops[j][1] === null) j++;
      const [from, to] = [stops[i - 1][1], Math.max(stops[j][1], stops[i - 1][1])];
      for (let k = i; k < j; k++) stops[k][1] = from + (to - from) * (k - i + 1) / (j - i + 1);
    }
  }
  return expandHints(stops);
};

// Each color hint among `stops` as WebKit's StyleGradient resolves it, in floats: dropped
// midway between its colors, made the next color's or the previous one's where it meets either,
// and otherwise replaced by nine stops, more of them on the hint's longer side, whose colors
// follow t^(log 0.5 / log m) for the hint's fraction m of the way; null if a color needed isn't
// between opaque rgb() stops (H214).
const expandHints = stops => {
  const f = Math.fround;
  stops = stops.map(([c, t]) => [c, t]);
  for (let x = 1; x < stops.length - 1;) {
    if (stops[x][0] !== null) { x++; continue; }
    const [color1, offset1] = stops[x - 1], [color2, offset2] = stops[x + 1];
    const offset = stops[x][1];
    if (f(offset - offset1) === f(offset2 - offset)) { stops.splice(x, 1); continue; }
    if (offset1 === offset) { stops[x][0] = color2; continue; }
    if (offset2 === offset) { stops[x][0] = color1; continue; }
    const midpoint = f(f(offset - offset1) / f(offset2 - offset1));
    const at = [];
    if (midpoint > 0.5) {
      for (let y = 0; y < 6; y++) at.push(f(offset1 + f(f(offset - offset1) * (7 + y)) / 13));
      at.push(offset, f(offset + f(offset2 - offset) / 3), f(offset + f(f(offset2 - offset) * 2) / 3));
    } else {
      at.push(f(offset1 + f(offset - offset1) / 3), f(offset1 + f(f(offset - offset1) * 2) / 3), offset);
      for (let y = 1; y < 7; y++) at.push(f(offset + f(f(offset2 - offset) * y) / 13));
    }
    const added = [];
    for (const t of at) {
      const relative = f(f(t - offset1) / f(offset2 - offset1));
      const multiplier = f(Math.pow(relative, f(f(Math.log(0.5)) / f(Math.log(midpoint)))));
      const color = blendColors(color1, color2, multiplier);
      if (!color) return null;
      added.push([color, t]);
    }
    stops.splice(x, 1, ...added);
    x += 9;
  }
  return stops;
};

// The color a fraction `p` of the way from opaque rgb() color `a` to `b`, as WebKit interpolates
// it in floats, or null.
const blendColors = (a, b, p) => {
  const f = Math.fround, rgb = c => /^rgb\((\d+), (\d+), (\d+)\)$/.exec(c)?.slice(1).map(v => f(v / 255));
  const [x, y] = [rgb(a), rgb(b)];
  if (!x || !y) return null;
  return `color(srgb ${x.map((v, k) => f(f(v * f(1 - p)) + f(y[k] * p))).join(' ')})`;
};

// Stops outside 0 to 1 moved to its ends, as WebKit's StyleGradient moves them: those before 0
// in the color between the last of them and the first after, which for a radial gradient is
// kept when that one lies at 0 (H128), and for a conic one those after 1 likewise (H129). Null
// if a color needed isn't between opaque rgb() stops.
const cutStops = (stops, conic = false) => {
  if (!stops) return null;
  const f = Math.fround, n = stops.length;
  stops = stops.map(([c, t]) => [c, t]);
  const i = stops.findIndex(([, t]) => t >= 0);
  if (i < 0) {
    if (!conic) return null;
    for (const stop of stops) stop[1] = 0;
  } else if (i > 0) {
    const [t0, t1] = [stops[i - 1][1], stops[i][1]];
    const color = conic || t1 > 0 ? blendColors(stops[i - 1][0], stops[i][0], f(-t0 / f(t1 - t0))) : '';
    if (color === null) return null;
    for (let k = 0; k < i; k++) stops[k] = [color || stops[k][0], 0];
  }
  if (!conic) return stops;
  let j = n - 1;
  while (j >= 0 && stops[j][1] > 1) j--;
  if (j < 0) for (const stop of stops) stop[1] = 1;
  else if (j < n - 1) {
    const [t0, t1] = [stops[j][1], stops[j + 1][1]];
    const color = blendColors(stops[j][0], stops[j + 1][0], f(f(1 - t0) / f(t1 - t0)));
    if (color === null) return null;
    for (let k = j + 1; k < n; k++) stops[k] = [color, 1];
  }
  return stops;
};

// A gradient position's offset of pixels, percentages of `extent` or calc(100% - pixels), or null.
const offset = (v, extent) => {
  let m;
  if ((m = /^(-?[\d.]+)px$/.exec(v))) return parseFloat(m[1]);
  if ((m = /^(-?[\d.]+)%$/.exec(v))) return parseFloat(m[1]) / 100 * extent;
  if ((m = /^calc\(100% - ([\d.]+)px\)$/.exec(v))) return extent - parseFloat(m[1]);
  return null;
};

// A conic gradient's fields over the padding box (px, py, pw, ph) from its arguments, or null
// (H125): `line` its center, the angle it starts from in radians and 0, with `conic` set, and
// its stops' locations fractions of a turn. Its center is as a radial gradient's. Translucent
// stops are sent too, which the renderer interpolates premultiplied as WebKit does (H130).
// Stops outside a turn, and a repeating one's stops repeated over it, are cut to its ends as
// WebKit cuts them (H129), between opaque stops only.
const conicGradient = (args, px0, py0, pw, ph, repeating = false) => {
  if (!(pw > 0 && ph > 0)) return null;
  let from = 0, position = ['50%', '50%'];
  if (!/^rgb/.test(args[0])) {
    const tokens = args.shift().match(/calc\([^)]*\)|\S+/g);
    if (tokens[0] === 'from') {
      const m = /^(-?[\d.]+)deg$/.exec(tokens[1]);
      if (!m) return null;
      from = parseFloat(m[1]);
      tokens.splice(0, 2);
    }
    if (tokens.length) {
      if (tokens[0] !== 'at') return null;
      position = tokens.slice(1);
    }
  }
  if (position.length !== 2) return null;
  const cx = offset(position[0], pw), cy = offset(position[1], ph);
  if (cx === null || cy === null) return null;
  if (args.some(a => /px$/.test(a))) return null;
  let stops = gradientStops(args.map(a => a.replace(/(-?[\d.]+)deg$/, (_, d) => `${parseFloat(d) / 3.6}%`)), 1);
  if (stops && repeating) stops = repeatStops(stops);
  if (stops && (stops[0][1] < 0 || stops[stops.length - 1][1] > 1)) stops = cutStops(stops, true);
  if (!stops || stops.some(([c, at]) => !/^(rgba?\(|color\(srgb )/.test(c) || at < 0 || at > 1)) return null;
  return { x: px0, y: py0, w: pw, h: ph, line: [px0 + cx, py0 + cy, from * Math.PI / 180, 0], conic: true,
    stops: stops.map(([c, at]) => `${c} ${at}`).join(';'), radius: 0 };
};

// A radial gradient's fields over the padding box (px, py, pw, ph) from its arguments, or null
// (H124). Its center is `at` a position of pixels, percentages or calc(100% - pixels), the box's
// center by default. Its ending shape is a circle or an ellipse, of lengths or an extent keyword,
// farthest-corner by default; an ellipse's corner keywords keep the aspect ratio of the matching
// side keyword, as WebKit sizes them. Stops in pixels are along the horizontal radius, and stops
// past it lengthen both radii, as WebKit scales its end radius. A repeating one's stops repeat out
// to the farthest corner, and those before the center are cut to the color at it, as WebKit's
// StyleGradient cuts them (H128).
const radialGradient = (args, px0, py0, pw, ph, repeating = false) => {
  if (!(pw > 0 && ph > 0)) return null;
  let shape = 'ellipse', size = ['farthest-corner'], position = ['50%', '50%'];
  if (!/^rgba?\(/.test(args[0])) {
    const tokens = args.shift().match(/calc\([^)]*\)|\S+/g);
    const at = tokens.indexOf('at');
    const head = at < 0 ? tokens : tokens.slice(0, at);
    if (at >= 0) position = tokens.slice(at + 1);
    if (head[0] === 'circle' || head[0] === 'ellipse') shape = head.shift();
    if (head.length) size = head;
    if (shape === 'ellipse' && size.length === 1 && /px$/.test(size[0])) shape = 'circle';
  }
  if (position.length !== 2) return null;
  const cx = offset(position[0], pw), cy = offset(position[1], ph);
  if (cx === null || cy === null) return null;
  const near = [Math.min(cx, pw - cx), Math.min(cy, ph - cy)];
  const far = [Math.max(cx, pw - cx), Math.max(cy, ph - cy)];
  let rx, ry;
  if (size.length === 1 && /^(closest|farthest)-(side|corner)$/.test(size[0])) {
    const [dx, dy] = size[0].startsWith('closest') ? near : far;
    const corner = size[0].endsWith('corner');
    if (shape === 'circle') {
      rx = ry = corner ? Math.hypot(dx, dy) : (size[0].startsWith('closest') ? Math.min : Math.max)(
        ...(size[0].startsWith('closest') ? near : far));
    } else {
      // An ellipse through the corner with the side keyword's ratio: its horizontal radius is
      // hypot(dx, dy × dx / dy), as WebKit computes it.
      rx = corner ? Math.hypot(dx, dy * (dx / dy)) : dx;
      ry = rx / (dx / dy);
    }
  } else if (shape === 'circle' && size.length === 1) {
    rx = ry = offset(size[0], NaN);
  } else if (shape === 'ellipse' && size.length === 2) {
    [rx, ry] = [offset(size[0], pw), offset(size[1], ph)];
  } else return null;
  if (!(rx > 0 && ry > 0 && Number.isFinite(rx) && Number.isFinite(ry))) return null;
  let stops = gradientStops(args, rx);
  if (stops && repeating) stops = cutStops(repeatStops(stops, Math.max(1, Math.fround(Math.fround(Math.hypot(...far)) / Math.fround(rx)))));
  if (!stops || stops[0][1] < 0) return null;
  const last = stops[stops.length - 1][1];
  if (last > 1) {
    [rx, ry] = [rx * last, ry * last];
    for (const stop of stops) stop[1] /= last;
  }
  return { x: px0, y: py0, w: pw, h: ph, line: [px0 + cx, py0 + cy, rx, ry], radial: true,
    stops: stops.map(([c, at]) => `${c} ${at}`).join(';'), radius: 0 };
};

// The box an item paints in its own coordinates: a shadow's grown by its spread, moved by its
// offset and grown by the blur's reach (H114); any other item's own box.
const paintedBox = item => {
  if (item.kind !== 5) return [item.x, item.y, item.w, item.h];
  const [blur, dx, dy, spread] = item.shadow;
  const reach = Math.max(Math.ceil(blur), 2) + spread;
  return [item.x + dx - reach, item.y + dy - reach, item.w + 2 * reach, item.h + 2 * reach];
};

// An element's `clip-path` as a clip of its border box's coordinates, when it is a circle or an
// inset rectangle with one corner radius in pixels, as { rect, rounded, radii } (H141); null
// otherwise. WebKit clips to such a path as it clips to a rounded overflow box.
const pathClip = (cs, x, y, w, h) => {
  const v = cs.clipPath;
  if (!v || v === 'none') return null;
  const at = (value, unit, size) => (unit === '%' ? size * parseFloat(value) / 100 : parseFloat(value));
  let match = /^circle\(([\d.]+)px(?: at (-?[\d.]+)(px|%) (-?[\d.]+)(px|%))?\)$/.exec(v);
  if (match) {
    const r = parseFloat(match[1]);
    const cx = match[2] === undefined ? w / 2 : at(match[2], match[3], w);
    const cy = match[4] === undefined ? h / 2 : at(match[4], match[5], h);
    return { rect: [x + cx - r, y + cy - r, x + cx + r, y + cy + r], rounded: r > 0, radii: [r, r, r, r] };
  }
  match = /^inset\(((?:-?[\d.]+px ?){1,4})(?:round ([\d.]+)px)?\)$/.exec(v);
  if (match) {
    const values = match[1].trim().split(' ').map(parseFloat);
    const [t, r = t, b = t, l = r] = values;
    const radius = match[2] === undefined ? 0 : parseFloat(match[2]);
    const rect = [x + l, y + t, x + w - r, y + h - b];
    if (!(rect[2] > rect[0] && rect[3] > rect[1])) return null;
    const fit = Math.min(radius, (rect[2] - rect[0]) / 2, (rect[3] - rect[1]) / 2);
    return { rect, rounded: fit > 0, radii: [fit, fit, fit, fit] };
  }
  return null;
};

// An element's `clip-path` as its polygon's vertices in canvas pixels, [x, y, ...], when it is
// a `polygon()` under the nonzero rule of points in pixels or percentages of its border box, all
// inside the box; null otherwise (H207).
const polygonPath = (cs, x, y, w, h) => {
  const match = /^polygon\((.*)\)$/.exec(cs.clipPath ?? '');
  if (!match) return null;
  const points = [];
  for (const pair of match[1].split(',').map(p => p.trim())) {
    const xy = /^(-?[\d.]+)(px|%) (-?[\d.]+)(px|%)$/.exec(pair);
    if (!xy) return null;
    const px0 = xy[2] === '%' ? w * parseFloat(xy[1]) / 100 : parseFloat(xy[1]);
    const py0 = xy[4] === '%' ? h * parseFloat(xy[3]) / 100 : parseFloat(xy[3]);
    if (!(px0 >= 0 && px0 <= w && py0 >= 0 && py0 <= h)) return null;
    points.push(x + px0, y + py0);
  }
  return points.length >= 6 ? points : null;
};

let generatedContext;

// The string of an element's inline pseudo-element that draws only a string in the element's
// font, without a box of its own; null otherwise (H142, H148).
const generatedString = (cs, ps) => {
  const match = /^"((?:[^"\\]|\\.)*)"$/.exec(ps.content);
  if (!match || !match[1].trim() || /\\/.test(match[1])) return null;
  if (ps.display !== 'inline' || ps.position !== 'static' || ps.float !== 'none') return null;
  if (textStyleKey(ps) !== textStyleKey(cs) || ps.textTransform !== 'none' || ps.letterSpacing !== 'normal'
    || ps.wordSpacing !== '0px' || !/^rgba?\(/.test(ps.color)) return null;
  for (const side of ['Top', 'Right', 'Bottom', 'Left']) {
    if (px(ps[`margin${side}`]) || px(ps[`padding${side}`]) || px(ps[`border${side}Width`])) return null;
  }
  if (ps.backgroundColor !== 'rgba(0, 0, 0, 0)' || ps.backgroundImage !== 'none') return null;
  // Shadows and decorations would paint the string too, which isn't sent with them.
  if ([cs, ps].some(s => s.textShadow !== 'none' || s.textDecorationLine !== 'none')) return null;
  return match[1].replace(/\s+/g, ' ');
};

// An element's inline `::after` text as a typeset line starting where `last`, the line of its
// last text, ends, when the pseudo-element draws only a string in the element's font that fits
// on that line before the element's content edge (H148); null otherwise.
const afterText = (el, cs, last, g, x, w, insetRight) => {
  if (cs.direction !== 'ltr' || cs.whiteSpace.startsWith('pre')) return null;
  const ps = getComputedStyle(el, '::after');
  const text = generatedString(cs, ps);
  if (text === null) return null;
  generatedContext ??= new OffscreenCanvas(1, 1).getContext('2d');
  generatedContext.font = `${cs.fontStyle} ${cs.fontWeight} ${cs.fontSize} ${cs.fontFamily}`;
  const width = generatedContext.measureText(text).width;
  const start = last.x + last.w;
  // The content edge the string must end before: an inline element's last box, or a block's.
  let right;
  if (cs.display === 'inline') {
    const rects = el.getClientRects();
    if (!rects.length) return null;
    const rect = invertRect(g, rects[rects.length - 1]);
    right = rect.x + rect.w - px(cs.borderRightWidth) - px(cs.paddingRight);
    // The string ends where the element's last box ends, within a pixel.
    if (!(Math.abs(start + width - right) <= 1)) return null;
  } else {
    if (!/^(start|left|-webkit-auto)$/.test(cs.textAlign)) return null;
    right = x + w - insetRight;
    if (!(start + width <= right)) return null;
  }
  const glyphs = [...text].map(c => ({ c, x: start }));
  return { kind: 2, x: start, y: last.y, w: width, h: last.h, glyphs, fill: ps.color };
};

// An element's inline `::before` text as a typeset line ending where `first`, the line of its
// first text, starts, when the pseudo-element draws only a string in the element's font on that
// line (H142); null otherwise. WebKit lays the string out before the text, so its line starts at
// the element's content edge, and the text after it by the string's advance.
const beforeText = (el, cs, first, g, x, insetLeft) => {
  const ps = getComputedStyle(el, '::before');
  const text = generatedString(cs, ps);
  if (text === null) return null;
  // The content edge where the string starts: an inline element's first box, or a block's.
  let left;
  if (cs.display === 'inline') {
    const rect = el.getClientRects()[0];
    if (!rect) return null;
    left = invertRect(g, rect).x + px(cs.borderLeftWidth) + px(cs.paddingLeft);
  } else {
    if (!/^(start|left|-webkit-auto)$/.test(cs.textAlign) || cs.direction !== 'ltr' || px(cs.textIndent)) return null;
    left = x + insetLeft;
  }
  generatedContext ??= new OffscreenCanvas(1, 1).getContext('2d');
  generatedContext.font = `${cs.fontStyle} ${cs.fontWeight} ${cs.fontSize} ${cs.fontFamily}`;
  const width = generatedContext.measureText(text).width;
  // The string ends where the text starts, within a pixel.
  if (!(Math.abs(left + width - first.x) <= 1)) return null;
  const glyphs = [...text].map(c => ({ c, x: left }));
  return { kind: 2, x: left, y: first.y, w: width, h: first.h, glyphs, fill: ps.color };
};

// The deviation WebKit blurs an element's blur filter by, in CSS pixels, when the filter is a
// blur alone and the element is a square box of an opaque color without a border, a shadow or
// content, under a translation (H145); 0 otherwise. WebKit sizes the blur's kernel from the
// filter's deviation as three box blurs would approximate it, at least 2 CSS pixels, and blurs
// by a Gaussian of half that size.
const filterBlur = (el, cs, m) => {
  const match = /^blur\(([\d.]+)px\)$/.exec(cs.filter);
  const blur = match ? parseFloat(match[1]) : 0;
  if (!(blur > 0 && blur <= 1000) || !filteredBox(el, cs, m)) return 0;
  return filterDeviation(blur);
};

// The deviation WebKit blurs by for a filter's deviation, in CSS pixels.
const filterDeviation = blur => Math.max(2, Math.floor(blur * 3 * Math.sqrt(2 * Math.PI) / 4 + 0.5)) / 2;

// Whether an element is a square box of an opaque color without a border, a shadow or content,
// under a translation, which a filter can be drawn on as LDTX draws it (H145, H151).
const filteredBox = (el, cs, m) => {
  if (!/^rgb\(/.test(cs.backgroundColor) || cs.backgroundImage !== 'none'
    || cs.boxShadow !== 'none' || m[0] !== 1 || m[1] !== 0 || m[2] !== 0 || m[3] !== 1) return false;
  for (const side of ['Top', 'Right', 'Bottom', 'Left']) {
    if (cs[`border${side}Style`] !== 'none' && px(cs[`border${side}Width`]) > 0) return false;
  }
  for (const corner of ['TopLeft', 'TopRight', 'BottomRight', 'BottomLeft']) {
    if (cs[`border${corner}Radius`] !== '0px') return false;
  }
  if (el.firstElementChild || el.textContent.trim()) return false;
  return ['::before', '::after'].every(p => getComputedStyle(el, p).content === 'none');
};

// An element's drop shadow filter as [color, dx, dy, deviation], when the filter is one drop
// shadow and the element a box a filter can be drawn on (H151); null otherwise.
const filterDropShadow = (el, cs, m) => {
  const match = /^drop-shadow\((rgba?\([^)]*\)) (-?[\d.]+)px (-?[\d.]+)px ([\d.]+)px\)$/.exec(cs.filter);
  if (!match || !filteredBox(el, cs, m)) return null;
  const blur = parseFloat(match[4]);
  if (!(blur <= 1000)) return null;
  return [match[1], parseFloat(match[2]), parseFloat(match[3]), blur > 0 ? filterDeviation(blur) : 0];
};

// How an element blends, 1 multiplying (H150) or 2 screening (H177), when it is a box of an
// opaque color alone, without a border, a shadow, opacity, a filter or content; 0 otherwise.
const boxBlend = (el, cs) => {
  const mode = { multiply: 1, screen: 2 }[cs.mixBlendMode];
  if (!mode || !/^rgb\(/.test(cs.backgroundColor) || cs.backgroundImage !== 'none'
    || cs.boxShadow !== 'none' || cs.opacity !== '1' || cs.filter !== 'none') return 0;
  for (const side of ['Top', 'Right', 'Bottom', 'Left']) {
    if (cs[`border${side}Style`] !== 'none' && px(cs[`border${side}Width`]) > 0) return 0;
  }
  if (el.firstElementChild || el.textContent.trim()) return 0;
  return ['::before', '::after'].every(p => getComputedStyle(el, p).content === 'none') ? mode : 0;
};

// The single-precision matrix (3 × 3) and intercepts of a CSS color filter function as WebKit
// builds it, or null for other functions (H178, H179).
const colorFilterMatrix = (name, value) => {
  const f = Math.fround, v = f(value);
  const clamp01 = x => f(Math.min(1, Math.max(0, x)));
  const k = clamp01(f(1 - v));
  // The matrices with a weight and its complement on the diagonal, from `amount`'s complement.
  const toward = (w, rest, m) => [0, 1, 2].map(i => [0, 1, 2].map(j => i === j
    ? f(f(w[i][j]) + f(f(rest[i]) * m)) : f(f(w[i][j]) - f(f(w[i][j]) * m))));
  const zero = [0, 0, 0];
  switch (name) {
    case 'grayscale': {
      const row = [0.2126, 0.7152, 0.0722];
      return { m: toward([row, row, row], [0.7874, 0.2848, 0.9278], k), b: zero };
    }
    case 'sepia':
      return { m: toward([[0.393, 0.769, 0.189], [0.349, 0.686, 0.168], [0.272, 0.534, 0.131]],
        [0.607, 0.314, 0.869], k), b: zero };
    case 'saturate': {
      const row = [0.213, 0.715, 0.072];
      return { m: [0, 1, 2].map(i => [0, 1, 2].map(j => i === j
        ? f(f(row[j]) + f(f([0.787, 0.285, 0.928][j]) * v)) : f(f(row[j]) - f(f(row[j]) * v)))), b: zero };
    }
    case 'hue-rotate': {
      const a = f(v * Math.PI / 180), c = f(Math.cos(a)), s = f(Math.sin(a));
      const t = (p, q, r) => f(f(f(p) + f(c * f(q))) + f(s * f(r)));
      return { m: [
        [t(0.213, 0.787, -0.213), t(0.715, -0.715, -0.715), t(0.072, -0.072, 0.928)],
        [t(0.213, -0.213, 0.143), t(0.715, 0.285, 0.140), t(0.072, -0.072, -0.283)],
        [t(0.213, -0.213, -0.787), t(0.715, -0.715, 0.715), t(0.072, 0.928, 0.072)],
      ], b: zero };
    }
    case 'invert': {
      const amount = clamp01(v), d = f(1 - f(amount * 2));
      return { m: [[d, 0, 0], [0, d, 0], [0, 0, d]], b: [amount, amount, amount] };
    }
    case 'brightness': {
      const amount = f(Math.max(v, 0));
      return { m: [[amount, 0, 0], [0, amount, 0], [0, 0, amount]], b: zero };
    }
    case 'contrast': {
      const amount = f(Math.max(v, 0)), b = f(f(-0.5 * amount) + 0.5);
      return { m: [[amount, 0, 0], [0, amount, 0], [0, 0, amount]], b: [b, b, b] };
    }
    default: return null;
  }
};

// A lone opaque box's color under color filter functions (grayscale, sepia, saturate,
// hue-rotate, invert, brightness or contrast), each applied to the 8-bit result of the one
// before, as WebKit draws it (H178 to H180): a matrix without intercepts through vImage, each
// entry truncated toward zero to a 256th and the sum floored after dividing by 256, and one with
// intercepts in single precision, rounded; null for other elements and filters. The box may have no border, shadow, opacity, blending or
// content.
const colorFilterFill = (el, cs) => {
  // A list of functions, each applied to the 8-bit result of the one before (H180).
  const pattern = /(grayscale|sepia|saturate|hue-rotate|invert|brightness|contrast)\((-?[\d.]+)(deg)?\)/g;
  const functions = [...cs.filter.matchAll(pattern)];
  if (!functions.length || functions.map(m => m[0]).join(' ') !== cs.filter
    || functions.some(m => (m[1] === 'hue-rotate') !== (m[3] === 'deg'))) return null;
  if (!/^rgb\(/.test(cs.backgroundColor) || cs.backgroundImage !== 'none' || cs.boxShadow !== 'none'
    || cs.opacity !== '1' || cs.mixBlendMode !== 'normal') return null;
  for (const side of ['Top', 'Right', 'Bottom', 'Left']) {
    if (cs[`border${side}Style`] !== 'none' && px(cs[`border${side}Width`]) > 0) return null;
  }
  if (el.firstElementChild || el.textContent.trim()) return null;
  if (!['::before', '::after'].every(p => getComputedStyle(el, p).content === 'none')) return null;
  let c = cs.backgroundColor.match(/[\d.]+/g).slice(0, 3).map(Number);
  const f = Math.fround;
  // Rounded to the nearest 8-bit value, halves to even, and clamped, as a clamped byte array
  // stores a double.
  const clampedByte = v => {
    if (!(v > 0)) return 0;
    if (v >= 255) return 255;
    const r = Math.floor(v), d = v - r;
    return d > 0.5 || (d === 0.5 && r % 2 === 1) ? r + 1 : r;
  };
  for (const match of functions) {
    const { m, b } = colorFilterMatrix(match[1], parseFloat(match[2]));
    c = b.some(v => v !== 0)
      // With intercepts, WebKit computes in single precision and stores each result rounded.
      ? m.map((row, i) => clampedByte(f(f(f(f(row[0] * c[0]) + f(row[1] * c[1])) + f(row[2] * c[2])) + f(b[i] * 255))))
      // Without, vImage multiplies by the entries in 256ths, as its pixels show them truncated,
      // and floors the sum after dividing by 256.
      : m.map(row => Math.min(255, Math.max(0, Math.floor(
        row.reduce((acc, w, j) => acc + Math.trunc(f(w * 256)) * c[j], 0) / 256))));
  }
  return `rgb(${c[0]}, ${c[1]}, ${c[2]})`;
};

// An element's own opacity: its `opacity` times that of a filter of one `opacity()` function,
// which WebKit composites as it does the property (H219).
const ownOpacity = cs => {
  const match = /^opacity\(([\d.]+)(%?)\)$/.exec(cs.filter);
  const filter = match ? Math.min(1, parseFloat(match[1]) / (match[2] ? 100 : 1)) : 1;
  return parseFloat(cs.opacity) * filter;
};

// A value floored to a 64th of a pixel, as WebKit's layout units hold it.
const layoutUnit = v => Math.floor(v * 64) / 64;

// A font's ascent and descent at an element's size as WebKit lays text out with them, or null
// when they can't be told (H144). WebKit raises the ascent of Times, Helvetica and Courier by 15%
// of their height, rounded to a whole pixel at the size, which the canvas reports unrounded at a
// large size and rounds with the ascent at the size itself. So the font is measured at a large
// size, and whether it is raised is told by which ascent rounds to the canvas's at some sizes.
// Each font's result is kept for the rest of one capture, as measuring it takes 33 canvas
// measurements and every inline element asks (H227).
let fontAscents = new Map();
const fontAscent = cs => {
  const key = `${cs.fontStyle} ${cs.fontWeight} ${cs.fontSize} ${cs.fontFamily}`;
  if (!fontAscents.has(key)) fontAscents.set(key, measureFontAscent(cs));
  return fontAscents.get(key);
};
const measureFontAscent = cs => {
  generatedContext ??= new OffscreenCanvas(1, 1).getContext('2d');
  const measure = size => {
    generatedContext.font = `${cs.fontStyle} ${cs.fontWeight} ${size}px ${cs.fontFamily}`;
    return generatedContext.measureText('H');
  };
  // The canvas rounds its metrics to whole pixels, so the large size is a thousand times the
  // element's.
  const size = px(cs.fontSize), large = measure(size * 1000);
  // The canvas rounds the large metrics to whole pixels, within a few hundred-thousandths of the
  // em of fonts whose metrics are in units of 2048 to the em, as Times, Helvetica and the system
  // font's are; such values are taken in those units (H169).
  const em = v => {
    const units = Math.round(v * 2048) / 2048;
    return Math.abs(units - v) <= 0.6 / size / 1000 ? units : v;
  };
  const descent = em(large.fontBoundingBoxDescent / size / 1000);
  const measured = large.fontBoundingBoxAscent / size / 1000;
  const base = em((measured - 0.15 * descent) / 1.15);
  const raised = 0.15 * (base + descent);
  const ascent = em(measured);
  const plain = s => ascent * s;
  const adjusted = s => base * s + Math.round(raised * s);
  let [isPlain, isAdjusted] = [true, true];
  for (let s = 9; s <= 40; s += 1) {
    const reported = measure(s).fontBoundingBoxAscent;
    isPlain &&= Math.round(plain(s)) === reported;
    isAdjusted &&= Math.round(adjusted(s)) === reported;
  }
  if (isPlain === isAdjusted) return null;
  return { ascent: isPlain ? plain(size) : adjusted(size), descent: descent * size };
};

// A list item's disc marker outside it as a round box, when the item's first text starts at its
// content edge (H144); null otherwise. WebKit fills a circle whose diameter is a third of the
// font's ascent plus a half, a pixel into a marker box two-thirds of the ascent wide, in whole
// pixels, that ends 8 pixels before the content edge, and whose top lies the ascent above the
// baseline.
const listMarker = (el, cs, first, g, x, insetLeft) => {
  if (cs.display !== 'list-item' || cs.listStylePosition !== 'outside' || cs.listStyleImage !== 'none'
    || !/^(disc|square)$/.test(cs.listStyleType) || cs.direction !== 'ltr') return null;
  const ms = getComputedStyle(el, '::marker');
  // The marker's own style differs from the item's in properties a disc doesn't use, such as
  // tabular numbers, so only its font is compared.
  if (['fontFamily', 'fontSize', 'fontWeight', 'fontStyle', 'fontStretch'].some(k => ms[k] !== cs[k])
    || !/^rgb\(/.test(ms.color)) return null;
  // The item's content edge, where its first text must start.
  const left = x + insetLeft;
  if (!(Math.abs(left - first.x) <= 1)) return null;
  const metrics = fontAscent(cs);
  if (!metrics) return null;
  const { ascent: exact, descent } = metrics;
  const ascent = layoutUnit(exact);
  // WebKit paints the disc from the font's ascent in single precision, not in layout units
  // (H169).
  const f = Math.fround, a = f(exact), third = f(f(a * 2) / 3);
  const d = f(f(third + 1) / 2);
  const top = first.y + first.h - descent - a + f(f(3 * f(a - third)) / 2);
  // A square marker fills the disc's rectangle (H176).
  const square = cs.listStyleType === 'square';
  return { kind: 0, x: left - Math.floor(layoutUnit(ascent * 2 / 3)) - 7, y: top, w: d, h: d, fill: ms.color,
    radius: square ? 0 : d / 2, borderWidth: 0, border: ms.color };
};

// A counter as the CSS counter styles write it: decimal, roman numerals from 1 to 3999, and
// alphabetic letters from 1 (H192); null where the style has no form for it.
const counterText = (style, n) => {
  if (style === 'decimal') return String(n);
  if (/^(lower|upper)-roman$/.test(style)) {
    if (!(n >= 1 && n <= 3999)) return null;
    const digits = [[1000, 'm'], [900, 'cm'], [500, 'd'], [400, 'cd'], [100, 'c'], [90, 'xc'], [50, 'l'], [40, 'xl'],
      [10, 'x'], [9, 'ix'], [5, 'v'], [4, 'iv'], [1, 'i']];
    let text = '';
    for (const [value, letters] of digits) while (n >= value) { text += letters; n -= value; }
    return style === 'upper-roman' ? text.toUpperCase() : text;
  }
  if (/^(lower|upper)-(alpha|latin)$/.test(style)) {
    if (!(n >= 1)) return null;
    let text = '';
    for (; n > 0; n = Math.floor((n - 1) / 26)) text = String.fromCharCode(97 + (n - 1) % 26) + text;
    return style.startsWith('upper') ? text.toUpperCase() : text;
  }
  return null;
};

// A list item's decimal, roman or alphabetic marker outside it as a typeset line ending at its
// content edge, when the item is in an ordered list counted from its start and its first text
// starts at that edge (H149, H192); null otherwise.
const decimalMarker = (el, cs, first, g, x, insetLeft) => {
  if (cs.display !== 'list-item' || cs.listStylePosition !== 'outside' || cs.listStyleImage !== 'none'
    || counterText(cs.listStyleType, 1) === null || cs.direction !== 'ltr') return null;
  const list = el.parentElement;
  if (list?.tagName !== 'OL' || list.reversed || cs.counterReset !== 'none' || cs.counterIncrement !== 'none'
    || getComputedStyle(list).counterReset !== 'list-item 0' && getComputedStyle(list).counterReset !== 'none')
    return null;
  let index = list.start;
  for (const sibling of list.children) {
    if (sibling.hasAttribute('value')) return null;
    if (sibling === el) break;
    if (getComputedStyle(sibling).display === 'list-item') index++;
  }
  const ms = getComputedStyle(el, '::marker');
  if (['fontFamily', 'fontSize', 'fontWeight', 'fontStyle', 'fontStretch'].some(k => ms[k] !== cs[k])
    || !/^rgb\(/.test(ms.color)) return null;
  const left = x + insetLeft;
  if (!(Math.abs(left - first.x) <= 1)) return null;
  const counter = counterText(cs.listStyleType, index);
  if (counter === null) return null;
  const text = `${counter}. `;
  generatedContext ??= new OffscreenCanvas(1, 1).getContext('2d');
  generatedContext.font = `${cs.fontStyle} ${cs.fontWeight} ${cs.fontSize} ${cs.fontFamily}`;
  const width = generatedContext.measureText(text).width;
  const start = left - width;
  return { kind: 2, x: start, y: first.y, w: width, h: first.h, glyphs: [...text].map(c => ({ c, x: start })),
    fill: ms.color };
};

// The content edge where an element's generated content starts: an inline element's first box
// after its border and padding, or a block's content box when its text starts there; null
// otherwise.
const generatedLeft = (el, cs, g, x, insetLeft) => {
  if (cs.display === 'inline') {
    const rect = el.getClientRects()[0];
    return rect ? invertRect(g, rect).x + px(cs.borderLeftWidth) + px(cs.paddingLeft) : null;
  }
  if (!/^(start|left|-webkit-auto)$/.test(cs.textAlign) || cs.direction !== 'ltr' || px(cs.textIndent)) return null;
  return x + insetLeft;
};

// An element's `::before` as a box item, when it is an empty inline-block of a pixel size with
// an opaque background and no border, on the baseline of `first`, the line of its first text
// (H143); null otherwise. Its bottom margin edge sits on the baseline, which lies the font's
// descent above the text's bottom, and the text starts after its right margin.
const beforeBox = (el, cs, first, g, x, insetLeft) => {
  const ps = getComputedStyle(el, '::before');
  if (ps.content !== '""' || ps.display !== 'inline-block' || ps.position !== 'static' || ps.float !== 'none'
    || ps.verticalAlign !== 'baseline' || !/^rgb\(/.test(ps.backgroundColor) || ps.backgroundImage !== 'none'
    || !ps.width.endsWith('px') || !ps.height.endsWith('px') || ps.transform !== 'none') return null;
  for (const side of ['Top', 'Right', 'Bottom', 'Left']) {
    if (px(ps[`border${side}Width`]) || px(ps[`padding${side}`])) return null;
  }
  for (const corner of ['TopLeft', 'TopRight', 'BottomRight', 'BottomLeft']) {
    if (ps[`border${corner}Radius`] !== '0px') return null;
  }
  const left = generatedLeft(el, cs, g, x, insetLeft);
  if (left === null) return null;
  const w = px(ps.width), h = px(ps.height);
  const start = left + px(ps.marginLeft);
  if (!(Math.abs(start + w + px(ps.marginRight) - first.x) <= 1)) return null;
  generatedContext ??= new OffscreenCanvas(1, 1).getContext('2d');
  generatedContext.font = `${cs.fontStyle} ${cs.fontWeight} ${px(cs.fontSize) * 1000}px ${cs.fontFamily}`;
  const descent = generatedContext.measureText('H').fontBoundingBoxDescent / 1000;
  const y = first.y + first.h - descent - px(ps.marginBottom) - h;
  return { kind: 0, x: start, y, w, h, fill: ps.backgroundColor, radius: 0, borderWidth: 0,
    border: ps.backgroundColor };
};

// Applies a record's overflow clips to its items (H96): an item wholly outside a clip made under
// its own map is dropped, and a square box without a border is cut to the clips. Other items
// that a clip cuts, and items under another map, are sent whole.
// The clips' cuts of one list of `r`'s items (H96, H108).
const clipList = (r, clips) => {
  let [l, t, rr, b] = [-Infinity, -Infinity, Infinity, Infinity];
  let exact = true;
  for (const c of clips) {
    if (c.m !== r.m) continue;
    l = Math.max(l, c.rect[0]);
    t = Math.max(t, c.rect[1]);
    rr = Math.min(rr, c.rect[2]);
    b = Math.min(b, c.rect[3]);
    if (c.rounded) exact = false;
  }
  // The clips made under maps without rotation or skew, in canvas pixels snapped to device
  // pixels, sent with the items they cut (H108).
  const r_ = devicePixelRatio, snapEdge = v => (Number.isFinite(v) ? Math.round(v * r_) / r_ : v);
  let canvas = null;
  const rounds = [];
  for (const c of clips) {
    if (!axisAligned(c.m)) continue;
    const xs = [c.m[0] * c.rect[0] + c.m[4], c.m[0] * c.rect[2] + c.m[4]];
    const ys = [c.m[3] * c.rect[1] + c.m[5], c.m[3] * c.rect[3] + c.m[5]];
    const q = [Math.min(...xs), Math.min(...ys), Math.max(...xs), Math.max(...ys)].map(snapEdge);
    canvas = canvas ? [Math.max(canvas[0], q[0]), Math.max(canvas[1], q[1]), Math.min(canvas[2], q[2]),
      Math.min(canvas[3], q[3])] : q;
    // Radii in canvas pixels, by the corners of this clip (H110). A map that flips an axis
    // swaps them.
    if (c.rounded) {
      const scale = Math.min(Math.abs(c.m[0]), Math.abs(c.m[3]));
      let [tl, tr, br, bl] = c.radii.map(v => v * scale);
      if (c.m[0] < 0) [tl, tr, br, bl] = [tr, tl, bl, br];
      if (c.m[3] < 0) [tl, tr, br, bl] = [bl, br, tr, tl];
      rounds.push({ q, radii: [tl, tr, br, bl] });
    }
  }
  // A corner of the intersection keeps the radius of a rounded clip whose corner it is; where
  // rounded clips share a corner, the largest radius.
  const radii = [0, 0, 0, 0];
  if (canvas) {
    for (const { q, radii: rs } of rounds) {
      const at = [[0, 1], [2, 1], [2, 3], [0, 3]];
      at.forEach(([i, j], k) => {
        if (q[i] === canvas[i] && q[j] === canvas[j]) radii[k] = Math.max(radii[k], rs[k]);
      });
    }
  }
  const roundedCut = radii.some(v => v > 0);
  const limit = v => Math.max(-1e7, Math.min(1e7, v));
  const cut = canvas && [limit(canvas[0]), limit(canvas[1]), Math.max(0, limit(canvas[2]) - limit(canvas[0])),
    Math.max(0, limit(canvas[3]) - limit(canvas[1]))];
  const inside = item => {
    const xs = [], ys = [];
    const [ex, ey, ew, eh] = paintedBox(item);
    for (const [px_, py_] of [[ex, ey], [ex + ew, ey], [ex, ey + eh], [ex + ew, ey + eh]]) {
      const [cx, cy] = apply(item.m, px_, py_);
      xs.push(cx); ys.push(cy);
    }
    const [x0, y0, x1, y1] = [Math.min(...xs), Math.min(...ys), Math.max(...xs), Math.max(...ys)];
    if (x0 < canvas[0] || y0 < canvas[1] || x1 > canvas[2] || y1 > canvas[3]) return false;
    // Nor may it reach into a rounded corner's square.
    const corners = [[canvas[0], canvas[1], 1, 1], [canvas[2], canvas[1], -1, 1], [canvas[2], canvas[3], -1, -1],
      [canvas[0], canvas[3], 1, -1]];
    return corners.every(([cx, cy, sx, sy], k) => {
      const r = radii[k];
      if (!(r > 0)) return true;
      const inX = sx > 0 ? x0 < cx + r : x1 > cx - r;
      const inY = sy > 0 ? y0 < cy + r : y1 > cy - r;
      return !(inX && inY);
    });
  };
  const clip = list => {
    const out = [];
    for (const item of list) {
      // An item under a map of its own, as an SVG shape placed by a translation (H186), is
      // neither dropped nor cut in the record's coordinates.
      const own = item.m === r.m;
      const [ex, ey, ew, eh] = paintedBox(item);
      if (own && (ex + ew <= l || ex >= rr || ey + eh <= t || ey >= b)) continue;
      const [x0, y0, x1, y1] = [item.x, item.y, item.x + item.w, item.y + item.h];
      let kept = item;
      if (own && exact && item.kind === 0 && !(item.radius > 0) && !(item.borderWidth > 0)) {
        const [cx0, cy0, cx1, cy1] = [Math.max(x0, l), Math.max(y0, t), Math.min(x1, rr), Math.min(y1, b)];
        kept = cx0 === x0 && cy0 === y0 && cx1 === x1 && cy1 === y1 ? item
          : { ...item, x: cx0, y: cy0, w: cx1 - cx0, h: cy1 - cy0 };
      }
      // Text, images, bordered or rounded boxes and items under maps of their own, which the
      // capture can't cut, carry the clip.
      out.push(cut && !inside(kept) ? { ...kept, clip: cut, ...(roundedCut ? { clipRadii: radii } : {}) } : kept);
    }
    return out;
  };
  return clip;
};

// An element's box is cut by the clips around it, and its own text, inside its own overflow, by
// those and its own (H108).
const clipRecord = r => {
  const outer = clipList(r, r.clips);
  r.background = outer(r.background);
  r.foreground = outer(r.foreground);
  r.outline = outer(r.outline);
  if (r.text) {
    const inner = clipList(r, r.childClips);
    for (const [k, list] of r.text) r.text.set(k, inner(list));
  }
};

// Lines that overflow `limit` cut, as WebKit cuts them under text-overflow: ellipsis, to the
// clusters that end before the ellipsis would, followed by it in the font of `block`, the style
// of the block that truncates them (H97, H104).
let ellipsisContext, ascentContext;
// A line in `forced`, the last a line clamp keeps, ends with the ellipsis even when it fits (H107).
const ellipsized = (lines, cs, block, limit, start, forced) => lines.map(line => {
  const force = forced?.(line);
  if ((!force && line.x + line.w <= limit + 0.01) || !line.glyphs.length) return line;
  ellipsisContext ??= new OffscreenCanvas(1, 1).getContext('2d');
  ellipsisContext.font = `${block.fontStyle} ${block.fontWeight} ${block.fontSize} ${block.fontFamily}`;
  const width = ellipsisContext.measureText('\u2026').width;
  ellipsisContext.font = `${cs.fontStyle} ${cs.fontWeight} ${cs.fontSize} ${cs.fontFamily}`;
  // A typeset line's glyphs all sit at its start, so their ends are measured as prefixes.
  const measured = line.glyphs.length > 1 && line.glyphs.every(g => g.x === line.x);
  // CSS adds letter spacing after every cluster and word spacing to every space (H105).
  const letter = px(cs.letterSpacing), word = px(cs.wordSpacing);
  // A typeset line starts at its first cluster's rect, which WebKit snaps; an inline box's first
  // text starts where the box does.
  const origin = measured && start !== undefined ? Math.max(line.x, start) : line.x;
  const glyphs = [];
  let right = origin, prefix = '', gap = 0;
  for (let i = 0; i < line.glyphs.length; i++) {
    prefix += line.glyphs[i].c;
    const end = measured ? origin + ellipsisContext.measureText(prefix).width + letter * (i + 1)
      + word * (prefix.match(/ /g)?.length ?? 0)
      : i + 1 < line.glyphs.length ? line.glyphs[i + 1].x : line.x + line.w;
    // A space that doesn't fit still moves the ellipsis by its word spacing (H106).
    if (end > limit - width) {
      if (line.glyphs[i].c === ' ') gap = word;
      break;
    }
    glyphs.push(line.glyphs[i]);
    right = end;
  }
  // The ellipsis is drawn on its own, in the block's font and color.
  return { ...line, w: right - line.x, glyphs, ellipsis: { x: right + gap, w: width } };
});

// The row a line clamp of `count` keeps last in `block`: its top and right edge, in the block's
// coordinates under map `g`; null when the block has no more rows (H107).
const clampedRow = (block, g, count) => {
  const range = document.createRange();
  range.selectNodeContents(block);
  const rows = [];
  for (const rect of range.getClientRects()) {
    if (!rect.width) continue;
    const q = invertRect(g, rect);
    const row = rows.find(r => Math.abs(r.y - q.y) < q.h / 2);
    if (row) row.right = Math.max(row.right, q.x + q.w);
    else rows.push({ y: q.y, right: q.x + q.w });
  }
  rows.sort((a, b) => a.y - b.y);
  return rows.length > count ? rows[count - 1] : null;
};

// The widths of an element's borders (top, right, bottom, left) when they differ but are all
// solid, of one opaque color, with square corners, so that each side can be sent as a filled
// box; null otherwise, including for uniform borders, which a box item draws itself (H77).
const sideBorders = cs => {
  const widths = [cs.borderTopWidth, cs.borderRightWidth, cs.borderBottomWidth, cs.borderLeftWidth].map(px);
  if (widths.every(v => v === widths[0])) return null;
  for (const side of ['Top', 'Right', 'Bottom', 'Left']) {
    if (cs['border' + side + 'Style'] !== 'solid' || cs['border' + side + 'Color'] !== cs.borderTopColor) return null;
  }
  for (const corner of ['TopLeft', 'TopRight', 'BottomRight', 'BottomLeft']) {
    if (cs['border' + corner + 'Radius'] !== '0px') return null;
  }
  return /^rgb\(/.test(cs.borderTopColor) ? widths : null;
};

// A rounded element's border of solid sides, those with a width of one opaque color, whose
// widths differ, as { color, widths } (top, right, bottom, left); null where a corner isn't one
// radius in pixels or the radii don't fit the box (H217).
const roundedSides = (cs, w, h) => {
  const sides = ['Top', 'Right', 'Bottom', 'Left'];
  const widths = sides.map(s => cs[`border${s}Style`] === 'none' ? 0 : px(cs[`border${s}Width`]));
  if (widths.every(v => v === widths[0])) return null;
  const visible = sides.filter((s, i) => widths[i] > 0);
  if (!visible.length) return null;
  const color = cs[`border${visible[0]}Color`];
  if (!/^rgb\(/.test(color) || visible.some(s => cs[`border${s}Style`] !== 'solid' || cs[`border${s}Color`] !== color)) return null;
  const corners = ['TopLeft', 'TopRight', 'BottomRight', 'BottomLeft'];
  if (!corners.every(c => /^[\d.]+px$/.test(cs[`border${c}Radius`]))) return null;
  const [tl, tr, br, bl] = corners.map(c => px(cs[`border${c}Radius`]));
  if (!(tl + tr || br + bl || tl + bl || tr + br)) return null;
  if (tl + tr > w || bl + br > w || tl + bl > h || tr + br > h) return null;
  return { color, widths };
};

// A square, solid, opaque border of one width whose sides differ in color, as its top, right,
// bottom and left colors under a translation, which WebKit paints as four sides meeting on their
// corners' diagonals (H140); null otherwise.
const sideColors = (cs, m) => {
  const sides = ['Top', 'Right', 'Bottom', 'Left'];
  if (!(m[0] === 1 && m[1] === 0 && m[2] === 0 && m[3] === 1)) return null;
  const width = px(cs.borderTopWidth);
  if (!(width > 0)) return null;
  for (const s of sides) {
    if (!/^(solid|inset|outset)$/.test(cs[`border${s}Style`]) || px(cs[`border${s}Width`]) !== width
      || !/^rgb\(/.test(cs[`border${s}Color`])) return null;
  }
  // Rounded corners of one circular radius (H154), whether or not neighboring sides share a
  // color (H161).
  const radii = ['TopLeft', 'TopRight', 'BottomRight', 'BottomLeft'].map(c => cs[`border${c}Radius`]);
  const rounded = radii[0] !== '0px';
  if (rounded && (!/^[\d.]+px$/.test(radii[0]) || radii.some(r => r !== radii[0]))) return null;
  // An inset side is darkened on the top and left and lightened on the bottom and right, an
  // outset one the other way round (H147).
  const colors = sides.map((s, i) => {
    const style = cs[`border${s}Style`], color = cs[`border${s}Color`];
    return style === 'solid' ? color : shadedBorder(color, (i === 0 || i === 3) === (style === 'inset'));
  });
  if (colors.every(c => c === colors[0])) return null;
  return colors;
};

// A square, opaque groove or ridge border of one width under a translation, as the colors of
// its outer and inner halves: WebKit paints each side's outer half shaded as an inset side for
// a groove and as an outset one for a ridge, and its inner half the other way round, each half
// of each side a quad antialiased along its corners' diagonals (H175); null otherwise.
const grooveColors = (cs, m) => {
  const sides = ['Top', 'Right', 'Bottom', 'Left'];
  if (!(m[0] === 1 && m[1] === 0 && m[2] === 0 && m[3] === 1)) return null;
  const width = px(cs.borderTopWidth);
  if (!(width > 0)) return null;
  for (const s of sides) {
    if (!/^(groove|ridge)$/.test(cs[`border${s}Style`]) || px(cs[`border${s}Width`]) !== width
      || !/^rgb\(/.test(cs[`border${s}Color`])) return null;
  }
  if (['TopLeft', 'TopRight', 'BottomRight', 'BottomLeft'].some(c => cs[`border${c}Radius`] !== '0px')) return null;
  // The outer pass darkens a groove's top and left as an inset side does; the inner one
  // lightens them as an outset side does.
  const shade = outer => sides.map((s, i) => shadedBorder(cs[`border${s}Color`],
    (i === 0 || i === 3) === ((cs[`border${s}Style`] === 'groove') === outer)));
  return { outer: shade(true), inner: shade(false) };
};

// An `rgb()` border color as WebKit shades an inset or outset side (H147): darkened, unless
// nearly black, by scaling each channel by (v - 0.33) / v, or lightened, unless nearly white, by
// min(1, v + 0.33) / v, where v is its largest channel, rounded to 8 bits. WebKit computes the
// scaled channels in single precision, which can round a half down (H161).
const shadedBorder = (color, darken) => {
  const f = Math.fround;
  const c = color.match(/[\d.]+/g).slice(0, 3).map(v => f(parseFloat(v) / 255));
  const linear = v => (v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4);
  const luminance = 0.2126 * linear(c[0]) + 0.7152 * linear(c[1]) + 0.0722 * linear(c[2]);
  const v = Math.max(...c);
  let scale = 1;
  if (darken && luminance > 0.014443844) scale = Math.max(0, f(f(v - f(0.33)) / v));
  else if (!darken && luminance < 0.83077) {
    if (v === 0) return 'rgb(84, 84, 84)';
    scale = f(Math.min(1, f(v + f(0.33))) / v);
  }
  const [r, g, b] = c.map(x => Math.round(Math.min(255, f(f(x * scale) * 255))));
  return `rgb(${r}, ${g}, ${b})`;
};

// The size of an element's border box from its computed style, or null for boxes without one
// there (non-replaced inline boxes, SVG shapes).
const borderBoxSize = cs => {
  if (!cs.width.endsWith('px') || !cs.height.endsWith('px')) return null;
  let w = px(cs.width), h = px(cs.height);
  if (cs.boxSizing !== 'border-box') {
    w += horizontalInsets(cs);
    h += verticalInsets(cs);
  }
  return [w, h];
};

// Text is read a line at a time where LDTX lays out each line as WebKit does, so the capture
// sends where lines are and leaves glyph positions to CoreText (see
// docs/web-widget-display-list.md, H6). That holds for left-to-right text with collapsed white
// space and without justification or font features that CoreText is not given. Letter spacing
// in pixels is given to CoreText as kern (H29), and word spacing is added to spaces (H32).
// 0: never; 1: any text; 2: text without CJK, where text-autospace adds space between CJK and
// other scripts. WebKit's initial value is no-autospace, and it trims no CJK punctuation (H6b).
const typesetStyle = cs =>
  !((cs.letterSpacing === 'normal' || cs.letterSpacing.endsWith('px')) && cs.wordSpacing.endsWith('px')
  && !cs.textAlign.startsWith('justify') && cs.textAlignLast !== 'justify'
  && cs.fontFeatureSettings === 'normal' && cs.fontVariationSettings === 'normal'
  && cs.fontVariantLigatures === 'normal' && cs.fontVariantNumeric === 'normal'
  && cs.fontVariantCaps === 'normal' && cs.fontVariantEastAsian === 'normal'
  && cs.fontKerning !== 'none' && cs.textRendering !== 'optimizespeed'
  && cs.direction === 'ltr' && cs.writingMode === 'horizontal-tb'
  && /^(none|uppercase|lowercase|capitalize)$/.test(cs.textTransform)
  && (cs.whiteSpaceCollapse ? cs.whiteSpaceCollapse === 'collapse' : /^(normal|nowrap)$/.test(cs.whiteSpace)))
    ? 0 : (cs.textAutospace ?? 'no-autospace') === 'no-autospace' ? 1 : 2;
// Right-to-left scripts never; CJK only where text-autospace adds no space.
const typesetText = (text, style) => style !== 0
  && !/[\u0590-\u08FF\uFB1D-\uFDFF\uFE70-\uFEFF]/.test(text)
  && (style === 1 || !/[\u2E80-\u9FFF\uF900-\uFAFF\uFF00-\uFFEF]/.test(text));

// The lines of text node `n` under map `g`: each line's extent from one rect list of the whole
// node, the cluster each later line starts at by binary search over single-cluster rects, and
// its top and height from that cluster's rect.
// White space is collapsed as CSS does for `white-space: normal`: runs become one space, none
// at a line's start or end, and a node's leading space only if WebKit gave it a rect.
const typesetLines = (n, g, height, range, fragments, mapping) => {
  const rows = [];
  for (const fragment of fragments) {
    const q = invertRect(g, fragment, height);
    const row = rows.find(r => Math.abs(r.y - q.y) <= 0.5);
    if (row) {
      const right = Math.max(row.x + row.w, q.x + q.w);
      row.x = Math.min(row.x, q.x);
      row.w = right - row.x;
    } else rows.push(q);
  }
  if (!rows.length) return [];
  rows.sort((a, b) => a.y - b.y);
  const parts = [], starts = [];
  for (const part of textClusters(n.data, mapping)) {
    part.space = /^\s+$/.test(part.c);
    if (!part.space) starts.push(parts.length);
    parts.push(part);
  }
  // The rect of the k-th non-space cluster, read once.
  const read = new Map();
  const cluster = k => {
    if (read.has(k)) return read.get(k);
    const part = parts[starts[k]];
    range.setStart(n, part.offset);
    range.setEnd(n, part.offset + part.c.length);
    const rect = range.getClientRects()[0];
    const q = rect ? invertRect(g, rect, height) : null;
    read.set(k, q);
    return q;
  };
  const top = k => cluster(k)?.y ?? -Infinity;
  // The first non-space cluster of each row, by binary search over non-space clusters.
  const firsts = [0];
  for (let row = 1; row < rows.length; row++) {
    let low = firsts[row - 1] + 1, high = starts.length;
    while (low < high) {
      const mid = (low + high) >> 1;
      if (top(mid) >= rows[row].y - 0.5) high = mid;
      else low = mid + 1;
    }
    firsts.push(low);
  }
  const lines = [];
  for (let row = 0; row < rows.length; row++) {
    const from = starts[firsts[row]], to = row + 1 < rows.length ? starts[firsts[row + 1]] : parts.length;
    if (from === undefined) break;
    const glyphs = [];
    // A node's leading space, on the first row, stays only if it was not collapsed into the
    // previous node's.
    if (row === 0 && from > 0) {
      range.setStart(n, 0);
      range.setEnd(n, parts[from].offset);
      const rect = range.getClientRects()[0];
      if (rect && rect.width + rect.height > 0 && rect.width > 0.01) glyphs.push({ c: ' ', x: rows[0].x });
    }
    for (let k = from; k < to; k++) {
      const part = parts[k];
      if (!part.space) glyphs.push({ c: part.shown, x: rows[row].x });
      else if (k + 1 < to && !parts[k + 1].space) glyphs.push({ c: ' ', x: rows[row].x });
    }
    // The row's rect spans every font of its runs; the line's top and height are those of its
    // first cluster, as WebKit places the baseline by the first run's font. The line starts at
    // that cluster too unless it keeps a leading space, or the row starts within the pixel
    // after it: WebKit snaps the cluster's rect down, and its glyphs start at the row (H115).
    const first = cluster(firsts[row]) ?? rows[row];
    const unsnapped = rows[row].x > first.x && rows[row].x < first.x + 1;
    const x = glyphs[0]?.c === ' ' || unsnapped ? rows[row].x : first.x;
    for (const glyph of glyphs) glyph.x = x;
    // A cluster's rect is floored to a 64th of a pixel where the row's keeps WebKit's float, from
    // which it paints: where the two agree that closely, the row's top and height are taken
    // (H195).
    const exact = Math.abs(rows[row].y - first.y) < 1 / 64 && Math.abs(rows[row].h - first.h) < 1 / 32;
    lines.push({ x, y: exact ? rows[row].y : first.y, w: rows[row].x + rows[row].w - x,
      h: exact ? rows[row].h : first.h, glyphs });
  }
  return lines;
};

// The lines of text node `n` that is not typeset: each cluster's rect read on its own.
const clusterLines = (n, g, height, mapping) => {
  const range = document.createRange();
  const lines = [];
  let line = null;
  for (const { c: ch, offset, shown } of textClusters(n.data, mapping)) {
    range.setStart(n, offset);
    range.setEnd(n, offset + ch.length);
    // White space that survives collapsing is kept as a space, so the rasterizer lays out the
    // line with its advance; collapsed white space has no rect. A line never starts with white
    // space, and white space does not widen it.
    const space = /^\s+$/.test(ch);
    if (space && !line) continue;
    const rects = range.getClientRects();
    if (!rects.length) continue;
    const rc = invertRect(g, rects[rects.length - 1], height);
    if (space) {
      if (rc.w > 0.01 && Math.abs(rc.y - line.y) <= 0.5) line.glyphs.push({ c: ' ', x: rc.x });
      continue;
    }
    if (!line || Math.abs(rc.y - line.y) > 0.5) {
      line = { x: rc.x, y: rc.y, w: 0, h: rc.h, glyphs: [] };
      lines.push(line);
    }
    line.glyphs.push({ c: shown, x: rc.x });
    line.w = rc.x + rc.w - line.x;
  }
  return lines;
};

// The properties of an element's style that place its text within its line boxes, besides the
// line boxes themselves.
const textStyleKey = cs => [
  cs.font, cs.fontFamily, cs.fontStretch, cs.fontSizeAdjust, cs.fontSynthesis, cs.fontOpticalSizing,
  cs.fontFeatureSettings, cs.fontVariationSettings, cs.fontVariantLigatures, cs.fontVariantNumeric,
  cs.fontVariantCaps, cs.fontVariantEastAsian, cs.fontVariantPosition, cs.fontKerning,
  cs.letterSpacing, cs.wordSpacing, cs.textAlign, cs.textAlignLast, cs.textJustify, cs.textRendering,
  cs.textTransform, cs.textAutospace, cs.direction, cs.unicodeBidi, cs.writingMode,
  cs.textOrientation, cs.whiteSpace, cs.whiteSpaceCollapse, cs.textWrap, cs.tabSize, cs.hyphens,
].join('|');

// The lines of each text node as last read, reused while the node's text, its style, its map
// and the size of every rect of its line boxes are unchanged: a cluster's place within its line
// follows from those. Reading a cluster's rect costs WebKit a measure of its whole run, about
// 0.3 µs per character and far more right after layout changed, while the node's own rects cost
// under 1 µs. A font load can change glyph advances, so it drops every node's lines.
let lineCache = new WeakMap();
document.fonts.addEventListener('loadingdone', () => { lineCache = new WeakMap(); });
// How far every rect moved from `values`, or null if they differ otherwise.
const rectShift = (values, rects) => {
  if (values.length !== rects.length * 4 || !rects.length) return null;
  const dx = rects[0].x - values[0], dy = rects[0].y - values[1];
  for (let i = 0; i < rects.length; i++) {
    const r = rects[i];
    if (r.x - values[4 * i] !== dx || r.y - values[4 * i + 1] !== dy
      || values[4 * i + 2] !== r.width || values[4 * i + 3] !== r.height) return null;
  }
  return [dx, dy];
};
// Line boxes that moved as a whole move their lines by as much, and when the map only translates
// by whole layout units (1/64 px) the moved lines are exactly what reading them again gives: a
// rect's coordinates are layout units, so every sum stays exact. A chat moves every older line
// when a message arrives.
const shiftsExactly = g => g[0] === 1 && g[1] === 0 && g[2] === 0 && g[3] === 1
  && Number.isInteger(g[4] * 64) && Number.isInteger(g[5] * 64);
const shiftLines = (lines, dx, dy) => lines.map(l => ({
  x: l.x + dx, y: l.y + dy, w: l.w, h: l.h, glyphs: l.glyphs.map(c => ({ c: c.c, x: c.x + dx })),
}));
const textLines = (n, g, aligned, typeset, style, mapping) => {
  const range = document.createRange();
  range.selectNodeContents(n);
  const fragments = range.getClientRects();
  const cached = lineCache.get(n);
  const shift = cached && cached.data === n.data && cached.typeset === typeset
    && cached.style === style && cached.g.every((v, i) => v === g[i])
    ? rectShift(cached.rects, fragments) : null;
  if (shift && shift[0] === 0 && shift[1] === 0) return cached.lines;
  const rects = [];
  for (const r of fragments) rects.push(r.x, r.y, r.width, r.height);
  if (shift && shiftsExactly(g)) {
    const lines = shiftLines(cached.lines, shift[0], shift[1]);
    lineCache.set(n, { ...cached, rects, lines });
    return lines;
  }
  const height = aligned ? undefined : caretHeight(n, g);
  const lines = typeset ? typesetLines(n, g, height, range, fragments, mapping)
    : clusterLines(n, g, height, mapping);
  lineCache.set(n, { data: n.data, typeset, style, g: g.slice(), rects, lines });
  return lines;
};

// Items in WebKit's paint order (H81 to H83). A layer is the root, a positioned element or a
// stacking context: a transformed, translucent, isolated, fixed or sticky element, or a
// positioned element or a flex or grid item with a z-index. A layer paints its background, the
// stacking contexts with negative z-indices it holds, its contents, its own outline, and the
// remaining layers it holds by z-index, in tree order where they tie. A layer that isn't a
// stacking context leaves the layers in it to the context holding it. Contents outside other
// layers are painted in phases: the backgrounds of blocks, floats, then the foreground (text,
// images, inline boxes and inline blocks) in tree order, then outlines, children's before their
// parent's. A float, an inline block or a flex or grid item is painted whole, in its phase, as a
// layer's contents are.
// A translucent layer painting two items or more, not counting clear boxes, is a group: WebKit paints it into a transparent
// layer composited at its opacity, so its items are sent after a group item with their opacity
// relative to the group's (H109). A layer whose opacity is animated is a group at any opacity,
// so the list keeps its shape while it fades and deltas can carry the fade.
const paintOrder = (root, items) => {
  const emitting = new Set(), groups = [];
  const emit = (record, list) => {
    emitting.add(record);
    for (const item of list) {
      item.owner = record;
      record.indices.push(items.length);
      items.push(item);
    }
  };
  const held = (context, negative, others) => {
    for (const c of context.children) {
      if (c.layer) (c.z < 0 ? negative : others).push(c);
      if (!c.context) held(c, negative, others);
    }
  };
  const blocks = r => {
    for (const c of r.children) {
      if (c.layer || c.atomic) continue;
      if (!c.inline) emit(c, c.background);
      blocks(c);
    }
  };
  const floats = r => {
    for (const c of r.children) {
      if (c.layer || (c.atomic && !c.float)) continue;
      if (c.float) whole(c);
      else floats(c);
    }
  };
  // An element's text is interleaved with its children as in the document (H85).
  const foreground = r => {
    emit(r, r.foreground);
    const text = k => {
      const list = r.text?.get(k);
      if (list) emit(r, list);
    };
    text(null);
    for (const c of r.children) {
      if (!c.layer && !c.float) {
        if (c.atomic) whole(c);
        else {
          if (c.inline) emit(c, c.background);
          foreground(c);
        }
      }
      text(c.el);
    }
  };
  const outlines = r => {
    for (const c of r.children) {
      if (c.layer || c.atomic) continue;
      outlines(c);
      emit(c, c.outline);
    }
  };
  const contents = r => {
    blocks(r);
    floats(r);
    foreground(r);
    outlines(r);
  };
  const whole = r => {
    emit(r, r.background);
    contents(r);
    emit(r, r.outline);
  };
  const paint = layer => {
    const start = items.length;
    const negative = [], others = [];
    if (layer.context) held(layer, negative, others);
    const byZ = (a, b) => a.z - b.z;
    emit(layer, layer.background);
    for (const l of negative.sort(byZ)) paint(l);
    contents(layer);
    emit(layer, layer.outline);
    for (const l of others.sort(byZ)) paint(l);
    let painting = 0;
    for (let i = start; i < items.length && painting < 2; i++) if (paints(items[i])) painting++;
    if ((layer.ownOpacity < 1 || layer.fading) && painting >= 2) {
      groups.push({ layer, start, end: items.length });
    }
  };
  if (root) paint(root);
  if (!groups.length) return;
  // Outer groups first where groups start together; they nest, as layers paint inside layers.
  groups.sort((a, b) => a.start - b.start || b.end - a.end);
  const placed = [], moved = new Array(items.length), open = [];
  let next = 0;
  for (let i = 0; i <= items.length; i++) {
    while (open.length && open[open.length - 1].end === i) {
      const g = open.pop();
      g.marker.count = placed.length - g.index - 1;
    }
    if (i === items.length) break;
    while (next < groups.length && groups[next].start === i) {
      const g = groups[next++], outer = open[open.length - 1];
      g.layer.outer = outer ? outer.layer : null;
      g.marker = { kind: 3, m: identity, x: 0, y: 0, w: 0, h: 0, count: 0,
        opacity: relativeOpacity(g.layer, g.layer.outer) };
      g.index = placed.length;
      placed.push(g.marker);
      open.push(g);
    }
    const it = items[i], outer = open[open.length - 1];
    if (outer) {
      it.owner.group = outer.layer;
      it.opacity = relativeOpacity(it.owner, outer.layer);
    }
    moved[i] = placed.length;
    placed.push(it);
  }
  items.length = 0;
  for (const it of placed) items.push(it);
  for (const r of emitting) r.indices = r.indices.map(i => moved[i]);
  for (const g of groups) g.layer.marker = g.index;
};

// Whether an item can paint: a box with a transparent fill and no visible border paints nothing.
const clear = c => c === 'rgba(0, 0, 0, 0)' || c === 'transparent';
const paints = it => it.kind !== 0 || !clear(it.fill) || (it.borderWidth > 0 && !clear(it.border));

// The opacity of `record` within the group of layer `group`, or within the page if null: its own
// and its ancestors' below the group's.
const relativeOpacity = (record, group) => {
  let opacity = 1;
  for (let r = record; r && r !== group; r = r.parent) opacity *= r.ownOpacity;
  return opacity;
};

// Elements whose opacity an animation or transition changes.
const fadingElements = () => {
  const fading = new Set();
  for (const a of document.getAnimations()) {
    const effect = a.effect;
    if (a.playState === 'idle' || !effect || !effect.target || effect.pseudoElement) continue;
    const fades = typeof CSSTransition !== 'undefined' && a instanceof CSSTransition
      ? a.transitionProperty === 'opacity'
      : typeof effect.getKeyframes === 'function' && effect.getKeyframes().some(k => 'opacity' in k);
    if (fades) fading.add(effect.target);
  }
  return fading;
};

// Each item carries the matrix accumulated from its own and its ancestors' transforms (`m`).
// `g` is the part of it that WebKit applies while the capture reads positions: it leaves out the
// transforms with depth, which are taken off by a paused script animation on top of the
// element's effect stack, cancelled afterwards. Writing the style instead would start CSS
// transitions, and transitions win over !important in the cascade.
// The walk does not enter an element with display: none, so nothing in it is styled or measured,
// but iframes in it are listed as hidden frames, in document order, so their pages keep time.
const extract = () => {
  fontAscents = new Map();
  const before = new Map();
  const fading = fadingElements();
  const root = document.documentElement;
  const walker = root && elements(root);
  for (let el = root; el; ) {
    const cs = getComputedStyle(el);
    if (cs.display === 'none') {
      forEachIframe(el, f => before.set(f, null));
      el = skipSubtree(walker);
      continue;
    }
    const transformed = hasTransform(cs);
    before.set(el, { transformed, depth: transformed && hasDepth(cs), opacity: ownOpacity(cs) });
    el = walker.nextNode();
  }
  const overrides = [];
  for (const [el, b] of before) {
    if (!b || !b.depth) continue;
    const none = { transform: 'none', translate: 'none', rotate: 'none', scale: 'none' };
    const a = el.animate([none, none], { duration: 1, fill: 'both' });
    a.pause();
    a.currentTime = 0;
    overrides.push(a);
  }
  // Each element visited gets a record for partial frames (see partialFrame): its parent's
  // record, its own transform placed at its position (null without one), its geometry, its own
  // opacity, and the indices of its items, which paintOrder places.
  const items = [], frames = [], state = new Map(), records = [];
  // The text items of each block that truncates its line with an ellipsis (H104).
  const truncated = new Map();
  let depth = false;
  try {
    for (const [el, b] of before) {
      if (!b) {
        frames.push(hiddenFrame);
        continue;
      }
      const parent = el.parentElement ? state.get(el.parentElement) : null;
      const pm = parent ? parent.m : identity, pg = parent ? parent.g : identity;
      const cs = getComputedStyle(el);
      const r = el.getBoundingClientRect();
      // Under a map without rotation or skew, an untransformed element's bounding box inverts
      // exactly, so its size is not read from its style.
      const size = b.transformed || !axisAligned(pg) ? borderBoxSize(cs) : null;
      let x, y, w, h, m = pm, g = pg, local = null;
      if (b.depth) depth = true;
      if (size) {
        [w, h] = size;
        const own = !b.transformed ? identity : b.depth ? affine(ownMatrix(el, cs, w, h)) : ownAffine(el, cs, w, h);
        [x, y] = boxPosition(pg, b.depth ? identity : own, w, h, r);
        if (b.transformed) {
          local = placed(own, x, y);
          m = multiply(pm, local);
          if (!b.depth) g = multiply(pg, placed(own, x, y));
        }
      } else if (axisAligned(pg)) {
        ({ x, y, w, h } = invertRect(pg, r));
      } else {
        // An inline box broken over lines has one rect per line. Each is inverted with the
        // height of the element's text plus its vertical padding and borders, and the item
        // covers them all, as it does without transforms.
        let height;
        const text = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
        for (let n = text.nextNode(); n && height === undefined; n = text.nextNode()) height = caretHeight(n, pg);
        if (height !== undefined) {
          height += verticalInsets(cs);
        }
        let left = Infinity, top = Infinity, right = -Infinity, bottom = -Infinity;
        for (const fragment of el.getClientRects()) {
          const q = invertRect(pg, fragment, height);
          left = Math.min(left, q.x);
          top = Math.min(top, q.y);
          right = Math.max(right, q.x + q.w);
          bottom = Math.max(bottom, q.y + q.h);
        }
        [x, y, w, h] = left <= right ? [left, top, right - left, bottom - top] : [r.x, r.y, 0, 0];
      }
      [x, y, w, h] = [finite(x), finite(y), finite(w), finite(h)];
      const opacity = (parent ? parent.opacity : 1) * b.opacity;
      const record = { el, parent: parent ? parent.record : null, local, x, y, w, h, ownOpacity: b.opacity,
        m, opacity, indices: [], frame: -1, children: [], background: [], foreground: [], outline: [] };
      const positioned = cs.position !== 'static';
      // The overflow clips of the ancestors this element is clipped by, each in the coordinates
      // of the map it was made under (H96). An absolutely positioned element escapes those
      // between it and its containing block, and a fixed one all of them.
      record.depth = parent ? parent.record.depth + 1 : 0;
      let clips = parent ? parent.record.childClips : [];
      if (cs.position === 'fixed') clips = [];
      else if (cs.position === 'absolute') {
        let block = parent ? parent.record : null;
        while (block && !block.containing) block = block.parent;
        clips = clips.filter(c => block && c.depth <= block.depth);
      }
      record.clips = clips;
      record.containing = positioned || b.transformed;
      // Flex and grid items paint as inline blocks, and a z-index makes them stacking contexts
      // without a position (H83).
      const item = parent && /(^|-)(flex|grid)$/.test(parent.record.display);
      record.display = cs.display;
      record.fading = fading.has(el);
      record.context = !parent || b.transformed || b.opacity < 1 || record.fading || cs.isolation === 'isolate'
        || cs.position === 'fixed' || cs.position === 'sticky' || ((positioned || item) && cs.zIndex !== 'auto');
      record.layer = record.context || positioned;
      record.z = record.context ? parseInt(cs.zIndex) || 0 : 0;
      record.float = cs.float !== 'none';
      record.atomic = record.float || item || cs.display.startsWith('inline-');
      record.order = item ? parseInt(cs.order) || 0 : 0;
      record.inline = cs.display === 'inline';
      if (parent) parent.record.children.push(record);
      records.push(record);
      state.set(el, { m, g, opacity, record });
      const paddingLeft = truncate64(px(cs.paddingLeft)), paddingTop = truncate64(px(cs.paddingTop));
      const insetLeft = px(cs.borderLeftWidth) + paddingLeft;
      const insetTop = px(cs.borderTopWidth) + paddingTop;
      const contentWidth = w - insetLeft - px(cs.borderRightWidth) - truncate64(px(cs.paddingRight));
      const contentHeight = h - insetTop - px(cs.borderBottomWidth) - truncate64(px(cs.paddingBottom));
      record.childClips = clips;
      if (cs.overflowX !== 'visible' || cs.overflowY !== 'visible') {
        const right = px(cs.borderRightWidth), bottom = px(cs.borderBottomWidth);
        const left = px(cs.borderLeftWidth), top = px(cs.borderTopWidth);
        const clipX = cs.overflowX !== 'visible', clipY = cs.overflowY !== 'visible';
        const rect = [clipX ? x + left : -Infinity, clipY ? y + top : -Infinity,
          clipX ? x + w - right : Infinity, clipY ? y + h - bottom : Infinity];
        // The padding box's corners: each border radius less the borders beside it (H110).
        const radii = [[left, top, 'TopLeft'], [right, top, 'TopRight'], [right, bottom, 'BottomRight'],
          [left, bottom, 'BottomLeft']].map(([a, b, c]) => {
          const [rx, ry = rx] = cs[`border${c}Radius`].split(' ').map(px);
          return Math.max(0, Math.min(rx - a, ry - b));
        });
        const rounded = radii.some(v => v > 0);
        record.childClips = [...clips, { rect, m, depth: record.depth, rounded, radii }];
      }
      // A clip path clips the element's own items and its descendants (H141).
      const path = pathClip(cs, x, y, w, h);
      if (path) {
        const own = { ...path, m, depth: record.depth };
        record.clips = [...record.clips, own];
        record.childClips = [...record.childClips, own];
      }
      if (el.localName === 'iframe') {
        record.frame = frames.length;
        frames.push({ m, x: x + insetLeft, y: y + insetTop, w: contentWidth, h: contentHeight, opacity,
          visible: cs.visibility === 'visible' });
      }
      if (cs.visibility !== 'visible') continue;
      const base = { m, x, y, w, h, opacity };
      const isRoot = el === document.documentElement || el === document.body;
      const shape = svgShape(el, cs);
      const outerStyle = cs;
      if (shape) {
        // A filled SVG circle or rectangle as a box (H184, H185). WebKit doesn't snap an SVG
        // shape's edges, so an untransformed one moves by a translation instead, which the
        // renderer covers exactly rather than snapping (H186).
        // The box is centered where the shape's bounds are, with or without its stroke; an
        // ellipse's is scaled down its height (H193).
        const scaleY = shape.scaleY ?? 1;
        const left = x + (w - shape.w) / 2, top = y + (h - shape.h * scaleY) / 2;
        const exact = m.every((v, i) => v === identity[i]) || scaleY !== 1
          ? { m: multiply(m, [1, 0, 0, scaleY, left, top]), x: 0, y: 0 } : { x: left, y: top };
        record.background.push({ ...base, ...exact, w: shape.w, h: shape.h, kind: 0, fill: shape.fill,
          radius: shape.radius, borderWidth: shape.borderWidth, border: shape.border });
      } else if (!isRoot && w > 0 && h > 0) {
        // A gradient border image takes the border's place: the box is drawn without its border,
        // then the image's regions (H194).
        const imageBorder = borderImageGradients(outerStyle, x, y, w, h);
        const cs = imageBorder ? styleWith(outerStyle, { borderTopStyle: 'none', borderRightStyle: 'none',
          borderBottomStyle: 'none', borderLeftStyle: 'none' }) : outerStyle;
        // Shadows without blur: each a box grown by its spread and moved by its offset, the last
        // listed painted first (H79). WebKit paints none under the border box, so where the box
        // doesn't cover it, the shadow is sent as the parts of that box around it (H88).
        const radius = px(cs.borderTopLeftRadius);
        const covered = /^rgb\(/.test(cs.backgroundColor) && ['Top', 'Right', 'Bottom', 'Left'].every(s =>
          px(cs[`border${s}Width`]) === 0 || /^rgb\(/.test(cs[`border${s}Color`]));
        // Blurred outer shadows are sent with the box's corner radii where it is rounded (H114,
        // H118), mixed with the others in their order (H119).
        const corners = ['TopLeft', 'TopRight', 'BottomRight', 'BottomLeft'].map(c => px(cs[`border${c}Radius`]));
        // Corners alike and elliptical send their vertical radius under a shadow without spread
        // (H212).
        const ellipse = /^([\d.]+)px ([\d.]+)px$/.exec(cs.borderTopLeftRadius);
        const radiusY = ellipse && parseFloat(ellipse[2]) > 0
          && ['TopRight', 'BottomRight', 'BottomLeft'].every(c => cs[`border${c}Radius`] === cs.borderTopLeftRadius)
          ? parseFloat(ellipse[2]) : 0;
        for (const [, blurred, ...shadow] of outerShadows(cs, w, h)) {
          if (blurred) {
            const [color, dx, dy, blur, spread] = shadow;
            record.background.push({ ...base, kind: 5, fill: color, border: cs.backgroundColor,
              shadow: [blur, dx, dy, spread], ...(corners.some(r => r > 0) ? { radii: corners } : {}),
              ...(radiusY && spread === 0 ? { radiusY } : {}) });
            continue;
          }
          const [color, dx, dy, spread] = shadow;
          const box = [x + dx - spread, y + dy - spread, w + 2 * spread, h + 2 * spread];
          const parts = covered ? [box] : rectMinus(box, [x, y, w, h]);
          for (const [sx, sy, sw, sh] of parts) {
            record.background.push({ ...base, kind: 0, x: sx, y: sy, w: sw, h: sh, fill: color,
              radius: covered && radius > 0 ? Math.max(0, radius + spread) : 0, borderWidth: 0, border: color });
          }
        }
        const sides = sideBorders(cs), colors = sideColors(cs, m), blur = filterBlur(el, cs, m);
        const drop = blur ? null : filterDropShadow(el, cs, m);
        if (drop) {
          // A box alone under a drop shadow filter: its shadow, blurred as WebKit blurs it, then
          // the box (H151).
          const [color, dx, dy, deviation] = drop;
          record.background.push(deviation
            ? { ...base, kind: 6, x: x + dx, y: y + dy, fill: color, blur: deviation }
            : { ...base, kind: 0, x: x + dx, y: y + dy, fill: color, radius: 0, borderWidth: 0, border: color });
          record.background.push({ ...base, kind: 0, fill: cs.backgroundColor, radius: 0, borderWidth: 0,
            border: cs.backgroundColor });
        } else if (blur) {
          // A box alone under a blur filter, which LDTX blurs as WebKit does (H145).
          record.background.push({ ...base, kind: 6, fill: cs.backgroundColor, blur });
        } else if (grooveColors(cs, m)) {
          // A groove or ridge border as two seamed mitered borders: its outer half, as deep as
          // half the width rounded up to device pixels, then its inner half on a transparent
          // box inset by as much (H175).
          const { outer, inner } = grooveColors(cs, m), width = px(cs.borderTopWidth);
          const half = Math.ceil(width / 2 * devicePixelRatio) / devicePixelRatio;
          record.background.push({ ...base, kind: 0, fill: cs.backgroundColor, radius: 0, borderWidth: half,
            border: outer[0], mitered: true, seamed: true, sides: outer.slice(1) });
          record.background.push({ ...base, kind: 0, x: x + half, y: y + half, w: w - 2 * half, h: h - 2 * half,
            fill: 'rgba(0, 0, 0, 0)', radius: 0, borderWidth: width - half, border: inner[0], mitered: true,
            seamed: true, sides: inner.slice(1) });
        } else if (colors) {
          // Sides of different colors, sent as a mitered border with each side's color (H140).
          record.background.push({ ...base, kind: 0, fill: cs.backgroundColor, radius: px(cs.borderTopLeftRadius),
            borderWidth: px(cs.borderTopWidth), border: colors[0], mitered: true, sides: colors.slice(1) });
        } else if (dashedBorder(cs) && (!dashedBorder(cs).colors || m.every((v, i) => v === identity[i]))) {
          // A square dashed or dotted border as WebKit draws it: the background, then each side's
          // corner squares and dashes as rectangles (H92, H93).
          const dashed = dashedBorder(cs);
          record.background.push({ ...base, kind: 0, fill: cs.backgroundColor, radius: 0, borderWidth: 0,
            border: dashed.color });
          const dotted = dashed.style === 'dotted', t = dashed.width;
          // Sides of other colors than their neighbors, each clipped to its quad between the
          // outer and inner corners, as WebKit clips a dashed side it miters; a rect the clip
          // cuts is sent as the polygon left of it (H226).
          const quads = [
            [[x, y], [x + w, y], [x + w - t, y + t], [x + t, y + t]],
            [[x + w, y], [x + w, y + h], [x + w - t, y + h - t], [x + w - t, y + t]],
            [[x + w, y + h], [x, y + h], [x + t, y + h - t], [x + w - t, y + h - t]],
            [[x, y + h], [x, y], [x + t, y + t], [x + t, y + h - t]],
          ];
          for (const [sx, sy, sw, sh, i] of dashedSides(x, y, w, h, t, dotted, dashed.visible)) {
            const fill = dashed.colors ? dashed.colors[i] : dashed.color;
            const clipped = dashed.colors ? clipToConvex([[sx, sy], [sx + sw, sy], [sx + sw, sy + sh], [sx, sy + sh]], quads[i]) : null;
            if (clipped && !(clipped.length === 4 && clipped.every(([px0, py0]) => (px0 === sx || px0 === sx + sw)
              && (py0 === sy || py0 === sy + sh)))) {
              if (clipped.length >= 3) record.background.push({ ...base, kind: 8, x: sx, y: sy, w: sw, h: sh, fill,
                points: clipped.flat() });
              continue;
            }
            record.background.push({ ...base, kind: 0, x: sx, y: sy, w: sw, h: sh, fill,
              radius: 0, borderWidth: 0, border: fill });
          }
        } else if (roundedDashedRadius(cs) && m.every((v, i) => v === identity[i])
          && (/^rgb\(/.test(cs.backgroundColor) || cs.backgroundColor === 'rgba(0, 0, 0, 0)')
          && Math.min(...snapBox(x, y, w, h).slice(2)) > 2 * roundedDashedRadius(cs)) {
          // A rounded dashed or dotted border, untransformed, as WebKit strokes it, over the
          // snapped box (H208), with an opaque background, which WebKit paints with the border in
          // a layer clipped to the rounded box (H209), or none.
          const radius = roundedDashedRadius(cs);
          const background = /^rgb\(/.test(cs.backgroundColor) ? cs.backgroundColor : null;
          const [sx, sy, sw, sh] = snapBox(x, y, w, h);
          record.background.push({ ...base, kind: 9, x: sx, y: sy, w: sw, h: sh, fill: cs.borderTopColor, radius,
            borderWidth: px(cs.borderTopWidth), dotted: cs.borderTopStyle === 'dotted', background });
        } else if (roundedSides(cs, w, h) && m.every((v, i) => v === identity[i])
          && (/^rgb\(/.test(cs.backgroundColor) || cs.backgroundColor === 'rgba(0, 0, 0, 0)')) {
          // A rounded solid border of one opaque color whose sides differ in width, untransformed,
          // over the snapped box, as WebKit paints it side by side, with an opaque background,
          // which WebKit paints with the border in a layer clipped to the rounded box, or none
          // (H217).
          const [sx, sy, sw, sh] = snapBox(x, y, w, h);
          const corners = ['TopLeft', 'TopRight', 'BottomRight', 'BottomLeft'].map(c => px(cs[`border${c}Radius`]));
          const { color, widths } = roundedSides(cs, w, h);
          const background = /^rgb\(/.test(cs.backgroundColor) ? cs.backgroundColor : null;
          record.background.push({ ...base, kind: 10, x: sx, y: sy, w: sw, h: sh, fill: color, radii: corners,
            widths, background });
        } else if (sides) {
          // Square-cornered borders of one opaque color but different widths: the background,
          // then each side as its own rectangle, as WebKit paints them (H63, H77).
          record.background.push({ ...base, kind: 0, fill: cs.backgroundColor, radius: 0, borderWidth: 0,
            border: cs.borderTopColor });
          const [top, right, bottom, left] = sides;
          for (const [sx, sy, sw, sh] of [[x, y, w, top], [x, y + h - bottom, w, bottom], [x, y, left, h],
            [x + w - right, y, right, h]]) {
            if (sw > 0 && sh > 0) record.background.push({ ...base, kind: 0, x: sx, y: sy, w: sw, h: sh, fill: cs.borderTopColor,
              radius: 0, borderWidth: 0, border: cs.borderTopColor });
          }
        } else if (doubleBorder(cs)) {
          // A double border as two borders a third of its width each, the outer one on the
          // background and the inner one inset by two thirds, its radius shrunk with it (H87).
          // WebKit paints a square one as four sides meeting on their corners' diagonals (H120).
          const third = px(cs.borderTopWidth) / 3, radius = px(cs.borderTopLeftRadius);
          const mitered = radius === 0 && /^rgb\(/.test(cs.borderTopColor) ? { mitered: true } : {};
          record.background.push({ ...base, kind: 0, fill: cs.backgroundColor, radius, borderWidth: third,
            border: cs.borderTopColor, ...mitered });
          record.background.push({ ...base, kind: 0, x: x + 2 * third, y: y + 2 * third, w: w - 4 * third,
            h: h - 4 * third, fill: 'rgba(0, 0, 0, 0)', radius: radius > 0 ? Math.max(0, radius - 2 * third) : 0,
            borderWidth: third, border: cs.borderTopColor, ...mitered });
        } else if (clippedBackground(cs)) {
          // A background clipped to the padding or content box: the background at that box, its
          // radius shrunk by the inset, then the border on a transparent box (H90), painted in a
          // layer as over the background WebKit paints it with (H121).
          const [il, it, ir, ib] = clippedBackground(cs), radius = px(cs.borderTopLeftRadius);
          record.background.push({ ...base, kind: 0, x: x + il, y: y + it, w: w - il - ir, h: h - it - ib,
            fill: cs.backgroundColor, radius: Math.max(0, radius - il), borderWidth: 0, border: cs.backgroundColor });
          record.background.push({ ...base, kind: 0, fill: 'rgba(0, 0, 0, 0)', radius,
            borderWidth: cs.borderTopStyle === 'none' ? 0 : px(cs.borderTopWidth), border: cs.borderTopColor,
            ...(/^rgba\(0, 0, 0, 0\)$/.test(cs.backgroundColor) ? {} : { layered: true }) });
        } else {
          // A borderless box's corners of different radii travel each, with the largest as the
          // box's radius (H112). A bordered one keeps its top left radius.
          const corners = ['TopLeft', 'TopRight', 'BottomRight', 'BottomLeft'].map(c => px(cs[`border${c}Radius`]));
          const borderless = cs.borderTopStyle === 'none' || !(px(cs.borderTopWidth) > 0);
          const differ = borderless && corners.some(v => v !== corners[0]);
          // Corners alike and elliptical, on an untransformed box without a border, send their
          // vertical radius beside the horizontal one, up to radii the renderer's masks hold
          // (H206).
          const ellipse = /^([\d.]+)px ([\d.]+)px$/.exec(cs.borderTopLeftRadius);
          const elliptical = borderless && ellipse && m.every((v, i) => v === identity[i])
            && ['TopRight', 'BottomRight', 'BottomLeft'].every(c => cs[`border${c}Radius`] === cs.borderTopLeftRadius)
            && Math.min(parseFloat(ellipse[1]), parseFloat(ellipse[2])) > 0
            && Math.max(parseFloat(ellipse[1]), parseFloat(ellipse[2])) <= 60;
          // A lone box under a gradient mask is sent as the gradient of its color (H183).
          // As WebKit paints it, the box in a layer and the mask composited into it destination in
          // (H199), where the box is drawn alone in its own layer.
          const ownMask = record.opacity === 1 && !record.clips.length
            && maskedGradient(el, cs, ...snapBox(x, y, w, h), true);
          const masked = !ownMask && maskedGradient(el, cs, x, y, w, h);
          // A plain opaque box under a polygon clip path, with no content of its own, as the
          // polygon filled with its color (H207).
          const polygon = borderless && corners.every(v => v === 0) && m.every((v, i) => v === identity[i])
            && record.opacity === 1 && !record.clips.length && cs.backgroundImage === 'none'
            && /^rgb\(/.test(cs.backgroundColor) && !el.firstChild && polygonPath(cs, x, y, w, h);
          if (polygon) record.background.push({ ...base, kind: 8, fill: cs.backgroundColor, points: polygon });
          else if (ownMask) {
            record.background.push({ ...base, kind: 3, m: identity, x: 0, y: 0, w: 0, h: 0, count: 2, opacity: 1 },
              { ...base, kind: 0, fill: cs.backgroundColor, radius: 0, borderWidth: 0, border: cs.backgroundColor },
              { ...base, kind: 4, ...ownMask, composite: 2 });
          } else if (masked) record.background.push({ ...base, kind: 4, ...masked });
          // A lone box under a color filter takes the filtered color (H178, H179).
          else record.background.push({ ...base, kind: 0, fill: colorFilterFill(el, cs) ?? cs.backgroundColor,
            ...(boxBlend(el, cs) ? { blend: boxBlend(el, cs) } : {}),
            radius: differ ? Math.max(...corners) : corners[0], ...(differ ? { radii: corners } : {}),
            ...(elliptical ? { radius: parseFloat(ellipse[1]), radiusY: parseFloat(ellipse[2]) } : {}),
            borderWidth: cs.borderTopStyle === 'none' ? 0 : px(cs.borderTopWidth), border: cs.borderTopColor });
        }
        // A linear gradient whose colors change only at hard stops, along an axis: its constant
        // segments as rectangles over the padding box (H95).
        // Several background layers are each sent as their own gradient, the last listed first,
        // as WebKit paints them; none is sent if one can't be (H215).
        const layers = backgroundLayers(cs);
        const hard = layers ? [] : hardGradient(cs, x, y, w, h);
        for (const [sx, sy, sw, sh, color] of hard) {
          record.background.push({ ...base, kind: 0, x: sx, y: sy, w: sw, h: sh, fill: color, radius: 0, borderWidth: 0,
            border: color });
        }
        // Any other linear gradient over the padding box, which LDTX draws with Core Graphics
        // as WebKit does (H113). Under a border WebKit paints the border box with the padding
        // box as a tile, through a pattern of a tile one pixel deep along an axis (H123). An
        // untransformed one is laid out over its box snapped to device pixels, as WebKit lays
        // out a background (H197).
        const untransformed = m.every((v, i) => v === identity[i]);
        const smooth = hard.length || layers ? null
          : smoothGradient(cs, ...(untransformed ? snapBox(x, y, w, h) : [x, y, w, h]));
        const layered = layers?.map(style => smoothGradient(style, ...(untransformed ? snapBox(x, y, w, h) : [x, y, w, h])));
        if (layered?.every(g => g && !g.radial && !g.conic)
          && ['Top', 'Right', 'Bottom', 'Left'].every(s => cs[`border${s}Style`] === 'none' || !(px(cs[`border${s}Width`]) > 0))) {
          for (const gradient of layered) record.background.push({ ...base, kind: 4, ...gradient });
        }
        const bordered = ['Top', 'Right', 'Bottom', 'Left']
          .some(s => cs[`border${s}Style`] !== 'none' && px(cs[`border${s}Width`]) > 0);
        // A rounded one sends its corners, which the renderer clips it to as WebKit clips a
        // background to its rounded box before filling it (H135).
        const ownCorners = smooth && circularCorners(cs, w, h);
        // A gradient sized in pixels and repeated from the padding box's corner over a square box
        // without a border that its tiles cover exactly, as a gradient item a tile, each laid out
        // over its tile as WebKit lays out the pattern's one (H204).
        const tiledGradient = !hard.length && !smooth && untransformed
          && /gradient\(/.test(cs.backgroundImage) && !/^url/.test(cs.backgroundImage)
          && backgroundTiles(styleWith(cs, { backgroundImage: 'url("gradient")' }), x, y, w, h);
        // One sized in pixels and not repeated, placed at pixels or percentages inside the box, as
        // one gradient item over its tile (H205).
        const placed = !hard.length && !smooth && !tiledGradient && untransformed
          && /gradient\(/.test(cs.backgroundImage) && !/^url/.test(cs.backgroundImage)
          && placedTile(cs, x, y, w, h);
        const tiles = tiledGradient ? tiledGradient.tiles : placed ? [placed] : [];
        for (const [tx, ty, tw, th] of tiles) {
          const tile = smoothGradient(styleWith(cs, { backgroundSize: 'auto', backgroundRepeat: 'repeat',
            backgroundPosition: '0% 0%' }), tx, ty, tw, th);
          if (tile) record.background.push({ ...base, kind: 4, ...tile });
        }
        if (smooth) {
          record.background.push({ ...base, kind: 4, ...smooth, ...(bordered && !smooth.radial && !smooth.conic ? { tiled: true } : {}),
            ...(ownCorners.some(v => v > 0) ? { radii: ownCorners } : {}) });
        }
        for (const region of imageBorder ?? []) record.background.push({ ...base, kind: 4, ...region });
        // A gradient clipped to the text of an element holding only a text node, without a
        // border, rounded corners, opacity or clips, sent with that text (H196).
        if ((cs.backgroundClip === 'text' || cs.webkitBackgroundClip === 'text') && !bordered
          && el.childNodes.length === 1 && el.firstChild.nodeType === Node.TEXT_NODE && record.opacity === 1
          && !record.clips.length && circularCorners(cs, w, h)?.every(v => v === 0)) {
          const gradient = smoothGradient(styleWith(cs, { backgroundClip: 'border-box' }), ...snapBox(x, y, w, h));
          if (gradient && !gradient.radial && !gradient.conic) record.textClip = { ...base, kind: 4, ...gradient, composite: true };
        }
        // A background image repeated over the box as image items, one a tile (H181).
        const tiled = backgroundTiles(cs, x, y, w, h);
        if (tiled && untransformed) {
          // One image item over the tiles, marked tiled with its first tile, which the renderer
          // fills through Core Graphics's tiling as WebKit fills a background pattern (H200).
          const [tx, ty, tw, th] = tiled.tiles[0];
          record.background.push({ ...base, kind: 1, x, y, w, h, source: tiled.url, radius: 0, tiled: true,
            tile: [tx, ty, tw, th] });
        } else if (tiled) {
          for (const [tx, ty, tw, th] of tiled.tiles) {
            record.background.push({ ...base, kind: 1, x: tx, y: ty, w: tw, h: th, source: tiled.url, radius: 0 });
          }
        }
        // Inset shadows without blur in a square padding box: the parts of it outside the box
        // moved by the offset and shrunk by the spread, the last listed painted first (H89).
        const insets = insetShadows(cs);
        if (insets.length) {
          const left = px(cs.borderLeftWidth), top = px(cs.borderTopWidth);
          const padding = [x + left, y + top, w - left - px(cs.borderRightWidth), h - top - px(cs.borderBottomWidth)];
          for (const [color, dx, dy, spread, blur] of insets.reverse()) {
            if (blur > 0) {
              // A blurred one, which LDTX blurs as WebKit blurs it, inside the padding box (H152).
              const [px0, py0, pw, ph] = padding;
              const radii = insetRadii(cs);
              record.background.push({ ...base, kind: 5, x: px0, y: py0, w: pw, h: ph, fill: color,
                border: cs.backgroundColor, shadow: [blur, dx, dy, spread], inner: true,
                ...(radii?.some(r => r > 0) ? { radii } : {}) });
              continue;
            }
            const hole = [padding[0] + dx + spread, padding[1] + dy + spread, padding[2] - 2 * spread,
              padding[3] - 2 * spread];
            const parts = hole[2] > 0 && hole[3] > 0 ? rectMinus(padding, hole) : [padding];
            for (const [sx, sy, sw, sh] of parts) {
              record.background.push({ ...base, kind: 0, x: sx, y: sy, w: sw, h: sh, fill: color, radius: 0,
                borderWidth: 0, border: color });
            }
          }
        }
      }
      if (!isRoot && w > 0 && h > 0 && px(cs.outlineWidth) > 0) {
        // An outline drawn as a border outside the border box by the outline offset (H78), painted
        // after its layer's contents (H80, H81): solid as a transparent box, double as two
        // (H87), dashed and dotted as rectangles around a square one (H92, H93, H94).
        const width = px(cs.outlineWidth), out = px(cs.outlineOffset) + width;
        const radius = px(cs.borderTopLeftRadius);
        const [ox, oy, ow, oh] = [x - out, y - out, w + 2 * out, h + 2 * out];
        const outer = radius > 0 ? radius + out : 0, color = cs.outlineColor;
        const ring = (inset, borderWidth) => ({ ...base, kind: 0, x: ox + inset, y: oy + inset, w: ow - 2 * inset,
          h: oh - 2 * inset, fill: 'rgba(0, 0, 0, 0)', radius: outer > 0 ? Math.max(0, outer - inset) : 0, borderWidth,
          border: color });
        const style = cs.outlineStyle;
        if (style === 'solid') record.outline.push(ring(0, width));
        else if (style === 'double' && width >= 3) {
          // Square ones painted as four mitered sides (H120).
          const mitered = outer === 0 && /^rgb\(/.test(color);
          record.outline.push(...[ring(0, width / 3), ring(2 * width / 3, width / 3)].map(r => mitered ? { ...r, mitered } : r));
        }
        else if ((style === 'dashed' || style === 'dotted') && outer === 0 && /^rgb\(/.test(color)) {
          for (const [sx, sy, sw, sh] of dashedSides(ox, oy, ow, oh, width, style === 'dotted')) {
            record.outline.push({ ...base, kind: 0, x: sx, y: sy, w: sw, h: sh, fill: color, radius: 0, borderWidth: 0,
              border: color });
          }
        } else if ((style === 'dashed' || style === 'dotted') && outer > width && /^rgb\(/.test(color)
          && m.every((v, i) => v === identity[i])
          && ['TopRight', 'BottomRight', 'BottomLeft'].every(c => cs[`border${c}Radius`] === cs.borderTopLeftRadius)
          && /^[\d.]+px$/.test(cs.borderTopLeftRadius) && Math.min(...snapBox(ox, oy, ow, oh).slice(2)) > 2 * outer) {
          // A rounded one, its corners alike, as a dashed border item around the outline box,
          // its radius grown by the offset and the width, as WebKit strokes it with the border's
          // procedure (H221).
          const [sx, sy, sw, sh] = snapBox(ox, oy, ow, oh);
          record.outline.push({ ...base, kind: 9, x: sx, y: sy, w: sw, h: sh, fill: color, radius: outer,
            borderWidth: width, dotted: style === 'dotted', background: null });
        }
      }
      if (el.localName === 'img' && el.complete) {
        record.foreground.push({ ...base, kind: 1, x: x + insetLeft, y: y + insetTop, w: contentWidth, h: contentHeight,
          source: el.currentSrc, radius: Math.max(0, px(cs.borderTopLeftRadius) - px(cs.borderTopWidth)) });
      }
      const font = { family: cs.fontFamily, size: px(cs.fontSize), weight: parseInt(cs.fontWeight) || 400,
        italic: cs.fontStyle !== 'normal', letterSpacing: cs.letterSpacing === 'normal' ? 0 : px(cs.letterSpacing),
        wordSpacing: px(cs.wordSpacing),
        // Small capitals from the font's own feature, as WebKit draws them where the font has it
        // (H189).
        ...(cs.fontVariantCaps === 'small-caps' ? { smallCaps: true } : {}) };
      const aligned = axisAligned(g);
      // Read only for elements with text: most elements have none.
      let typesettable, style, mapping, shadows, decorations, ascent, descent;
      for (let n = el.firstChild; n; n = n.nextSibling) {
        if (n.nodeType !== 3 || !n.data.trim()) continue;
        if (style === undefined) {
          typesettable = typesetStyle(cs);
          mapping = caseMapping(cs, el);
          style = textStyleKey(cs) + (mapping ? '|' + mapping.key : '');
          shadows = textShadows(cs, m).reverse();
          decorations = cs.textDecorationLine === 'none' && cs.display !== 'inline' ? [] : null;
          if (decorations === null) {
            ascentContext ??= new OffscreenCanvas(1, 1).getContext('2d');
            // The canvas rounds font metrics to whole pixels, so the ascent is read at 1000 times
            // the size, where that rounding is below a LayoutUnit at the real one.
            ascentContext.font = `${cs.fontStyle} ${cs.fontWeight} ${px(cs.fontSize) * 1000}px ${cs.fontFamily}`;
            const metrics = ascentContext.measureText('H');
            ascent = metrics.fontBoundingBoxAscent / 1000;
            descent = metrics.fontBoundingBoxDescent / 1000;
            // Times, Helvetica and Courier have their ascent raised by a rounded part, which the
            // large size leaves unrounded; decorations are placed from the rounded one (H156).
            const placed = fontAscent(cs)?.ascent ?? ascent;
            const skip = cs.textDecorationSkipInk !== 'none';
            decorations = decorationLines(el, placed).map(d => ({ ...d, skip: skip && d.line !== 'line-through' }));
          }
        }
        const typeset = typesetText(n.data, typesettable);
        // What capitalize continues depends on text outside the node, so it is part of the key.
        const context = mapping?.kind === 'capitalize' ? capitalizeContext(n) : null;
        const nodeMapping = context === null ? mapping : { ...mapping, context };
        // Keyed by the element before the text that has a record, for paintOrder.
        let after = n.previousElementSibling;
        while (after && !before.get(after)) after = after.previousElementSibling;
        record.text ??= new Map();
        if (!record.text.has(after)) record.text.set(after, []);
        const list = record.text.get(after);
        let lines = textLines(n, g, aligned, typeset, context === null ? style : style + context, nodeMapping);
        // The block that truncates the text: the element, or the one its inline ancestors lie in.
        let block = el, bs = cs;
        while (bs.display === 'inline' && block.parentElement) bs = getComputedStyle(block = block.parentElement);
        let ellipses = null;
        const clamp = bs.display === '-webkit-box' && bs.webkitBoxOrient === 'vertical'
          ? parseInt(bs.webkitLineClamp) || 0 : 0;
        if ((clamp > 0 || (bs.textOverflow === 'ellipsis' && bs.overflowX !== 'visible')) && bs.direction !== 'rtl'
          && cs.direction !== 'rtl' && (block === el || aligned)) {
          const right = block === el ? x + w : (q => q.x + q.w)(invertRect(g, block.getBoundingClientRect()));
          let forced;
          if (clamp > 0) {
            // The line a clamp keeps last, from the block's line rects; the ellipsis follows the
            // text that ends it, so only that ends where the row does is cut (H107).
            const row = clampedRow(block, g, clamp);
            forced = line => row && Math.abs(line.y - row.y) < line.h / 2
              && line.x + line.w >= row.right - 0.5;
          }
          lines = ellipsized(lines, cs, bs, right - px(bs.borderRightWidth) - truncate64(px(bs.paddingRight)),
            block !== el && n === el.firstChild ? x : undefined, forced);
          if (!truncated.has(block)) truncated.set(block, []);
          ellipses = truncated.get(block);
        }
        // An underline over glyphs that may reach it is sent marked to skip their ink, which the
        // renderer cuts from the glyphs' outlines, when it is without a transform (H156, H159,
        // H160).
        const untransformed = m[0] === 1 && m[1] === 0 && m[2] === 0 && m[3] === 1 && !m[4] && !m[5];
        const inked = d => d.skip && d.line === 'underline' && /^(solid|double|dotted|dashed)$/.test(d.style) && untransformed
          && descending.test(n.data);
        // WebKit strokes a wavy underline whole, without skipping ink, under the glyphs (H157).
        const drawn = decorations.filter(d => !d.skip || inked(d) || (d.line === 'underline' && d.style === 'wavy')
          || !(d.line === 'underline' ? descending : ascending).test(n.data));
        const boxes = (line, d) => {
          // WebKit rounds an underline's or overline's origin to a device pixel in the element's
          // coordinates, and the graphics context then rounds every line's origin in device
          // pixels, x to the nearest and y down the page, which alone places a line-through (H100,
          // H103).
          const r = devicePixelRatio;
          // WebKit lays a text box out in floats, half its leading above it, where a client rect
          // rounds its edges to LayoutUnits; a line-through, placed from the unrounded top, takes
          // it from the box's center less half the font's height (H116).
          const boxTop = d.line === 'line-through' ? line.y + line.h / 2 - (ascent + descent) / 2 : line.y;
          let ox = line.x, oy = boxTop + d.top;
          if (d.line !== 'line-through') [ox, oy] = [Math.round(ox * r) / r, Math.round(oy * r) / r];
          const [dx, dy] = apply(m, ox, oy);
          const X = Math.round(dx * r) / r, Y = (m[3] < 0 ? Math.floor : Math.ceil)(dy * r) / r;
          const n = m, det = n[0] * n[3] - n[1] * n[2];
          const left = (n[3] * (X - n[4]) - n[2] * (Y - n[5])) / det;
          const top = (-n[1] * (X - n[4]) + n[0] * (Y - n[5])) / det;
          const height = Math.ceil(d.thickness * r) / r;
          const end = left + line.w;
          // The renderer snaps a box's own coordinates before its map, as WebKit snaps backgrounds,
          // so under a translation alone the line is sent where it lands, untransformed, and keeps
          // its own coordinates for a partial frame that moves it with its element (H103).
          const moved = m[0] === 1 && m[1] === 0 && m[2] === 0 && m[3] === 1 && (m[4] || m[5]);
          // The renderer also snaps a box in its own coordinates before any other map, so under a
          // scale or a rotation the line's origin goes into the map's translation, on the device
          // pixel WebKit snaps it to (H117, H122).
          const scaled = !moved && (m[0] !== 1 || m[1] !== 0 || m[2] !== 0 || m[3] !== 1);
          const item = (y, x = left, w = line.w) => {
            const box = { ...base, kind: 0, x, y, w, h: height, fill: d.color, radius: 0, borderWidth: 0,
              border: d.color };
            if (moved) return { ...box, m: identity, x: x + m[4], y: y + m[5], local: { x, y } };
            if (scaled) {
              const at = [m[0], m[1], m[2], m[3], X + m[0] * (x - left) + m[2] * (y - top),
                Y + m[1] * (x - left) + m[3] * (y - top)];
              return { ...box, m: at, x: 0, y: 0, local: { x, y } };
            }
            return box;
          };
          // Both lines of a double underline skip the first line's crossings with the ink (H159).
          if (d.style === 'double') {
            const lines = [item(top), item(top + 2 * height)];
            return inked(d) ? lines.map(it => ({ ...it, skipsInk: true })) : lines;
          }
          if (d.style === 'wavy') {
            // A wavy underline as WebKit strokes it: Bézier waves of a step of a 4.5th of the font
            // size, their control points 1.5 / 16 of it above and below the line (H155).
            if (moved || scaled) return [];
            return [{ ...base, kind: 7, x: left, y: top + WAVE_OFFSET, w: line.w, h: height, fill: d.color,
              wave: [d.size / 4.5, d.size * 1.5 / 16] }];
          }
          if (d.style === 'solid') return [inked(d) ? { ...item(top), skipsInk: true } : item(top)];
          const dash = d.style === 'dotted' ? height : 2 * height, parts = [];
          for (let x = left; x < end; x += 2 * dash) parts.push(item(top, x, Math.min(dash, end - x)));
          // Every dash of a dotted or dashed one is marked, for the renderer to lay them out again
          // between the gaps as WebKit does, the last of several reaching the line's end (H160).
          if (!inked(d)) return parts;
          if (parts.length > 1) parts[parts.length - 1].w = end - parts[parts.length - 1].x;
          return parts.map(it => ({ ...it, skipsInk: true }));
        };
        // A background clipped to the text, as WebKit paints it: the text in black into a layer,
        // then the gradient composited into it source-in, the layer over what lies under it
        // (H196).
        const clipped = record.textClip && lines.filter(l => l.glyphs.length);
        if (clipped?.length) {
          list.push({ ...base, kind: 3, m: identity, x: 0, y: 0, w: 0, h: 0, count: clipped.length + 1, opacity: 1 });
          for (const line of clipped) list.push({ ...base, kind: 2, ...line, font, fill: 'rgb(0, 0, 0)', typeset });
          list.push(record.textClip);
        }
        for (const line of lines) {
          // Each line's shadows, the last listed first, as copies under it (H86), blurred ones
          // with their blur (H139).
          const start = list.length;
          for (const [color, dx, dy, blur] of shadows) {
            list.push({ ...base, kind: 2, ...shiftLines([line], dx, dy)[0], font, fill: color, typeset,
              ...(blur > 0 ? { blur } : {}) });
          }
          // Underlines and overlines under the text and line-throughs over it, from the box top
          // with the thickness rounded up to a device pixel, as WebKit paints them (H98, H100).
          for (const d of drawn) if (d.line !== 'line-through') list.push(...boxes(line, d));
          // A text stroke, sent as a copy of the line stroked with its width over it, the line
          // itself filled without font smoothing, as WebKit fills stroked text (H153), and with
          // the stroke's width, which WebKit fills and strokes in one call (H166).
          const stroke = px(cs.webkitTextStrokeWidth);
          const stroked = line.glyphs.length && stroke > 0 && stroke <= 1000
            && /^rgba?\(/.test(cs.webkitTextStrokeColor);
          // One upright cluster of vertical text, which the renderer draws from the line's center
          // as WebKit draws it (H187).
          // Its line's over side, the right in vertical-rl, is floored to a device pixel (H188).
          const over = Math.floor((line.x + line.w) * devicePixelRatio) / devicePixelRatio - line.w - line.x;
          const upright = !uprightCluster(cs, line) ? {}
            : { upright: true, ...shiftLines([line], over, 0)[0] };
          if (line.glyphs.length) {
            list.push({ ...base, kind: 2, ...line, font, fill: cs.color, typeset, ...upright,
              ...(stroked ? { unsmoothed: true, stroke } : {}) });
          }
          if (stroked) list.push({ ...base, kind: 2, ...line, font, fill: cs.webkitTextStrokeColor, typeset, stroke, ...upright });
          for (const mark of emphasisMarks(cs, line, font, typeset)) list.push({ ...base, ...mark });
          for (const d of drawn) if (d.line === 'line-through') list.push(...boxes(line, d));
          if (line.ellipsis) {
            const { x: ex, w: ew } = line.ellipsis;
            list.push({ ...base, kind: 2, x: ex, y: line.y, w: ew, h: line.h, glyphs: [{ c: '\u2026', x: ex }],
              font: { ...font, family: bs.fontFamily, size: px(bs.fontSize), weight: parseInt(bs.fontWeight) || 400,
                italic: bs.fontStyle !== 'normal', letterSpacing: 0, wordSpacing: 0 }, fill: bs.color, typeset });
          }
          ellipses?.push({ list, items: list.slice(start), x: line.x, cut: !!line.ellipsis });
        }
      }
      // Inline `::after` text after the element's last text, which starts where that text
      // ends (H148).
      const lines = record.text?.get(null);
      const last = lines?.[lines.length - 1];
      if (last?.kind === 2 && !last.blur && !last.stroke && el.lastChild?.nodeType === 3) {
        const after = afterText(el, cs, last, g, x, w, w - insetLeft - contentWidth);
        if (after) lines.push({ ...base, ...after, font, typeset: true });
      }
      // Inline `::before` text in the element's font, before its first text, which ends where
      // that text starts (H142).
      const generated = record.text?.get(null)?.[0];
      if (generated?.kind === 2 && el.firstChild?.nodeType === 3) {
        const before = beforeText(el, cs, generated, g, x, insetLeft);
        if (before) record.text.get(null).unshift({ ...base, ...before, font, typeset: true });
        // An empty inline-block `::before` box with a background, before the text (H143).
        const box = before ? null : beforeBox(el, cs, generated, g, x, insetLeft);
        if (box) record.text.get(null).unshift({ ...base, ...box });
        // A list item's disc marker outside it, as a round box before the item's text (H144).
        // WebKit fills the circle where it falls and at its size rather than on whole pixels,
        // as it fills a box under a transform, so it is sent as a unit circle under a map that
        // scales it to the disc and moves it into place.
        const marker = listMarker(el, cs, generated, g, x, insetLeft);
        const decimal = marker ? null : decimalMarker(el, cs, generated, g, x, insetLeft);
        if (decimal) record.text.get(null).unshift({ ...base, ...decimal, font, typeset: true, tabular: true });
        if (marker) {
          const [a, b, c, d, e, f] = m, s = marker.w;
          record.text.get(null).unshift({ ...base, ...marker, x: 0, y: 0, w: 1, h: 1, radius: marker.radius > 0 ? 0.5 : 0,
            m: [a * s, b * s, c * s, d * s, a * marker.x + c * marker.y + e, b * marker.x + d * marker.y + f] });
        }
      }
    }
  } finally {
    for (const a of overrides) a.cancel();
  }
  const transparent = c => c === 'rgba(0, 0, 0, 0)' || c === 'transparent';
  const rootColor = root ? getComputedStyle(root).backgroundColor : 'transparent';
  const canvasColor = transparent(rootColor) && document.body ? getComputedStyle(document.body).backgroundColor : rootColor;
  // A block's line ends at its first cut: text after it, in other nodes, is not drawn (H104).
  for (const lines of truncated.values()) {
    const cut = Math.min(...lines.filter(l => l.cut).map(l => l.x));
    for (const l of lines) {
      if (l.x <= cut) continue;
      for (const item of l.items) l.list.splice(l.list.indexOf(item), 1);
    }
  }
  for (const r of records) if (r.clips.length || (r.text && r.childClips.length)) clipRecord(r);
  // Flex and grid items paint in the order their `order` sets, document order among equals (H84).
  for (const r of records) if (r.children.some(c => c.order)) r.children.sort((a, b) => a.order - b.order);
  paintOrder(records[0], items);
  return { items, frames, canvasColor, records, depth };
};

// Partial frames (docs/web-widget-display-list.md, H7b): when nothing changed since the last
// capture but animations of transform and opacity, layout is unchanged, so the last list is
// updated by recomposing maps and opacity from the animated elements' own transforms. Changes
// are seen through a MutationObserver, scroll, resize and load events, and the page's
// animations. CSSOM writes are not seen, so every `fullCaptureInterval`-th capture is full.
const fullCaptureInterval = 60;
const layoutFreeProperties = new Set(['transform', 'translate', 'rotate', 'scale', 'opacity']);
const timingKeys = new Set(['offset', 'computedOffset', 'easing', 'composite']);
const layoutFreeCache = new WeakMap();
const isLayoutFree = a => {
  let free = layoutFreeCache.get(a);
  if (free !== undefined) return free;
  free = false;
  const effect = a.effect;
  if (effect && effect.target && !effect.pseudoElement) {
    if (typeof CSSTransition !== 'undefined' && a instanceof CSSTransition) {
      free = layoutFreeProperties.has(a.transitionProperty);
    } else if (typeof effect.getKeyframes === 'function') {
      free = true;
      for (const k of effect.getKeyframes()) {
        for (const p in k) if (!timingKeys.has(p) && !layoutFreeProperties.has(p)) free = false;
      }
    }
  }
  layoutFreeCache.set(a, free);
  return free;
};
let changed = true;
const changeObserver = new MutationObserver(() => { changed = true; });
changeObserver.observe(document, { subtree: true, childList: true, attributes: true, characterData: true });
const markChanged = () => { changed = true; };
for (const type of ['scroll', 'resize']) window.addEventListener(type, markChanged, true);
for (const type of ['load', 'error']) document.addEventListener(type, markChanged, true);
document.fonts.addEventListener('loadingdone', markChanged);
// The last list, the animations in effect when it was made with their targets, and the
// captures since the last full one.
let last = null, lastAnimations = new Map(), sinceFull = 0;

// The records of elements whose animations changed since the last list, or null if this frame
// needs a full capture.
const animatedRecords = () => {
  if (changeObserver.takeRecords().length) changed = true;
  if (changed || !last || last.depth || sinceFull + 1 >= fullCaptureInterval) return null;
  const byElement = last.byElement ??= new Map(last.records.map(r => [r.el, r]));
  const animations = new Map(), targets = new Set();
  for (const a of document.getAnimations()) {
    if (a.playState === 'idle') continue;
    const target = a.effect && a.effect.target;
    animations.set(a, target);
    if (!isLayoutFree(a)) {
      // A layout animation that is new or still running changes layout; a paused or filled one
      // that was there before does not.
      if (a.playState === 'running' || !lastAnimations.has(a)) return null;
      continue;
    }
    const r = byElement.get(target);
    if (r) targets.add(r);
  }
  for (const [a, target] of lastAnimations) {
    if (animations.has(a)) continue;
    // An animation that ended or was cancelled leaves its element at its base style.
    if (!isLayoutFree(a)) return null;
    const r = byElement.get(target);
    if (r) targets.add(r);
  }
  lastAnimations = animations;
  return targets;
};

// Updates `last` for animated records and returns the indices of the items and frames that
// changed, or null if an animated element now has a transform with depth.
const partialFrame = targets => {
  const styles = [];
  for (const r of targets) {
    const cs = getComputedStyle(r.el);
    if (hasDepth(cs)) return null;
    styles.push([r, cs]);
  }
  const dirty = new Set();
  for (const [r, cs] of styles) {
    r.local = hasTransform(cs) ? placed(ownAffine(r.el, cs, r.w, r.h), r.x, r.y) : null;
    r.ownOpacity = ownOpacity(cs);
    dirty.add(r);
  }
  const { items, frames, records } = last;
  const changedItems = [], changedFrames = [];
  for (const r of records) {
    const p = r.parent;
    if (!dirty.has(r) && !(p && dirty.has(p))) continue;
    dirty.add(r);
    // A clip travels in canvas pixels and a delta can't move it, so a moved clipped item takes
    // a full capture (H108). So does an element that turned translucent outside a stacking
    // context, which changes paint order and groups.
    if (r.indices.some(i => items[i].clip) || (r.ownOpacity < 1 && !r.context)) return null;
    r.m = r.local ? multiply(p ? p.m : identity, r.local) : p ? p.m : identity;
    r.opacity = (p ? p.opacity : 1) * r.ownOpacity;
    // Items in a group take their opacity within it, and a group its own within the group
    // holding it (H109).
    const opacity = r.group ? relativeOpacity(r, r.group) : r.opacity;
    if (r.marker !== undefined) {
      items[r.marker].opacity = relativeOpacity(r, r.outer);
      changedItems.push(r.marker);
    }
    const update = i => {
      items[i].m = r.m;
      items[i].opacity = opacity;
      // A line sent where it lands moves with its element from its own coordinates (H103).
      if (items[i].local) Object.assign(items[i], items[i].local);
      changedItems.push(i);
    };
    r.indices.forEach(update);
    if (r.frame >= 0) {
      frames[r.frame] = { ...frames[r.frame], m: r.m, opacity: r.opacity };
      changedFrames.push(r.frame);
    }
  }
  return { changedItems, changedFrames };
};

// The current list, and what changed since the last one if only maps and opacity did. `whole`
// skips partial frames.
const captureList = whole => {
  const targets = whole ? null : animatedRecords();
  const delta = targets && partialFrame(targets);
  if (delta) {
    sinceFull++;
    return { list: last, delta };
  }
  changed = false;
  changeObserver.takeRecords();
  last = extract();
  lastAnimations = new Map();
  for (const a of document.getAnimations()) if (a.playState !== 'idle') lastAnimations.set(a, a.effect && a.effect.target);
  sinceFull = 0;
  return { list: last, delta: null };
};

const MAGIC = 0x3157574c, DELTA_MAGIC = 0x3144574c, VERSION = 15, NO_STRING = 0xffffffff;
// The bytes travel as a string of UTF-16 code units, the cheapest binary-safe value that
// callAsyncJavaScript returns. An odd length is padded with one zero byte.
const packBytes = (buffer, length) => {
  const units = new Uint16Array(buffer, 0, (length + 1) >> 1);
  let payload = '';
  for (let i = 0; i < units.length; i += 8192) payload += String.fromCharCode.apply(null, units.subarray(i, i + 8192));
  return payload;
};
const encode = list => {
  const strings = [], index = new Map();
  const string = s => {
    if (s == null) return NO_STRING;
    let i = index.get(s);
    if (i === undefined) { i = strings.length; strings.push(s); index.set(s, i); }
    return i;
  };
  let glyphCount = 0, capacity = 24 + list.frames.length * 45;
  for (const it of list.items) {
    capacity += 144;
    if (it.glyphs) { glyphCount += it.glyphs.length; capacity += it.glyphs.length * 5; }
  }
  const buffer = new ArrayBuffer(capacity + (capacity & 1)), view = new DataView(buffer);
  let o = 0;
  const f32 = v => { view.setFloat32(o, finite(v), true); o += 4; };
  const u32 = v => { view.setUint32(o, v, true); o += 4; };
  const u16 = v => { view.setUint16(o, v, true); o += 2; };
  const u8 = v => { view.setUint8(o, v); o += 1; };
  const box = e => { for (let k = 0; k < 6; k++) f32(e.m[k]); f32(e.x); f32(e.y); f32(e.w); f32(e.h); f32(e.opacity); };
  u32(MAGIC); u32(VERSION); u32(list.items.length); u32(glyphCount); u32(list.frames.length);
  u32(string(list.canvasColor));
  for (const e of list.frames) { box(e); u8(e.visible ? 1 : 0); }
  for (const it of list.items) {
    u8(it.kind);
    box(it);
    // An overflow clip in canvas pixels (H108).
    u8((it.clip ? (it.clipRadii ? 3 : 1) : 0) | (it.radii ? 4 : 0) | (it.mitered ? 8 : 0) | (it.layered ? 16 : 0)
      | (it.tiled || it.skipsInk ? 32 : 0) | (it.radial || it.blend || it.inner ? 64 : 0)
      | (it.conic || it.seamed ? 128 : 0));
    if (it.clip) for (const v of it.clip) f32(v);
    if (it.clip && it.clipRadii) for (const v of it.clipRadii) f32(v);
    // An item's own corners of different radii (H112).
    if (it.radii) for (const v of it.radii) f32(v);
    if (it.kind === 0) {
      u32(string(it.fill)); f32(it.radius); f32(it.radiusY ?? 0); f32(it.borderWidth); u32(string(it.border));
      // A mitered border's right, bottom and left colors (H140).
      if (it.mitered) for (const c of it.sides ?? [it.border, it.border, it.border]) u32(string(c));
      // A blending box's mode (H150, H177).
      if (it.blend) u8(it.blend);
    }
    else if (it.kind === 1) { u32(string(it.source)); f32(it.radius); if (it.tiled) for (const v of it.tile) f32(v); }
    else if (it.kind === 3) u32(it.count);
    else if (it.kind === 4) { u32(string(it.stops)); for (const v of it.line) f32(v); u8(it.composite === 2 ? 2 : it.composite ? 1 : 0); }
    else if (it.kind === 5) { u32(string(it.fill)); u32(string(it.border)); for (const v of it.shadow) f32(v); f32(it.radiusY ?? 0); }
    else if (it.kind === 6) { u32(string(it.fill)); f32(it.blur); }
    else if (it.kind === 7) { u32(string(it.fill)); f32(it.wave[0]); f32(it.wave[1]); }
    else if (it.kind === 8) { u32(string(it.fill)); u32(string(it.points.join(' '))); }
    else if (it.kind === 10) { u32(string(it.fill)); u32(string(it.background)); for (const v of it.widths) f32(v); }
    else if (it.kind === 9) { u32(string(it.fill)); u32(string(it.background)); f32(it.radius); f32(it.borderWidth); u8(it.dotted ? 1 : 0); }
    else {
      u32(string(it.font.family)); f32(it.font.size); u16(Math.min(0xffff, Math.max(0, it.font.weight)));
      u8((it.font.italic ? 1 : 0) | (it.typeset ? 2 : 0) | (it.blur ? 4 : 0) | (it.tabular ? 8 : 0)
        | (it.stroke ? 16 : 0) | (it.unsmoothed ? 32 : 0) | (it.upright ? 64 : 0)
        | (it.font.smallCaps ? 128 : 0));
      u8(it.marks === undefined ? 0 : 1);
      f32(it.font.letterSpacing || 0); f32(it.font.wordSpacing || 0);
      if (it.blur) f32(it.blur);
      if (it.stroke) f32(it.stroke);
      u32(string(it.fill));
      let text = '';
      for (const g of it.glyphs) text += g.c;
      // An emphasis mark's source ends with the cluster it marks (H195).
      u32(string(text + (it.marks ?? ''))); u32(it.glyphs.length);
      for (const g of it.glyphs) { f32(g.x); u8(g.c.length); }
    }
  }
  return [packBytes(buffer, o), o, strings];
};

// A delta against the last list (LDTXWebWidgetWire.h): new maps and opacity of changed items
// and frames.
const encodeDelta = (list, { changedItems, changedFrames }) => {
  const length = 24 + (changedItems.length + changedFrames.length) * 32;
  const buffer = new ArrayBuffer(length), view = new DataView(buffer);
  let o = 0;
  const f32 = v => { view.setFloat32(o, finite(v), true); o += 4; };
  const u32 = v => { view.setUint32(o, v, true); o += 4; };
  u32(DELTA_MAGIC); u32(VERSION); u32(list.items.length); u32(list.frames.length);
  u32(changedItems.length); u32(changedFrames.length);
  const entry = (i, e) => { u32(i); for (let k = 0; k < 6; k++) f32(e.m[k]); f32(e.opacity); };
  for (const i of changedItems) entry(i, list.items[i]);
  for (const i of changedFrames) entry(i, list.frames[i]);
  return [packBytes(buffer, o), o, []];
};

// Each capture is named by a generation unique to this world. The host passes the generation of
// the list it holds for this frame, and a delta is sent only against the list this world sent
// last, so a capture the host discarded is followed by a full one.
// crypto.randomUUID needs a secure context, which a widget page served over http is not.
const session = Array.from(crypto.getRandomValues(new Uint32Array(4)), v => v.toString(36)).join('');
let generation = 0, sentGeneration = '';

// One JS handle per iframe element in document order, null when it has no window.
const frameHandles = () => {
  const handles = [];
  forEachIframe(document.documentElement, f => {
    handles.push(f.contentWindow ? window.webkit.createJSHandle(f.contentWindow) : null);
  });
  return handles;
};

// Runs this frame's tick in the page world (clock.js) and resolves with its errors. It rejects at
// once if no clock accepted the tick.
const tickPage = t => new Promise((resolve, reject) => {
  const done = e => resolve(Array.isArray(e.detail) ? e.detail.map(String) : []);
  document.addEventListener('ldtx-ticked', done, { once: true });
  if (document.dispatchEvent(new CustomEvent('ldtx-tick', { detail: t, cancelable: true }))) {
    document.removeEventListener('ldtx-ticked', done);
    reject(new Error('This frame has no clock.'));
  }
});

// Ticks the frame to `t` without capturing it. Returns [errors, frameHandles].
Object.defineProperty(window, '__ldtxAdvance', {
  configurable: false, writable: false,
  value: async t => [await tickPage(t), frameHandles()],
});

// Returns [payload, byteLength, strings, frameHandles, generation, base]. The payload is a whole
// list when `base` is empty and a delta against generation `base` otherwise. frameHandles is
// empty without iframes. `whole` makes a full capture, for tests.
const capture = (held, whole) => {
  const { list, delta } = captureList(whole);
  const base = delta && held === sentGeneration ? sentGeneration : '';
  const result = base ? encodeDelta(list, delta) : encode(list);
  sentGeneration = `${session}:${++generation}`;
  result.push(list.frames.length ? frameHandles() : [], sentGeneration, base);
  return result;
};
Object.defineProperty(window, '__ldtxCapture', { configurable: false, writable: false, value: capture });

// Ticks the frame to `t` and captures it in one call. Returns what __ldtxCapture does, followed
// by the tick's errors.
Object.defineProperty(window, '__ldtxTickAndCapture', {
  configurable: false, writable: false,
  value: async (t, held, whole) => {
    const errors = await tickPage(t);
    return [...capture(held, whole), errors];
  },
});

if (window === window.top) {
  const ready = () => window.webkit.messageHandlers.ldtxWebWidgetReady.postMessage(true);
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', ready); else ready();
}
