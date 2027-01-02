#include "scena_client.hpp"
#include "ipc_protocol.hpp"
#include "policy.hpp"

#include "include/cef_app.h"
#include "include/cef_cookie.h"

#include <algorithm>
#include <cctype>
#include <cstring>
#include <fcntl.h>
#include <limits>
#include <sstream>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

namespace scena::cef {

namespace {

std::string json_array(const std::vector<std::string>& items) {
    std::ostringstream oss;
    oss << '[';
    for (size_t i = 0; i < items.size(); ++i) {
        if (i > 0) oss << ',';
        oss << '"' << scena::ipc::json_escape(items[i]) << '"';
    }
    oss << ']';
    return oss.str();
}

}  // namespace

ScenaClient::ScenaClient(std::string shm_path, int width, int height, EventCallback emit)
    : shm_path_(std::move(shm_path)),
      width_(std::max(128, width)),
      height_(std::max(128, height)),
      emit_(std::move(emit)) {}

ScenaClient::~ScenaClient() {
    if (shm_ptr_ && shm_ptr_ != MAP_FAILED) {
        ::munmap(shm_ptr_, shm_size_);
    }
    if (shm_fd_ >= 0) {
        ::close(shm_fd_);
    }
}

void ScenaClient::SetPolicy(ChannelPolicy policy) {
    std::lock_guard<std::mutex> lock(mu_);
    std::string ch_id = policy.channel_id;
    policy_ = policy;
    if (!ch_id.empty()) {
        if (auto it = slots_.find(ch_id); it != slots_.end()) {
            it->second.policy = std::move(policy);
        }
    }
}

void ScenaClient::AddExtraAllowedHost(const std::string& host) {
    std::string h = scena::ipc::to_lower_ascii(host);
    if (h.empty()) return;
    std::lock_guard<std::mutex> lock(mu_);
    auto append_unique = [&h](std::vector<std::string>& list) {
        if (std::find(list.begin(), list.end(), h) == list.end()) {
            list.push_back(h);
        }
    };
    append_unique(policy_.extra_allowed_hosts);
    const std::string& active_id = pool_.active_channel_id();
    if (!active_id.empty()) {
        if (auto it = slots_.find(active_id); it != slots_.end()) {
            append_unique(it->second.policy.extra_allowed_hosts);
        }
    }
}

void ScenaClient::Resize(int width, int height, float scale_factor) {
    CefRefPtr<CefBrowser> b;
    CefRefPtr<CefBrowser> popup;
    bool scale_changed = false;
    {
        std::lock_guard<std::mutex> lock(mu_);
        width_ = std::max(128, width);
        height_ = std::max(128, height);
        if (scale_factor > 0.0f) {
            float clamped = scena::policy::clamp_scale_factor(scale_factor);
            if (clamped != scale_factor_) {
                scale_factor_ = clamped;
                scale_changed = true;
            }
        }
        b = browser_;
        popup = popup_stack_.top(nullptr);
    }
    if (b) {
        if (scale_changed) b->GetHost()->NotifyScreenInfoChanged();
        b->GetHost()->WasResized();
    }
    if (popup) {
        if (scale_changed) popup->GetHost()->NotifyScreenInfoChanged();
        popup->GetHost()->WasResized();
    }
}

void ScenaClient::ClosePopup() {
    CefRefPtr<CefBrowser> popup;
    {
        std::lock_guard<std::mutex> lock(mu_);
        popup = popup_stack_.top(nullptr);
    }
    if (popup) {
        popup->GetHost()->CloseBrowser(true);
    }
}

CefRefPtr<CefBrowser> ScenaClient::GetBrowser() {
    std::lock_guard<std::mutex> lock(mu_);
    return browser_;
}

CefRefPtr<CefBrowser> ScenaClient::GetActiveInputBrowser() {
    std::lock_guard<std::mutex> lock(mu_);
    return popup_stack_.top(browser_);
}

void ScenaClient::ClearHostData(const std::vector<std::string>& hosts) {
    CefRefPtr<CefBrowser> b;
    {
        std::lock_guard<std::mutex> lock(mu_);
        b = browser_;
    }
    if (!b || !b->GetHost()) return;
    auto req_ctx = b->GetHost()->GetRequestContext();
    if (!req_ctx) return;
    auto cm = req_ctx->GetCookieManager(nullptr);
    if (!cm) return;
    for (const auto& h : hosts) {
        if (h.empty()) continue;
        std::string url = "https://" + h + "/";
        cm->DeleteCookies(url, "", nullptr);
        std::string www_url = "https://www." + h + "/";
        cm->DeleteCookies(www_url, "", nullptr);
    }
    // Strictly guard storage clear to owned non-shared hosts (never clear accounts.google.com / accounts.youtube.com etc.).
    bool storage_cleared = false;
    if (auto frame = b->GetMainFrame()) {
        std::string current = frame->GetURL().ToString();
        if (scena::policy::should_clear_origin_storage(current, hosts)) {
            frame->ExecuteJavaScript(
                "(() => { try { localStorage.clear(); sessionStorage.clear(); } catch (_) {} })();",
                frame->GetURL(), 0);
            storage_cleared = true;
        }
    }
    cm->FlushStore(nullptr);
    if (emit_) {
        std::ostringstream oss;
        oss << "{\"type\":\"session_cleared\",\"reason\":\""
            << (storage_cleared ? "cookies_and_storage" : "cookies_only") << "\"}";
        emit_(oss.str());
    }
}

void ScenaClient::SetColorScheme(bool dark_mode) {
    ApplyColorSchemeAll(dark_mode);
}

int ScenaClient::NextDevToolsIdLocked() {
    if (next_devtools_id_ <= 0 || next_devtools_id_ >= 1000000000) {
        next_devtools_id_ = 10;
    }
    return next_devtools_id_++;
}

void ScenaClient::ApplyColorScheme(CefRefPtr<CefBrowser> browser, bool dark_mode) {
    if (!browser || !browser->GetHost()) return;
    std::string scheme = dark_mode ? "dark" : "light";
    std::string user_agent;
    int media_id = 0;
    int ua_id = 0;
    {
        std::lock_guard<std::mutex> lock(mu_);
        std::string ch_id = LookupChannelForBrowserLocked(browser);
        const ChannelPolicy* pol = &policy_;
        if (!ch_id.empty()) {
            if (auto it = slots_.find(ch_id); it != slots_.end()) {
                pol = &it->second.policy;
            }
        }
        if (!pol->dark_theme_scheme.empty() && dark_mode) {
            scheme = pol->dark_theme_scheme;
        }
        user_agent = pol->user_agent;
        media_id = NextDevToolsIdLocked();
        if (!user_agent.empty()) {
            ua_id = NextDevToolsIdLocked();
        }
    }
    std::string msg = "{\"id\":" + std::to_string(media_id) +
                      ",\"method\":\"Emulation.setEmulatedMedia\",\"params\":{\"features\":[{\"name\":\"prefers-color-scheme\",\"value\":\"" +
                      scena::ipc::json_escape(scheme) + "\"}]}}";
    browser->GetHost()->SendDevToolsMessage(msg.data(), msg.size());
    if (!user_agent.empty()) {
        std::string ua = "{\"id\":" + std::to_string(ua_id) +
                         ",\"method\":\"Emulation.setUserAgentOverride\",\"params\":{\"userAgent\":\"" +
                         scena::ipc::json_escape(user_agent) + "\"}}";
        browser->GetHost()->SendDevToolsMessage(ua.data(), ua.size());
    }
    InstallDocumentStartDarkTheme(browser, dark_mode);
}

void ScenaClient::InstallDocumentStartDarkTheme(CefRefPtr<CefBrowser> browser, bool dark_mode) {
    if (!browser || !browser->GetHost()) return;
    std::string storage_js;
    scena::policy::DocStartPlan plan;
    int remove_msg_id = 0;
    int add_msg_id = 0;
    std::string slot_ch_id;
    {
        std::lock_guard<std::mutex> lock(mu_);
        slot_ch_id = LookupChannelForBrowserLocked(browser);
        if (!slot_ch_id.empty()) {
            if (auto it = slots_.find(slot_ch_id); it != slots_.end()) {
                storage_js = it->second.policy.dark_theme_storage_js;
                plan = it->second.docstart_tracker.plan(dark_mode, storage_js);
                if (!plan.remove_id.empty()) {
                    remove_msg_id = NextDevToolsIdLocked();
                }
                if (plan.add_needed) {
                    add_msg_id = NextDevToolsIdLocked();
                }
            }
        }
    }

    if (!slot_ch_id.empty() && !plan.remove_id.empty()) {
        std::string rm = "{\"id\":" + std::to_string(remove_msg_id) +
                         ",\"method\":\"Page.removeScriptToEvaluateOnNewDocument\",\"params\":{\"identifier\":\"" +
                         scena::ipc::json_escape(plan.remove_id) + "\"}}";
        browser->GetHost()->SendDevToolsMessage(rm.data(), rm.size());
    }

    std::string script;
    if (dark_mode) {
        script = "(() => { try { document.documentElement.style.colorScheme = 'dark'; "
                 "if (!document.getElementById('__scena_docstart_dark')) { "
                 "const st = document.createElement('style'); st.id='__scena_docstart_dark'; "
                 "st.textContent='html,body{color-scheme:dark;background-color:#0a0b0e;}'; "
                 "(document.head||document.documentElement).appendChild(st); } ";
        if (!storage_js.empty()) {
            script += storage_js + " ";
        }
        script += "} catch(_) {} })();";
    } else {
        script = "(() => { try { document.documentElement.style.colorScheme = 'light'; "
                 "const st = document.getElementById('__scena_docstart_dark'); if (st) st.remove(); "
                 "} catch(_) {} })();";
    }

    if (!slot_ch_id.empty() && plan.add_needed && dark_mode) {
        std::string msg = "{\"id\":" + std::to_string(add_msg_id) +
                          ",\"method\":\"Page.addScriptToEvaluateOnNewDocument\",\"params\":{\"source\":\"" +
                          scena::ipc::json_escape(script) + "\"}}";
        if (browser->GetHost()->SendDevToolsMessage(msg.data(), msg.size())) {
            std::lock_guard<std::mutex> lock(mu_);
            if (auto it = slots_.find(slot_ch_id); it != slots_.end()) {
                it->second.docstart_tracker.record_add_sent(add_msg_id, storage_js);
            }
        }
    }

    // Apply immediately on the live main frame so dark<->light switches take effect without reload.
    if (auto frame = browser->GetMainFrame()) {
        frame->ExecuteJavaScript(script, frame->GetURL(), 0);
    }
}

void ScenaClient::OnDevToolsResult(CefRefPtr<CefBrowser> browser,
                                   int message_id,
                                   bool success,
                                   const void* result,
                                   size_t result_size) {
    std::string identifier;
    if (success && result && result_size > 0) {
        std::string json(static_cast<const char*>(result), result_size);
        identifier = scena::ipc::extract_json_string(json, "identifier");
    }
    std::string remove_id;
    int remove_msg_id = 0;
    {
        std::lock_guard<std::mutex> lock(mu_);
        std::string ch_id = LookupChannelForBrowserLocked(browser);
        if (ch_id.empty()) {
            return;
        }
        auto it = slots_.find(ch_id);
        if (it == slots_.end() || !it->second.docstart_tracker.tracks_msg_id(message_id)) {
            return;
        }
        remove_id = it->second.docstart_tracker.on_add_result(message_id, identifier);
        if (!remove_id.empty()) {
            remove_msg_id = NextDevToolsIdLocked();
        }
    }
    if (!remove_id.empty() && browser && browser->GetHost()) {
        std::string rm = "{\"id\":" + std::to_string(remove_msg_id) +
                         ",\"method\":\"Page.removeScriptToEvaluateOnNewDocument\",\"params\":{\"identifier\":\"" +
                         scena::ipc::json_escape(remove_id) + "\"}}";
        browser->GetHost()->SendDevToolsMessage(rm.data(), rm.size());
    }
}

void ScenaClient::ApplyChannelHints(CefRefPtr<CefBrowser> browser, bool dark_mode, const ChannelPolicy& pol) {
    if (!browser) return;
    auto frame = browser->GetMainFrame();
    if (!frame) return;
    if (dark_mode && !pol.dark_theme_storage_js.empty()) {
        frame->ExecuteJavaScript(pol.dark_theme_storage_js, frame->GetURL(), 0);
    }
    if (!pol.custom_css.empty()) {
        std::string escaped = scena::ipc::json_escape(pol.custom_css);
        std::string js = "(() => { if (document.getElementById('__scena_custom_css')) return; const s = document.createElement('style'); s.id='__scena_custom_css'; s.textContent=\"" + escaped + "\"; (document.head||document.documentElement).appendChild(s); })();";
        frame->ExecuteJavaScript(js, frame->GetURL(), 0);
    }
    if (!pol.user_script.empty()) {
        frame->ExecuteJavaScript(pol.user_script, frame->GetURL(), 0);
    }
}

bool ScenaClient::IsHostAllowedForPolicy(const ChannelPolicy& pol, const std::string& url, bool is_main_frame) const {
    return scena::policy::is_host_allowed(
        url,
        is_main_frame,
        pol.allowed_hosts,
        pol.auth_hosts,
        pol.extra_allowed_hosts,
        pol.channel_id);
}

bool ScenaClient::EnsureShmMapped(size_t bytes) {
    if (bytes == 0 || bytes > std::numeric_limits<size_t>::max() / 2) {
        return false;
    }
    const size_t total_bytes = bytes * 2;  // Double-buffered slots 0 and 1 prevent reader tearing.
    if (shm_ptr_ && shm_size_ >= total_bytes) {
        return true;
    }
    if (shm_ptr_ && shm_ptr_ != MAP_FAILED) {
        ::munmap(shm_ptr_, shm_size_);
        shm_ptr_ = nullptr;
        shm_size_ = 0;
    }
    if (shm_fd_ < 0) {
        shm_fd_ = ::open(shm_path_.c_str(), O_RDWR | O_CREAT | O_NOFOLLOW, 0600);
        if (shm_fd_ < 0) return false;
        struct stat st {};
        if (::fstat(shm_fd_, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != ::geteuid()) {
            ::close(shm_fd_);
            shm_fd_ = -1;
            return false;
        }
    }
    if (::ftruncate(shm_fd_, static_cast<off_t>(total_bytes)) != 0) {
        return false;
    }
    void* ptr = ::mmap(nullptr, total_bytes, PROT_READ | PROT_WRITE, MAP_SHARED, shm_fd_, 0);
    if (ptr == MAP_FAILED) {
        return false;
    }
    shm_ptr_ = ptr;
    shm_size_ = total_bytes;
    return true;
}

void ScenaClient::GetViewRect(CefRefPtr<CefBrowser> /*browser*/, CefRect& rect) {
    std::lock_guard<std::mutex> lock(mu_);
    rect = CefRect(0, 0, width_, height_);
}

bool ScenaClient::GetScreenInfo(CefRefPtr<CefBrowser> /*browser*/, CefScreenInfo& screen_info) {
    std::lock_guard<std::mutex> lock(mu_);
    screen_info.device_scale_factor = scale_factor_;
    screen_info.rect = CefRect(0, 0, width_, height_);
    screen_info.available_rect = screen_info.rect;
    return true;
}

void ScenaClient::OnPaint(CefRefPtr<CefBrowser> browser,
                          PaintElementType type,
                          const RectList& /*dirtyRects*/,
                          const void* buffer,
                          int width,
                          int height) {
    if (type != PET_VIEW || !buffer || width <= 0 || height <= 0) return;
    size_t stride = static_cast<size_t>(width) * 4;
    size_t total = stride * static_cast<size_t>(height);
    uint64_t seq = 0;
    int buf_idx = 0;
    {
        std::lock_guard<std::mutex> lock(mu_);
        CefRefPtr<CefBrowser> active = popup_stack_.top(browser_);
        if (active && browser && !browser->IsSame(active)) {
            return;
        }
        if (!EnsureShmMapped(total)) return;
        seq = ++frame_seq_;
        buf_idx = static_cast<int>(seq & 1u);
        auto* dst = static_cast<uint8_t*>(shm_ptr_) + (static_cast<size_t>(buf_idx) * total);
        std::memcpy(dst, buffer, total);
    }
    std::ostringstream oss;
    oss << "{\"type\":\"frame\""
        << ",\"width\":" << width
        << ",\"height\":" << height
        << ",\"stride\":" << stride
        << ",\"bufferIndex\":" << buf_idx
        << ",\"shmPath\":\"" << scena::ipc::json_escape(shm_path_) << "\""
        << ",\"frameSeq\":" << seq << "}";
    if (emit_) emit_(oss.str());
}

bool ScenaClient::OnBeforeBrowse(CefRefPtr<CefBrowser> browser,
                                 CefRefPtr<CefFrame> frame,
                                 CefRefPtr<CefRequest> request,
                                 bool /*user_gesture*/,
                                 bool /*is_redirect*/) {
    if (!frame || !request) return false;
    bool is_main = frame->IsMain();
    std::string url = request->GetURL().ToString();
    bool allowed = false;
    std::string ch_id;
    {
        std::lock_guard<std::mutex> lock(mu_);
        ch_id = LookupChannelForBrowserLocked(browser);
        const ChannelPolicy* pol = &policy_;
        if (!ch_id.empty()) {
            if (auto it = slots_.find(ch_id); it != slots_.end()) {
                pol = &it->second.policy;
            }
        }
        allowed = IsHostAllowedForPolicy(*pol, url, is_main);
    }
    if (!allowed) {
        if (is_main) {
            std::string host = scena::ipc::extract_host(url);
            std::ostringstream oss;
            oss << "{\"type\":\"blocked\""
                << ",\"channelID\":\"" << scena::ipc::json_escape(ch_id) << "\""
                << ",\"url\":\"" << scena::ipc::json_escape(url) << "\""
                << ",\"blockedHost\":\"" << scena::ipc::json_escape(host) << "\""
                << ",\"reason\":\"Host outside channel allowlist\"}";
            if (emit_) emit_(oss.str());
        }
        return true;
    }
    return false;
}

std::string ScenaClient::BuildBridgeJS(const ChannelPolicy& pol) const {
    std::ostringstream js;
    js << "(() => { if (window.__scenaMedia) return;"
       << "const titleSel = " << json_array(pol.title_selectors) << ";"
       << "const subSel = " << json_array(pol.sub_selectors) << ";"
       << "const imgSel = " << json_array(pol.cover_selectors) << ";"
       << "function firstText(l){for(const s of l){try{const e=document.querySelector(s);if(e&&e.textContent&&e.textContent.trim())return e.textContent.trim();}catch(_){}}return '';}"
       << "function firstImg(l){for(const s of l){try{const e=document.querySelector(s);if(e&&e.src&&e.src.startsWith('https://'))return e.src;}catch(_){}}return '';}"
       << "function jsonLd(){for(const sc of document.querySelectorAll('script[type=\"application/ld+json\"]')){try{const d=JSON.parse(sc.textContent||'{}');const i=d.image||(d['@graph']&&d['@graph'][0]&&d['@graph'][0].image);if(typeof i==='string'&&i.startsWith('https://'))return i;if(i&&typeof i.url==='string'&&i.url.startsWith('https://'))return i.url;}catch(_){}}return '';}"
       << scena::policy::media_playing_probe_js()
       << "let lastPlaying = null;"
       << "window.__scenaMedia = { report() { try {"
       << "const ms = navigator.mediaSession && navigator.mediaSession.metadata;"
       << "const msArt = ms && ms.artwork && ms.artwork.length ? ms.artwork[ms.artwork.length-1].src : '';"
       << "const og = document.querySelector('meta[property=\"og:image\"]');"
       << "const ogUrl = og && og.content && og.content.startsWith('https://') ? og.content : '';"
       << "const ldUrl = jsonLd(); const domImg = firstImg(imgSel);"
       << "const art = (msArt&&msArt.startsWith('https://')?msArt:'') || ldUrl || ogUrl || domImg;"
       << "const strat = msArt ? 'media_session' : (ldUrl ? 'json_ld' : (ogUrl ? 'og_image' : (domImg ? 'dom_selector' : '')));"
       << "const playingNow = anyPlaying(); lastPlaying = playingNow;"
       << "const payload = JSON.stringify({url:location.href,title:firstText(titleSel)||(ms&&ms.title)||document.title||'',subtitle:firstText(subSel)||(ms&&ms.artist)||'',ogImageURL:art,artworkStrategy:strat,playing:playingNow});"
       << "if (window.scenaMediaReport) window.scenaMediaReport(payload);"
       << "} catch (_) {} } };"
       << "const origPush = history.pushState, origReplace = history.replaceState;"
       << "history.pushState = function(){ const r = origPush.apply(this, arguments); setTimeout(()=>window.__scenaMedia.report(), 150); return r; };"
       << "history.replaceState = function(){ const r = origReplace.apply(this, arguments); setTimeout(()=>window.__scenaMedia.report(), 150); return r; };"
       << "window.addEventListener('popstate', ()=>setTimeout(()=>window.__scenaMedia.report(), 150));"
       << "document.addEventListener('play', ()=>setTimeout(()=>window.__scenaMedia.report(), 100), true);"
       << "document.addEventListener('pause', ()=>setTimeout(()=>window.__scenaMedia.report(), 100), true);"
       << "document.addEventListener('ended', ()=>setTimeout(()=>window.__scenaMedia.report(), 100), true);"
       << "document.addEventListener('volumechange', ()=>setTimeout(()=>{ if (anyPlaying() !== lastPlaying) window.__scenaMedia.report(); }, 100), true);"
       << "window.__scenaMedia.report(); })();";
    return js.str();
}

std::string ScenaClient::BuildMediaIdentityJS() const {
    return R"JS((() => {
  try {
    const probe = () => {
    try {
    const norm = s => (typeof s === 'string' ? s.replace(/\s+/g, ' ').trim() : '');
    const utf8Len = s => { try { return new TextEncoder().encode(s).length; } catch (_) { return s.length * 2; } };
    const blocks = [];
    const nodes = document.querySelectorAll('script[type="application/ld+json"]');
    for (let i = 0; i < nodes.length && blocks.length < 8; i++) {
      const txt = (nodes[i].textContent || '').trim();
      if (txt && utf8Len(txt) <= 16384) blocks.push(txt);
    }
    const readMeta = sel => {
      try { const el = document.querySelector(sel); return el ? norm(el.getAttribute('content') || '').slice(0, 512) : ''; } catch (_) { return ''; }
    };
    const domSels = [
      '[data-uia="video-title"] h4', '[data-uia="video-title"]',
      '.previewModal--player-titleTreatment-logo[alt]',
      'h1[data-uia="title-info-title"]', '[data-automation-id="title"]', 'h1'
    ];
    const ignored = new Set(['netflix', 'home', 'browse', 'sign in', 'prime video', 'amazon prime video']);
    let domTitle = '';
    for (const sel of domSels) {
      const els = document.querySelectorAll(sel);
      for (let i = 0; i < els.length && i < 4; i++) {
        const el = els[i];
        let raw = el.tagName === 'IMG' ? (el.getAttribute('alt') || '') : (el.textContent || '');
        const t = norm(raw).slice(0, 256);
        if (t && !ignored.has(t.toLowerCase())) { domTitle = t; break; }
      }
      if (domTitle) break;
    }
    let domYear = null;
    for (const sel of ['.previewModal--detailsMetadata .year', '[data-uia="item-year"]', '[data-automation-id="release-year-badge"]']) {
      const el = document.querySelector(sel);
      if (el) {
        const m = norm(el.textContent || '').match(/\b((?:18|19|20)\d{2})\b/);
        if (m) { const y = parseInt(m[1], 10); if (y >= 1888 && y <= 2035) { domYear = y; break; } }
      }
    }
    let domMediaTypeHint = '';
    for (const sel of ['.previewModal--detailsMetadata .duration', '[data-uia="item-seasons"]']) {
      const el = document.querySelector(sel);
      if (el && /(?:seasons?|episodes?|limited series|季|集)/i.test(norm(el.textContent || ''))) { domMediaTypeHint = 'tv'; break; }
    }
    const domWatchProviders = [];
    const seen = new Set();
    const denied = /(?:watchlist|registration\/signin|ap\/signin|\blogin\b)/i;
    for (const sel of ['[data-testid*="watch-option"]', 'a[aria-label*="Watch on"]', 'a[href*="offsite"]']) {
      const pels = document.querySelectorAll(sel);
      for (let i = 0; i < pels.length && domWatchProviders.length < 20; i++) {
        const el = pels[i];
        const a = el.tagName === 'A' ? el : (el.querySelector && el.querySelector('a[href]'));
        const href = a ? (a.getAttribute('href') || '').trim() : '';
        if (href && denied.test(href)) continue;
        const img = el.querySelector && el.querySelector('img[alt]');
        const aria = norm(el.getAttribute('aria-label') || (a ? a.getAttribute('aria-label') : '') || '').replace(/^watch on\s+/i, '');
        const name = (aria || (img ? norm(img.getAttribute('alt') || '') : '') || norm(el.textContent || '')).slice(0, 48);
        if (!name || seen.has(name.toLowerCase())) continue;
        seen.add(name.toLowerCase());
        const low = norm(el.textContent || '').toLowerCase();
        const offer = /\bfree\b|\bads\b/.test(low) ? 'free' : (/\brent\b/.test(low) ? 'rent' : (/\bbuy\b/.test(low) ? 'buy' : 'subscription'));
        domWatchProviders.push({ name, offer, href });
      }
    }
    const ms = navigator.mediaSession && navigator.mediaSession.metadata;
    const payload = JSON.stringify({
      jsonLDBlocks: blocks,
      ogTitle: readMeta('meta[property="og:title"]'),
      ogType: readMeta('meta[property="og:type"]'),
      ogImage: readMeta('meta[property="og:image"]'),
      metaTitle: readMeta('meta[name="title"]'),
      documentTitle: norm(document.title || '').slice(0, 512),
      href: location.href,
      mediaSessionTitle: ms ? norm(ms.title || '').slice(0, 256) : '',
      mediaSessionArtist: ms ? norm(ms.artist || '').slice(0, 256) : '',
      domTitle, domYear, domMediaTypeHint, domWatchProviders
    });
    if (utf8Len(payload) <= 65536 && window.scenaMediaIdentity) {
      window.scenaMediaIdentity(payload);
    }
    } catch (_) {}
    };
    const isMain = !!window.__scenaIdentityProbe;
    window.__scenaIdentityProbe = probe;
    if (!isMain) {
      const origP = history.pushState, origR = history.replaceState;
      history.pushState = function(){ const r = origP.apply(this, arguments); setTimeout(probe, 450); setTimeout(probe, 1500); return r; };
      history.replaceState = function(){ const r = origR.apply(this, arguments); setTimeout(probe, 450); setTimeout(probe, 1500); return r; };
      window.addEventListener('popstate', () => { setTimeout(probe, 450); });
    }
    probe();
  } catch (_) {}
})();)JS";
}

