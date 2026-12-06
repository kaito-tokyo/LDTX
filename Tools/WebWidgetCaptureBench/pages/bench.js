// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

// Times capture.js on the current page. It runs in the same world as capture.js: the harness's
// isolated content world, or the page itself in Safari.
//
// WebKit coarsens performance.now() to 1 ms here, so each measurement repeats its work until at
// least `budget` ms pass and reports the time per repetition. Besides extract() and encode(),
// each stage of extract() is repeated on its own with the same DOM calls: reading computed
// styles, reading boxes, taking transforms off (with the style recalculation it causes), and
// reading the rect of every text cluster.

const benchTime = (budget, body) => {
  let count = 0;
  const start = performance.now();
  let elapsed = 0;
  do {
    body();
    count++;
    elapsed = performance.now() - start;
  } while (elapsed < budget);
  return elapsed / count;
};

// The elements extract() visits, in its order: display: none subtrees are skipped.
const benchElements = () => {
  const out = [];
  const root = document.documentElement;
  const walker = elements(root);
  for (let el = root; el; ) {
    if (getComputedStyle(el).display === 'none') {
      el = skipSubtree(walker);
      continue;
    }
    out.push(el);
    el = walker.nextNode();
  }
  return out;
};

// Options: budget in ms per measurement; dirty changes an inherited custom property on the root
// before every repetition, so every element's style is recomputed as on a page that changed.
const __ldtxBench = ({ budget = 200, dirty = false } = {}) => {
  let tick = 0;
  const touch = dirty
    ? () => document.documentElement.style.setProperty('--ldtx-bench', String(++tick))
    : () => {};
  for (let i = 0; i < 3; i++) encode(extract());

  const list = extract();
  const visited = benchElements();
  const transformed = visited.filter(el => getComputedStyle(el).transform !== 'none');
  const textNodes = [];
  for (const el of visited) {
    for (let n = el.firstChild; n; n = n.nextSibling) {
      if (n.nodeType === 3 && n.data.trim()) textNodes.push(n);
    }
  }
  let clusterCount = 0;
  for (const n of textNodes) clusterCount += clusters(n.data).length;

  const result = {
    elements: document.getElementsByTagName('*').length,
    visited: visited.length,
    transformed: transformed.length,
    textNodes: textNodes.length,
    clusters: clusterCount,
    items: list.items.length,
    bytes: encode(list)[1],
  };
  result.touchMs = benchTime(budget, touch);
  result.extractMs = benchTime(budget, () => { touch(); extract(); }) - result.touchMs;
  result.encodeMs = benchTime(budget, () => encode(list));
  result.styleMs = benchTime(budget, () => {
    touch();
    for (const el of visited) {
      const cs = getComputedStyle(el);
      cs.transform; cs.transformOrigin; cs.opacity; cs.display; cs.visibility; cs.color;
      cs.backgroundColor; cs.borderTopWidth; cs.fontFamily; cs.fontSize;
    }
  }) - result.touchMs;
  // The same styles plus every property that decides paint order (stacking contexts, paint
  // phases, flex and grid order), joined into one signature per frame as the display list's
  // Ordering Array would compare it.
  result.orderStyleMs = benchTime(budget, () => {
    touch();
    let signature = '';
    for (const el of visited) {
      const cs = getComputedStyle(el);
      cs.transform; cs.transformOrigin; cs.opacity; cs.display; cs.visibility; cs.color;
      cs.backgroundColor; cs.borderTopWidth; cs.fontFamily; cs.fontSize;
      signature += cs.position + cs.zIndex + cs.translate + cs.rotate + cs.scale + cs.perspective
        + cs.filter + cs.backdropFilter + cs.mixBlendMode + cs.isolation + cs.clipPath
        + cs.maskImage + cs.willChange + cs.contain + cs.containerType + cs.viewTransitionName
        + cs.float + cs.order + cs.transformStyle + cs.offsetPath + '|';
    }
    return signature;
  }) - result.touchMs;
  result.boxesMs = benchTime(budget, () => {
    touch();
    for (const el of visited) { el.getBoundingClientRect(); el.clientWidth; el.clientHeight; }
  }) - result.touchMs;
  // Taking transforms off and putting them back, then the style recalculation that the next
  // read forces.
  result.overridesMs = benchTime(budget, () => {
    const overrides = transformed.map(el => {
      const a = el.animate([{ transform: 'none' }, { transform: 'none' }], { duration: 1, fill: 'both' });
      a.pause();
      a.currentTime = 0;
      return a;
    });
    getComputedStyle(document.documentElement).opacity;
    document.documentElement.getBoundingClientRect();
    for (const a of overrides) a.cancel();
    getComputedStyle(document.documentElement).opacity;
    document.documentElement.getBoundingClientRect();
  });
  // Reading each transformed element's matrix, as rebuilding positions without overrides
  // needs: parsed from the computed string (six significant digits), or from Typed OM (double
  // precision).
  result.matrixStringMs = benchTime(budget, () => {
    touch();
    for (const el of transformed) new DOMMatrix(getComputedStyle(el).transform);
  }) - result.touchMs;
  result.matrixTypedMs = benchTime(budget, () => {
    touch();
    for (const el of transformed) el.computedStyleMap().get('transform').toMatrix();
  }) - result.touchMs;
  // The steps extract() takes per transformed element to rebuild its position, each repeated
  // on its own: reading its size, creating its Typed OM map, reading its transform origin and
  // transform there, and the whole own matrix with the individual transform properties.
  result.sizeMs = benchTime(budget, () => {
    touch();
    for (const el of transformed) borderBoxSize(getComputedStyle(el));
  }) - result.touchMs;
  result.typedMapMs = benchTime(budget, () => {
    touch();
    for (const el of transformed) el.computedStyleMap();
  }) - result.touchMs;
  result.typedOriginMs = benchTime(budget, () => {
    touch();
    for (const el of transformed) String(el.computedStyleMap().get('transform-origin'));
  }) - result.touchMs;
  result.typedTransformMs = benchTime(budget, () => {
    touch();
    for (const el of transformed) el.computedStyleMap().get('transform');
  }) - result.touchMs;
  result.ownMatrixMs = benchTime(budget, () => {
    touch();
    for (const el of transformed) ownAffine(el, getComputedStyle(el), 20, 20);
  }) - result.touchMs;
  result.textMs = benchTime(budget, () => {
    const range = document.createRange();
    for (const n of textNodes) {
      let i = 0;
      for (const ch of clusters(n.data)) {
        range.setStart(n, i);
        range.setEnd(n, i + ch.length);
        i += ch.length;
        range.getClientRects();
      }
    }
  });
  // The same text walk without the rects: segmentation, range updates and the loop itself.
  result.textWithoutRectsMs = benchTime(budget, () => {
    const range = document.createRange();
    for (const n of textNodes) {
      let i = 0;
      for (const ch of clusters(n.data)) {
        range.setStart(n, i);
        range.setEnd(n, i + ch.length);
        i += ch.length;
      }
    }
  });
  // One rect query per text node over its whole text, as a line-level capture would start.
  result.textWholeNodeMs = benchTime(budget, () => {
    const range = document.createRange();
    for (const n of textNodes) {
      range.selectNodeContents(n);
      range.getClientRects();
    }
  });
  return result;
};
