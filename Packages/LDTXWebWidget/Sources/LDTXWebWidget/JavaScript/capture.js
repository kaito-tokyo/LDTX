// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

// Display list capture for a web widget frame. It runs in an isolated content world of every
// frame, so the page cannot see or replace it, and encodes the frame's DOM into the wire format
// described in LDTXWebWidgetWire.h.
(() => {
  if (window.__ldtxCapture) return;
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

  // Reads every element's layout with transforms taken off, so boxes and glyph positions are in
  // untransformed CSS pixels; each item carries the matrix accumulated from its own and its
  // ancestors' transforms. Transforms are taken off by a paused script animation of
  // transform: none on top of the element's effect stack, cancelled afterwards. Writing the style
  // instead would start CSS transitions, and transitions win over !important in the cascade.
  const extract = () => {
    const all = [document.documentElement, ...document.documentElement.querySelectorAll('*')];
    const before = new Map();
    for (const el of all) {
      const cs = getComputedStyle(el);
      before.set(el, { transform: cs.transform, origin: cs.transformOrigin, opacity: parseFloat(cs.opacity) });
    }
    const overrides = [];
    for (const el of all) {
      if (before.get(el).transform === 'none') continue;
      const a = el.animate([{ transform: 'none' }, { transform: 'none' }], { duration: 1, fill: 'both' });
      a.pause();
      a.currentTime = 0;
      overrides.push(a);
    }
    const items = [], frames = [], state = new Map();
    try {
      for (const el of all) {
        const parent = el.parentElement ? state.get(el.parentElement) : null;
        const cs = getComputedStyle(el);
        const r = el.getBoundingClientRect();
        const b = before.get(el);
        let m = parent ? parent.m : [1, 0, 0, 1, 0, 0];
        if (b.transform !== 'none') {
          const d = new DOMMatrix(b.transform);
          const [ox, oy] = b.origin.split(' ').map(px);
          const ax = r.x + ox, ay = r.y + oy;
          m = multiply(m, multiply([1, 0, 0, 1, ax, ay], multiply([d.a, d.b, d.c, d.d, d.e, d.f], [1, 0, 0, 1, -ax, -ay])));
        }
        const opacity = (parent ? parent.opacity : 1) * b.opacity;
        const hidden = (parent && parent.hidden) || cs.display === 'none';
        state.set(el, { m, opacity, hidden });
        const insetLeft = px(cs.borderLeftWidth) + px(cs.paddingLeft);
        const insetTop = px(cs.borderTopWidth) + px(cs.paddingTop);
        const contentWidth = el.clientWidth - px(cs.paddingLeft) - px(cs.paddingRight);
        const contentHeight = el.clientHeight - px(cs.paddingTop) - px(cs.paddingBottom);
        if (el.localName === 'iframe') {
          frames.push({ m, x: r.x + insetLeft, y: r.y + insetTop, w: contentWidth, h: contentHeight, opacity,
            visible: !hidden && cs.visibility === 'visible' });
        }
        if (hidden || cs.visibility !== 'visible') continue;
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
        for (const n of el.childNodes) {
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
    const rootColor = getComputedStyle(document.documentElement).backgroundColor;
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
  const frameHandles = () => [...document.querySelectorAll('iframe')]
    .map(f => (f.contentWindow ? window.webkit.createJSHandle(f.contentWindow) : null));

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
})();