void ScenaClient::OnLoadingProgressChange(CefRefPtr<CefBrowser> browser, double progress) {
    if (!emit_ || !browser) return;
    bool is_active_browser = false;
    std::string channel_id;
    {
        std::lock_guard<std::mutex> lock(mu_);
        is_active_browser = browser_ && browser->IsSame(browser_);
        channel_id = pool_.active_channel_id();
    }
    if (!is_active_browser) return;
    std::ostringstream oss;
    oss << "{\"type\":\"load_progress\",\"channelID\":\"" << scena::ipc::json_escape(channel_id)
        << "\",\"progress\":" << progress << "}";
    emit_(oss.str());
}

void ScenaClient::OnFullscreenModeChange(CefRefPtr<CefBrowser> browser, bool fullscreen) {
    if (!emit_ || !browser) return;
    std::string channel_id;
    {
        std::lock_guard<std::mutex> lock(mu_);
        channel_id = LookupChannelForBrowserLocked(browser);
    }
    if (channel_id.empty()) return;
    std::ostringstream oss;
    oss << "{\"type\":\"fullscreen\""
        << ",\"fullscreen\":" << (fullscreen ? "true" : "false")
        << ",\"channelID\":\"" << scena::ipc::json_escape(channel_id) << "\"}";
    emit_(oss.str());
}

