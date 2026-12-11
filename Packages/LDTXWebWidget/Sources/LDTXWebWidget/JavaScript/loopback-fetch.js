// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

// Loopback fetch for a web widget frame. It runs in the page world of every frame at document
// start. WebKit blocks `http://localhost` from an `https` page as mixed content, so `fetch` calls
// to an http loopback URL are sent to LDTX, which decides natively whether they go and sends
// them without the page's Origin or cookies. Every other call goes to the page's own `fetch`
// unchanged. Only `fetch` is relayed: XMLHttpRequest, WebSocket, media elements and workers are
// not.
(() => {
  const handler = window.webkit?.messageHandlers?.ldtxLoopbackFetch;
  if (!handler || window.fetch.__ldtxLoopback) return;
  const pageFetch = window.fetch;

  const isLoopbackHTTP = url =>
    url.protocol === 'http:' &&
    (url.hostname === 'localhost' || url.hostname.endsWith('.localhost') ||
      url.hostname === '127.0.0.1' || url.hostname === '[::1]');

  const urlOf = input => {
    try {
      return new URL(input instanceof Request ? input.url : String(input), location.href);
    } catch {
      return null;
    }
  };

  const toBase64 = buffer => {
    const bytes = new Uint8Array(buffer);
    let text = '';
    for (let i = 0; i < bytes.length; i += 0x8000) {
      text += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
    }
    return btoa(text);
  };

  const fromBase64 = text => {
    const binary = atob(text);
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
    return bytes;
  };

  const loopbackFetch = async (input, init) => {
    const request = new Request(input, init);
    const signal = request.signal;
    const abortReason = () => signal.reason ?? new DOMException('The operation was aborted.', 'AbortError');
    if (signal.aborted) throw abortReason();
    const hasBody = request.method !== 'GET' && request.method !== 'HEAD';
    const body = hasBody ? toBase64(await request.arrayBuffer()) : null;
    const headers = [];
    request.headers.forEach((value, name) => headers.push([name, value]));

    const reply = await new Promise((resolve, reject) => {
      const onAbort = () => reject(abortReason());
      signal.addEventListener('abort', onAbort, { once: true });
      handler.postMessage({ url: request.url, method: request.method, headers, body })
        .then(resolve, error => reject(new TypeError(`Load failed: ${error?.message ?? error}`)))
        .finally(() => signal.removeEventListener('abort', onAbort));
    });

    const nullBody = request.method === 'HEAD' || [204, 205, 304].includes(reply.status);
    const response = new Response(nullBody ? null : fromBase64(reply.body), {
      status: reply.status,
      headers: reply.headers,
    });
    Object.defineProperty(response, 'url', { value: request.url });
    return response;
  };

  const fetch = function (input, init) {
    const url = urlOf(input);
    return url && isLoopbackHTTP(url) ? loopbackFetch(input, init) : pageFetch.call(window, input, init);
  };
  Object.defineProperty(fetch, '__ldtxLoopback', { value: true });
  Object.defineProperty(window, 'fetch', { value: fetch, configurable: true, writable: true });
})();
