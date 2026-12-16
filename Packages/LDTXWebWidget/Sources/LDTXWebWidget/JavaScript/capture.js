// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

// Display list capture for a web widget frame. It runs in an isolated content world of every
// frame, so the page cannot see or replace it, and encodes the frame's DOM into version 16 of the
// wire format (Packages/LDTXWebWidget/Sources/LDTXWebWidgetWire/docs/web-widget-wire-format.md). The world's globals are its own, so the script declares its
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
// it (Packages/LDTXWebWidget/Sources/LDTXWebWidget/docs/web-widget-display-list.md, H31): the last character of the text before it, passing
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

// Positions are read without taking transforms off. Every API that returns a position gives the
// bounding box of the transformed geometry, so each element's untransformed layout position is
// rebuilt from its bounding box, its size and the transforms that map it (see
// Packages/LDTXWebWidget/Sources/LDTXWebWidget/docs/web-widget-display-list.md, H2 to H2g). Sizes come from computed styles, with padding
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
// Packages/LDTXWebWidget/Sources/LDTXWebWidget/docs/web-widget-display-list.md, H6). That holds for left-to-right text with collapsed white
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
    // that cluster too unless it keeps a leading space.
    const first = cluster(firsts[row]) ?? rows[row];
    const x = glyphs[0]?.c === ' ' ? rows[row].x : first.x;
    for (const glyph of glyphs) glyph.x = x;
    lines.push({ x, y: first.y, w: rows[row].x + rows[row].w - x, h: first.h, glyphs });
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

// Text variants. A font's ascent and descent, read from a canvas at 1000 times the size, where
// its rounding to whole pixels is below what a line's box shows.
let metricsContext = null;
const fontMetrics = new Map();
const metricsOf = (style, weight, size, family) => {
  const key = `${style}|${weight}|${size}|${family}`;
  let m = fontMetrics.get(key);
  if (!m) {
    metricsContext ??= new OffscreenCanvas(1, 1).getContext('2d');
    metricsContext.font = `${style} ${weight} ${size * 1000}px ${family}`;
    const t = metricsContext.measureText('H');
    fontMetrics.set(key, (m = { ascent: t.fontBoundingBoxAscent / 1000, descent: t.fontBoundingBoxDescent / 1000 }));
  }
  return m;
};
// An element's text shadows, the one listed last first, as CSS paints them under the text.
const textShadows = cs => {
  if (cs.textShadow === 'none') return [];
  const shadows = [];
  for (const part of splitTop(cs.textShadow)) {
    const match = /^(rgba?\([^)]*\))\s+(\S+)px\s+(\S+)px\s+(\S+)px$/.exec(part);
    const color = match && rgba(match[1]);
    if (color >>> 24) shadows.push({ color, dx: px(match[2]), dy: px(match[3]), blur: Math.max(0, px(match[4])) });
  }
  return shadows.reverse();
};
// The decorations an element's text draws: its own and those of the inline elements it lies in,
// up to and including the nearest element that is not inline, as { line, style, color, thickness,
// size, offset } with the decorating element's font size and underline offset.
const DECORATION_LINES = new Set(['underline', 'overline', 'line-through']);
const decorationsOf = el => {
  const found = [];
  for (let e = el; e; e = e.parentElement) {
    const cs = getComputedStyle(e);
    if (cs.textDecorationLine !== 'none') {
      const color = rgba(cs.textDecorationColor), size = px(cs.fontSize), t = cs.textDecorationThickness;
      const thickness = t.endsWith('px') ? px(t) : t.endsWith('%') ? px(t) * size / 100 : size / 16;
      const o = cs.textUnderlineOffset;
      const offset = o.endsWith('px') ? px(o) : o.endsWith('%') ? px(o) * size / 100 : null;
      for (const line of cs.textDecorationLine.split(' ')) {
        if (DECORATION_LINES.has(line) && color >>> 24 && thickness > 0) {
          found.push({ line, style: cs.textDecorationStyle, color, thickness, size, offset,
            skipsInk: cs.textDecorationSkipInk !== 'none' });
        }
      }
    }
    if (cs.display !== 'inline') break;
  }
  return found;
};
// The records that draw decoration `d` of a text line `line` whose font has `metrics`, its line
// record `text` for an underline that skips ink. An underline lies its offset below the
// baseline, by default the font size / 32 at least 1, an overline at the top and a line-through
// two thirds of the ascent and half the default thickness down, each on a device pixel and its
// thickness rounded up to one. A double line has a
// second two thicknesses below the first; a dotted or dashed line is a repeating gradient of
// squares or of dashes two thicknesses long, as far apart; a wavy one a wave of a step of the
// font size / 4.5, half a thickness lower.
const decorationRecords = (record, line, d, metrics, text) => {
  const r = devicePixelRatio, h = Math.ceil(d.thickness * r - 1e-6) / r;
  const baseline = line.y + line.h - metrics.descent, ascent = line.h - metrics.descent;
  // WebKit puts each line on a device pixel: a line-through on the one below.
  const top = d.line === 'underline' ? Math.round((baseline + (d.offset ?? Math.max(1, Math.ceil(d.size / 32)))) * r) / r
    : d.line === 'overline' ? Math.round(line.y * r) / r
      : Math.ceil((line.y + ascent * 2 / 3 + d.size / 32 - h / 2) * r - 1e-6) / r;
  const base = { r: record, x: line.x, w: line.w, h, color: d.color, inText: true };
  const solid = y => (d.line === 'underline' && d.skipsInk
    ? { ...base, tag: TAG.inkSkippingLine, y, line: text } : { ...base, tag: TAG.fill, y });
  switch (d.style) {
    case 'double': return [solid(top), solid(top + 2 * h)];
    case 'wavy': return [{ ...base, tag: TAG.wave, y: top + h / 2, step: d.size / 4.5, amplitude: d.size * 1.5 / 16 }];
    case 'dotted': case 'dashed': {
      const dash = d.style === 'dotted' ? h : 2 * h, count = Math.ceil(line.w / (2 * dash));
      if (!(line.w > 0) || count > 512) return [solid(top)];
      const clear = (d.color & 0xffffff) >>> 0, stops = [];
      for (let k = 0; k < count; k++) {
        const start = 2 * k * dash / line.w, end = Math.min(1, (2 * k + 1) * dash / line.w);
        stops.push({ color: d.color, offset: start }, { color: d.color, offset: end },
          { color: clear, offset: end }, { color: clear, offset: Math.min(1, (2 * k + 2) * dash / line.w) });
      }
      return [{ ...base, tag: TAG.gradient, y: top, shape: 0, stops,
        geometry: [line.x, top, line.x + line.w, top] }];
    }
    default: return [solid(top)];
  }
};
// The marks text-emphasis puts over or under each cluster but spaces and punctuation of a
// horizontal line, in the text's font at half its size; empty for other styles and writing modes.
const EMPHASIS_MARKS = {
  dot: '\u2022', 'filled dot': '\u2022', 'open dot': '\u25E6', circle: '\u25CF', 'filled circle': '\u25CF',
  'open circle': '\u25CB', 'double-circle': '\u25C9', 'filled double-circle': '\u25C9',
  'open double-circle': '\u25CE', triangle: '\u25B2', 'filled triangle': '\u25B2', 'open triangle': '\u25B3',
  sesame: '\uFE45', 'filled sesame': '\uFE45', 'open sesame': '\uFE46',
};
const emphasisMarks = (record, cs, line, font, typeset) => {
  const style = cs.textEmphasisStyle ?? cs.webkitTextEmphasisStyle ?? 'none';
  const quoted = /^"(.+)"$/.exec(style);
  const mark = quoted ? quoted[1] : EMPHASIS_MARKS[style];
  const color = rgba(cs.textEmphasisColor ?? cs.webkitTextEmphasisColor ?? cs.color);
  if (!mark || !(color >>> 24) || cs.writingMode !== 'horizontal-tb') return [];
  const under = (cs.textEmphasisPosition ?? cs.webkitTextEmphasisPosition ?? 'over').startsWith('under');
  const markFont = { ...font, size: font.size / 2 };
  const m = metricsOf(cs.fontStyle, cs.fontWeight, markFont.size, cs.fontFamily);
  const h = m.ascent + m.descent, y = under ? line.y + line.h : line.y - h;
  metricsContext.font = `${cs.fontStyle} ${cs.fontWeight} ${font.size}px ${cs.fontFamily}`;
  metricsContext.letterSpacing = `${font.letterSpacing ?? 0}px`;
  const items = [];
  let before = '';
  for (const glyph of line.glyphs) {
    // A typeset line's clusters start where the text before them ends.
    const x = typeset ? line.x + metricsContext.measureText(before).width : glyph.x;
    before += glyph.c;
    if (/^[\s\p{P}]+$/u.test(glyph.c)) continue;
    items.push({ r: record, tag: TAG.emphasisMark, x, y, w: metricsContext.measureText(glyph.c).width, h,
      font: markFont, color, mark, cluster: glyph.c, inText: true });
  }
  metricsContext.letterSpacing = '0px';
  return items;
};