void ScenaClient::OnAddressChange(CefRefPtr<CefBrowser> browser,
                                  CefRefPtr<CefFrame> frame,
                                  const CefString& /*url*/) {
    if (!frame || !browser) return;
    bool is_active_browser = false;
    std::string js;
    {
        std::lock_guard<std::mutex> lock(mu_);
        is_active_browser = browser_ && browser->IsSame(browser_);
        if (!scena::policy::should_emit_main_nav(is_active_browser, frame->IsMain())) {
            return;
        }
        std::string ch_id = LookupChannelForBrowserLocked(browser);
        auto it = slots_.find(ch_id);
        js = BuildBridgeJS(it != slots_.end() ? it->second.policy : policy_);
    }
    EmitNavState(browser);
    frame->ExecuteJavaScript(js, frame->GetURL(), 0);
}

void ScenaClient::EmitNavState(CefRefPtr<CefBrowser> browser) {
    if (!browser || !emit_) return;
    std::string ch_id;
    {
        std::lock_guard<std::mutex> lock(mu_);
        ch_id = LookupChannelForBrowserLocked(browser);
    }
    std::string url = browser->GetMainFrame() ? browser->GetMainFrame()->GetURL().ToString() : "";
    std::ostringstream oss;
    oss << "{\"type\":\"nav\""
        << ",\"channelID\":\"" << scena::ipc::json_escape(ch_id) << "\""
        << ",\"url\":\"" << scena::ipc::json_escape(url) << "\""
        << ",\"canGoBack\":" << (browser->CanGoBack() ? "true" : "false")
        << ",\"canGoForward\":" << (browser->CanGoForward() ? "true" : "false") << "}";
    emit_(oss.str());
}

