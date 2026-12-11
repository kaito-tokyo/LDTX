// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

// Audio capture for a web widget frame. It runs in the page world of every frame at document
// start, only when the host captures audio. Each AudioContext the page creates is a stream: its
// `destination` is a node that feeds a capture worklet instead of the speakers, and the worklet
// sends the stream to LDTX in chunks of interleaved stereo Float32 samples, numbered by the
// context's own sample clock. Media elements are routed into one capture context of the frame
// when they start playing. Cross-origin media without CORS is tainted, so it reaches LDTX as
// silence.
//
// WebKit throttles the audio rendering of a page that has played nothing audible for about 30 s,
// so each context also sends a constant 1e-6 signal (-120 dBFS) to the real destination. Contexts
// that start suspended are resumed when the host ticks the frame, which counts as a user gesture,
// unless the page suspended them itself.
(() => {
  const handler = window.webkit?.messageHandlers?.ldtxAudioCapture;
  const Native = window.AudioContext;
  if (!handler || !Native || Native.__ldtxAudio) return;

  const chunkFrames = 1024;
  const keepAliveLevel = 1e-6;
  const processorName = 'ldtx-audio-capture';
  const WorkletNode = window.AudioWorkletNode;
  const destinationOf = Object.getOwnPropertyDescriptor(BaseAudioContext.prototype, 'destination').get;
  const nativeResume = Native.prototype.resume;
  const nativeSuspend = Native.prototype.suspend;
  const nativeClose = Native.prototype.close;
  const nativeCreateMediaElementSource = Native.prototype.createMediaElementSource;
  const nativePlay = HTMLMediaElement.prototype.play;
  const nativePause = HTMLMediaElement.prototype.pause;
  const createObjectURL = URL.createObjectURL;
  const post = message => handler.postMessage(message);

  // The worklet numbers each chunk by the context frame of its first sample and sends silence
  // while nothing is connected, so a stream's frames stay contiguous while the page is quiet.
  const processor = `
    class Capture extends AudioWorkletProcessor {
      constructor() {
        super();
        this.samples = new Float32Array(${chunkFrames * 2});
        this.count = 0;
        this.first = 0;
      }
      process(inputs) {
        const input = inputs[0];
        const left = input[0];
        const right = input[1] || left;
        const frames = left ? left.length : 128;
        for (let i = 0; i < frames; i++) {
          if (this.count === 0) this.first = currentFrame + i;
          this.samples[2 * this.count] = left ? left[i] : 0;
          this.samples[2 * this.count + 1] = right ? right[i] : 0;
          if (++this.count === ${chunkFrames}) {
            this.port.postMessage({ first: this.first, samples: this.samples.buffer },
              [this.samples.buffer]);
            this.samples = new Float32Array(${chunkFrames * 2});
            this.count = 0;
          }
        }
        return true;
      }
    }
    registerProcessor('${processorName}', Capture);
  `;
  let moduleURL = null;
  const moduleURLOf = () =>
    moduleURL ??= createObjectURL(new Blob([processor], { type: 'text/javascript' }));

  const toBase64 = buffer => {
    const bytes = new Uint8Array(buffer);
    let text = '';
    for (let i = 0; i < bytes.length; i += 0x8000) {
      text += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
    }
    return btoa(text);
  };

  const streamPrefix = Math.random().toString(36).slice(2, 10);
  let nextStream = 0;
  const destinations = new WeakMap();
  const streams = new WeakMap();
  const pageSuspended = new WeakSet();
  const open = new Set();

  const attach = context => {
    const stream = `${streamPrefix}-${nextStream++}`;
    const real = destinationOf.call(context);
    const destination = context.createGain();
    for (const key of ['maxChannelCount']) {
      Object.defineProperty(destination, key, { get: () => real[key], configurable: true });
    }
    destinations.set(context, destination);
    streams.set(context, stream);
    open.add(context);

    const keepAlive = context.createConstantSource();
    keepAlive.offset.value = keepAliveLevel;
    keepAlive.connect(real);
    keepAlive.start();

    context.audioWorklet.addModule(moduleURLOf()).then(() => {
      if (context.state === 'closed') return;
      const node = new WorkletNode(context, processorName, {
        numberOfInputs: 1, numberOfOutputs: 0, channelCount: 2,
        channelCountMode: 'explicit', channelInterpretation: 'speakers',
      });
      node.port.onmessage = e => post({
        stream, first: e.data.first, rate: context.sampleRate, samples: toBase64(e.data.samples),
      });
      destination.connect(node);
    }, () => post({ stream, failed: 'worklet' }));
    nativeResume.call(context).catch(() => {});
  };

  class AudioContext extends Native {
    constructor(...args) {
      super(...args);
      attach(this);
    }
    get destination() {
      return destinations.get(this) ?? destinationOf.call(this);
    }
    createMediaElementSource(element) {
      routed.add(element);
      return nativeCreateMediaElementSource.call(this, element);
    }
    suspend() {
      pageSuspended.add(this);
      return nativeSuspend.call(this);
    }
    resume() {
      pageSuspended.delete(this);
      return nativeResume.call(this);
    }
    close() {
      if (open.delete(this)) post({ stream: streams.get(this), ended: true });
      return nativeClose.call(this);
    }
  }
  Object.defineProperty(AudioContext, '__ldtxAudio', { value: true });
  const define = (key, value) =>
    Object.defineProperty(window, key, { value, configurable: true, writable: true });
  define('AudioContext', AudioContext);
  if (window.webkitAudioContext) define('webkitAudioContext', AudioContext);

  // Media elements play into one capture context of the frame, created on the first play.
  const routed = new WeakSet();
  let mediaContext = null;
  const route = element => {
    if (!(element instanceof HTMLMediaElement) || routed.has(element)) return;
    try {
      mediaContext ??= new AudioContext();
      mediaContext.createMediaElementSource(element).connect(mediaContext.destination);
    } catch {
      routed.add(element);
    }
  };
  // WebKit sometimes stops a media element whose output goes through Web Audio right after a
  // seek, most often when a loop wraps: currentTime stops while the element still reports that it
  // is playing, with no waiting or stalled event, and seeking again does not start it. pause()
  // then play() does, so an element that makes no progress for a second of audio time while it
  // has data is restarted that way. Page time does not run on its own, so the audio clock of a
  // running context measures the second.
  const playing = new Map();
  const watch = element => {
    if (element instanceof HTMLMediaElement) playing.set(element, null);
  };
  const audioTime = () => {
    for (const context of open) {
      if (context.state === 'running') return context.currentTime;
    }
    return null;
  };
  const restartStalled = () => {
    const now = audioTime();
    if (now === null) return;
    for (const [element, last] of playing) {
      if (element.paused || element.ended) {
        playing.delete(element);
      } else if (!last || last.position !== element.currentTime || element.seeking
        || element.playbackRate === 0 || element.readyState < HTMLMediaElement.HAVE_FUTURE_DATA) {
        playing.set(element, { position: element.currentTime, since: now });
      } else if (now - last.since >= 1) {
        playing.set(element, null);
        nativePause.call(element);
        nativePlay.call(element).catch(() => {});
      }
    }
  };

  Object.defineProperty(HTMLMediaElement.prototype, 'play', {
    configurable: true, writable: true,
    value: function play(...args) {
      route(this);
      watch(this);
      return nativePlay.apply(this, args);
    },
  });
  // Autoplaying elements start without play(). The event does not bubble, but a capturing
  // listener on the window sees it for every element in the document.
  window.addEventListener('play', e => {
    route(e.target);
    watch(e.target);
  }, true);

  // The host's tick is a user gesture, so contexts the page did not suspend can start here.
  document.addEventListener('ldtx-tick', () => {
    for (const context of open) {
      if (context.state === 'closed') {
        open.delete(context);
        post({ stream: streams.get(context), ended: true });
      } else if (context.state !== 'running' && !pageSuspended.has(context)) {
        nativeResume.call(context).catch(() => {});
      }
    }
    restartStalled();
  });
})();
