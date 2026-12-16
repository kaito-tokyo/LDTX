// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

// Captures text blocks for the spike in Packages/LDTXWebWidget/Sources/LDTXWebWidget/docs/web-widget-text.md: each block's lines as WebKit
// broke them, each line's segments with computed styles, and the baselines WebKit used. It does
// not probe every character: line boundaries inside a text node are found by binary search.
(() => {
  const stats = { charProbes: 0, textNodes: 0 };
  const canvas = document.createElement('canvas').getContext('2d');
  const ascentCache = new Map();

  const isInline = (display) => display === 'inline' || display === 'contents';
  const blockOf = (element) => {
    while (element && isInline(getComputedStyle(element).display)) element = element.parentElement;
    return element;
  };
  const fontString = (cs) =>
    `${cs.fontStyle} ${cs.fontWeight} ${cs.fontSize} ${cs.fontFamily}`;
  // The ascent WebKit uses for a text box: its content area starts this far above the baseline.
  const ascentOf = (cs) => {
    const key = fontString(cs);
    if (!ascentCache.has(key)) {
      canvas.font = key;
      const m = canvas.measureText('x');
      ascentCache.set(key, { ascent: m.fontBoundingBoxAscent, descent: m.fontBoundingBoxDescent });
    }
    return ascentCache.get(key);
  };

  const charRect = (node, offset) => {
    stats.charProbes++;
    const range = document.createRange();
    range.setStart(node, offset);
    range.setEnd(node, offset + 1);
    const rect = [...range.getClientRects()].find((r) => r.width > 0 || r.height > 0);
    return rect || null;
  };
  // The fragment index of the first rendered character at or after `offset`, or -1.
  const fragmentAt = (node, offset, fragments) => {
    for (let i = offset; i < node.data.length; i++) {
      const r = charRect(node, i);
      if (!r || r.width === 0) continue;
      const cx = r.left + r.width / 2, cy = r.top + r.height / 2;
      const index = fragments.findIndex((f) =>
        cx >= f.left - 0.5 && cx <= f.right + 0.5 && cy >= f.top - 0.5 && cy <= f.bottom + 0.5);
      if (index >= 0) return index;
    }
    return -1;
  };
  // Splits a text node into per-fragment character ranges by binary search.
  const splitNode = (node, fragments) => {
    const starts = [0];
    for (let k = 1; k < fragments.length; k++) {
      let lo = starts[k - 1], hi = node.data.length;
      while (lo < hi) {
        const mid = (lo + hi) >> 1;
        const index = fragmentAt(node, mid, fragments);
        if (index === -1 || index >= k) hi = mid; else lo = mid + 1;
      }
      starts.push(lo);
    }
    return fragments.map((f, k) => ({ start: starts[k], end: k + 1 < starts.length ? starts[k + 1] : node.data.length, rect: f }));
  };

  const transform = (text, cs, lang) => {
    switch (cs.textTransform) {
      case 'uppercase': return text.toLocaleUpperCase(lang || undefined);
      case 'lowercase': return text.toLocaleLowerCase(lang || undefined);
      case 'capitalize': return text.replace(/(^|\s)(\S)/g, (m, a, b) => a + b.toLocaleUpperCase(lang || undefined));
      default: return text;
    }
  };
  // text-decoration-line is not inherited: decorations come from the nearest decorating
  // ancestor inside the block, with that ancestor's color, thickness and offset.
  const decorationOf = (element, block) => {
    for (let e = element; e; e = e.parentElement) {
      const cs = getComputedStyle(e);
      if (cs.textDecorationLine !== 'none') {
        return {
          line: cs.textDecorationLine, color: cs.textDecorationColor,
          style: cs.textDecorationStyle, thickness: cs.textDecorationThickness,
          offset: cs.textUnderlineOffset, fontSize: parseFloat(cs.fontSize),
          ascent: ascentOf(cs).ascent, descent: ascentOf(cs).descent,
        };
      }
      if (e === block) break;
    }
    return null;
  };
  const collapses = (ws) => !(ws.startsWith('pre') && ws !== 'pre-line') && ws !== 'break-spaces';

  // Fragments on one line, such as the runs of mixed-direction text, become one rect per line.
  const mergeByLine = (rects) => {
    const lines = [];
    for (const r of rects) {
      const line = lines.find((l) => Math.abs(l.top - r.top) < 0.5 && Math.abs(l.bottom - r.bottom) < 0.5);
      if (line) {
        line.left = Math.min(line.left, r.left); line.right = Math.max(line.right, r.right);
      } else {
        lines.push({ left: r.left, right: r.right, top: r.top, bottom: r.bottom });
      }
    }
    return lines;
  };

  const blocks = new Map();
  const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT, {
    acceptNode: (n) => n.nodeType === Node.TEXT_NODE || n.tagName === 'IMG'
      ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_SKIP,
  });
  let node;
  while ((node = walker.nextNode())) {
    const isImage = node.nodeType === Node.ELEMENT_NODE;
    const parent = isImage ? node.parentElement : node.parentElement;
    const cs = getComputedStyle(parent);
    if (cs.display === 'none' || cs.visibility !== 'visible') continue;
    const block = blockOf(parent);
    if (!blocks.has(block)) blocks.set(block, []);
    if (isImage) {
      // An atomic inline: its margin box takes room in the line, and it is painted at its rect.
      const ics = getComputedStyle(node);
      const r = node.getBoundingClientRect();
      const ml = parseFloat(ics.marginLeft) || 0, mr = parseFloat(ics.marginRight) || 0;
      blocks.get(block).push({
        node, parent, cs, start: 0, end: 1, image: {
          x: r.left, y: r.top, w: r.width, h: r.height, marginLeft: ml, marginRight: mr,
          color: node.dataset.color || '#888',
        },
        rect: { left: r.left - ml, right: r.right + mr, top: r.top, bottom: r.bottom },
      });
      continue;
    }
    stats.textNodes++;
    const range = document.createRange();
    range.selectNodeContents(node);
    const fragments = mergeByLine([...range.getClientRects()].filter((r) => r.width > 0));
    if (!fragments.length) continue;
    const pieces = fragments.length === 1
      ? [{ start: 0, end: node.data.length, rect: fragments[0] }]
      : splitNode(node, fragments);
    for (const piece of pieces) blocks.get(block).push({ node, parent, cs, ...piece });
  }

  const result = [];
  for (const [block, pieces] of blocks) {
    const bcs = getComputedStyle(block);
    const br = block.getBoundingClientRect();
    const pad = (s) => parseFloat(s) || 0;
    const content = {
      x: br.left + pad(bcs.borderLeftWidth) + pad(bcs.paddingLeft),
      y: br.top + pad(bcs.borderTopWidth) + pad(bcs.paddingTop),
      w: block.clientWidth - pad(bcs.paddingLeft) - pad(bcs.paddingRight),
      h: block.clientHeight - pad(bcs.paddingTop) - pad(bcs.paddingBottom),
    };
    // A new line starts where a fragment begins left of where the previous one ended, lower down.
    const lines = [];
    let current = null, prev = null;
    for (const p of pieces) {
      if (!current || (p.rect.left < prev.rect.right - 1 && p.rect.top > prev.rect.top + 0.5)) {
        current = { segments: [] };
        lines.push(current);
      }
      current.segments.push(p);
      prev = p;
    }
    const outLines = lines.map((line) => {
      const segments = [];
      let text = '';
      for (const p of line.segments) {
        if (p.image) {
          const m = ascentOf(p.cs);
          segments.push({
            text: '\uFFFC', image: p.image,
            left: p.rect.left, right: p.rect.right, top: p.rect.top, bottom: p.rect.bottom,
            baseline: p.rect.bottom, fontFamily: p.cs.fontFamily, fontSize: parseFloat(p.cs.fontSize),
            fontWeight: parseInt(p.cs.fontWeight) || 400, italic: p.cs.fontStyle !== 'normal',
            color: p.cs.color, letterSpacing: p.cs.letterSpacing, verticalAlign: 'image',
            spikeFont: null, fillColor: p.cs.webkitTextFillColor, strokeWidth: 0,
            strokeColor: p.cs.webkitTextStrokeColor, paintOrder: 'normal', textShadow: 'none',
            decoration: null, textAutospace: p.cs.textAutospace || 'normal',
          });
          text += '\uFFFC';
          continue;
        }
        let s = p.node.data.slice(p.start, p.end);
        if (collapses(p.cs.whiteSpace)) {
          s = s.replace(/[ \t\n\r]+/g, ' ');
          if ((text.endsWith(' ') || text === '') && s.startsWith(' ')) s = s.slice(1);
        }
        s = transform(s, p.cs, p.parent.closest('[lang]')?.lang);
        if (!s.length) continue;
        const m = ascentOf(p.cs);
        segments.push({
          text: s,
          left: p.rect.left, right: p.rect.right, top: p.rect.top, bottom: p.rect.bottom,
          baseline: p.rect.top + m.ascent,
          fontFamily: p.cs.fontFamily, fontSize: parseFloat(p.cs.fontSize),
          fontWeight: parseInt(p.cs.fontWeight) || 400, italic: p.cs.fontStyle !== 'normal',
          color: p.cs.color, letterSpacing: p.cs.letterSpacing, verticalAlign: p.cs.verticalAlign,
          spikeFont: p.parent.closest('[data-spike-font]')?.dataset.spikeFont || null,
          fillColor: p.cs.webkitTextFillColor, strokeWidth: parseFloat(p.cs.webkitTextStrokeWidth) || 0,
          strokeColor: p.cs.webkitTextStrokeColor, paintOrder: p.cs.paintOrder,
          textShadow: p.cs.textShadow, decoration: decorationOf(p.parent, blockOf(p.parent)),
          textAutospace: p.cs.textAutospace || 'normal',
        });
        text += s;
      }
      // Trailing collapsible white space hangs; it is not part of the measured line.
      const last = segments[segments.length - 1];
      if (last && !last.image && collapses(line.segments[line.segments.length - 1].cs.whiteSpace)) {
        last.text = last.text.replace(/ +$/, '');
        if (!last.text.length) segments.pop();
      }
      const root = segments.find((s) => s.verticalAlign === 'baseline') || segments[0];
      return {
        segments,
        baseline: root ? root.baseline : 0,
        left: Math.min(...line.segments.map((p) => p.rect.left)),
        right: Math.max(...line.segments.map((p) => p.rect.right)),
        top: Math.min(...line.segments.map((p) => p.rect.top)),
        bottom: Math.max(...line.segments.map((p) => p.rect.bottom)),
      };
    }).filter((l) => l.segments.length);
    result.push({
      tag: block.tagName.toLowerCase() + (block.id ? '#' + block.id : ''),
      textOverflow: bcs.textOverflow, overflowX: bcs.overflowX,
      content, textAlign: bcs.textAlign, direction: bcs.direction, lineHeight: bcs.lineHeight,
      lines: outLines,
    });
  }
  return JSON.stringify({ blocks: result, stats, width: innerWidth, height: innerHeight });
})()