void ScenaClient::OnLoadEnd(CefRefPtr<CefBrowser> browser,
                            CefRefPtr<CefFrame> frame,
                            int /*httpStatusCode*/) {
    if (!frame || !browser) return;
    std::vector<CefString> frame_ids;
    browser->GetFrameIdentifiers(frame_ids);
    std::vector<std::string> live_ids;
    live_ids.reserve(frame_ids.size());
    for (const auto& id : frame_ids) {
        live_ids.push_back(id.ToString());
    }
    const std::string frame_id = frame->GetIdentifier().ToString();
    std::string js;
    bool dark = true;
    bool is_active_browser = false;
    bool is_pooled = false;
    bool aggregate_changed = false;
    bool aggregate_playing = false;
    std::string ch_id;
    ChannelPolicy slot_policy;
    {
        std::lock_guard<std::mutex> lock(mu_);
        dark = dark_mode_;
        is_active_browser = browser_ && browser->IsSame(browser_);
        ch_id = LookupChannelForBrowserLocked(browser);
        if (!ch_id.empty()) {
            is_pooled = true;
            auto it = slots_.find(ch_id);
            if (it != slots_.end()) {
                slot_policy = it->second.policy;
                bool before = it->second.playback_tracker.any_playing();
                (void)it->second.playback_tracker.prune_dead_frames(live_ids);
                (void)it->second.playback_tracker.set_frame_playing(frame_id, false);
                aggregate_playing = it->second.playback_tracker.any_playing();
                aggregate_changed = (before != aggregate_playing);
            } else {
                slot_policy = policy_;
            }
            js = frame->IsMain() ? BuildBridgeJS(slot_policy) : scena::policy::subframe_media_bridge_js();
        }
    }
    if (aggregate_changed && emit_) {
        std::string main_url = browser->GetMainFrame() ? browser->GetMainFrame()->GetURL().ToString() : "";
        if (!main_url.empty()) {
            std::ostringstream oss;
            oss << "{\"type\":\"media\""
                << ",\"channelID\":\"" << scena::ipc::json_escape(ch_id) << "\""
                << ",\"url\":\"" << scena::ipc::json_escape(main_url) << "\""
                << ",\"playing\":" << (aggregate_playing ? "true" : "false")
                << ",\"subframe\":true}";
            emit_(oss.str());
        }
    }
    if (!frame->IsMain()) {
        if (is_pooled) {
            frame->ExecuteJavaScript(js, frame->GetURL(), 0);
        }
        return;
    }
    ApplyColorScheme(browser, dark);
    if (is_pooled) {
        ApplyChannelHints(browser, dark, slot_policy);
        frame->ExecuteJavaScript(js, frame->GetURL(), 0);
    }
    if (is_active_browser) {
        EmitNavState(browser);
        std::string id_js = BuildMediaIdentityJS();
        frame->ExecuteJavaScript(id_js, frame->GetURL(), 0);
    }
}