// Corner radii as 8 numbers: the horizontal and vertical radius of the top left, top right,
// bottom right and bottom left corners, scaled down together as CSS does when two corners
// overlap along a side.
const CORNERS = ['TopLeft', 'TopRight', 'BottomRight', 'BottomLeft'];
const radiusLength = (v, size) => (v.endsWith('%') ? (parseFloat(v) || 0) * size / 100 : px(v));
const fit = (size, sum) => (sum > size ? size / sum : 1);
const square = cs => CORNERS.every(c => cs[`border${c}Radius`] === '0px');
const cornerRadii = (cs, w, h) => {
  const r = [];
  for (const c of CORNERS) {
    const [a, b = a] = cs[`border${c}Radius`].split(' ');
    r.push(Math.max(0, radiusLength(a, w)), Math.max(0, radiusLength(b, h)));
  }
  const f = Math.min(fit(w, r[0] + r[2]), fit(w, r[6] + r[4]), fit(h, r[1] + r[7]), fit(h, r[3] + r[5]));
  return f < 1 ? r.map(v => v * f) : r;
};
// The padding box's radii: each corner's radii less the widths of the borders beside it.
const innerRadii = (r, left, top, right, bottom) => [
  r[0] - left, r[1] - top, r[2] - right, r[3] - top, r[4] - right, r[5] - bottom, r[6] - left, r[7] - bottom,
].map(v => Math.max(0, v));
// Clip chains of the wire are at most 32 deep; deeper overflow clips are left out.
const MAXIMUM_CLIP_DEPTH = 32;
// A clip of the record's own, inside the clip it is cut by, for one of its items; undefined when
// the chain is already as deep as it can be.
const ownClip = (record, x, y, w, h, corners) => {
  const depth = (record.clip ? record.clip.depth : 0) + 1;
  if (depth > MAXIMUM_CLIP_DEPTH) return undefined;
  record.ownsClip = true;
  return { r: record, parent: record.clip, depth, x, y, w, h, corners };
};

// Splits `text` at each `separator` outside parentheses.
const splitTop = (text, separator = ',') => {
  const parts = [];
  let depth = 0, start = 0;
  for (let i = 0; i < text.length; i++) {
    const ch = text[i];
    if (ch === '(') depth++;
    else if (ch === ')') depth--;
    else if (ch === separator && depth === 0) { parts.push(text.slice(start, i).trim()); start = i + 1; }
  }
  parts.push(text.slice(start).trim());
  return parts.filter(p => p.length);
};

// Borders. Each side's width, style and color, top, right, bottom and left; a side of style none
// or hidden has no width.
const SIDES = ['Top', 'Right', 'Bottom', 'Left'];
const borderSides = cs => SIDES.map(side => {
  const style = cs[`border${side}Style`];
  const width = style === 'none' || style === 'hidden' ? 0 : px(cs[`border${side}Width`]);
  return { width, style, color: width > 0 ? rgba(cs[`border${side}Color`]) : 0 };
});
// A color as WebKit darkens and lightens the shaded sides of inset, outset, groove and ridge
// borders: scaled by its brightest channel, white darkened and black lightened to a gray. A
// color already about as dark as dark gray, or as light as light gray, is left as it is.
const channels = c => [c & 255, (c >>> 8) & 255, (c >>> 16) & 255, c >>> 24];
const packColor = ([r, g, b, a]) => (Math.round(r) | Math.round(g) << 8 | Math.round(b) << 16 | a << 24) >>> 0;
const distance2 = ([r, g, b], v) => (r - v) ** 2 + (g - v) ** 2 + (b - v) ** 2;
const shade = (color, k, topLeftDark) => {
  const c = channels(color), [r, g, b, a] = c, v = Math.max(r, g, b) / 255;
  if ((k === 0 || k === 3) === topLeftDark) {
    if (distance2(c, 0) <= 3 * 32 ** 2) return color;
    if (r === 255 && g === 255 && b === 255) return packColor([171, 171, 171, a]);
    const f = Math.max(0, (v - 0.33) / v);
    return packColor([r * f, g * f, b * f, a]);
  }
  if (distance2(c, 255) <= 3 * 20 ** 2) return color;
  if (v === 0) return packColor([84, 84, 84, a]);
  const f = Math.min(1, v + 0.33) / v;
  return packColor([Math.min(255, r * f), Math.min(255, g * f), Math.min(255, b * f), a]);
};
// The records that paint a box's border, given its sides, over `background` (0 for none): one
// border record for a solid border of one width and color, a dashed border for a dashed or dotted
// one, and side borders otherwise, two of them for double, groove and ridge borders, which paint
// two bands. Sides whose styles differ are each painted solid in their own shading.
const borderRecords = (base, sides, corners, background) => {
  const visible = sides.filter(s => s.width > 0);
  if (!visible.length) return [];
  const [first] = visible;
  const same = sides.every(s => s.width === first.width && s.style === first.style && s.color === first.color);
  if (same && first.style === 'solid') return [{ ...base, tag: TAG.border, corners, width: first.width, color: first.color, background }];
  if (same && (first.style === 'dashed' || first.style === 'dotted')) {
    return [{ ...base, tag: TAG.dashedBorder, corners, width: first.width, color: first.color, background,
      dotted: first.style === 'dotted' }];
  }
  const widths = sides.map(s => s.width);
  const band = (inset, share, colorOf, back) => {
    const [t, r, b, l] = widths.map(v => v * inset);
    return { ...base, tag: TAG.sideBorder, x: base.x + l, y: base.y + t, w: Math.max(0, base.w - l - r),
      h: Math.max(0, base.h - t - b), corners: corners && innerRadii(corners, l, t, r, b),
      widths: widths.map(v => v * share), colors: sides.map(colorOf), background: back };
  };
  const style = visible.every(s => s.style === first.style) ? first.style : null;
  if (style === 'double' || style === 'groove' || style === 'ridge') {
    const [outer, inner] = style === 'double' ? [[0, 1 / 3], [2 / 3, 1 / 3]] : [[0, 1 / 2], [1 / 2, 1 / 2]];
    const grooved = style === 'groove';
    const outerColor = style === 'double' ? s => s.color : (s, k) => shade(s.color, k, grooved);
    const innerColor = style === 'double' ? s => s.color : (s, k) => shade(s.color, k, !grooved);
    const records = [band(outer[0], outer[1], outerColor, background)];
    records.push(band(inner[0], inner[1], innerColor, 0));
    return records;
  }
  return [band(0, 1, (s, k) => (s.style === 'inset' ? shade(s.color, k, true)
    : s.style === 'outset' ? shade(s.color, k, false) : s.color), background)];
};

