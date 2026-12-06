// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

// Benchmark pages for Web Widget capture, built from `?case=<name>&n=<size>`. Each case isolates
// one cost that the analysis of capture.js predicted (README.md).
const latin = 'The quick brown fox jumps over the lazy dog. ';
const japanese = '吾輩は猫である。名前はまだ無い。どこで生れたかとんと見当がつかぬ。';
const repeat = (text, n) => text.repeat(Math.ceil(n / text.length)).slice(0, n);

const cases = {
  // One text node of n characters on one line: per-cluster rects within one long text box.
  line: n => `<div style="white-space:nowrap">${repeat(latin, n)}</div>`,
  'line-ja': n => `<div style="white-space:nowrap">${repeat(japanese, n)}</div>`,
  // The same characters as n / 10 elements of 10 characters each: short text boxes.
  spans: n => {
    let html = '<div style="white-space:nowrap">';
    for (let i = 0; i < n / 10; i++) html += `<span>${repeat(latin.slice(i % 10), 10)}</span>`;
    return html + '</div>';
  },
  // One text node of n characters wrapped in a narrow box: many lines in one node.
  wrap: n => `<div style="width:300px">${repeat(latin, n)}</div>`,
  // n boxes without text: the per-element cost.
  boxes: n => {
    let html = '';
    for (let i = 0; i < n; i++) {
      html += `<div style="position:absolute;left:${(i * 7) % 1200}px;top:${(i * 13) % 680}px;`
        + `width:20px;height:20px;background:rgb(${i % 256},80,160)"></div>`;
    }
    return html;
  },
  // n boxes with a transform: the cost of taking transforms off.
  transforms: n => {
    let html = '';
    for (let i = 0; i < n; i++) {
      html += `<div style="position:absolute;left:${(i * 7) % 1200}px;top:${(i * 13) % 680}px;`
        + `width:20px;height:20px;background:rgb(${i % 256},80,160);`
        + `transform:translate(${i % 5}px,${i % 3}px) rotate(${i % 30}deg)"></div>`;
    }
    return html;
  },
  // n boxes under display: none, next to 10 visible boxes: what pruning skips.
  hidden: n => cases.boxes(10) + `<div style="display:none">${cases.boxes(n)}</div>`,
  // A stream overlay: a ticker, an alert with a running animation, and a chat of n messages.
  overlay: n => {
    let html = '<style>@keyframes pulse{to{transform:scale(1.1)}}'
      + '.alert{position:absolute;left:400px;top:40px;padding:16px;border-radius:12px;'
      + 'background:rgba(20,20,40,.8);color:#fff;font:700 32px system-ui;'
      + 'animation:pulse 1s infinite alternate}'
      + '.chat{position:absolute;left:16px;bottom:16px;width:360px;font:16px system-ui;color:#fff}'
      + '.msg{margin:4px 0;padding:4px 8px;border-radius:6px;background:rgba(0,0,0,.5)}'
      + '.name{font-weight:700;color:#9cf;margin-right:6px}</style>'
      + `<div style="position:absolute;left:0;top:0;width:1280px;background:#222;color:#fff;`
      + `font:20px system-ui;white-space:nowrap">${repeat(latin, 120)}</div>`
      + '<div class="alert">New follower: someone!</div><div class="chat">';
    for (let i = 0; i < n; i++) {
      html += `<div class="msg"><span class="name">viewer${i}</span>${repeat(latin.slice(i % 20), 40)}</div>`;
    }
    return html + '</div>';
  },
};

// Builds the page for `name` and `n` into the body.
const build = (name, n) => {
  document.body.innerHTML = cases[name](n);
  return document.body.getElementsByTagName('*').length;
};