void ScenaClient::OnLoadError(CefRefPtr<CefBrowser> browser,
                              CefRefPtr<CefFrame> frame,
                              ErrorCode errorCode,
                              const CefString& errorText,
                              const CefString& failedUrl) {
    if (!frame || !frame->IsMain() || errorCode == ERR_ABORTED || !emit_) return;
    bool is_active_browser = false;
    std::string ch_id;
    {
        std::lock_guard<std::mutex> lock(mu_);
        is_active_browser = browser_ && browser && browser->IsSame(browser_);
        ch_id = LookupChannelForBrowserLocked(browser);
    }
    if (!is_active_browser) return;
    std::ostringstream oss;
    oss << "{\"type\":\"error\""
        << ",\"channelID\":\"" << scena::ipc::json_escape(ch_id) << "\""
        << ",\"url\":\"" << scena::ipc::json_escape(failedUrl.ToString()) << "\""
        << ",\"error\":\"" << scena::ipc::json_escape(errorText.ToString()) << "\"}";
    emit_(oss.str());
}

bool ScenaClient::OnProcessMessageReceived(CefRefPtr<CefBrowser> browser,
                                           CefRefPtr<CefFrame> frame,
                                           CefProcessId /*source_process*/,
                                           CefRefPtr<CefProcessMessage> message) {
    std::string ch_id;
    {
        std::lock_guard<std::mutex> lock(mu_);
        ch_id = LookupChannelForBrowserLocked(browser);
    }
    if (ch_id.empty()) return false;
    if (message->GetName() == "scenaSubframeMediaReport" && message->GetArgumentList()->GetSize() > 0 && emit_) {
        if (!frame || frame->IsMain()) return true;
        std::string raw = message->GetArgumentList()->GetString(0).ToString();
        if (raw.size() > scena::policy::kMaxMediaPayloadBytes) {
            return true;
        }
        bool sub_playing = false;
        if (!scena::ipc::has_json_bool(raw, "playing", sub_playing)) {
            return true;
        }
        std::vector<CefString> frame_ids;
        browser->GetFrameIdentifiers(frame_ids);
        std::vector<std::string> live_ids;
        live_ids.reserve(frame_ids.size());
        for (const auto& id : frame_ids) live_ids.push_back(id.ToString());
        const std::string frame_id = frame->GetIdentifier().ToString();
        bool changed = false;
        bool aggregate_playing = false;
        {
            std::lock_guard<std::mutex> lock(mu_);
            if (auto it = slots_.find(ch_id); it != slots_.end()) {
                bool before = it->second.playback_tracker.any_playing();
                (void)it->second.playback_tracker.prune_dead_frames(live_ids);
                (void)it->second.playback_tracker.set_frame_playing(frame_id, sub_playing);
                aggregate_playing = it->second.playback_tracker.any_playing();
                changed = (before != aggregate_playing);
            }
        }
        if (changed) {
            std::string main_url = browser->GetMainFrame() ? browser->GetMainFrame()->GetURL().ToString() : "";
            if (!main_url.empty()) {
                std::ostringstream oss;
                oss << "{\"type\":\"media\""
                    << ",\"channelID\":\"" << scena::ipc::json_escape(ch_id) << "\""
                    << ",\"url\":\"" << scena::ipc::json_escape(main_url) << "\""
                    << ",\"playing\":" << (aggregate_playing ? "true" : "false") << "}";
                emit_(oss.str());
            }
        }
        return true;
    }
    if (message->GetName() == "scenaMediaIdentity" && message->GetArgumentList()->GetSize() > 0 && emit_) {
        std::string raw = message->GetArgumentList()->GetString(0).ToString();
        if (raw.size() > scena::policy::kMaxMediaPayloadBytes) {
            return true;
        }
        std::string page_url = scena::ipc::extract_json_string(raw, "href");
        std::ostringstream oss;
        oss << "{\"type\":\"media_identity\""
            << ",\"channelID\":\"" << scena::ipc::json_escape(ch_id) << "\""
            << ",\"url\":\"" << scena::ipc::json_escape(page_url) << "\""
            << ",\"payloadJSON\":\"" << scena::ipc::json_escape(raw) << "\"}";
        emit_(oss.str());
        return true;
    }
    if (message->GetName() == "scenaMediaReport" && message->GetArgumentList()->GetSize() > 0 && emit_) {
        if (frame && !frame->IsMain()) return true;
        std::string raw = message->GetArgumentList()->GetString(0).ToString();
        if (raw.size() > scena::policy::kMaxMediaPayloadBytes) {
            return true;
        }
        bool playing = false;
        bool has_playing = scena::ipc::has_json_bool(raw, "playing", playing);
        if (has_playing && frame) {
            std::vector<CefString> frame_ids;
            browser->GetFrameIdentifiers(frame_ids);
            std::vector<std::string> live_ids;
            live_ids.reserve(frame_ids.size());
            for (const auto& id : frame_ids) live_ids.push_back(id.ToString());
            const std::string frame_id = frame->GetIdentifier().ToString();
            std::lock_guard<std::mutex> lock(mu_);
            if (auto it = slots_.find(ch_id); it != slots_.end()) {
                (void)it->second.playback_tracker.prune_dead_frames(live_ids);
                (void)it->second.playback_tracker.set_frame_playing(frame_id, playing);
                playing = it->second.playback_tracker.any_playing();
            }
        }
        std::ostringstream oss;
        oss << "{\"type\":\"media\""
            << ",\"channelID\":\"" << scena::ipc::json_escape(ch_id) << "\""
            << ",\"url\":\"" << scena::ipc::json_escape(scena::ipc::extract_json_string(raw, "url")) << "\""
            << ",\"title\":\"" << scena::ipc::json_escape(scena::ipc::extract_json_string(raw, "title")) << "\""
            << ",\"subtitle\":\"" << scena::ipc::json_escape(scena::ipc::extract_json_string(raw, "subtitle")) << "\""
            << ",\"ogImageURL\":\"" << scena::ipc::json_escape(scena::ipc::extract_json_string(raw, "ogImageURL")) << "\""
            << ",\"artworkStrategy\":\"" << scena::ipc::json_escape(scena::ipc::extract_json_string(raw, "artworkStrategy")) << "\"";
        if (has_playing) {
            oss << ",\"playing\":" << (playing ? "true" : "false");
        }
        oss << "}";
        emit_(oss.str());
        return true;
    }
    return false;
}