// Box shadows as { inset, color, dx, dy, blur, spread }, in the order listed.
const boxShadows = cs => {
  if (cs.boxShadow === 'none') return [];
  const shadows = [];
  for (const part of splitTop(cs.boxShadow)) {
    const color = /(?:rgba?|color)\([^)]*\)/.exec(part);
    const lengths = part.replace(color?.[0] ?? '', '').split(/\s+/).filter(t => /^-?[\d.]+(px)?$/.test(t)).map(px);
    if (!color || lengths.length < 2) continue;
    const [dx, dy, blur = 0, spread = 0] = lengths;
    shadows.push({ inset: /\binset\b/.test(part), color: rgba(color[0]), dx, dy, blur: Math.max(0, blur), spread });
  }
  return shadows;
};

// Outlines, filters and clip paths. An element's outline as border records around its border
// box grown by its offset and width, its rounded corners grown as much; empty for none and for
// auto, the platform's focus ring.
const outlineRecords = (record, cs, x, y, w, h, corners) => {
  const style = cs.outlineStyle, width = px(cs.outlineWidth), color = rgba(cs.outlineColor);
  if (style === 'none' || style === 'auto' || !(width > 0) || !(color >>> 24)) return [];
  const grow = px(cs.outlineOffset) + width, ow = w + 2 * grow, oh = h + 2 * grow;
  if (!(ow > 0 && oh > 0)) return [];
  const side = { width, style, color };
  return borderRecords({ r: record, x: x - grow, y: y - grow, w: ow, h: oh }, [side, side, side, side],
    corners && corners.map(v => (v > 0 ? Math.max(0, v + grow) : 0)), 0);
};
// An element's filter when it is one blur, as { blur } with its standard deviation, or one drop
// shadow, as { shadow } in the form of an outer box shadow; null for any other filter.
const filterOf = cs => {
  const parts = splitTop(cs.filter, ' ');
  if (parts.length !== 1) return null;
  const blur = /^blur\((\S+)px\)$/.exec(parts[0]);
  if (blur) return { blur: px(blur[1]) };
  const drop = /^drop-shadow\((rgba?\([^)]*\))\s+(\S+)px\s+(\S+)px\s+(\S+)px\)$/.exec(parts[0]);
  return drop ? { shadow: { inset: false, color: rgba(drop[1]), dx: px(drop[2]), dy: px(drop[3]),
    blur: 2 * px(drop[4]), spread: 0 } } : null;
};
// A clip path's length or percentage of `extent`, or null.
const shapeLength = (t, extent) => (t.endsWith('%') ? parseFloat(t) / 100 * extent
  : /^-?[\d.]+(px)?$/.test(t) ? px(t) : null);
// An element's clip path as a rounded rectangle in its border box's coordinates, { x, y, w, h,
// corners }, when it is an inset(), a circle() or an ellipse() of the border box; null otherwise.
const shapeClip = (cs, x, y, w, h) => {
  const m = /^(inset|circle|ellipse)\((.*)\)(?:\s+border-box)?$/.exec(cs.clipPath);
  if (!m) return null;
  if (m[1] === 'inset') {
    const [box, round] = m[2].split(/\s+round\s+/);
    const [t, r = t, b = t, l = r] = box.trim().split(/\s+/);
    const [it, ir, ib, il] = [shapeLength(t, h), shapeLength(r, w), shapeLength(b, h), shapeLength(l, w)];
    if ([it, ir, ib, il].includes(null)) return null;
    const cw = Math.max(0, w - il - ir), ch = Math.max(0, h - it - ib);
    let corners = null;
    if (round) {
      const four = v => [v[0], v[1] ?? v[0], v[2] ?? v[0], v[3] ?? v[1] ?? v[0]];
      const [across, down = across] = round.split('/').map(v => four(v.trim().split(/\s+/)));
      corners = [];
      for (let k = 0; k < 4; k++) corners.push(shapeLength(across[k], cw) ?? 0, shapeLength(down[k], ch) ?? 0);
      const f = Math.min(fit(cw, corners[0] + corners[2]), fit(cw, corners[6] + corners[4]),
        fit(ch, corners[1] + corners[7]), fit(ch, corners[3] + corners[5]));
      if (f < 1) corners = corners.map(v => v * f);
    }
    return { x: x + il, y: y + it, w: cw, h: ch, corners };
  }
  const [lengths, at = ''] = m[2].split(/\s*\bat\b\s*/);
  const [cx, cy] = positionIn(at.split(/\s+/).filter(Boolean), w, h);
  const tokens = lengths.split(/\s+/).filter(Boolean);
  const radius = (t, extent, near, far) => (t === undefined || t === 'closest-side' ? near
    : t === 'farthest-side' ? far : shapeLength(t, extent));
  const [rx, ry] = m[1] === 'circle'
    ? Array(2).fill(radius(tokens[0], Math.hypot(w, h) / Math.SQRT2, Math.min(cx, w - cx, cy, h - cy),
      Math.max(cx, w - cx, cy, h - cy)))
    : [radius(tokens[0], w, Math.min(cx, w - cx), Math.max(cx, w - cx)),
      radius(tokens[1], h, Math.min(cy, h - cy), Math.max(cy, h - cy))];
  if (rx === null || ry === null) return null;
  return { x: x + cx - rx, y: y + cy - ry, w: 2 * rx, h: 2 * ry, corners: [rx, ry, rx, ry, rx, ry, rx, ry] };
};
// An element's clip path as the points of a polygon() of its border box under the nonzero rule,
// in the frame's coordinates; null otherwise.
const polygonPoints = (cs, x, y, w, h) => {
  const m = /^polygon\((.*)\)(?:\s+border-box)?$/.exec(cs.clipPath);
  if (!m) return null;
  const parts = splitTop(m[1]);
  if (parts[0] === 'evenodd') return null;
  if (parts[0] === 'nonzero') parts.shift();
  const points = [];
  for (const part of parts) {
    const [a, b] = part.split(/\s+/), px_ = shapeLength(a, w), py_ = shapeLength(b ?? '', h);
    if (px_ === null || py_ === null) return null;
    points.push({ x: x + px_, y: y + py_ });
  }
  return points.length >= 3 ? points : null;
};

