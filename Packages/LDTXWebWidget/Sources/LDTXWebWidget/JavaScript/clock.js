// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

// Virtual clock for a web widget frame. It runs in the page world of every frame at document
// start, so the page's own clock never advances: the host calls `__ldtxTick(t)` once per output
// frame with the frame's time in milliseconds since the page loaded.
//
// rAF, timers, performance.now, Date.now and page visibility are replaced. CSS animations,
// transitions and script animations are driven by writing their start times, and their events
// are dispatched here, because WebKit sends them from a rendering update that does not run while
// the view is hidden. WebKit's own (trusted) copies of those events are swallowed, so a page sees
// one copy whether or not WebKit's rendering update runs.
(() => {
  if (window.__ldtxTick) return;
  let now = 0;
  const dateBase = Date.now();
  const define = (o, k, v) => Object.defineProperty(o, k, { value: v, configurable: true, writable: true });
  define(performance, 'now', () => now);
  define(Date, 'now', () => dateBase + now);

  const rafs = new Map();
  let nextRaf = 1;
  define(window, 'requestAnimationFrame', cb => { const id = nextRaf++; rafs.set(id, cb); return id; });
  define(window, 'cancelAnimationFrame', id => { rafs.delete(id); });
  const timers = new Map();
  let nextTimer = 1;
  const addTimer = (cb, ms, args, repeat) => {
    const id = nextTimer++, delay = Math.max(0, Number(ms) || 0);
    timers.set(id, { at: now + delay, delay: repeat ? Math.max(delay, 1) : delay, cb, args, repeat });
    return id;
  };
  define(window, 'setTimeout', (cb, ms, ...args) => addTimer(cb, ms, args, false));
  define(window, 'setInterval', (cb, ms, ...args) => addTimer(cb, ms, args, true));
  define(window, 'clearTimeout', id => { timers.delete(id); });
  define(window, 'clearInterval', id => { timers.delete(id); });

  Object.defineProperty(Document.prototype, 'visibilityState', { get: () => 'visible', configurable: true });
  Object.defineProperty(Document.prototype, 'hidden', { get: () => false, configurable: true });
  for (const type of ['visibilitychange', 'animationstart', 'animationiteration', 'animationend',
    'animationcancel', 'transitionrun', 'transitionstart', 'transitionend', 'transitioncancel']) {
    window.addEventListener(type, e => { if (e.isTrusted) e.stopImmediatePropagation(); }, true);
  }

  // Each tracked animation keeps its virtual start and the phase and iteration it was last in.
  const tracked = new Map();
  const errors = [];
  const isTransition = a => typeof CSSTransition !== 'undefined' && a instanceof CSSTransition;
  const isCSS = a => isTransition(a) || (typeof CSSAnimation !== 'undefined' && a instanceof CSSAnimation);
  const phaseOf = timing => {
    if (timing.localTime == null) return 'idle';
    if (timing.localTime < timing.delay) return 'before';
    return timing.localTime < timing.delay + timing.activeDuration ? 'active' : 'after';
  };
  const fire = (a, kind, elapsed) => {
    const target = a.effect && a.effect.target;
    if (!target) return;
    const pseudoElement = a.effect.pseudoElement || '';
    target.dispatchEvent(isTransition(a)
      ? new TransitionEvent('transition' + kind, { bubbles: true, propertyName: a.transitionProperty,
        elapsedTime: elapsed / 1000, pseudoElement })
      : new AnimationEvent('animation' + kind, { bubbles: true, animationName: a.animationName,
        elapsedTime: elapsed / 1000, pseudoElement }));
  };
  const sync = sendEvents => {
    const timeline = document.timeline.currentTime;
    for (const a of document.getAnimations()) {
      if (tracked.has(a)) continue;
      tracked.set(a, { start: now, phase: 'new', iteration: 0, finished: false });
      if (isTransition(a)) fire(a, 'run', 0);
    }
    // Every animation's state is read before any start time is written, and every start time is
    // written before events are sent: a read after a write updates all animations, so
    // interleaving them costs time quadratic in the number of animations. Events then see every
    // animation at the new time, as in a rendering update.
    const running = [];
    for (const [a, s] of tracked) {
      const state = a.playState;
      if (state === 'idle') { tracked.delete(a); continue; }
      if (state !== 'paused') running.push([a, (now - s.start) * a.playbackRate]);
    }
    for (const [a, elapsed] of running) {
      if (timeline != null) a.startTime = timeline - elapsed; else a.currentTime = elapsed;
    }
    for (const [a, s] of tracked) {
      // A handler of an earlier event may have cancelled this animation.
      if (a.playState === 'idle') { tracked.delete(a); continue; }
      const finished = a.playState === 'finished';
      if (sendEvents && finished && !s.finished) {
        a.dispatchEvent(new AnimationPlaybackEvent('finish',
          { currentTime: a.currentTime, timelineTime: document.timeline.currentTime }));
      }
      s.finished = finished;
      if (!sendEvents || !isCSS(a) || !a.effect) continue;
      const timing = a.effect.getComputedTiming();
      const phase = phaseOf(timing);
      const iteration = timing.currentIteration ?? s.iteration;
      if ((s.phase === 'new' || s.phase === 'before') && (phase === 'active' || phase === 'after')) {
        fire(a, 'start', 0);
      } else if (phase === 'active' && s.phase === 'active' && iteration > s.iteration && !isTransition(a)) {
        fire(a, 'iteration', iteration * (timing.duration || 0));
      }
      if (phase === 'after' && s.phase !== 'after') fire(a, 'end', timing.activeDuration);
      if (s.phase !== 'new' || phase !== 'before') s.phase = phase;
      s.iteration = iteration;
      if (phase === 'after' && finished && timing.fill !== 'forwards' && timing.fill !== 'both') tracked.delete(a);
    }
  };
  const run = (cb, args) => {
    try {
      if (typeof cb === 'function') cb(...args); else (0, eval)(String(cb));
    } catch (e) {
      if (errors.length < 16) errors.push(String(e && e.stack || e));
    }
  };

  // Runs due timers in time order, then animation updates and events, then rAF callbacks, in the
  // order of the HTML rendering update. A microtask checkpoint follows each callback. Returns the
  // errors thrown by callbacks during this tick.
  const tick = async t => {
    errors.length = 0;
    if (!(t >= now)) t = now;
    for (;;) {
      let next = null;
      for (const [id, timer] of timers) {
        if (timer.at <= t && (!next || timer.at < next[1].at)) next = [id, timer];
      }
      if (!next) break;
      const [id, timer] = next;
      now = Math.max(now, timer.at);
      if (timer.repeat) timer.at += timer.delay; else timers.delete(id);
      run(timer.cb, timer.args);
      await null;
    }
    now = t;
    sync(true);
    const callbacks = [...rafs.values()];
    rafs.clear();
    for (const cb of callbacks) { run(cb, [t]); await null; }
    sync(false);
    return [...errors];
  };
  Object.defineProperty(window, '__ldtxTick', {
    configurable: false, writable: false, enumerable: false, value: tick,
  });
  // The capture world ticks this frame in the same call that captures it: it dispatches
  // `ldtx-tick` with the time on the document, this listener accepts it by cancelling the event,
  // and `ldtx-ticked` carries the errors back. Events reach listeners in every world, and their
  // details cross between worlds. The page can see and send these events too, but it can already
  // call __ldtxTick, and faking them changes only its own frames.
  document.addEventListener('ldtx-tick', e => {
    e.preventDefault();
    tick(Number(e.detail)).then(errors => {
      document.dispatchEvent(new CustomEvent('ldtx-ticked', { detail: errors }));
    });
  });
})();
