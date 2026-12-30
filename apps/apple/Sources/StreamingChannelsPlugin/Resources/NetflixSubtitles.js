// Runs at document start in the main frame of Scena's Netflix channel only.
// The only value passed back to the app is a short status code.
(() => {
  'use strict';
  if (window !== window.top || !['https://www.netflix.com', 'https://netflix.com'].includes(location.origin)) return;
  if (window.scenaNetflixSubtitles) return;

  const cache = new Map();
  const hooks = [];
  const lifetime = new AbortController();
  let phase = null;
  let episode = '';
  let nextProbe = 0;
  let request = null;
  let lines = [];
  let frame = 0;
  let overlay, upper, lower, sheet, host, scope;
  const nativeSelector = '.player-timedtext';
  const activeClass = 'scena-captions-active';
  const hostClass = 'scena-captions-host';

  function status(value) {
    if (value === phase) return;
    phase = value;
    try { window.webkit?.messageHandlers?.scenaNetflixStatus?.postMessage(value); } catch {}
  }

  function player() {
    const api = window.netflix?.appContext?.state?.playerApp?.getAPI?.()?.videoPlayer;
    const sessions = api?.getAllPlayerSessionIds?.() ?? [];
    const key = sessions.filter(s => /watch/i.test(s)).at(-1) ?? sessions.at(-1);
    return key ? api.getVideoPlayerBySessionId(key) : null;
  }

  function playingID() {
    const route = location.pathname.match(/^\/watch\/(\d{1,20})(?:\/|$)/);
    if (!route) return '';
    // Netflix may resume a different episode from the series URL. Prefetch order is unrelated.
    try {
      const id = String(player()?.getMovieId?.());
      if (/^\d{1,20}$/.test(id)) return id;
    } catch {}
    return route[1];
  }

  function subtitleURL(raw) {
    if (typeof raw !== 'string' || raw.length > 16384) return false;
    try {
      const u = new URL(raw);
      return u.protocol === 'https:' && !u.username && !u.password && !u.port &&
        /(^|\.)(nflxvideo\.net|nflxso\.net|nflxext\.com)$/.test(u.hostname);
    } catch { return false; }
  }

  function englishFiles(rows) {
    const urls = new Set();
    let found = false;
    for (const track of rows) {
      const lang = track?.bcp47 ?? track?.language?.bcp47 ?? track?.language;
      if (!/^en(-|$)/i.test(lang) || track.isNoneTrack || track.isForcedNarrative ||
          /forced/i.test(track.rawTrackType ?? track.trackType ?? '')) continue;
      found = true;
      const resources = track.ttDownloadables ?? track.downloadables ?? {};
      const files = Object.entries(resources).slice(0, 32).map(([key, file]) =>
        [file?.contentProfile ?? file?.profile ?? key, file]);
      files.sort(([a], [b]) => Number(/vtt/i.test(b)) - Number(/vtt/i.test(a)));
      for (const [profile, file] of files) {
        if (!/vtt|imsc|ttml|dfxp|^simplesdh$/i.test(profile) || /image|png|enc/i.test(profile)) continue;
        for (const item of Object.values(file?.urls ?? file?.downloadUrls ?? {}).slice(0, 8)) {
          const url = typeof item === 'string' ? item : item?.url;
          if (subtitleURL(url)) urls.add(url);
          if (urls.size === 4) return [...urls];
        }
      }
    }
    return found ? [...urls] : null;
  }

  function remember(id, rows) {
    if (!/^\d{1,20}$/.test(id) || !Array.isArray(rows) || rows.length > 200) return;
    const files = englishFiles(rows);
    const old = cache.get(id);
    if (old && ((!files?.length && old.files?.length) || old.files?.join('\n') === files?.join('\n'))) return;
    cache.delete(id);
    cache.set(id, {files, tried: false});
    const active = playingID();
    if (cache.size > 8) cache.delete([...cache.keys()].find(key => key !== active));
    if (id === active) schedule();
  }

  function observe(data, depth = 0) {
    if (!data || typeof data !== 'object' || depth > 3 || lifetime.signal.aborted) return;
    const tracks = data.timedtexttracks ?? data.textTracks;
    if (Array.isArray(tracks)) {
      remember(String(data.movieId ?? data.videoId ?? data.viewableId), tracks);
      return;
    }
    for (const field of ['result', 'manifest', 'data', 'value']) observe(data[field], depth + 1);
  }

  // Preserve the page's parser, reviver and response semantics. Only ask for additional
  // plain text profiles alongside the formats already requested by the player.
  function install(object, key, wrap) {
    const previous = object[key];
    const replacement = wrap(previous);
    object[key] = replacement;
    hooks.push(() => { if (object[key] === replacement) object[key] = previous; });
  }

  install(JSON, 'parse', parse => function(...args) {
    const value = Reflect.apply(parse, this, args);
    if (typeof args[0] === 'string' && /timedtexttracks|textTracks/.test(args[0])) {
      try { observe(value); } catch {}
    }
    return value;
  });
  install(JSON, 'stringify', stringify => function(...args) {
    const body = args[0];
    try {
      if (!lifetime.signal.aborted && typeof body?.url === 'string' &&
          /(?:^|\/)(?:licensedManifest|manifest)(?:[/?]|$)/i.test(body.url) &&
          Array.isArray(body.params?.profiles) && body.params.profiles.length < 1000) {
        const profiles = new Set(body.params.profiles);
        for (const name of ['webvtt-lssdh-ios8', 'imsc1.1', 'dfxp-ls-sdh', 'simplesdh']) profiles.add(name);
        args[0] = {...body, params: {...body.params, profiles: [...profiles]}};
      }
    } catch {}
    return Reflect.apply(stringify, this, args);
  });
  if (window.Response?.prototype.json) {
    install(Response.prototype, 'json', json => function(...args) {
      return Reflect.apply(json, this, args).then(data => {
        try { observe(data); } catch {}
        return data;
      });
    });
  }

  function parseCues(documentText) {
    const result = [];
    let ticks = 10000000, fps = 30;
    function seconds(value) {
      const unit = /^(\d+(?:\.\d+)?)(ms|s|m|h|f|t)$/.exec(value);
      if (unit) return +unit[1] * ({ms: 0.001, s: 1, m: 60, h: 3600, f: 1 / fps, t: 1 / ticks})[unit[2]];
      const clock = /^(?:(\d+):)?(\d\d):(\d\d)(?:[.,](\d+)|:(\d+(?:\.\d+)?))?$/.exec(value);
      if (!clock) return NaN;
      return +(clock[1] || 0) * 3600 + +clock[2] * 60 + +clock[3] +
        (clock[5] ? +clock[5] / fps : Number('0.' + (clock[4] || '0')));
    }
    function add(start, end, text) {
      text = text.trim();
      if (start >= 0 && end > start && Number.isFinite(end) && text && text.length <= 10000)
        result.push({start, end, text});
    }
    if (documentText.trimStart().startsWith('WEBVTT')) {
      // Use an inert template to decode entities. Only plain text ever reaches the overlay.
      const template = document.createElement('template');
      for (const part of documentText.replace(/\r/g, '').split(/\n[ \t]*\n+/)) {
        if (/^(?:NOTE|REGION|STYLE)\b/.test(part)) continue;
        const match = /^(\S+)\s+-->\s+(\S+)[^\n]*\n([\s\S]*)/m.exec(part);
        if (!match) continue;
        template.innerHTML = match[3].replace(/<br\s*\/?>/gi, '\n');
        add(seconds(match[1]), seconds(match[2]), template.content.textContent);
        if (result.length === 50000) break;
      }
    } else {
      if (/<!DOCTYPE/i.test(documentText)) return [];
      const xml = new DOMParser().parseFromString(documentText, 'application/xml');
      const root = xml.documentElement;
      if (root?.localName !== 'tt' || xml.querySelector('parsererror')) return [];
      const rate = name => Number(root.getAttributeNS('http://www.w3.org/ns/ttml#parameter', name) ||
                                  root.getAttribute('ttp:' + name));
      ticks = rate('tickRate') || ticks;
      fps = rate('frameRate') || fps;
      for (const br of Array.from(xml.getElementsByTagNameNS('*', 'br'))) br.replaceWith('\n');
      for (const p of xml.getElementsByTagNameNS('*', 'p')) {
        const start = seconds(p.getAttribute('begin'));
        const end = p.hasAttribute('end') ? seconds(p.getAttribute('end')) : start + seconds(p.getAttribute('dur'));
        add(start, end, p.textContent);
        if (result.length === 50000) break;
      }
    }
    return result.sort((a, b) => a.start - b.start);
  }

  async function readCaption(url, signal) {
    const response = await fetch(url, {signal, credentials: 'omit', redirect: 'error', cache: 'no-store',
                                       referrerPolicy: 'no-referrer'});
    if (!response.ok || (response.url && !subtitleURL(response.url))) throw Error('network');
    const limit = 8 * 1024 * 1024;
    if (Number(response.headers.get('Content-Length')) > limit) throw Error('format');
    if (!response.body) {
      const text = await response.text();
      if (text.length > limit) throw Error('format');
      return text;
    }
    const stream = response.body.getReader();
    const decoder = new TextDecoder();
    let count = 0, text = '';
    try {
      for (;;) {
        const chunk = await stream.read();
        if (chunk.done) return text + decoder.decode();
        count += chunk.value.byteLength;
        if (count > limit) {
          await stream.cancel();
          throw Error('format');
        }
        text += decoder.decode(chunk.value, {stream: true});
      }
    } finally { stream.releaseLock(); }
  }

  async function load(id, entry) {
    entry.tried = true;
    const task = new AbortController();
    request = task;
    status('waiting');
    let failure = 'network';
    try {
      for (const url of entry.files) {
        try {
          const signal = AbortSignal.any([task.signal, AbortSignal.timeout(10000)]);
          const text = await readCaption(url, signal);
          if (task.signal.aborted || id !== playingID()) return;
          const parsed = parseCues(text);
          if (!parsed.length) { failure = 'format'; continue; }
          lines = parsed;
          schedule();
          return;
        } catch (error) {
          if (task.signal.aborted) return;
          if (error.message === 'format') failure = 'format';
        }
      }
      if (id === playingID()) status(failure);
    } finally {
      if (request === task) request = null;
    }
  }

  // Both rows always reserve two lines. Blank cues do not change the anchor or reveal
  // Netflix's own moving caption layer for a frame during a DOM replacement.
  function mount(target, container) {
    if (host === target && scope === container && overlay?.isConnected && sheet?.isConnected) return;
    unmount();
    host = target;
    scope = container;
    sheet = document.createElement('style');
    sheet.textContent = `
      .scena-captions-host { position: relative !important; }
      .scena-captions-active .player-timedtext { opacity: 0 !important; }
      #scena-bilingual-subtitles {
        position: absolute; inset: auto 5% 12%; pointer-events: none; z-index: 2147483000;
        display: grid; grid-template-rows: repeat(2, 2.6em); gap: 0.2em;
        text-align: center; color: white; white-space: pre-line; overflow-wrap: anywhere;
        font: 600 clamp(18px, 2.4vw, 32px)/1.3 system-ui, sans-serif;
        text-shadow: 0 1px 3px black, 0 0 5px black;
      }
      #scena-chinese-subtitle { align-self: end; display: flex; flex-flow: column; align-items: center; }
      #scena-chinese-subtitle canvas { max-width: 100%; object-fit: contain; }
      #scena-english-subtitle { align-self: start; }
    `;
    (document.head ?? document.documentElement).append(sheet);
    if (getComputedStyle(host).position === 'static') host.classList.add(hostClass);
    overlay = document.createElement('div');
    overlay.id = 'scena-bilingual-subtitles';
    overlay.setAttribute('aria-live', 'off');
    upper = document.createElement('div');
    upper.id = 'scena-chinese-subtitle';
    lower = document.createElement('div');
    lower.id = 'scena-english-subtitle';
    lower.lang = 'en';
    overlay.append(upper, lower);
    host.append(overlay);
  }

  function unmount() {
    scope?.classList.remove(activeClass);
    host?.classList.remove(hostClass);
    overlay?.remove();
    sheet?.remove();
    host = scope = overlay = sheet = lower = upper = null;
  }

  function visible(el) {
    return el.getClientRects().length && getComputedStyle(el).visibility === 'visible';
  }

  function snapshot(container) {
    // Netflix can leave a hidden root behind when switching episodes.
    const root = [...container.querySelectorAll(nativeSelector)].findLast(visible);
    if (!root) return '';
    const text = root.innerText.trim().slice(0, 10000);
    if (text) return text;
    const images = [...root.querySelectorAll('img,canvas')].filter(visible);
    if (!images.length) return root.querySelector('svg, picture, video') ? null : '';
    if (images.length > 8 || images.some(image => {
      const w = image.naturalWidth ?? image.width, h = image.naturalHeight ?? image.height;
      return !w || !h || w > 4096 || h > 1080 || (image.tagName === 'IMG' && !image.complete);
    })) return null;
    return images;
  }

  function mirror(content) {
    if (typeof content === 'string') {
      if (upper.textContent !== content || upper.childElementCount) upper.textContent = content;
      return true;
    }
    // Copy only the rendered caption images, never the video or remote image URLs.
    const images = content;
    if (upper.childNodes.length !== images.length || upper.firstChild.tagName !== 'CANVAS') {
      upper.replaceChildren(...images.map(() => document.createElement('canvas')));
    }
    for (const [index, image] of images.entries()) {
      const width = image.naturalWidth ?? image.width;
      const height = image.naturalHeight ?? image.height;
      const copy = upper.children[index];
      if (copy.width !== width) copy.width = width;
      if (copy.height !== height) copy.height = height;
      const maxHeight = (2.6 / images.length) + 'em';
      if (copy.style.maxHeight !== maxHeight) copy.style.maxHeight = maxHeight;
      try {
        const ctx = copy.getContext('2d');
        ctx.globalCompositeOperation = 'copy';
        ctx.drawImage(image, 0, 0);
      } catch { return false; }
    }
    return true;
  }

  function englishAt(time) {
    let from = 0, to = lines.length;
    while (from < to) {
      const mid = (from + to) >> 1;
      if (lines[mid].start > time) to = mid;
      else from = mid + 1;
    }
    const active = new Set();
    for (let i = Math.max(0, from - 8); i < from; i++) {
      if (time < lines[i].end) active.add(lines[i].text);
    }
    return [...active].join('\n');
  }

  function draw(video) {
    const full = document.fullscreenElement;
    const parent = full && full.contains(video) && full !== video ? full : video.parentElement;
    if (!parent) { unmount(); return; }
    const container = video.closest('.watch-video') ?? document.body;
    const content = snapshot(container);
    if (content !== null) mount(parent, container);
    if (content === null || !mirror(content)) {
      // Unsupported caption image. Let Netflix continue drawing its own subtitles.
      unmount();
      status('format');
      return;
    }
    if (!scope.classList.contains(activeClass)) scope.classList.add(activeClass);
    status('ready');
    const english = englishAt(video.currentTime);
    const text = upper.textContent === english ? '' : english;
    if (lower.textContent !== text) lower.textContent = text;
  }

  function reset() {
    request?.abort();
    request = null;
    lines = [];
    nextProbe = 0;
    unmount();
  }

  function sync() {
    if (lifetime.signal.aborted) return;
    const id = playingID();
    if (episode !== id) {
      reset();
      episode = id;
      const cached = cache.get(id);
      if (cached) cached.tried = false;
      status(id ? 'waiting' : 'idle');
    }
    if (!id) return;
    const videos = [...document.querySelectorAll('video')].filter(visible);
    const video = videos.find(v => v.closest('.watch-video') && !v.paused) ??
                  videos.find(v => v.closest('.watch-video')) ?? videos.find(v => !v.paused) ?? videos[0];
    if (!video) { if (overlay) unmount(); return; }
    if (lines.length) { draw(video); return; }
    if (request) return;
    if (performance.now() >= nextProbe) {
      nextProbe = performance.now() + 2000;
      try {
        const tracks = player()?.getTimedTextTrackList?.();
        if (Array.isArray(tracks) && tracks.length && tracks.length <= 200 && englishFiles(tracks)?.length)
          remember(id, tracks);
      } catch {}
    }
    const entry = cache.get(id);
    if (!entry || entry.tried) return;
    if (!entry.files?.length) {
      entry.tried = true;
      status(entry.files ? 'format' : 'missing');
      return;
    }
    load(id, entry);
  }

  function schedule() {
    if (frame || lifetime.signal.aborted) return;
    frame = requestAnimationFrame(() => { frame = 0; sync(); });
  }

  // Only react to Netflix's caption content and root changes. Our own writes are ignored.
  const observer = new MutationObserver(records => {
    if (!lines.length) return;
    if (records.some(record => {
      const el = record.target.nodeType === 1 ? record.target : record.target.parentElement;
      if (el?.closest(nativeSelector)) return true;
      return [...record.addedNodes, ...record.removedNodes].some(node =>
        node.nodeType === 1 && (node.matches(nativeSelector) || node.querySelector(nativeSelector)));
    })) schedule();
  });
  observer.observe(document, {subtree: true, childList: true, characterData: true});
  const on = {capture: true, signal: lifetime.signal};
  for (const event of ['loadedmetadata', 'timeupdate', 'play', 'pause', 'seeked', 'fullscreenchange', 'pageshow']) {
    window.addEventListener(event, schedule, on);
  }
  // Poll for autoplay, player replacement and canvas updates without relying on DOM mutations.
  const timer = setInterval(() => {
    if (episode || location.pathname.startsWith('/watch/')) sync();
  }, 125);
  function stop() {
    if (lifetime.signal.aborted) return;
    lifetime.abort();
    observer.disconnect();
    clearInterval(timer);
    cancelAnimationFrame(frame);
    for (const undo of hooks) undo();
    reset();
    cache.clear();
    status('idle');
    delete window.scenaNetflixSubtitles;
  }
  window.scenaNetflixSubtitles = {get phase() { return phase; }, stop};
  window.addEventListener('pagehide', stop, on);
  status('idle');
  sync();
})();