// Gradients. A length or percentage as a fraction of `extent`, or null.
const fraction = (t, extent) => (/%$/.test(t) ? parseFloat(t) / 100 : /^-?[\d.]+(px)?$/.test(t) ? px(t) / (extent || 1) : null);
const angleOf = t => {
  const m = /^(-?[\d.]+)(deg|rad|grad|turn)$/.exec(t);
  return m ? parseFloat(m[1]) * angleUnits[m[2]] : null;
};
// A position (`at x y`) in the w × h area, keywords included.
const positionIn = (tokens, w, h) => {
  const keyword = { left: 0, center: 0.5, right: 1, top: 0, bottom: 1 };
  let x = 0.5 * w, y = 0.5 * h;
  const values = tokens.slice(0, 2);
  if (values.length === 1 && (values[0] === 'top' || values[0] === 'bottom')) values.unshift('center');
  if (values[0] === 'top' || values[0] === 'bottom' || values[1] === 'left' || values[1] === 'right') values.reverse();
  if (values[0] !== undefined) x = values[0] in keyword ? keyword[values[0]] * w : (fraction(values[0], w) ?? 0.5) * w;
  if (values[1] !== undefined) y = values[1] in keyword ? keyword[values[1]] * h : (fraction(values[1], h) ?? 0.5) * h;
  return [x, y];
};
// A gradient's color stops as [{ color, offset }], offsets fractions of a line of `extent`
// pixels (`angles` for a conic gradient's), placed as CSS places them: the first at 0 and the last
// at 1 unless given, none before an earlier one, and unplaced ones spread between their
// neighbors. Color hints are left out. Null if a stop cannot be read.
const colorStops = (args, extent, angles = false) => {
  const stops = [];
  for (const arg of args) {
    const m = /^((?:rgba?|color)\([^)]*\))\s*(.*)$/.exec(arg);
    if (!m) {
      if (fraction(arg, extent) !== null || angleOf(arg) !== null) continue;
      return null;
    }
    const color = rgba(m[1]);
    const positions = m[2].split(/\s+/).filter(Boolean)
      .map(t => (angles ? (angleOf(t) !== null ? angleOf(t) / (2 * Math.PI) : fraction(t, 1)) : fraction(t, extent)));
    if (positions.some(p => p === null)) return null;
    if (!positions.length) stops.push({ color, offset: null });
    for (const offset of positions) stops.push({ color, offset });
  }
  if (!stops.length) return null;
  if (stops[0].offset === null) stops[0].offset = 0;
  if (stops.length > 1 && stops.at(-1).offset === null) stops.at(-1).offset = 1;
  let max = -Infinity;
  for (const s of stops) if (s.offset !== null) s.offset = max = Math.max(max, s.offset);
  for (let i = 0; i < stops.length; i++) {
    if (stops[i].offset !== null) continue;
    let j = i;
    while (stops[j].offset === null) j++;
    const from = stops[i - 1].offset, step = (stops[j].offset - from) / (j - i + 1);
    for (let k = i; k < j; k++) stops[k].offset = from + step * (k - i + 1);
  }
  return stops;
};
// Stops repeated over [lower, upper], as a repeating gradient repeats them.
const repeatStops = (stops, lower, upper) => {
  const first = stops[0].offset, period = stops.at(-1).offset - first;
  if (!(period > 1e-6)) return [{ color: stops.at(-1).color, offset: 0 }];
  const out = [];
  const from = Math.floor((lower - first) / period), to = Math.ceil((upper - first) / period);
  if (to - from > 256) return null;
  for (let k = from; k < to; k++) for (const s of stops) out.push({ color: s.color, offset: s.offset + k * period });
  return out;
};
// A background image's gradient over the w × h positioning area at (x, y), as a gradient record's
// fields { shape, geometry, stops } in the same pixels; null for other images.
const gradientOf = (image, x, y, w, h) => {
  const m = /^(repeating-)?(linear|radial|conic)-gradient\((.*)\)$/.exec(image);
  if (!m) return null;
  const repeating = !!m[1], kind = m[2];
  const args = splitTop(m[3]);
  const isStop = a => /^(?:rgba?|color)\(/.test(a);
  const config = args.length && !isStop(args[0]) ? args.shift().split(/\s+/) : [];
  if (kind === 'linear') {
    let dx = 0, dy = 1;
    if (config[0] === 'to') {
      const sx = config.includes('left') ? -1 : config.includes('right') ? 1 : 0;
      const sy = config.includes('top') ? -1 : config.includes('bottom') ? 1 : 0;
      // Toward a corner, the line is perpendicular to the diagonal between the other two.
      [dx, dy] = sx && sy ? [sx * h, sy * w] : [sx, sy];
    } else if (config.length) {
      const a = angleOf(config[0]);
      if (a === null) return null;
      [dx, dy] = [Math.sin(a), -Math.cos(a)];
    }
    const n = Math.hypot(dx, dy) || 1;
    [dx, dy] = [dx / n, dy / n];
    const length = Math.abs(w * dx) + Math.abs(h * dy);
    let stops = colorStops(args, length);
    if (stops && repeating) stops = repeatStops(stops, 0, 1);
    if (!stops) return null;
    const cx = x + w / 2, cy = y + h / 2;
    return { shape: 0, stops,
      geometry: [cx - dx * length / 2, cy - dy * length / 2, cx + dx * length / 2, cy + dy * length / 2] };
  }
  const at = config.indexOf('at');
  const [px0, py0] = positionIn(at >= 0 ? config.slice(at + 1) : [], w, h);
  const shapeTokens = at >= 0 ? config.slice(0, at) : config;
  if (kind === 'conic') {
    const from = shapeTokens[0] === 'from' ? angleOf(shapeTokens[1]) : 0;
    if (from === null) return null;
    let stops = colorStops(args, 1, true);
    if (stops && repeating) stops = repeatStops(stops, 0, 1);
    if (!stops) return null;
    return { shape: 2, stops, geometry: [x + px0, y + py0, from, 0] };
  }
  const circle = shapeTokens.includes('circle') || (shapeTokens.filter(t => fraction(t, 1) !== null).length === 1 && !shapeTokens.includes('ellipse'));
  const sizes = shapeTokens.filter(t => t !== 'circle' && t !== 'ellipse');
  const sideX = [px0, w - px0].map(Math.abs), sideY = [py0, h - py0].map(Math.abs);
  let rx, ry;
  const extent = sizes[0] ?? 'farthest-corner';
  if (/^(closest|farthest)-(side|corner)$/.test(extent)) {
    const pick = extent.startsWith('closest') ? Math.min : Math.max;
    const sx = pick(...sideX), sy = pick(...sideY);
    if (extent.endsWith('side')) [rx, ry] = circle ? [pick(sx, sy), pick(sx, sy)] : [sx, sy];
    else if (circle) rx = ry = Math.hypot(sx, sy);
    else [rx, ry] = [sx * Math.SQRT2, sy * Math.SQRT2];
  } else {
    const lengthIn = (t, extent) => (/%$/.test(t) ? parseFloat(t) / 100 * extent : /^-?[\d.]+(px)?$/.test(t) ? px(t) : null);
    rx = lengthIn(sizes[0], w);
    ry = circle || sizes[1] === undefined ? rx : lengthIn(sizes[1], h);
    if (rx === null || ry === null) return null;
  }
  let stops = colorStops(args, rx);
  if (!stops) return null;
  if (repeating) {
    // Out to the farthest corner, in units of the horizontal radius.
    const reach = rx > 0 ? Math.hypot(Math.max(...sideX), Math.max(...sideY) * rx / (ry || rx)) / rx : 1;
    stops = repeatStops(stops, 0, reach);
    if (!stops) return null;
  }
  return { shape: 1, stops, geometry: [x + px0, y + py0, rx, ry] };
};
// An element's background gradients, bottom layer first, each over its painting area with its
// clip box: { box: [x, y, w, h], clip: 'border-box' | 'padding-box' | 'content-box', ...gradient }.
// Layers that are not gradients are left out.
const backgroundGradients = (cs, x, y, w, h, insets) => {
  if (!cs.backgroundImage.includes('gradient(')) return [];
  const layers = splitTop(cs.backgroundImage);
  const clips = splitTop(cs.backgroundClip), origins = splitTop(cs.backgroundOrigin);
  const boxOf = name => {
    const [t, r, b, l] = name === 'content-box' ? insets.content : name === 'padding-box' ? insets.padding : [0, 0, 0, 0];
    return [x + l, y + t, Math.max(0, w - l - r), Math.max(0, h - t - b), t, r, b, l];
  };
  const gradients = [];
  for (let i = layers.length - 1; i >= 0; i--) {
    const clip = clips[i % clips.length] ?? 'border-box';
    const [ox, oy, ow, oh] = boxOf(origins[i % origins.length] ?? 'padding-box');
    const g = gradientOf(layers[i], ox, oy, ow, oh);
    if (g) gradients.push({ ...g, clip, box: boxOf(clip) });
  }
  return gradients;
};

// Each item carries the matrix accumulated from its own and its ancestors' transforms (`m`).
// `g` is the part of it that WebKit applies while the capture reads positions: it leaves out the
// transforms with depth, which are taken off by a paused script animation on top of the
// element's effect stack, cancelled afterwards. Writing the style instead would start CSS
// transitions, and transitions win over !important in the cascade.
// The walk does not enter an element with display: none, so nothing in it is styled or measured,
// but iframes in it are listed as hidden frames, in document order, so their pages keep time.
const extract = () => {
  const before = new Map();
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
    before.set(el, { transformed, depth: transformed && hasDepth(cs), opacity: parseFloat(cs.opacity) });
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
  // record, its own transform placed at its position (null without one), its geometry and its
  // own opacity. Content records name the element record that places them.
  const content = [], state = new Map(), records = [];
  let frameCount = 0;
  let depth = false;
  try {
    for (const [el, b] of before) {
      if (!b) {
        frameCount++;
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
        m, opacity, transform: 0, ownsTransform: false, ownsClip: false, placements: [],
        containing: b.transformed || cs.position !== 'static', transformed: b.transformed };
      records.push(record);
      state.set(el, { m, g, opacity, record });
      // The overflow clip the element is cut by, and the one its own text and descendants are.
      // An absolutely positioned element escapes the clips between it and its containing block,
      // and a fixed one those of every untransformed ancestor.
      let block = record.parent;
      if (cs.position === 'absolute') while (block && !block.containing) block = block.parent;
      else if (cs.position === 'fixed') while (block && !block.transformed) block = block.parent;
      record.clip = block ? block.childClip : null;
      // A clip path of a rounded rectangle, a circle or an ellipse cuts the element and all it holds.
      const shape = cs.clipPath === 'none' ? null : shapeClip(cs, x, y, w, h);
      if (shape && (record.clip ? record.clip.depth : 0) < MAXIMUM_CLIP_DEPTH) {
        record.ownsClip = true;
        record.clip = { r: record, parent: record.clip, depth: (record.clip ? record.clip.depth : 0) + 1, ...shape };
      }
      record.childClip = record.clip;
      const isRoot = el === document.documentElement || el === document.body;
      if (!isRoot && (cs.overflowX !== 'visible' || cs.overflowY !== 'visible')
        && (record.clip ? record.clip.depth : 0) < MAXIMUM_CLIP_DEPTH) {
        const left = px(cs.borderLeftWidth), top = px(cs.borderTopWidth);
        const right = px(cs.borderRightWidth), bottom = px(cs.borderBottomWidth);
        // An axis that is not clipped extends far past anything drawn.
        const clipX = cs.overflowX !== 'visible', clipY = cs.overflowY !== 'visible';
        record.ownsClip = true;
        record.childClip = {
          r: record, parent: record.clip, depth: (record.clip ? record.clip.depth : 0) + 1,
          x: clipX ? x + left : x - 1e7, y: clipY ? y + top : y - 1e7,
          w: clipX ? Math.max(0, w - left - right) : 2e7, h: clipY ? Math.max(0, h - top - bottom) : 2e7,
          corners: square(cs) ? null : innerRadii(cornerRadii(cs, w, h), left, top, right, bottom),
        };
      }
      const paddingLeft = truncate64(px(cs.paddingLeft)), paddingTop = truncate64(px(cs.paddingTop));
      const insetLeft = px(cs.borderLeftWidth) + paddingLeft;
      const insetTop = px(cs.borderTopWidth) + paddingTop;
      const contentWidth = w - insetLeft - px(cs.borderRightWidth) - truncate64(px(cs.paddingRight));
      const contentHeight = h - insetTop - px(cs.borderBottomWidth) - truncate64(px(cs.paddingBottom));
      if (el.localName === 'iframe') {
        content.push({ tag: TAG.frameEmbed, r: record, x: x + insetLeft, y: y + insetTop, w: contentWidth,
          h: contentHeight, frame: frameCount++, visible: cs.visibility === 'visible' });
      }
      if (cs.visibility !== 'visible') continue;
      if (!isRoot && w > 0 && h > 0) {
        const background = rgba(cs.backgroundColor);
        const sides = borderSides(cs);
        const shadows = cs.boxShadow === 'none' ? [] : boxShadows(cs).filter(s => s.color >>> 24);
        // A filter and a polygon clip path are drawn only on a box that holds nothing, whose
        // drawing they change as LDTX can draw it; on others they are left out.
        const bare = !el.firstElementChild && !replaced.has(el.localName)
          && !Array.prototype.some.call(el.childNodes, n => n.nodeType === 3 && n.data.trim());
        const filter = bare && cs.filter !== 'none' ? filterOf(cs) : null;
        if (filter?.shadow && filter.shadow.color >>> 24 && !shadows.length) shadows.push(filter.shadow);
        const padding = SIDES.map(side => px(cs[`border${side}Width`]));
        const gradients = backgroundGradients(cs, x, y, w, h, {
          padding,
          content: [padding[0] + paddingTop, padding[1] + truncate64(px(cs.paddingRight)),
            padding[2] + truncate64(px(cs.paddingBottom)), padding[3] + paddingLeft],
        });
        const bordered = sides.some(s => s.width > 0 && s.color >>> 24);
        const painted = bordered || background >>> 24 || shadows.length || gradients.length;
        const corners = painted && !square(cs) ? cornerRadii(cs, w, h) : null;
        const base = { r: record, x, y, w, h };
        // Outer shadows under the box, the last listed lowest; then the background color, its
        // gradients, bottom layer first, the inset shadows and the border.
        for (const s of shadows.toReversed()) {
          if (!s.inset) content.push({ ...base, tag: TAG.shadow, corners, color: s.color, background: 0, blur: s.blur, dx: s.dx, dy: s.dy, spread: s.spread });
        }
        const insets = shadows.filter(s => s.inset).toReversed();
        const layered = gradients.length || insets.length;
        const borders = bordered ? borderRecords(base, sides, corners, layered ? 0 : background) : [];
        // Under an opaque solid border, the background stops at the border's inner edge, so that
        // it doesn't show through the border's antialiased outer edge, as WebKit avoids bleeding.
        const [t, r, b, l] = padding;
        const opaque = corners && sides.every(s => s.width > 0 && s.style === 'solid' && s.color >>> 24 === 255);
        const inner = { x: x + l, y: y + t, w: Math.max(0, w - l - r), h: Math.max(0, h - t - b),
          corners: corners && innerRadii(corners, l, t, r, b) };
        const simple = !layered && !borders.length && !shadows.length;
        const points = bare && simple && cs.clipPath.startsWith('polygon') ? polygonPoints(cs, x, y, w, h) : null;
        if (points && background >>> 24) {
          content.push({ ...base, tag: TAG.polygon, color: background, points });
        } else if (filter?.blur > 0 && simple && !corners && background >>> 24) {
          content.push({ ...base, tag: TAG.blurredFill, color: background, deviation: filter.blur });
        } else if (background >>> 24 && (layered || !borders.length)) {
          content.push({ ...base, tag: TAG.fill, corners, color: background, ...(opaque && layered ? inner : {}) });
        }
        for (const g of gradients) {
          const [gx, gy, gw, gh, gt, gr, gb, gl] = opaque && g.clip === 'border-box' ? [inner.x, inner.y, inner.w, inner.h, t, r, b, l] : g.box;
          content.push({ r: record, tag: TAG.gradient, x: gx, y: gy, w: gw, h: gh, shape: g.shape, geometry: g.geometry,
            stops: g.stops, clip: corners ? ownClip(record, gx, gy, gw, gh, innerRadii(corners, gl, gt, gr, gb)) : undefined });
        }
        for (const s of insets) {
          content.push({ r: record, tag: TAG.insetShadow, ...inner, color: s.color, blur: s.blur, dx: s.dx, dy: s.dy, spread: s.spread });
        }
        content.push(...borders);
      }
      if (el.localName === 'img' && el.complete) {
        const corners = square(cs) ? null : innerRadii(cornerRadii(cs, w, h), px(cs.borderLeftWidth),
          px(cs.borderTopWidth), px(cs.borderRightWidth), px(cs.borderBottomWidth));
        content.push({ tag: TAG.image, r: record, x: x + insetLeft, y: y + insetTop, w: contentWidth,
          h: contentHeight, source: el.currentSrc, corners });
      }
      const font = { family: cs.fontFamily, size: px(cs.fontSize), weight: parseInt(cs.fontWeight) || 400,
        style: cs.fontStyle !== 'normal' ? 1 : 0 };
      const spacing = { letterSpacing: cs.letterSpacing === 'normal' ? 0 : px(cs.letterSpacing),
        wordSpacing: px(cs.wordSpacing) };
      const aligned = axisAligned(g);
      // Read only for elements with text: most elements have none.
      let typesettable, style, mapping, fill, stroke, shadows, decorations, metrics;
      for (let n = el.firstChild; n; n = n.nextSibling) {
        if (n.nodeType !== 3 || !n.data.trim()) continue;
        if (style === undefined) {
          fill = rgba(cs.webkitTextFillColor || cs.color);
          const strokeWidth = px(cs.webkitTextStrokeWidth), strokeColor = rgba(cs.webkitTextStrokeColor);
          stroke = strokeWidth > 0 && strokeColor >>> 24 ? { width: strokeWidth, color: strokeColor } : null;
          shadows = textShadows(cs);
          record.textShadows = shadows.some(s => s.blur > 0);
          decorations = decorationsOf(el);
          metrics = metricsOf(cs.fontStyle, cs.fontWeight, font.size, cs.fontFamily);
          typesettable = typesetStyle(cs);
          mapping = caseMapping(cs, el);
          style = textStyleKey(cs) + (mapping ? '|' + mapping.key : '');
        }
        const typeset = typesetText(n.data, typesettable);
        // What capitalize continues depends on text outside the node, so it is part of the key.
        const context = mapping?.kind === 'capitalize' ? capitalizeContext(n) : null;
        const nodeMapping = context === null ? mapping : { ...mapping, context };
        for (const line of textLines(n, g, aligned, typeset, context === null ? style : style + context, nodeMapping)) {
          // Shadows, decorations, the text and its stroke and emphasis in CSS's paint order:
          // shadows, then underlines and overlines, the text, and line-throughs over it all.
          const text = { tag: TAG.textLine, r: record, ...line, ...spacing, font, color: fill, mode: typeset ? 1 : 0 };
          for (const s of shadows) {
            const shifted = { ...text, ...shiftLines([line], s.dx, s.dy)[0], color: s.color, inText: true };
            content.push(s.blur > 0 ? { ...shifted, tag: TAG.textShadow, blur: s.blur } : shifted);
          }
          for (const d of decorations) {
            if (d.line !== 'line-through') content.push(...decorationRecords(record, line, d, metrics, text));
          }
          content.push(text);
          if (stroke) content.push({ ...text, color: stroke.color, stroke: stroke.width });
          content.push(...emphasisMarks(record, cs, line, { ...font, ...spacing }, typeset));
          for (const d of decorations) {
            if (d.line === 'line-through') content.push(...decorationRecords(record, line, d, metrics, text));
          }
        }
      }
      // The outline over the element's own content.
      if (!isRoot && cs.outlineStyle !== 'none') {
        content.push(...outlineRecords(record, cs, x, y, w, h, square(cs) ? null : cornerRadii(cs, w, h)));
      }
    }
  } finally {
    for (const a of overrides) a.cancel();
  }
  const transparent = c => c === 'rgba(0, 0, 0, 0)' || c === 'transparent';
  const rootColor = root ? getComputedStyle(root).backgroundColor : 'transparent';
  const canvasColor = rgba(transparent(rootColor) && document.body ? getComputedStyle(document.body).backgroundColor : rootColor);
  return { content, frameCount, canvasColor, records, depth };
};

// Partial frames (Packages/LDTXWebWidget/Sources/LDTXWebWidget/docs/web-widget-display-list.md, H7b): when nothing changed since the last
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

// Updates `last` for animated records and returns the records whose transform or opacity was
// recomposed, in document order, or null if an animated element now has a transform with depth.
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
    r.ownOpacity = parseFloat(cs.opacity);
    dirty.add(r);
  }
  const changed = [];
  for (const r of last.records) {
    const p = r.parent;
    if (!dirty.has(r) && !(p && dirty.has(p))) continue;
    dirty.add(r);
    r.m = r.local ? multiply(p ? p.m : identity, r.local) : p ? p.m : identity;
    r.opacity = (p ? p.opacity : 1) * r.ownOpacity;
    changed.push(r);
  }
  return changed;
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