void ScenaClient::OnAfterCreated(CefRefPtr<CefBrowser> browser) {
    OnPooledBrowserCreated(browser);
}

void ScenaClient::OnBeforeClose(CefRefPtr<CefBrowser> browser) {
    bool should_quit = false;
    OnPooledBrowserBeforeClose(browser, &should_quit);
    if (should_quit) {
        CefQuitMessageLoop();
    }
}

bool ScenaClient::BeginShutdown() {
    DrainPoolForShutdown();
    std::lock_guard<std::mutex> lock(mu_);
    return !pool_.empty() || !popup_stack_.empty() || !closing_browsers_.empty();
}

bool ScenaClient::OnBeforePopup(CefRefPtr<CefBrowser> browser,
                                CefRefPtr<CefFrame> /*frame*/,
                                int /*popup_id*/,
                                const CefString& target_url,
                                const CefString& /*target_frame_name*/,
                                CefLifeSpanHandler::WindowOpenDisposition /*target_disposition*/,
                                bool user_gesture,
                                const CefPopupFeatures& /*popupFeatures*/,
                                CefWindowInfo& windowInfo,
                                CefRefPtr<CefClient>& client,
                                CefBrowserSettings& settings,
                                CefRefPtr<CefDictionaryValue>& /*extra_info*/,
                                bool* no_javascript_access) {
    std::string url = target_url.ToString();
    bool allowed = false;
    bool is_auth_popup = false;
    std::string ch_id;
    {
        std::lock_guard<std::mutex> lock(mu_);
        ch_id = LookupChannelForBrowserLocked(browser);
        const ChannelPolicy* pol = &policy_;
        if (!ch_id.empty()) {
            if (auto it = slots_.find(ch_id); it != slots_.end()) {
                pol = &it->second.policy;
            }
        }
        allowed = IsHostAllowedForPolicy(*pol, url, true);
        is_auth_popup = scena::policy::is_auth_popup_url(url, user_gesture, pol->auth_hosts);
    }
    // Fail closed: is_auth_popup_url NEVER overrides a rejected allowlist decision.
    if (allowed && is_auth_popup) {
        windowInfo.SetAsWindowless(0);
        windowInfo.shared_texture_enabled = false;
        settings.windowless_frame_rate = 30;
        client = this;
        if (no_javascript_access) {
            *no_javascript_access = false;
        }
        return false;
    }
    if (allowed && browser && browser->GetMainFrame()) {
        browser->GetMainFrame()->LoadURL(url);
        return true;
    }
    if (emit_) {
        std::string host = scena::ipc::extract_host(url);
        std::ostringstream oss;
        oss << "{\"type\":\"blocked\",\"channelID\":\"" << scena::ipc::json_escape(ch_id)
            << "\",\"url\":\"" << scena::ipc::json_escape(url)
            << "\",\"blockedHost\":\"" << scena::ipc::json_escape(host)
            << "\",\"reason\":\"Popup host outside channel allowlist\"}";
        emit_(oss.str());
    }
    return true;
}

