// Runs in Scena's isolated WebKit world. The native bridge owns lookups, corrections and navigation.
(() => {
  'use strict';
  const origins = ['https://www.netflix.com', 'https://netflix.com'];
  if (window !== window.top || !origins.includes(location.origin)) return;
  if (window.__scenaNetflixPosterRatings) {
    window.__scenaNetflixPosterRatings.setEnabled(true);
    return;
  }
  if (!window.webkit?.messageHandlers?.scenaNetflixPosterRatings) return;
  const send = body => window.webkit.messageHandlers.scenaNetflixPosterRatings.postMessage(body);
  const strings = {
    loading: 'Loading…', unrated: 'No score yet', unavailable: 'No match', retry: 'Retrying…',
    limit: 'API limit', missingIndex: 'Download IMDb ratings', edit: 'Correct IMDb match',
    open: 'Open on IMDb', search: 'Search IMDb', ...window.scenaPosterStrings
  };
  const cards = '.title-card, .title-card-container, [data-uia="title-card-container"], ' +
    '[data-uia="standard-card"], [data-uia="progress-card"], [data-uia="ranked-card"], [data-uia="episodic-card"]';
  const links = 'a[href*="/watch/"], a[href*="/title/"], a[href*="jbv="]';
  const hero = '[data-uia="billboard"]', preview = '.previewModal--wrapper';
  const surfaces = [cards, links, hero, preview].join(',');
  const idAttributes = ['data-title-id', 'data-video-id', 'data-videoid'];
  // Autoplay mounts a <video data-videoid> after the banner is visible. That
  // ID belongs to the preview clip and must never replace the title or a saved match.
  const idSelector = ':is(' + idAttributes.map(name => '[' + name + ']').join(',') + '):not(video,audio,source,track)';
  const clip = '[data-uia*="trailer" i], [data-uia*="teaser" i], [data-uia*="autoplay" i]';
  const validID = value => /^\d{1,20}$/.test(value);
  const nodeID = node => idAttributes.map(name => node?.getAttribute(name)).find(validID);
  const own = '.scena-netflix-poster-wrap';
  const records = new Map(), hints = new Map(), answers = new Map();
  let enabled = false, browsing = false, suspended = false, hover, timer, routeTimer, wakeup;
  let generation = 0, readingCache = false, activeRequests = 0, lastURL, indexWarning;

  function netflixURL(link) {
    try {
      const url = new URL(link.getAttribute('href'), location.href);
      if (origins.includes(url.origin) && !url.username && !url.password) return url;
    } catch { /* Ignore invalid links. */ }
  }

  function urlID(url) {
    if (!url) return;
    const id = url.searchParams.get('jbv') || url.pathname.match(/^\/(?:watch|title)\/(\d+)(?:\/|$)/)?.[1];
    if (validID(id)) return id;
  }

  function cardInfo(card) {
    if (card.closest(clip)) return;
    const firstLink = selector => [...card.querySelectorAll(selector)].find(node => !node.closest(clip));
    const inner = card.querySelector(cards);
    const link = card.matches(links) ? card : firstLink(links) || card.closest(links);
    if (!inner && !card.matches(cards)) {
      const rect = card.getBoundingClientRect();
      if (rect.width < 100 || rect.height < 60 || !card.querySelector('img, .boxart-container')) return;
    }
    const url = link && netflixURL(link);
    if (link && !url) return;
    const id = nodeID(card) || nodeID(inner) || nodeID(link) || urlID(url) ||
      uniqueID(card) || nodeID(card.parentElement?.closest(idSelector)) || '';
    if (link && !id) return;
    const title = (inner?.getAttribute('aria-label') || card.getAttribute('aria-label') ||
      link?.getAttribute('aria-label') || firstLink('a[aria-label]')?.getAttribute('aria-label') ||
      card.querySelector('.fallback-text, .boxart-text')?.textContent ||
      card.querySelector('img[alt]:not([alt=""])')?.alt || '').trim();
    const episode = card.dataset.uia === 'episodic-card' || inner?.dataset.uia === 'episodic-card';
    const type = inner?.dataset.type || card.dataset.type || link?.dataset.type;
    const year = inner?.dataset.year || card.dataset.year || link?.dataset.year;
    const host = card.querySelector('.boxart-container') || inner || card;
    return { kind: 'card', host, id, title, episode, type, year };
  }

  // Some featured titles have separate buttons for a series and an episode.
  // When their IDs conflict, use a title-only lookup and omit the correction action.
  function uniqueID(container) {
    const ids = new Set();
    for (const element of container.querySelectorAll(idSelector + ',' + links)) {
      if (element.closest(clip)) continue;
      for (const name of idAttributes) {
        const value = element.getAttribute(name);
        if (validID(value)) ids.add(value);
      }
      if (element.matches(links)) {
        const id = urlID(netflixURL(element));
        if (id) ids.add(id);
      }
    }
    return ids.size === 1 ? ids.values().next().value : '';
  }

  function billboardTitle(text) {
    const unquote = value => value.replace(/^《([^《》]+)》$/, '$1').trim();
    const label = text.replace(/^(?:featured content|精选内容|精選內容)\s*[:：]\s*/i, '');
    const suffix = /(?:[,，]\s*(?:film|movie|show|series|limited series|(?:season|part) \d+|[电電]影|影片|[剧劇]集|影集|[节節]目|第\s*\d+\s*[季部]|限定[剧劇]|迷你[剧劇]))+$/i;
    const title = unquote(unquote(label).replace(suffix, ''));
    const parts = title.split(/\s*[,，]\s*/).map(unquote);
    return parts.length === 2 && parts[0].normalize('NFKC').toLowerCase() === parts[1].normalize('NFKC').toLowerCase()
      ? parts[0] : title;
  }

  function featureInfo(root) {
    const featured = root.matches(hero);
    const host = featured && root.querySelector('[data-uia="billboard-actions"]');
    if (featured && !host) return;
    const text = selector => root.querySelector(selector)?.textContent.trim() || '';
    const title = featured ? billboardTitle((root.getAttribute('aria-label') || root.querySelector('img[alt]')?.alt || '').trim())
      : (root.querySelector('.previewModal--player_container img[alt]:not([alt=""]), img.previewModal--boxart')?.alt ||
        text('[data-uia="previewModal-title"], h1, h2')).trim();
    const focused = !featured && hover?.title === title && hover.root.isConnected && cardInfo(hover.root)?.id === hover.id ? hover : null;
    const detail = root.classList.contains('detail-modal');
    const routeID = detail && urlID(new URL(location.href));
    // A preview's Play link may identify a trailer or an individual episode.
    // Only trust the modal itself, the Details URL or its matching source poster.
    const id = nodeID(root) || routeID || focused?.id || (featured ? uniqueID(root) : '');
    if (!featured && !id) return;
    // Attribute rows may use separate elements, bare text or directional marks
    // around the year. Preserve boundaries between the year and the runtime.
    const clean = value => value.replace(/[\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]/g, '').trim();
    const fields = [];
    for (const attributes of root.querySelectorAll('[data-uia="attributes-elements"]')) {
      const nodes = document.createTreeWalker(attributes, NodeFilter.SHOW_TEXT);
      while (nodes.nextNode()) fields.push(clean(nodes.currentNode.data));
    }
    const info = clean(text('[data-uia="makeover-metadata"]') || text('[data-uia="videoMetadata--container"]'));
    const metadata = [...fields, info].join(' ');
    const format = metadata + ' ' + text('[data-uia="makeover-content-type-genre"]');
    const episode = !!focused?.episode && focused.id === id;
    const tv = episode || root.querySelector('[data-uia="episode-selector"]') ||
      /\b(series|show|seasons?|episodes?|parts?|volumes?|S\d+:E\d+)\b|[节節]目|限定[剧劇]|\d+\s*[季集]/i.test(format);
    const movie = /\b(movie|film)\b|[电電]影|影片|\d+\s*(?:h(?:ours?)?|m(?:ins?)?\b|小?[时時]|分[钟鐘])/i.test(format);
    const year = fields.find(field => /^(19|20)\d{2}$/.test(field)) ||
      metadata.match(/(?:^|\D)((?:19|20)\d{2})(?!\d)/)?.[1];
    return { kind: featured ? 'billboard' : 'preview', host, inline: featured, detail,
      id, title, episode, type: tv ? 'tv' : movie ? 'movie' : undefined, year };
  }

  function read(root) {
    const info = root.matches(hero + ',' + preview) ? featureInfo(root) : cardInfo(root);
    if (!info?.title || info.title.length > 256) return;
    const { id, title, type, year, episode } = info;
    const q = { id, title };
    if (episode) q.episode = true;
    if (episode || type === 'tv' || type === 'series') q.type = 'tv';
    else if (type === 'movie') q.type = type;
    // A series date can refer to a later season. Only an ID-less banner needs
    // that hint to distinguish shows with the same name in the local index.
    if ((q.type !== 'tv' || (info.kind === 'billboard' && !id)) && /^(?:19|20)\d{2}$/.test(year)) q.year = Number(year);
    return { ...info, q };
  }

  function votes(count) {
    const unit = count >= 999950000 ? 1e9 : count >= 999950 ? 1e6 : count >= 1000 ? 1e3 : 1;
    if (unit === 1) return String(count);
    return Number((count / unit).toFixed(1)) + (unit === 1e9 ? 'B' : unit === 1e6 ? 'M' : 'K');
  }

  function icon(d) {
    const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
    svg.setAttribute('viewBox', '0 0 16 16');
    svg.setAttribute('aria-hidden', 'true');
    svg.style.cssText = 'width:1em; height:1em';
    const path = document.createElementNS(svg.namespaceURI, 'path');
    path.setAttribute('stroke', 'currentColor');
    path.setAttribute('stroke-width', '1.5');
    path.setAttribute('stroke-linecap', 'round');
    path.setAttribute('fill', 'none');
    path.setAttribute('d', d);
    svg.append(path);
    return svg;
  }

  function clear(record) {
    record.wrap?.remove();
    if (record.position !== undefined && record.host.style.position === 'relative') record.host.style.position = record.position;
    record.wrap = record.position = record.paint = undefined;
  }

  async function activate(event, record, edit) {
    event.preventDefault();
    event.stopPropagation();
    if (!event.isTrusted || !browsing || !record.wrap?.isConnected) return;
    const info = read(record.root);
    const { q, imdbID } = record;
    if (!q || q.id !== info?.id || q.title !== info.title || (edit && !q.id)) return;
    const action = edit ? 'editMatch' : indexWarning ? 'indexSettings' : imdbID ? 'open' : 'search';
    const epoch = generation;
    try {
      const payload = { ...q, action };
      if (imdbID) payload.imdbID = imdbID;
      const reply = await send(payload);
      if (epoch === generation && reply?.changed) refresh();
    } catch { /* The originating tab may have closed. */ }
  }

  function mount(record, info) {
    const { host, inline } = info;
    const wrap = document.createElement('span');
    wrap.className = own.slice(1);
    wrap.dataset.kind = info.kind;
    wrap.style.cssText = 'display:inline-flex; z-index:5; vertical-align:middle; align-items:center;' +
      (inline ? 'position:relative; margin:5px 8px;' : 'position:absolute; right:0; top:0;');
    const badge = document.createElement('button'), edit = document.createElement('button');
    badge.type = edit.type = 'button';
    badge.className = 'scena-netflix-poster-rating';
    edit.className = 'scena-netflix-poster-edit';
    const common = 'all:initial; box-sizing:border-box; display:inline-flex; justify-content:center; align-items:center;' +
      'height:28px; font:700 14px/1.1 -apple-system,sans-serif; color:white; cursor:pointer; pointer-events:auto;';
    badge.style.cssText = common + 'gap:5px; padding:0 7px; white-space:nowrap; font-variant-numeric:tabular-nums;' +
      'box-shadow:0 1px 5px #0005; border-radius:' + (inline ? '6px;' : '0 6px 0 7px;');
    edit.style.cssText = common + 'position:absolute; width:28px; border-radius:5px; background:#212121;' +
      (inline ? 'left:100%;' : 'right:100%;');
    edit.append(icon('M2 14L3 10L11 2Q12 1 14 3Q15 4 14 5L6 13Z M9 4L12 7'));
    edit.setAttribute('aria-label', strings.edit);
    edit.title = strings.edit;
    for (const type of ['pointerdown', 'pointerup', 'mousedown', 'mouseup', 'keydown', 'keyup']) {
      wrap.addEventListener(type, event => event.stopPropagation());
    }
    badge.addEventListener('click', e => activate(e, record, false));
    badge.addEventListener('contextmenu', e => { if (record.q?.id && !indexWarning) activate(e, record, true); });
    edit.addEventListener('click', e => activate(e, record, true));
    function visibility() {
      const show = wrap.matches(':hover, :focus-within');
      edit.style.opacity = show ? '1' : '0';
      edit.style.pointerEvents = show ? 'auto' : 'none';
      for (const button of [badge, edit]) button.style.outline = button.matches(':focus-visible') ? '2px solid white' : 'none';
    }
    for (const type of ['mouseenter', 'mouseleave', 'focusin', 'focusout']) wrap.addEventListener(type, visibility);
    visibility();
    if (!inline && getComputedStyle(host).position === 'static') {
      record.position = host.style.position;
      host.style.position = 'relative';
    }
    wrap.append(badge, edit);
    host.append(wrap);
    Object.assign(record, { wrap, host, badge, edit, inline });
  }

  function render(record, info, entry) {
    // Keep the current score on screen while the same poster's new hints resolve.
    if (entry.result === undefined && Number.isFinite(record.shown?.score) && record.wrap?.isConnected &&
        record.host === info.host && entry.q.id && record.q.id === entry.q.id && record.q.title === entry.q.title) return;
    const result = entry.result;
    const ready = Number.isFinite(result?.score) && Number.isInteger(result.votes);
    const state = ready ? 'ready' : result?.state || 'loading';
    if (result === null) return clear(record);
    if (!record.wrap?.isConnected || record.host !== info.host || record.inline !== info.inline) {
      clear(record);
      mount(record, info);
    }
    const { badge, edit } = record;
    record.q = entry.q;
    record.imdbID = /^tt\d{5,12}$/.test(result?.imdbID) ? result.imdbID : undefined;
    if (record.paint === entry && record.shown === result) return;
    record.paint = entry;
    record.shown = result;
    badge.dataset.state = state;
    badge.dataset.imdbId = record.imdbID || '';
    badge.style.background = ready ? (result.verified ? '#d80d1c' : '#30171e') : '#242424';
    badge.style.border = ready && !result.verified ? '1px solid #ffffff80' : 'none';
    badge.style.minWidth = ready ? '104px' : '0';
    if (ready) {
      badge.dataset.verified = String(!!result.verified);
      const count = document.createElement('span');
      count.style.cssText = 'font-size:12px; font-weight:500';
      count.textContent = '(' + votes(result.votes) + ')';
      const shield = icon('M8 1L14 3.5V7Q14 11.5 8 15Q2 11.5 2 7V3.5Z ' +
        (result.verified ? 'M5.2 7.6L7.2 9.6L11 5.7' : 'M6.5 6A1.5 1.5 0 1 1 9 7.2Q8 7.8 8 8.6M8 11v.1'));
      badge.replaceChildren(result.score.toFixed(1) + ' ', count, shield);
    } else {
      delete badge.dataset.verified;
      badge.textContent = strings[state] || strings.loading;
    }
    const canEdit = entry.q.id && !indexWarning;
    edit.style.display = canEdit ? 'inline-flex' : 'none';
    edit.hidden = !canEdit;
    badge.title = indexWarning ? strings.missingIndex :
      [result?.label || strings.loading, record.imdbID ? strings.open : strings.search, canEdit && strings.edit]
        .filter(Boolean).join(' · ');
    badge.setAttribute('aria-label', badge.title);
  }

  function schedule() {
    if (browsing && timer === undefined) timer = setTimeout(update, 40);
  }

  // Cache reads bypass the network slots so a slow lookup can't block already-known scores.
  async function cached(batch, epoch) {
    readingCache = true;
    for (const item of batch) item.cache = 'reading';
    let reply;
    try { reply = await send({ action: 'cached', queries: batch.map(item => item.q) }); } catch {}
    if (generation !== epoch) return;
    readingCache = false;
    batch.forEach((item, i) => {
      // An intervening toolbar update may have requested another local read.
      if (item.cache !== 'reading') return;
      item.cache = 'checked';
      const result = reply?.results?.[i];
      if (result) {
        const next = item.next;
        remember(item, result);
        // Only a cold cache hit starts a refresh. Rechecks preserve any
        // existing retry deadline, including the API limit's backoff.
        if (result.stale) item.next = next ?? 0;
      }
    });
    schedule();
  }

  function remember(entry, result) {
    const retry = result?.state === 'retry' || result?.state === 'limit';
    entry.failures = retry ? (entry.failures || 0) + 1 : 0;
    if (!retry || !Number.isFinite(entry.result?.score)) entry.result = result ?? null;
    if (result?.state === 'missingIndex') indexWarning = result;
    if (!result || indexWarning) entry.next = Infinity;
    else {
      const seconds = result.retryAfter > 0 ? result.retryAfter :
        retry ? Math.min(60, 2 ** entry.failures) : result.stale ? 5 : Number.isFinite(result.score) ? 3600 : 300;
      entry.next = Date.now() + Math.max(100, seconds * 1000);
    }
  }

  // A card or the toolbar may learn the identity after the banner was painted.
  // Re-read the local cache only. Never borrow an ID just because a modal opened.
  function recheck(source) {
    if (!browsing || indexWarning) return;
    for (const record of records.values()) {
      const entry = record.paint;
      if (!record.near || !entry || entry.result?.verified) continue;
      if (source && (entry.q.id || record.info.kind !== 'billboard' ||
          (entry.q.title !== source.q.title && entry.result?.imdbID !== source.result.imdbID))) continue;
      entry.cache = undefined;
    }
    schedule();
  }

  async function lookup(entry, epoch) {
    activeRequests++;
    entry.busy = true;
    let result;
    try { result = await send({ ...entry.q, priority: entry.priority }); }
    catch { result = { state: 'retry' }; }
    activeRequests--;
    if (epoch === generation) {
      entry.busy = false;
      remember(entry, result);
      if (entry.q.id && result?.verified) recheck(entry);
    }
    schedule();
  }

  function pump(items) {
    clearTimeout(wakeup);
    const ordered = [...items].sort((a, b) => b.priority - a.priority);
    if (!readingCache) {
      const batch = ordered.filter(item => !item.cache && !item.busy).slice(0, 64);
      if (batch.length) cached(batch, generation);
    }
    let deadline = Infinity;
    for (const item of ordered) {
      if (item.busy || item.cache !== 'checked') continue;
      if (item.next > Date.now()) deadline = Math.min(deadline, item.next);
      else if (activeRequests < 2) lookup(item, generation);
    }
    if (isFinite(deadline)) wakeup = setTimeout(schedule, Math.max(10, deadline - Date.now()));
  }

  function priority(record) {
    if (record.info.kind !== 'card') return 20;
    if (hover?.root === record.root) return 10;
    const box = record.root.getBoundingClientRect();
    return box.left < innerWidth && box.right > 0 && box.top < innerHeight && box.bottom > 0 ? 5 : 1;
  }

  function update() {
    timer = undefined;
    syncRoute();
    if (!browsing) return;
    const visible = [], details = [];
    // Hover and Details panels supply metadata. Their UI belongs to Netflix and
    // the native toolbar, so only posters and billboards ever receive buttons.
    for (const [root, record] of records) {
      if (!root.isConnected || !root.matches(surfaces) || root.parentElement?.closest(surfaces)) {
        intersections.unobserve(root);
        records.delete(root);
        clear(record);
        continue;
      }
      if (!record.near) continue;
      if (record.dirty) {
        record.info = read(root);
        record.dirty = false;
      }
      const info = record.info;
      if (!info) { clear(record); continue; }
      if (info.id && (info.q.type || info.q.year) &&
          (info.kind === 'preview' || (info.kind === 'billboard' && !hints.has(info.id)))) {
        if (hints.size >= 256) hints.delete(hints.keys().next().value);
        hints.set(info.id, info.q);
      }
      record.priority = priority(record);
      if (info.kind === 'preview') {
        clear(record);
        if (info.detail) details.push(record);
      } else visible.push(record);
    }

    // A missing index applies to the entire channel. Show a single hint until the
    // post-download refresh instead of asking the native bridge about every card.
    if (indexWarning) {
      const first = visible.sort((a, b) => b.priority - a.priority)[0];
      for (const record of visible) {
        if (record !== first) clear(record);
        else render(record, record.info, { q: record.info.q, result: indexWarning });
      }
      return;
    }
    // A newly identified detail page can populate the local cache for an
    // ID-less banner. A matching visible poster already performs this lookup.
    for (const detail of details) {
      if (!visible.some(record => record.info.id === detail.info.id && record.info.title === detail.info.title)) {
        visible.push(detail);
      }
    }
    const items = new Set();
    for (const record of visible) {
      const info = record.info;
      const hint = hints.get(info.id);
      const q = { ...info.q };
      if (hint?.title === q.title && (!hint.type || !q.type || hint.type === q.type)) {
        if (hint.type) q.type ||= hint.type;
        if (hint.year) q.year ||= hint.year;
        if (q.type === 'tv') delete q.year;
      }
      const key = JSON.stringify([q.id, q.title, q.type, q.year, q.episode]);
      if (!answers.has(key)) answers.set(key, { q });
      const entry = answers.get(key);
      entry.priority = Math.max(items.has(entry) ? entry.priority : 0, record.priority);
      items.add(entry);
      if (info.kind !== 'preview') render(record, info, entry);
    }
    if (answers.size > 512) {
      for (const [key, item] of answers) {
        if (!items.has(item) && !item.busy) answers.delete(key);
        if (answers.size <= 512) break;
      }
    }
    pump(items);
  }

  const intersections = new IntersectionObserver(entries => {
    for (const entry of entries) {
      const record = records.get(entry.target);
      if (!record) continue;
      record.near = entry.isIntersecting;
      record.dirty = true;
      if (!record.near) clear(record);
    }
    schedule();
  }, { rootMargin: '180px 240px' });

  function discover(root) {
    function track(node) {
      if (records.has(node) || node.parentElement?.closest(surfaces) || node.closest('[data-list-context="windowedComingSoon"]')) return;
      records.set(node, { root: node, dirty: true });
      intersections.observe(node);
    }
    if (root.matches?.(surfaces)) track(root);
    root.querySelectorAll(surfaces).forEach(track);
  }

  function owningRecord(target) {
    let node = target?.closest(surfaces);
    while (node && !records.has(node)) node = node.parentElement?.closest(surfaces);
    return records.get(node);
  }

  function focus(event) {
    const record = owningRecord(event.target);
    if (!record || !record.root.matches(cards + ',' + links)) return;
    const info = cardInfo(record.root);
    if (!info || hover?.root === record.root && hover.id === info.id && hover.title === info.title) return;
    hover = { root: record.root, id: info.id, title: info.title, episode: info.episode };
    // Keep an existing preview tied to its source while Netflix replaces it.
    // The next metadata mutation will associate it with the new hover target.
    for (const item of records.values()) if (item.root.matches(preview) && !item.info) item.dirty = true;
    schedule();
  }

  const mutations = new MutationObserver(changes => {
    for (const change of changes) {
      const target = change.target.nodeType === 1 ? change.target : change.target.parentElement;
      if (!target || target.closest(own)) continue;
      if (change.type === 'childList' && [...change.addedNodes, ...change.removedNodes].every(n => n.matches?.(own))) continue;
      for (const node of change.addedNodes) if (node.nodeType === 1) discover(node);
      if (['class', 'data-uia', 'href'].includes(change.attributeName) && records.has(target) !== target.matches(surfaces)) {
        discover(target);
        schedule();
      }
      if (idAttributes.includes(change.attributeName)) {
        for (const node of target.querySelectorAll(surfaces)) {
          const child = records.get(node);
          if (child) child.dirty = true;
        }
        schedule();
      }
      const record = owningRecord(target);
      if (record) record.dirty = true;
      if (record || change.removedNodes.length) schedule();
    }
    syncRoute();
  });

  function stop() {
    browsing = false;
    generation++;
    clearTimeout(timer);
    clearTimeout(wakeup);
    timer = hover = indexWarning = undefined;
    readingCache = false;
    mutations.disconnect();
    intersections.disconnect();
    document.removeEventListener('mouseover', focus, true);
    document.removeEventListener('focusin', focus, true);
    for (const record of records.values()) clear(record);
    records.clear();
    hints.clear();
    answers.clear();
  }

  function syncRoute() {
    const active = enabled && !suspended && /^\/(?:browse|search|latest|kids|genre|title)(?:\/|$)/.test(location.pathname);
    if (active === browsing) {
      if (active && lastURL !== location.href) {
        lastURL = location.href;
        recheck();
        for (const item of records.values()) if (item.root.matches(preview)) item.dirty = true;
        schedule();
      }
      return;
    }
    if (!active) return stop();
    browsing = true;
    lastURL = location.href;
    mutations.observe(document, {
      childList: true, subtree: true, characterData: true, attributes: true,
      attributeFilter: ['href', 'alt', 'aria-label', 'class', 'data-uia', 'data-type', 'data-year', ...idAttributes]
    });
    document.addEventListener('mouseover', focus, true);
    document.addEventListener('focusin', focus, true);
    discover(document);
  }

  function refresh() { stop(); syncRoute(); }
  function hide() { suspended = true; stop(); }
  function show() { suspended = false; syncRoute(); }
  function retry() {
    for (const item of answers.values()) if (item.result?.state === 'retry') item.next = 0;
    schedule();
  }
  function setEnabled(value) {
    if (enabled === value) return;
    enabled = value;
    const listener = enabled ? 'addEventListener' : 'removeEventListener';
    window[listener]('popstate', syncRoute);
    window[listener]('pageshow', show);
    window[listener]('pagehide', hide);
    window[listener]('online', retry);
    if (enabled) {
      routeTimer = setInterval(syncRoute, 750);
      syncRoute();
    } else {
      clearInterval(routeTimer);
      stop();
    }
  }

  window.__scenaNetflixPosterRatings = {
    setEnabled, refresh, recheck: () => recheck(),
    dispose() { setEnabled(false); delete window.__scenaNetflixPosterRatings; }
  };
  setEnabled(true);
})();