// The bytes travel as a string of UTF-16 code units, the cheapest binary-safe value that
// callAsyncJavaScript returns. A message is a whole number of 4-byte words, two code units each.
const packBytes = (buffer, length) => {
  const units = new Uint16Array(buffer, 0, length >> 1);
  let payload = '';
  for (let i = 0; i < units.length; i += 8192) payload += String.fromCharCode.apply(null, units.subarray(i, i + 8192));
  return payload;
};

// Computed colors as the wire's 32-bit RGBA, red in the lowest byte, straight 8-bit sRGB. WebKit
// computes rgb(), rgba() and color(srgb | display-p3 …); other syntax is sent transparent.
const number = (t, percent) => (t === 'none' ? 0 : t.endsWith('%') ? (parseFloat(t) / 100) * percent : parseFloat(t));
const colorByte = v => (Number.isFinite(v) ? Math.round(Math.min(Math.max(v, 0), 1) * 255) : 0);
// Gamma-encoded Display P3 to gamma-encoded sRGB, out-of-gamut values clipped.
const p3ToSRGB = ([r, g, b]) => {
  const linear = v => Math.sign(v) * (Math.abs(v) <= 0.04045 ? Math.abs(v) / 12.92 : ((Math.abs(v) + 0.055) / 1.055) ** 2.4);
  const encoded = v => Math.sign(v) * (Math.abs(v) <= 0.0031308 ? Math.abs(v) * 12.92 : 1.055 * Math.abs(v) ** (1 / 2.4) - 0.055);
  const [lr, lg, lb] = [r, g, b].map(linear);
  return [1.2249401 * lr - 0.2249404 * lg, -0.0420569 * lr + 1.0420571 * lg, -0.0196376 * lr - 0.0786361 * lg + 1.0982735 * lb]
    .map(encoded);
};
const parseColor = css => {
  const m = /^(rgba?|color)\(([^()]*)\)$/.exec(css.trim().toLowerCase());
  if (!m) return 0;
  let tokens, alpha;
  if (m[2].includes(',')) {
    tokens = m[2].split(',').map(t => t.trim());
    alpha = tokens[3];
    tokens = tokens.slice(0, 3);
  } else {
    const [channels, a] = m[2].split('/');
    tokens = channels.trim().split(/\s+/);
    alpha = a?.trim();
  }
  let rgb;
  if (m[1] === 'color') {
    const space = tokens.shift();
    rgb = tokens.map(t => number(t, 1));
    if (space === 'display-p3') rgb = p3ToSRGB(rgb);
    else if (space !== 'srgb') return 0;
  } else rgb = tokens.map(t => number(t, 255) / 255);
  if (rgb.length !== 3) return 0;
  const [r, g, b, a] = [...rgb, alpha === undefined ? 1 : number(alpha, 1)].map(colorByte);
  return (r | (g << 8) | (b << 16) | (a << 24)) >>> 0;
};
const colors = new Map();
const rgba = css => {
  let color = colors.get(css);
  if (color === undefined) {
    if (colors.size >= 4096) colors.clear();
    colors.set(css, (color = parseColor(css)));
  }
  return color;
};