bool ScenaClient::CanDownload(CefRefPtr<CefBrowser> /*browser*/,
                              const CefString& url,
                              const CefString& /*request_method*/) {
    if (emit_) {
        std::ostringstream oss;
        oss << "{\"type\":\"blocked\""
            << ",\"url\":\"" << scena::ipc::json_escape(url.ToString()) << "\""
            << ",\"reason\":\"Downloads are disabled in Scena WebChannels\"}";
        emit_(oss.str());
    }
    return false;
}

bool ScenaClient::OnBeforeDownload(CefRefPtr<CefBrowser> /*browser*/,
                                   CefRefPtr<CefDownloadItem> download_item,
                                   const CefString& suggested_name,
                                   CefRefPtr<CefBeforeDownloadCallback> /*callback*/) {
    if (emit_) {
        std::string url = download_item ? download_item->GetURL().ToString() : "";
        std::ostringstream oss;
        oss << "{\"type\":\"blocked\""
            << ",\"url\":\"" << scena::ipc::json_escape(url) << "\""
            << ",\"blockedHost\":\"" << scena::ipc::json_escape(scena::ipc::extract_host(url)) << "\""
            << ",\"reason\":\"Blocked download: " << scena::ipc::json_escape(suggested_name.ToString()) << "\"}";
        emit_(oss.str());
    }
    return false;
}

}  // namespace scena::cef
