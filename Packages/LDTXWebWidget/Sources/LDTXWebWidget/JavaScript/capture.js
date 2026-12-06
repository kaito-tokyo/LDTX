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

// Reads every element's layout with transforms taken off, so boxes and glyph positions are in
// untransformed CSS pixels; each item carries the matrix accumulated from its own and its
// ancestors' transforms. Transforms are taken off by a paused script animation of
// transform: none on top of the element's effect stack, cancelled afterwards. Writing the style
// instead would start CSS transitions, and transitions win over !important in the cascade.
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
    before.set(el, { transform: cs.transform, origin: cs.transformOrigin, opacity: parseFloat(cs.opacity) });
    el = walker.nextNode();
  }
  const overrides = [];
  for (const [el, b] of before) {
    if (!b || b.transform === 'none') continue;
    const a = el.animate([{ transform: 'none' }, { transform: 'none' }], { duration: 1, fill: 'both' });
    a.pause();
    a.currentTime = 0;
    overrides.push(a);
  }
  const items = [], frames = [], state = new Map();
  try {
    for (const [el, b] of before) {
      if (!b) {
        frames.push(hiddenFrame);
        continue;
      }
      const parent = el.parentElement ? state.get(el.parentElement) : null;
      const cs = getComputedStyle(el);
      const r = el.getBoundingClientRect();
      let m = parent ? parent.m : [1, 0, 0, 1, 0, 0];
      if (b.transform !== 'none') {
        const d = new DOMMatrix(b.transform);
        const [ox, oy] = b.origin.split(' ').map(px);
        const ax = r.x + ox, ay = r.y + oy;
        m = multiply(m, multiply([1, 0, 0, 1, ax, ay], multiply([d.a, d.b, d.c, d.d, d.e, d.f], [1, 0, 0, 1, -ax, -ay])));
      }
      const opacity = (parent ? parent.opacity : 1) * b.opacity;
      state.set(el, { m, opacity });
      const insetLeft = px(cs.borderLeftWidth) + px(cs.paddingLeft);
      const insetTop = px(cs.borderTopWidth) + px(cs.paddingTop);
      const contentWidth = el.clientWidth - px(cs.paddingLeft) - px(cs.paddingRight);
      const contentHeight = el.clientHeight - px(cs.paddingTop) - px(cs.paddingBottom);
      if (el.localName === 'iframe') {
        frames.push({ m, x: r.x + insetLeft, y: r.y + insetTop, w: contentWidth, h: contentHeight, opacity,
          visible: cs.visibility === 'visible' });
      }
      if (cs.visibility !== 'visible') continue;
      const base = { m, x: r.x, y: r.y, w: r.width, h: r.height, opacity };
      const root = el === document.documentElement || el === document.body;
      if (!root && r.width > 0 && r.height > 0) {
        items.push({ ...base, kind: 0, fill: cs.backgroundColor, radius: px(cs.borderTopLeftRadius),
          borderWidth: cs.borderTopStyle === 'none' ? 0 : px(cs.borderTopWidth), border: cs.borderTopColor });
      }
      if (el.localName === 'img' && el.complete) {
        items.push({ ...base, kind: 1, x: r.x + insetLeft, y: r.y + insetTop, w: contentWidth, h: contentHeight,
          source: el.currentSrc, radius: Math.max(0, px(cs.borderTopLeftRadius) - px(cs.borderTopWidth)) });
      }
      const font = { family: cs.fontFamily, size: px(cs.fontSize), weight: parseInt(cs.fontWeight) || 400,
        italic: cs.fontStyle !== 'normal' };
      for (let n = el.firstChild; n; n = n.nextSibling) {
        if (n.nodeType !== 3 || !n.data.trim()) continue;
        const range = document.createRange();
        let line = null, i = 0;
        for (const ch of clusters(n.data)) {
          range.setStart(n, i);
          range.setEnd(n, i + ch.length);
          i += ch.length;
          // White space that survives collapsing is kept as a space, so the rasterizer lays out
          // the line with its advance; collapsed white space has no rect. A line never starts
          // with white space, and white space does not widen it.
          const space = /^\s+$/.test(ch);
          if (space && !line) continue;
          const rects = range.getClientRects();
          if (!rects.length) continue;
          const rc = rects[rects.length - 1];
          if (space) {
            if (rc.width > 0 && Math.abs(rc.top - line.y) <= 0.5) line.glyphs.push({ c: ' ', x: rc.left });
            continue;
          }
          if (!line || Math.abs(rc.top - line.y) > 0.5) {
            line = { ...base, kind: 2, x: rc.left, y: rc.top, w: 0, h: rc.height, font, fill: cs.color, glyphs: [] };
            items.push(line);
          }
          line.glyphs.push({ c: ch, x: rc.left });
          line.w = rc.right - line.x;
        }
      }
    }
  } finally {
    for (const a of overrides) a.cancel();
  }
  const transparent = c => c === 'rgba(0, 0, 0, 0)' || c === 'transparent';
  const rootColor = root ? getComputedStyle(root).backgroundColor : 'transparent';
  const canvasColor = transparent(rootColor) && document.body ? getComputedStyle(document.body).backgroundColor : rootColor;
  return { items, frames, canvasColor };
};

const MAGIC = 0x3157574c, VERSION = 1, NO_STRING = 0xffffffff;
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
    capacity += 72;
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
    if (it.kind === 0) { u32(string(it.fill)); f32(it.radius); f32(it.borderWidth); u32(string(it.border)); }
    else if (it.kind === 1) { u32(string(it.source)); f32(it.radius); }
    else {
      u32(string(it.font.family)); f32(it.font.size); u16(Math.min(0xffff, Math.max(0, it.font.weight)));
      u8(it.font.italic ? 1 : 0); u32(string(it.fill));
      let text = '';
      for (const g of it.glyphs) text += g.c;
      u32(string(text)); u32(it.glyphs.length);
      for (const g of it.glyphs) { f32(g.x); u8(g.c.length); }
    }
  }
  // The bytes travel as a string of UTF-16 code units, the cheapest binary-safe value that
  // callAsyncJavaScript returns. An odd length is padded with one zero byte.
  const units = new Uint16Array(buffer, 0, (o + 1) >> 1);
  let payload = '';
  for (let i = 0; i < units.length; i += 8192) payload += String.fromCharCode.apply(null, units.subarray(i, i + 8192));
  return [payload, o, strings];
};

// One JS handle per iframe element in document order, null when it has no window.
const frameHandles = () => {
  const handles = [];
  forEachIframe(document.documentElement, f => {
    handles.push(f.contentWindow ? window.webkit.createJSHandle(f.contentWindow) : null);
  });
  return handles;
};

// Returns the frame handles alone, for ticking child frames without capturing them.
Object.defineProperty(window, '__ldtxFrames', { configurable: false, writable: false, value: frameHandles });

// Returns [payload, byteLength, strings, frameHandles]. frameHandles is empty without iframes.
Object.defineProperty(window, '__ldtxCapture', {
  configurable: false, writable: false,
  value: () => {
    const list = extract();
    const result = encode(list);
    result.push(list.frames.length ? frameHandles() : []);
    return result;
  },
});

if (window === window.top) {
  const ready = () => window.webkit.messageHandlers.ldtxWebWidgetReady.postMessage(true);
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', ready); else ready();
}