// Version 16 (Packages/LDTXWebWidget/Sources/LDTXWebWidgetWire/docs/web-widget-wire-format.md): typed tables of fixed-size records and an Order of
// runs. Every element with content has a placement for each clip its content is cut by, with
// its transform and its opacity, unless it has none of them and neither it nor an ancestor is
// animated, and every transformed element its own transform record, so that a partial frame
// patches those records by index.
const MAGIC = 0x3257574c, VERSION = 16, PATCH = 0x8000, AFFINE_REF = 1 << 28;
const TAG = {
  translate: 0x01, affine: 0x02, clip: 0x04, radii: 0x05, placement: 0x06, font: 0x07, stops: 0x08, points: 0x09,
  glyphs: 0x0a, fill: 0x10, inkSkippingLine: 0x11, border: 0x12, dashedBorder: 0x13, sideBorder: 0x14, image: 0x16,
  textLine: 0x17, textShadow: 0x18, emphasisMark: 0x19, gradient: 0x1a, shadow: 0x1b, insetShadow: 0x1c,
  blurredFill: 0x1d, wave: 0x1e, polygon: 0x1f, frameEmbed: 0x20, order: 0x30,
};
const place = (w, it) => { w.u32(it.placement); w.f32(it.x); w.f32(it.y); w.f32(it.w); w.f32(it.h); };
// Each tag's record size and writer.
const RECORDS = {
  [TAG.translate]: [8, (w, m) => { w.f32(m[4]); w.f32(m[5]); }],
  [TAG.affine]: [24, (w, m) => { for (let k = 0; k < 6; k++) w.f32(m[k]); }],
  [TAG.clip]: [28, (w, c) => {
    w.u32(c.c.r.transform); w.u32(c.parent); w.f32(c.c.x); w.f32(c.c.y); w.f32(c.c.w); w.f32(c.c.h); w.u32(c.radii);
  }],
  [TAG.radii]: [32, (w, r) => { for (let k = 0; k < 8; k++) w.f32(r[k]); }],
  [TAG.placement]: [12, (w, p) => { w.u32(p.r.transform); w.u32(p.clip); w.f32(p.r.opacity); }],
  [TAG.font]: [12, (w, f) => { w.u32(f.family); w.f32(f.size); w.u16(Math.min(0xffff, Math.max(0, f.weight))); w.u8(f.style); w.u8(0); }],
  [TAG.stops]: [8, (w, s) => { w.u32(s.color); w.f32(s.offset); }],
  [TAG.glyphs]: [8, (w, g) => { w.f32(g.x); w.u8(g.c.length); w.u8(0); w.u16(0); }],
  [TAG.fill]: [28, (w, it) => { place(w, it); w.u32(it.color); w.u32(it.radii); }],
  [TAG.inkSkippingLine]: [28, (w, it) => { place(w, it); w.u32(it.color); w.u32(it.line.index); }],
  [TAG.border]: [40, (w, it) => {
    place(w, it); w.u32(it.radii); w.f32(it.width); w.u32(it.color); w.u32(it.background); w.u32(0);
  }],
  [TAG.dashedBorder]: [40, (w, it) => {
    place(w, it); w.u32(it.radii); w.f32(it.width); w.u32(it.color); w.u32(it.background); w.u32(it.dotted ? 1 : 0);
  }],
  [TAG.sideBorder]: [64, (w, it) => {
    place(w, it); w.u32(it.radii); for (const v of it.widths) w.f32(v); for (const c of it.colors) w.u32(c);
    w.u32(it.background); w.u32(0);
  }],
  [TAG.gradient]: [48, (w, it) => {
    place(w, it); for (const v of it.geometry) w.f32(v); w.u32(it.stopFirst); w.u32(it.stops.length);
    w.u8(it.shape); w.u8(0); w.u16(0);
  }],
  [TAG.shadow]: [48, (w, it) => {
    place(w, it); w.u32(it.color); w.u32(it.background); w.f32(it.blur); w.f32(it.dx); w.f32(it.dy); w.f32(it.spread);
    w.u32(it.radii);
  }],
  [TAG.insetShadow]: [44, (w, it) => {
    place(w, it); w.u32(it.color); w.f32(it.blur); w.f32(it.dx); w.f32(it.dy); w.f32(it.spread); w.u32(it.radii);
  }],
  [TAG.image]: [44, (w, it) => {
    place(w, it); w.u32(it.sourceIndex); w.u32(it.radii); w.f32(it.x); w.f32(it.y); w.f32(it.w); w.f32(it.h);
  }],
  [TAG.textLine]: [56, (w, it) => {
    place(w, it); w.u32(it.fontIndex); w.u32(it.color); w.u32(it.text); w.u32(it.glyphFirst); w.u32(it.glyphs.length);
    w.f32(it.letterSpacing); w.f32(it.wordSpacing); w.f32(it.stroke ?? 0); w.u32(it.mode);
  }],
  [TAG.textShadow]: [56, (w, it) => {
    place(w, it); w.u32(it.fontIndex); w.u32(it.color); w.u32(it.text); w.u32(it.glyphFirst); w.u32(it.glyphs.length);
    w.f32(it.letterSpacing); w.f32(it.wordSpacing); w.f32(it.blur); w.u32(it.mode);
  }],
  [TAG.emphasisMark]: [36, (w, it) => {
    place(w, it); w.u32(it.fontIndex); w.u32(it.color); w.u32(it.markIndex); w.u32(it.clusterIndex);
  }],
  [TAG.wave]: [32, (w, it) => { place(w, it); w.u32(it.color); w.f32(it.step); w.f32(it.amplitude); }],
  [TAG.points]: [8, (w, p) => { w.f32(p.x); w.f32(p.y); }],
  [TAG.blurredFill]: [28, (w, it) => { place(w, it); w.u32(it.color); w.f32(it.deviation); }],
  [TAG.polygon]: [32, (w, it) => { place(w, it); w.u32(it.color); w.u32(it.pointFirst); w.u32(it.points.length); }],
  [TAG.frameEmbed]: [28, (w, it) => { place(w, it); w.u32(it.frame); w.u32(it.visible ? 1 : 0); }],
  [TAG.order]: [12, (w, run) => { w.u8(0); w.u8(run.tag); w.u16(0); w.u32(run.first); w.u32(run.count); }],
};

