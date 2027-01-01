import Foundation

/// Self-contained DOM Fullscreen API shim injected into every frame alongside the media bridge.
///
/// Workaround for Apple WebKit's `WKFullScreenWindowController` / `VideoLayerManagerObjC` zero-frame
/// bug when SPAs (e.g., Netflix) swap `<video>` elements during HTML5 element fullscreen: native
/// element fullscreen is disabled (`isElementFullscreenEnabled = false`), and this shim expands the
/// requested element via CSS `position: fixed; inset: 0` while coordinating macOS native window
/// fullscreen through the `scenaMedia` script message handler.
enum WebChannelFullscreenShim {
    static let script: String = """
    (() => {
        if (window.__scenaFullscreenShimInstalled) { return; }
        window.__scenaFullscreenShimInstalled = true;

        const STYLE_ID = '__scena_fs_style';
        const TARGET_CLASS = '__scena-fs-target';
        const ANCESTOR_CLASS = '__scena-fs-ancestor';
        const ROOT_CLASS = '__scena-fs-root';

        const isIframe = (() => {
            try { return window !== window.top; } catch (e) { return true; }
        })();

        const CSS_TEXT = [
            '.' + ANCESTOR_CLASS + ' {',
            '  transform: none !important;',
            '  filter: none !important;',
            '  backdrop-filter: none !important;',
            '  -webkit-backdrop-filter: none !important;',
            '  perspective: none !important;',
            '  contain: none !important;',
            '  clip-path: none !important;',
            '  overflow: visible !important;',
            '  z-index: auto !important;',
            '  isolation: auto !important;',
            '  will-change: auto !important;',
            '}',
            'html.' + ROOT_CLASS + ', body.' + ROOT_CLASS + ' {',
            '  overflow: hidden !important;',
            '}',
            '.' + TARGET_CLASS + ' {',
            '  position: fixed !important;',
            '  inset: 0 !important;',
            '  top: 0 !important;',
            '  left: 0 !important;',
            '  right: 0 !important;',
            '  bottom: 0 !important;',
            '  width: 100vw !important;',
            '  height: 100vh !important;',
            '  max-width: none !important;',
            '  max-height: none !important;',
            '  margin: 0 !important;',
            '  padding: 0 !important;',
            '  z-index: 2147483647 !important;',
            '  background: #000 !important;',
            '  border: none !important;',
            '  border-radius: 0 !important;',
            '  transform: none !important;',
            '  box-sizing: border-box !important;',
            '}',
            'video.' + TARGET_CLASS + ' {',
            '  object-fit: contain !important;',
            '}',
            'iframe.' + TARGET_CLASS + ' {',
            '  border: 0 !important;',
            '}'
        ].join('\\n');

        let fsTarget = null;
        let fsAncestors = [];
        let iframeFsActive = false;
        let iframeFsEl = null;
        let mutationObserver = null;

        function postFullscreen(flag, iframeFlag) {
            try {
                const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.scenaMedia;
                if (handler && typeof handler.postMessage === 'function') {
                    handler.postMessage({
                        event: 'fullscreen',
                        fullscreen: !!flag,
                        isIframe: !!iframeFlag
                    });
                }
            } catch (e) {}
        }

        function ensureStyle() {
            try {
                if (typeof document === 'undefined' || !document) { return; }
                const existing = typeof document.getElementById === 'function' ? document.getElementById(STYLE_ID) : null;
                if (existing) { return; }
                const parent = document.head || document.documentElement;
                if (!parent || typeof document.createElement !== 'function') { return; }
                const style = document.createElement('style');
                style.id = STYLE_ID;
                style.textContent = CSS_TEXT;
                parent.appendChild(style);
            } catch (e) {}
        }

        function nextComposedAncestor(node) {
            if (!node) { return null; }
            if (node.parentElement) { return node.parentElement; }
            const p = node.parentNode;
            if (p && p.host && p.host.nodeType === 1) { return p.host; }
            return null;
        }

        function clearAppliedClasses() {
            if (fsTarget && fsTarget.classList) {
                try { fsTarget.classList.remove(TARGET_CLASS); } catch (e) {}
            }
            for (let i = 0; i < fsAncestors.length; i++) {
                const anc = fsAncestors[i];
                if (anc && anc.classList) {
                    try { anc.classList.remove(ANCESTOR_CLASS); } catch (e) {}
                }
            }
            fsAncestors = [];
            try {
                if (document.documentElement && document.documentElement.classList) {
                    document.documentElement.classList.remove(ROOT_CLASS);
                }
                if (document.body && document.body.classList) {
                    document.body.classList.remove(ROOT_CLASS);
                }
            } catch (e) {}
        }

        function applyClasses(target) {
            ensureStyle();
            if (target && target.classList) {
                try { target.classList.add(TARGET_CLASS); } catch (e) {}
            }
            const nextAncestors = [];
            let node = nextComposedAncestor(target);
            while (node) {
                if (node.nodeType === 1 && node.classList) {
                    try {
                        node.classList.add(ANCESTOR_CLASS);
                        nextAncestors.push(node);
                    } catch (e) {}
                }
                node = nextComposedAncestor(node);
            }
            fsAncestors = nextAncestors;
            try {
                if (document.documentElement && document.documentElement.classList) {
                    document.documentElement.classList.add(ROOT_CLASS);
                }
                if (document.body && document.body.classList) {
                    document.body.classList.add(ROOT_CLASS);
                }
            } catch (e) {}
        }

        function stopObserver() {
            if (mutationObserver) {
                try { mutationObserver.disconnect(); } catch (e) {}
                mutationObserver = null;
            }
        }

        function startObserver() {
            if (mutationObserver || typeof MutationObserver !== 'function') { return; }
            const root = document.documentElement || document;
            if (!root) { return; }
            try {
                mutationObserver = new MutationObserver(() => {
                    if (!fsTarget) {
                        stopObserver();
                        return;
                    }
                    if (fsTarget.isConnected === false) {
                        const wasIframeContainer = iframeFsActive && fsTarget === iframeFsEl;
                        exitFullscreenInternal(true, wasIframeContainer);
                        return;
                    }
                    ensureStyle();
                    if (fsTarget.classList && !fsTarget.classList.contains(TARGET_CLASS)) {
                        try { fsTarget.classList.add(TARGET_CLASS); } catch (e) {}
                    }
                    if (document.documentElement && document.documentElement.classList && !document.documentElement.classList.contains(ROOT_CLASS)) {
                        try { document.documentElement.classList.add(ROOT_CLASS); } catch (e) {}
                    }
                    if (document.body && document.body.classList && !document.body.classList.contains(ROOT_CLASS)) {
                        try { document.body.classList.add(ROOT_CLASS); } catch (e) {}
                    }
                });
                mutationObserver.observe(root, { childList: true, subtree: true });
            } catch (e) {
                mutationObserver = null;
            }
        }

        function dispatchFullscreenChange(eventTarget) {
            const names = ['fullscreenchange', 'webkitfullscreenchange'];
            const canDispatchOnTarget = eventTarget
                && eventTarget !== document
                && eventTarget.isConnected !== false
                && typeof eventTarget.dispatchEvent === 'function';
            for (let i = 0; i < names.length; i++) {
                const name = names[i];
                try {
                    if (typeof Event === 'function') {
                        const ev = new Event(name, { bubbles: true, cancelable: false });
                        if (canDispatchOnTarget) {
                            eventTarget.dispatchEvent(ev);
                        } else if (document && typeof document.dispatchEvent === 'function') {
                            document.dispatchEvent(ev);
                        }
                    }
                } catch (e) {}
            }
        }

        function enterFullscreenInternal(target, notifyHost, fromIframe) {
            if (!target || target.nodeType !== 1) { return; }
            if (target.isConnected === false) { return; }
            const wasActive = (fsTarget !== null) || iframeFsActive;
            if (fsTarget === target) {
                ensureStyle();
                if (target.classList && !target.classList.contains(TARGET_CLASS)) {
                    try { target.classList.add(TARGET_CLASS); } catch (e) {}
                }
                if (fromIframe) {
                    iframeFsActive = true;
                    iframeFsEl = target;
                }
                return;
            }
            if (fsTarget !== null) {
                clearAppliedClasses();
            }
            fsTarget = target;
            if (fromIframe) {
                iframeFsActive = true;
                iframeFsEl = target;
            } else {
                iframeFsActive = false;
                iframeFsEl = null;
            }
            applyClasses(target);
            startObserver();
            if (notifyHost && !wasActive) {
                postFullscreen(true, isIframe);
            }
            dispatchFullscreenChange(target);
        }

        function exitFullscreenInternal(notifyHost, reportIframe) {
            const prevTarget = fsTarget;
            const hadAny = (prevTarget !== null) || iframeFsActive;
            if (!hadAny) { return; }
            const notifyAsIframe = (typeof reportIframe === 'boolean') ? reportIframe : (isIframe || iframeFsActive);
            stopObserver();
            clearAppliedClasses();
            fsTarget = null;
            iframeFsActive = false;
            iframeFsEl = null;
            if (notifyHost) {
                postFullscreen(false, notifyAsIframe);
            }
            dispatchFullscreenChange(prevTarget || document);
        }

        function collectIframes() {
            const result = [];
            const seen = new Set();
            function visit(root) {
                if (!root || typeof root.querySelectorAll !== 'function') { return; }
                const frames = root.querySelectorAll('iframe');
                for (let i = 0; i < frames.length; i++) {
                    const f = frames[i];
                    if (!seen.has(f)) {
                        seen.add(f);
                        result.push(f);
                    }
                }
                const all = root.querySelectorAll('*');
                const limit = Math.min(all.length, 4000);
                for (let i = 0; i < limit; i++) {
                    try {
                        if (all[i].shadowRoot) { visit(all[i].shadowRoot); }
                    } catch (e) {}
                }
            }
            visit(document);
            return result;
        }

        function resolvedIframeURL(iframe) {
            try {
                const raw = iframe.getAttribute('src') || iframe.src || '';
                if (!raw) { return null; }
                return new URL(raw, window.location ? window.location.href : undefined);
            } catch (e) {
                return null;
            }
        }

        function findIframeTarget(meta) {
            const active = document.activeElement;
            const activeIframe = (active && active.tagName === 'IFRAME') ? active : null;
            const frames = collectIframes();
            if (frames.length === 0) { return activeIframe; }
            const targetURL = (meta && typeof meta.url === 'string' && meta.url.length > 0) ? meta.url : null;
            const targetHost = (meta && typeof meta.host === 'string' && meta.host.length > 0) ? meta.host.toLowerCase() : null;
            const targetProto = (meta && typeof meta.protocol === 'string' && meta.protocol.length > 0) ? meta.protocol.toLowerCase() : null;

            if (activeIframe && targetURL) {
                const u = resolvedIframeURL(activeIframe);
                if (u && u.href === targetURL) { return activeIframe; }
            }
            if (targetURL) {
                for (let i = 0; i < frames.length; i++) {
                    const u = resolvedIframeURL(frames[i]);
                    if (u && u.href === targetURL) { return frames[i]; }
                }
            }
            if (activeIframe && targetHost) {
                const u = resolvedIframeURL(activeIframe);
                if (u && u.hostname.toLowerCase() === targetHost) { return activeIframe; }
            }
            if (targetHost) {
                const originMatches = frames.filter(f => {
                    const u = resolvedIframeURL(f);
                    if (!u) { return false; }
                    if (u.hostname.toLowerCase() !== targetHost) { return false; }
                    if (targetProto && u.protocol.toLowerCase() !== targetProto + ':') { return false; }
                    return true;
                });
                if (originMatches.length === 1) { return originMatches[0]; }
                if (originMatches.length > 1) {
                    return originMatches.sort((a, b) => {
                        const ra = a.getBoundingClientRect ? a.getBoundingClientRect() : { width: 0, height: 0 };
                        const rb = b.getBoundingClientRect ? b.getBoundingClientRect() : { width: 0, height: 0 };
                        return (rb.width * rb.height) - (ra.width * ra.height);
                    })[0];
                }
            }
            if (activeIframe) { return activeIframe; }
            if (frames.length === 1) { return frames[0]; }
            return frames.sort((a, b) => {
                const ra = a.getBoundingClientRect ? a.getBoundingClientRect() : { width: 0, height: 0 };
                const rb = b.getBoundingClientRect ? b.getBoundingClientRect() : { width: 0, height: 0 };
                return (rb.width * rb.height) - (ra.width * ra.height);
            })[0];
        }

        function setIframeFullscreen(flag, meta) {
            if (isIframe) { return false; }
            if (flag) {
                const frame = findIframeTarget(meta);
                if (frame) {
                    enterFullscreenInternal(frame, false, true);
                    return true;
                }
                iframeFsActive = true;
                return false;
            }
            if (iframeFsActive || iframeFsEl !== null) {
                exitFullscreenInternal(false, true);
                return true;
            }
            return false;
        }

        function exitFullscreenFromHost() {
            if (!isIframe && iframeFsActive) {
                const candidates = iframeFsEl ? [iframeFsEl] : collectIframes();
                for (let i = 0; i < candidates.length; i++) {
                    try {
                        const cw = candidates[i].contentWindow;
                        if (cw && cw.__scenaMedia && typeof cw.__scenaMedia.exitFullscreenFromHost === 'function') {
                            cw.__scenaMedia.exitFullscreenFromHost();
                        }
                    } catch (e) {}
                }
            }
            exitFullscreenInternal(false, isIframe || iframeFsActive);
            return true;
        }

        function isDOMFullscreen() {
            return fsTarget !== null || iframeFsActive;
        }

        function defineSafeGetter(obj, prop, getter) {
            if (!obj) { return; }
            try {
                Object.defineProperty(obj, prop, {
                    configurable: true,
                    enumerable: true,
                    get: getter
                });
            } catch (e) {}
        }

        function defineSafeMethod(obj, prop, fn) {
            if (!obj) { return; }
            try {
                Object.defineProperty(obj, prop, {
                    configurable: true,
                    writable: true,
                    value: fn
                });
            } catch (e) {}
        }

        const getterDefs = [
            ['fullscreenEnabled', () => true],
            ['webkitFullscreenEnabled', () => true],
            ['webkitFullScreenEnabled', () => true],
            ['fullscreenElement', () => fsTarget],
            ['webkitFullscreenElement', () => fsTarget],
            ['webkitCurrentFullScreenElement', () => fsTarget],
            ['fullscreen', () => fsTarget !== null],
            ['webkitIsFullScreen', () => fsTarget !== null]
        ];
        for (let i = 0; i < getterDefs.length; i++) {
            const name = getterDefs[i][0];
            const getter = getterDefs[i][1];
            let installed = false;
            if (typeof Document !== 'undefined' && Document.prototype) {
                try {
                    Object.defineProperty(Document.prototype, name, {
                        configurable: true,
                        enumerable: true,
                        get: getter
                    });
                    installed = true;
                } catch (e) {}
            }
            if (!installed && typeof document !== 'undefined' && document) {
                defineSafeGetter(document, name, getter);
            }
        }

        if (typeof ShadowRoot !== 'undefined' && ShadowRoot.prototype) {
            defineSafeGetter(ShadowRoot.prototype, 'fullscreenElement', function() {
                if (!fsTarget) { return null; }
                try {
                    if (typeof fsTarget.getRootNode === 'function' && fsTarget.getRootNode() === this) {
                        return fsTarget;
                    }
                    let node = fsTarget;
                    while (node) {
                        if (node === this) { return fsTarget; }
                        node = node.parentNode;
                    }
                } catch (e) {}
                return null;
            });
        }

        function requestFullscreenImpl() {
            enterFullscreenInternal(this, true, false);
            return Promise.resolve();
        }
        function exitFullscreenImpl() {
            exitFullscreenInternal(true, isIframe || iframeFsActive);
            return Promise.resolve();
        }

        if (typeof Element !== 'undefined' && Element.prototype) {
            defineSafeMethod(Element.prototype, 'requestFullscreen', requestFullscreenImpl);
            defineSafeMethod(Element.prototype, 'webkitRequestFullscreen', requestFullscreenImpl);
            defineSafeMethod(Element.prototype, 'webkitRequestFullScreen', requestFullscreenImpl);
        }

        if (typeof HTMLVideoElement !== 'undefined' && HTMLVideoElement.prototype) {
            defineSafeMethod(HTMLVideoElement.prototype, 'webkitEnterFullscreen', function() {
                enterFullscreenInternal(this, true, false);
            });
            defineSafeMethod(HTMLVideoElement.prototype, 'webkitEnterFullScreen', function() {
                enterFullscreenInternal(this, true, false);
            });
            defineSafeMethod(HTMLVideoElement.prototype, 'webkitExitFullscreen', function() {
                if (fsTarget === this || fsTarget !== null) {
                    exitFullscreenInternal(true, isIframe || iframeFsActive);
                }
            });
            defineSafeMethod(HTMLVideoElement.prototype, 'webkitExitFullScreen', function() {
                if (fsTarget === this || fsTarget !== null) {
                    exitFullscreenInternal(true, isIframe || iframeFsActive);
                }
            });
            defineSafeGetter(HTMLVideoElement.prototype, 'webkitDisplayingFullscreen', function() {
                return fsTarget === this;
            });
        }

        const exitMethodTargets = [];
        if (typeof Document !== 'undefined' && Document.prototype) { exitMethodTargets.push(Document.prototype); }
        else if (typeof document !== 'undefined' && document) { exitMethodTargets.push(document); }
        for (let i = 0; i < exitMethodTargets.length; i++) {
            defineSafeMethod(exitMethodTargets[i], 'exitFullscreen', exitFullscreenImpl);
            defineSafeMethod(exitMethodTargets[i], 'webkitExitFullscreen', exitFullscreenImpl);
            defineSafeMethod(exitMethodTargets[i], 'webkitCancelFullScreen', exitFullscreenImpl);
        }

        if (typeof document !== 'undefined' && document && typeof document.addEventListener === 'function') {
            document.addEventListener('keydown', (e) => {
                if (!isDOMFullscreen()) { return; }
                if (!e || e.defaultPrevented || e.isComposing || e.metaKey || e.ctrlKey || e.altKey) { return; }
                const isEscape = e.key === 'Escape' || e.key === 'Esc' || e.keyCode === 27;
                if (!isEscape) { return; }
                const target = e.target;
                if (target && target.nodeType === 1) {
                    const tag = target.tagName;
                    if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || target.isContentEditable) {
                        return;
                    }
                }
                if (typeof e.preventDefault === 'function') { e.preventDefault(); }
                exitFullscreenInternal(true, isIframe || iframeFsActive);
            }, true);
        }

        window.__scenaMedia = Object.assign(window.__scenaMedia || {}, {
            exitFullscreenFromHost,
            setIframeFullscreen,
            isDOMFullscreen
        });
    })();
    """
}