// Writes a message: `sections` maps a tag to [index, record] pairs and to the table's length
// after the message; a delta's sections are patches, every record preceded by its index.
const writeMessage = (list, sections, delta, generation, base) => {
  let size = 28;
  for (const [tag, { rows }] of sections) size += 12 + rows.length * (RECORDS[tag][0] + (delta ? 4 : 0));
  const buffer = new ArrayBuffer(size), view = new DataView(buffer);
  let o = 0;
  const w = {
    f32: v => { view.setFloat32(o, finite(v), true); o += 4; },
    u32: v => { view.setUint32(o, v, true); o += 4; },
    u16: v => { view.setUint16(o, v, true); o += 2; },
    u8: v => { view.setUint8(o, v); o += 1; },
  };
  w.u32(MAGIC); w.u16(VERSION); w.u16(delta ? 1 : 0); w.u32(list.canvasColor); w.u32(list.frameCount);
  w.u32(generation); w.u32(base); w.u32(sections.size);
  for (const [tag, { rows, length }] of sections) {
    const [recordSize, write] = RECORDS[tag];
    const patch = delta && tag !== TAG.order;
    w.u16(patch ? tag | PATCH : tag); w.u16(recordSize + (patch ? 4 : 0)); w.u32(rows.length); w.u32(length);
    for (const [index, row] of rows) {
      if (patch) w.u32(index);
      write(w, row);
    }
  }
  return packBytes(buffer, o);
};

const isTranslation = m => m[0] === 1 && m[1] === 0 && m[2] === 0 && m[3] === 1;

// The whole list. Returns [payload, strings].
const encode = (list, generation) => {
  const strings = [], stringIndex = new Map();
  const string = s => {
    let i = stringIndex.get(s);
    if (i === undefined) { i = strings.length; strings.push(s); stringIndex.set(s, i); }
    return i;
  };
  const sections = new Map();
  const add = (tag, row) => {
    let section = sections.get(tag);
    if (!section) sections.set(tag, (section = { rows: [], length: 1 }));
    section.rows.push([section.length, row]);
    return section.length++;
  };
  const byValue = new Map();
  const shared = (tag, key, row) => {
    let i = byValue.get(key);
    if (i === undefined) byValue.set(key, (i = add(tag, row)));
    return i;
  };
  const radii = corners => (corners && corners.some(v => v > 0) ? shared(TAG.radii, `r${corners.join(',')}`, corners) : 0);
  const clipIndex = new Map();
  const clip = c => {
    if (!c) return 0;
    let i = clipIndex.get(c);
    if (i === undefined) clipIndex.set(c, (i = add(TAG.clip, { c, parent: clip(c.parent), radii: radii(c.corners) })));
    return i;
  };
  const placement = (r, c) => {
    let p = r.placements.find(p => p.c === c);
    if (!p) {
      const index = clip(c);
      p = { c, clip: index, index: r.transform === 0 && index === 0 && r.opacity === 1 && !r.animated ? 0 : -1 };
      if (p.index) p.index = add(TAG.placement, { r, clip: index });
      r.placements.push(p);
    }
    return p.index;
  };
  const animated = new Set(lastAnimations.values());
  for (const r of list.records) {
    r.animated = animated.has(r.el) || !!r.parent?.animated;
    r.ownsTransform = !!r.local;
    r.transform = !r.local ? (r.parent ? r.parent.transform : 0)
      : isTranslation(r.m) ? add(TAG.translate, r.m) : (AFFINE_REF | add(TAG.affine, r.m)) >>> 0;
    r.placements = [];
  }
  let run = null;
  for (const it of list.content) {
    // An element's own text is cut by its own overflow clip, and some items by a clip of their own.
    // Blurred text shadows are drawn only under a translation.
    if (it.tag === TAG.textShadow && it.r.transform & AFFINE_REF) continue;
    it.placement = placement(it.r, it.clip ?? (it.tag === TAG.textLine || it.inText ? it.r.childClip : it.r.clip));
    it.radii = radii(it.corners);
    if (it.tag === TAG.image) it.sourceIndex = string(it.source);
    if (it.tag === TAG.textLine || it.tag === TAG.textShadow || it.tag === TAG.emphasisMark) {
      const f = { ...it.font, family: string(it.font.family) };
      it.fontIndex = shared(TAG.font, `f${f.family}|${f.size}|${f.weight}|${f.style}`, f);
    }
    if (it.tag === TAG.textLine || it.tag === TAG.textShadow) {
      it.text = string(it.glyphs.map(g => g.c).join(''));
      it.glyphFirst = sections.get(TAG.glyphs)?.length ?? 1;
      for (const g of it.glyphs) add(TAG.glyphs, g);
    }
    if (it.tag === TAG.emphasisMark) {
      it.markIndex = string(it.mark);
      it.clusterIndex = string(it.cluster);
    }
    if (it.tag === TAG.gradient) {
      it.stopFirst = sections.get(TAG.stops)?.length ?? 1;
      for (const stop of it.stops) add(TAG.stops, stop);
    }
    if (it.tag === TAG.polygon) {
      it.pointFirst = sections.get(TAG.points)?.length ?? 1;
      for (const point of it.points) add(TAG.points, point);
    }
    const index = add(it.tag, it);
    it.index = index;
    if (run && run.tag === it.tag && run.first + run.count === index) run.count++;
    else add(TAG.order, (run = { tag: it.tag, first: index, count: 1 }));
  }
  list.lengths = {};
  for (const tag of [TAG.translate, TAG.affine, TAG.placement]) list.lengths[tag] = sections.get(tag)?.length ?? 1;
  return [writeMessage(list, sections, false, generation, 0), strings];
};

// A delta that patches the transforms and placements of `changed` records, or null when one of
// them now needs a placement it was not given or a clip of its own a new transform reference.
const encodeDelta = (list, changed, generation, base) => {
  const lengths = { ...list.lengths }, sections = new Map();
  const patch = (tag, index, row) => {
    let section = sections.get(tag);
    if (!section) sections.set(tag, (section = { rows: [] }));
    section.rows.push([index, row]);
  };
  for (const r of changed) {
    const before = r.transform;
    if (!r.local) {
      r.transform = r.parent ? r.parent.transform : 0;
      r.ownsTransform = false;
    } else {
      const tag = isTranslation(r.m) ? TAG.translate : TAG.affine;
      const ref = tag === TAG.affine ? AFFINE_REF : 0;
      if (r.ownsTransform && r.transform !== 0 && (r.transform & AFFINE_REF) === ref) {
        patch(tag, r.transform & ~AFFINE_REF, r.m);
      } else {
        const index = lengths[tag]++;
        patch(tag, index, r.m);
        r.transform = (ref | index) >>> 0;
        r.ownsTransform = true;
      }
    }
    if (r.transform !== before && r.ownsClip) return null;
    // Blurred text shadows are sent only under a translation, so they come and go with one.
    if (r.textShadows && (r.transform & AFFINE_REF) !== (before & AFFINE_REF)) return null;
    for (const p of r.placements) {
      if (p.index > 0) patch(TAG.placement, p.index, { r, clip: p.clip });
      else if (r.transform !== 0 || r.opacity !== 1) return null;
    }
  }
  for (const [tag, section] of sections) {
    section.rows.sort((a, b) => a[0] - b[0]);
    section.length = lengths[tag];
  }
  list.lengths = lengths;
  return [writeMessage(list, sections, true, generation, base), []];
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

// Returns [payload, strings, frameHandles, generation, base]. The payload is a whole list when
// `base` is empty and a delta against generation `base` otherwise; its strings are appended to
// those the host holds. frameHandles is empty without iframes. `whole` makes a full capture, for
// tests.
const capture = (held, whole) => {
  const { list, delta } = captureList(whole);
  const next = generation + 1;
  let result = delta && held === sentGeneration ? encodeDelta(list, delta, next, generation) : null;
  const base = result ? sentGeneration : '';
  result ??= encode(list, next);
  generation = next;
  sentGeneration = `${session}:${generation}`;
  const [payload, strings] = result;
  return [payload, strings, list.frameCount ? frameHandles() : [], sentGeneration, base];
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
