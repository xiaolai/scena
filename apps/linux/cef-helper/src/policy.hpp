#pragma once

#include "ipc_protocol.hpp"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <iomanip>
#include <sstream>
#include <string>
#include <type_traits>
#include <unordered_set>
#include <vector>

namespace scena::policy {

constexpr size_t kMaxMediaPayloadBytes = 64 * 1024;

inline const std::vector<std::string>& common_auth_hosts() {
    static const std::vector<std::string> hosts = {
        "accounts.google.com",
        "accounts.youtube.com",
        "apis.google.com",
        "gds.google.com",
        "consent.google.com",
        "myaccount.google.com",
        "oauth2.googleapis.com",
        "ssl.gstatic.com",
        "gstatic.com",
        "appleid.apple.com",
        "idmsa.apple.com",
        "login.microsoftonline.com",
        "login.live.com",
        "graph.qq.com",
        "open.weixin.qq.com",
        "ptlogin2.qq.com",
        "xui.ptlogin2.qq.com",
    };
    return hosts;
}

inline const std::vector<std::string>& specific_open_auth_hosts() {
    static const std::vector<std::string> hosts = {
        "open.weixin.qq.com",
        "open.douyin.com",
        "open.weibo.com",
    };
    return hosts;
}

inline std::string extract_scheme(const std::string& url) {
    auto colon = url.find(':');
    if (colon == std::string::npos) return {};
    return scena::ipc::to_lower_ascii(url.substr(0, colon));
}

inline std::string extract_path_and_query(const std::string& url) {
    auto scheme_end = url.find("://");
    if (scheme_end == std::string::npos) return {};
    auto path_start = url.find('/', scheme_end + 3);
    if (path_start == std::string::npos) return "/";
    auto frag = url.find('#', path_start);
    return scena::ipc::to_lower_ascii(
        frag == std::string::npos ? url.substr(path_start) : url.substr(path_start, frag - path_start));
}

inline const std::vector<std::string>& amazon_auth_gateway_hosts() {
    static const std::vector<std::string> hosts = {
        "amazon.com",
        "amazon.co.jp",
        "amazon.co.uk",
        "amazon.de",
        "amazon.ca",
        "amazon.com.au",
    };
    return hosts;
}

inline std::string percent_decode_utf8(const std::string& s) {
    std::string out;
    out.reserve(s.size());
    auto hex = [](char c) -> int {
        if (c >= '0' && c <= '9') return c - '0';
        if (c >= 'a' && c <= 'f') return c - 'a' + 10;
        if (c >= 'A' && c <= 'F') return c - 'A' + 10;
        return -1;
    };
    for (size_t i = 0; i < s.size(); ++i) {
        if (s[i] == '%' && i + 2 < s.size()) {
            int hi = hex(s[i + 1]);
            int lo = hex(s[i + 2]);
            if (hi >= 0 && lo >= 0) {
                out.push_back(static_cast<char>((hi << 4) | lo));
                i += 2;
                continue;
            }
        }
        out.push_back(s[i]);
    }
    return out;
}

inline std::string extract_path_only(const std::string& url) {
    auto scheme_end = url.find("://");
    if (scheme_end == std::string::npos) return {};
    auto path_start = url.find('/', scheme_end + 3);
    if (path_start == std::string::npos) return "/";
    auto end = url.find_first_of("?#", path_start);
    return end == std::string::npos ? url.substr(path_start) : url.substr(path_start, end - path_start);
}

inline bool has_dot_dot_path_segment(const std::string& raw_url) {
    std::string raw_path = extract_path_only(raw_url);
    std::string decoded = percent_decode_utf8(raw_path);
    for (const std::string* cand : {&raw_path, &decoded}) {
        size_t start = 0;
        while (start <= cand->size()) {
            size_t end = cand->find_first_of("/\\", start);
            std::string seg = (end == std::string::npos)
                ? cand->substr(start)
                : cand->substr(start, end - start);
            if (seg == ".." || percent_decode_utf8(seg) == "..") {
                return true;
            }
            if (end == std::string::npos) break;
            start = end + 1;
        }
    }
    return false;
}

inline std::string normalized_amazon_gateway_bare_host(const std::string& url) {
    if (extract_scheme(url) != "https") return {};
    std::string host = scena::ipc::extract_host(url);
    while (!host.empty() && host.back() == '.') host.pop_back();
    if (host.empty()) return {};
    std::string bare = (host.size() > 4 && host.rfind("www.", 0) == 0) ? host.substr(4) : host;
    for (const auto& gw : amazon_auth_gateway_hosts()) {
        if (bare == gw) return bare;
    }
    return {};
}

// Allows Amazon's path-scoped auth gateways (/ap/, /ax/) on regional retail hosts only for
// channels configured with Amazon SSO auth hosts, without opening retail pages like /dp/.
inline bool is_scoped_amazon_auth_parsed(const std::string& raw_url,
                                         const std::vector<std::string>& auth_hosts) {
    if (normalized_amazon_gateway_bare_host(raw_url).empty() || has_dot_dot_path_segment(raw_url)) {
        return false;
    }
    std::string low_path = scena::ipc::to_lower_ascii(extract_path_only(raw_url));
    if (low_path.rfind("/ap/", 0) != 0 && low_path.rfind("/ax/", 0) != 0) {
        return false;
    }
    for (const auto& entry : auth_hosts) {
        std::string norm = scena::ipc::normalize_host_pattern(entry);
        for (const auto& gw : amazon_auth_gateway_hosts()) {
            if (norm == gw || (norm.size() > gw.size() + 1 &&
                               norm[norm.size() - gw.size() - 1] == '.' &&
                               norm.compare(norm.size() - gw.size(), gw.size(), gw) == 0)) {
                return true;
            }
        }
    }
    return false;
}

// Allows Prime Video's path-scoped video routes (/gp/video, /detail/) on regional Amazon hosts
// without widening allowedHosts to retail commerce pages like /dp/.
inline bool is_scoped_prime_video_amazon_parsed(const std::string& raw_url,
                                                const std::string& channel_id) {
    if (scena::ipc::to_lower_ascii(channel_id) != "com.scenaplayer.plugin.primevideo") {
        return false;
    }
    if (normalized_amazon_gateway_bare_host(raw_url).empty() || has_dot_dot_path_segment(raw_url)) {
        return false;
    }
    std::string low_path = scena::ipc::to_lower_ascii(extract_path_only(raw_url));
    return low_path == "/gp/video" ||
           low_path.rfind("/gp/video/", 0) == 0 ||
           low_path.rfind("/detail/", 0) == 0;
}

// Strict navigation allowlist check (P0-4):
// - Disallows chrome:, file:, javascript:, etc.
// - Main frame allows about:blank and about:srcdoc only for non-network schemes.
// - Subframes allow https:, blob: (data: disallowed to match Rust core).
// - Fails CLOSED when both allowed_hosts and auth_hosts are empty.
// - Always checks COMMON_AUTH_HOSTS + extra_allowed_hosts + scoped Amazon auth/Prime routes.
inline bool is_host_allowed(const std::string& url,
                            bool is_main_frame,
                            const std::vector<std::string>& allowed_hosts,
                            const std::vector<std::string>& auth_hosts,
                            const std::vector<std::string>& extra_allowed_hosts,
                            const std::string& channel_id = "") {
    std::string trimmed = url;
    while (!trimmed.empty() && (trimmed.front() == ' ' || trimmed.front() == '\t')) {
        trimmed.erase(trimmed.begin());
    }
    std::string scheme = extract_scheme(trimmed);
    if (scheme == "about") {
        std::string low = scena::ipc::to_lower_ascii(trimmed);
        return low == "about:blank" || low == "about:srcdoc";
    }
    if (!is_main_frame) {
        return scheme == "https" || scheme == "blob";
    }
    if (scheme != "https") {
        return false;
    }
    if (allowed_hosts.empty() && auth_hosts.empty()) {
        return false;
    }
    std::string host = scena::ipc::extract_host(trimmed);
    if (host.empty()) return false;
    for (const auto& p : allowed_hosts) {
        if (scena::ipc::host_matches(host, p)) return true;
    }
    for (const auto& p : auth_hosts) {
        if (scena::ipc::host_matches(host, p)) return true;
    }
    for (const auto& p : extra_allowed_hosts) {
        if (scena::ipc::host_matches(host, p)) return true;
    }
    for (const auto& p : common_auth_hosts()) {
        if (scena::ipc::host_matches(host, p)) return true;
    }
    if (is_scoped_amazon_auth_parsed(trimmed, auth_hosts)) return true;
    if (is_scoped_prime_video_amazon_parsed(trimmed, channel_id)) return true;
    return false;
}

// Identifies OAuth / SSO / QR-connect popup URLs that must open as real child popups
// to preserve window.opener and window.postMessage. Caller MUST ALSO verify is_host_allowed()
// so popup classification never overrides a rejected allowlist decision!
// Bare "open." prefix and generic "/login" substring are intentionally excluded.
inline bool is_auth_popup_url(const std::string& url,
                              bool user_gesture,
                              const std::vector<std::string>& auth_hosts) {
    std::string low = scena::ipc::to_lower_ascii(url);
    if (low == "about:blank") {
        return user_gesture;
    }
    if (extract_scheme(low) != "https") {
        return false;
    }
    std::string host = scena::ipc::extract_host(low);
    if (host.empty()) return false;
    for (const auto& p : common_auth_hosts()) {
        if (scena::ipc::host_matches(host, p)) return true;
    }
    for (const auto& p : specific_open_auth_hosts()) {
        if (scena::ipc::host_matches(host, p)) return true;
    }
    for (const auto& p : auth_hosts) {
        if (scena::ipc::host_matches(host, p)) return true;
    }
    static const char* const kPrefixes[] = {
        "signin.", "ap.", "account.", "accounts.", "auth.", "login.",
        "passport.", "id.", "oauth.", "ptlogin2.", "xui.",
        "sso.", "secure.",
    };
    for (const char* pref : kPrefixes) {
        if (host.rfind(pref, 0) == 0) return true;
    }
    static const char* const kPathTokens[] = {
        "/signin", "/ap/signin", "/auth/", "/oauth", "/oauth2",
        "/sso/", "/qrconnect", "/xlogin", "/connect/oauth",
    };
    std::string pq = extract_path_and_query(low);
    for (const char* tok : kPathTokens) {
        if (pq.find(tok) != std::string::npos) return true;
    }
    return false;
}

// Guards ClearHostData so localStorage/sessionStorage are only cleared when the current
// main-frame origin matches one of the channel's owned non-shared hosts AND is NOT a shared
// auth/SSO origin (e.g. accounts.youtube.com is rejected even when youtube.com is owned).
inline bool should_clear_origin_storage(const std::string& current_url,
                                        const std::vector<std::string>& owned_hosts) {
    if (owned_hosts.empty() || extract_scheme(current_url) != "https") {
        return false;
    }
    std::string host = scena::ipc::extract_host(current_url);
    if (host.empty()) return false;
    for (const auto& auth : common_auth_hosts()) {
        if (scena::ipc::host_matches(host, auth)) return false;
    }
    for (const auto& auth : specific_open_auth_hosts()) {
        if (scena::ipc::host_matches(host, auth)) return false;
    }
    for (const auto& p : owned_hosts) {
        if (scena::ipc::host_matches(host, p)) return true;
    }
    return false;
}

// Shared popup stack policy used directly by ScenaClient and unit-tested without CEF.
template <typename Handle, typename Equals>
class PopupStack {
public:
    void push(Handle h) { stack_.push_back(h); }

    bool empty() const { return stack_.empty(); }

    size_t size() const { return stack_.size(); }

    Handle top(Handle fallback) const {
        return stack_.empty() ? fallback : stack_.back();
    }

    bool remove_matching(const Handle& h, Equals eq) {
        for (auto it = stack_.rbegin(); it != stack_.rend(); ++it) {
            if (eq(*it, h)) {
                stack_.erase(std::next(it).base());
                return true;
            }
        }
        return false;
    }

    bool contains(const Handle& h, Equals eq) const {
        for (const auto& item : stack_) {
            if (eq(item, h)) return true;
        }
        return false;
    }

    std::vector<Handle> drain() {
        std::vector<Handle> out;
        out.swap(stack_);
        return out;
    }

private:
    std::vector<Handle> stack_;
};

// Only the main browser's main frame may update toolbar URL/history navigation state.
inline bool should_emit_main_nav(bool is_main_browser, bool is_main_frame) {
    return is_main_browser && is_main_frame;
}

// Allows warm CEF helper reuse across channels strictly when profile store UUID and Widevine CDM
// configuration match AND the target URL passes the destination channel's navigation allowlist.
inline bool can_switch_channel_in_place(const std::string& active_store_uuid,
                                        const std::string& active_widevine_dir,
                                        const std::string& req_store_uuid,
                                        const std::string& req_widevine_dir,
                                        const std::string& req_url,
                                        const std::vector<std::string>& allowed_hosts,
                                        const std::vector<std::string>& auth_hosts,
                                        const std::vector<std::string>& extra_allowed_hosts,
                                        const std::string& channel_id = "") {
    if (active_store_uuid.empty() || req_store_uuid.empty()) {
        return false;
    }
    if (active_store_uuid != req_store_uuid || active_widevine_dir != req_widevine_dir) {
        return false;
    }
    return is_host_allowed(req_url, true, allowed_hosts, auth_hosts, extra_allowed_hosts, channel_id);
}

// Clamps requested HiDPI device scale factor into a safe [1.0, 4.0] range.
inline float clamp_scale_factor(double raw) {
    if (!(raw >= 1.0)) return 1.0f;
    if (raw > 4.0) return 4.0f;
    return static_cast<float>(raw);
}

// Selects SwiftShader software rendering strictly when forced or when no real GPU/EGL display exists.
inline bool should_use_swiftshader(bool has_wayland, bool has_x11, bool has_render_node, bool force_software) {
    if (force_software) return true;
    if (!has_render_node) return true;
    return !has_wayland && !has_x11;
}

// Decodes UTF-8 text into UTF-16 code units (supporting BMP CJK and non-BMP surrogate pairs).
inline std::vector<char16_t> utf8_to_utf16(const std::string& utf8) {
    std::vector<char16_t> out;
    size_t i = 0;
    const size_t n = utf8.size();
    while (i < n) {
        uint8_t b0 = static_cast<uint8_t>(utf8[i]);
        uint32_t cp = 0;
        if (b0 < 0x80) {
            cp = b0;
            i += 1;
        } else if ((b0 & 0xE0) == 0xC0 && i + 1 < n) {
            cp = ((b0 & 0x1Fu) << 6) | (static_cast<uint8_t>(utf8[i + 1]) & 0x3Fu);
            i += 2;
        } else if ((b0 & 0xF0) == 0xE0 && i + 2 < n) {
            cp = ((b0 & 0x0Fu) << 12) |
                 ((static_cast<uint8_t>(utf8[i + 1]) & 0x3Fu) << 6) |
                 (static_cast<uint8_t>(utf8[i + 2]) & 0x3Fu);
            i += 3;
        } else if ((b0 & 0xF8) == 0xF0 && i + 3 < n) {
            cp = ((b0 & 0x07u) << 18) |
                 ((static_cast<uint8_t>(utf8[i + 1]) & 0x3Fu) << 12) |
                 ((static_cast<uint8_t>(utf8[i + 2]) & 0x3Fu) << 6) |
                 (static_cast<uint8_t>(utf8[i + 3]) & 0x3Fu);
            i += 4;
        } else {
            ++i;
            continue;
        }
        if (cp <= 0xFFFFu) {
            if (cp < 0xD800u || cp > 0xDFFFu) {
                out.push_back(static_cast<char16_t>(cp));
            }
        } else if (cp <= 0x10FFFFu) {
            uint32_t v = cp - 0x10000u;
            out.push_back(static_cast<char16_t>(0xD800u + (v >> 10)));
            out.push_back(static_cast<char16_t>(0xDC00u + (v & 0x3FFu)));
        }
    }
    return out;
}

// Tracks DevTools Page.addScriptToEvaluateOnNewDocument registration so dark-theme
// document-start scripts are never duplicated on repeated OnLoadEnd events and are
// always removed on dark->light switches or policy changes (even for late async replies).
struct DocStartPlan {
    std::string remove_id;
    bool add_needed = false;
};

class DocStartScriptTracker {
public:
    DocStartPlan plan(bool dark_mode, const std::string& storage_js) {
        DocStartPlan out;
        desired_dark_ = dark_mode;
        desired_storage_js_ = dark_mode ? storage_js : std::string{};

        if (!dark_mode) {
            if (!installed_id_.empty()) {
                out.remove_id = installed_id_;
                installed_id_.clear();
                installed_storage_js_.clear();
            }
            return out;
        }

        if (!installed_id_.empty()) {
            if (installed_storage_js_ == storage_js) {
                return out;
            }
            out.remove_id = installed_id_;
            installed_id_.clear();
            installed_storage_js_.clear();
        }
        if (pending_msg_id_ != 0 && pending_storage_js_ == storage_js) {
            return out;
        }
        out.add_needed = true;
        return out;
    }

    void record_add_sent(int msg_id, const std::string& storage_js) {
        pending_msg_id_ = msg_id;
        pending_storage_js_ = storage_js;
        inflight_add_ids_.push_back(msg_id);
    }

    // Returns a script identifier that must be removed immediately when the async reply
    // arrives for a stale (light-mode or superseded) registration.
    std::string on_add_result(int msg_id, const std::string& identifier) {
        auto it = std::find(inflight_add_ids_.begin(), inflight_add_ids_.end(), msg_id);
        if (it == inflight_add_ids_.end()) {
            return {};
        }
        inflight_add_ids_.erase(it);
        if (msg_id == pending_msg_id_) {
            bool matches_desired = desired_dark_ && pending_storage_js_ == desired_storage_js_;
            pending_msg_id_ = 0;
            pending_storage_js_.clear();
            if (!matches_desired || identifier.empty()) {
                return identifier;
            }
            std::string displaced = installed_id_;
            installed_id_ = identifier;
            installed_storage_js_ = desired_storage_js_;
            return displaced;
        }
        // Reply from an earlier superseded add request: remove immediately.
        return identifier;
    }

    bool tracks_msg_id(int msg_id) const {
        return msg_id > 0 && std::find(inflight_add_ids_.begin(), inflight_add_ids_.end(), msg_id) != inflight_add_ids_.end();
    }

    void reset() {
        desired_dark_ = false;
        desired_storage_js_.clear();
        installed_id_.clear();
        installed_storage_js_.clear();
        pending_msg_id_ = 0;
        pending_storage_js_.clear();
        inflight_add_ids_.clear();
    }

    const std::string& installed_id() const { return installed_id_; }
    int pending_msg_id() const { return pending_msg_id_; }

private:
    bool desired_dark_ = false;
    std::string desired_storage_js_;
    std::string installed_id_;
    std::string installed_storage_js_;
    int pending_msg_id_ = 0;
    std::string pending_storage_js_;
    std::vector<int> inflight_add_ids_;
};

// Patches AudioContext / webkitAudioContext once per frame so pause_media can suspend Web Audio.
inline std::string audio_context_tracker_js() {
    return R"JS((() => {
  try {
    if (window.__scenaAudioCtxPatched) return;
    window.__scenaAudioCtxPatched = true;
    const list = (window.__scenaAudioContexts = []);
    const track = ctx => {
      try {
        if (list.length >= 64) list.shift();
        list.push(typeof WeakRef === 'function' ? new WeakRef(ctx) : ctx);
      } catch (_) {}
    };
    for (const key of ['AudioContext', 'webkitAudioContext']) {
      const Orig = window[key];
      if (typeof Orig !== 'function') continue;
      const Wrapped = function(...args) {
        const ctx = Reflect.construct(Orig, args, new.target || Wrapped);
        track(ctx);
        return ctx;
      };
      Wrapped.prototype = Orig.prototype;
      Object.setPrototypeOf(Wrapped, Orig);
      window[key] = Wrapped;
    }
  } catch (_) {}
})();)JS";
}

// Traverses document + open Shadow DOM roots to pause media elements and suspend tracked AudioContexts.
// Keeps browser-level SetAudioMuted authoritative without touching mute state.
inline std::string pause_media_js() {
    return R"JS((() => {
  try {
    const seen = new Set();
    const walk = root => {
      if (!root || seen.has(root)) return;
      seen.add(root);
      if (root.querySelectorAll) {
        root.querySelectorAll('video,audio').forEach(el => {
          try {
            if (!el.paused) {
              el.dataset.scenaPaused = '1';
              el.pause();
            }
          } catch (_) {}
        });
        root.querySelectorAll('*').forEach(el => {
          if (el.shadowRoot) walk(el.shadowRoot);
        });
      }
    };
    walk(document);
    const list = window.__scenaAudioContexts;
    if (Array.isArray(list)) {
      const keep = [];
      for (const entry of list) {
        const ctx = entry && typeof entry.deref === 'function' ? entry.deref() : entry;
        if (!ctx || ctx.state === 'closed') continue;
        keep.push(entry);
        try {
          if (ctx.state === 'running' && typeof ctx.suspend === 'function') {
            ctx.__scenaSuspended = true;
            Promise.resolve(ctx.suspend()).catch(() => {});
          }
        } catch (_) {}
      }
      list.length = 0;
      for (const entry of keep) list.push(entry);
    }
  } catch (_) {}
})();)JS";
}

// Resumes only Scena-suspended AudioContexts without forcing media elements to play.
inline std::string resume_audio_context_js() {
    return R"JS((() => {
  try {
    const list = window.__scenaAudioContexts;
    if (Array.isArray(list)) {
      for (const entry of list) {
        const ctx = entry && typeof entry.deref === 'function' ? entry.deref() : entry;
        if (!ctx || !ctx.__scenaSuspended) continue;
        delete ctx.__scenaSuspended;
        try {
          if (ctx.state === 'suspended' && typeof ctx.resume === 'function') {
            Promise.resolve(ctx.resume()).catch(() => {});
          }
        } catch (_) {}
      }
    }
  } catch (_) {}
})();)JS";
}

// Restores media element volume to fallback_volume (clamped to [0.05, 1.0]) when stuck at 0 and clears element mute.
inline std::string ensure_nonzero_volume_js(double fallback_volume) {
    double clamped = (std::isfinite(fallback_volume) && fallback_volume > 0.0)
                         ? std::clamp(fallback_volume, 0.05, 1.0)
                         : 1.0;
    std::ostringstream oss;
    oss << std::fixed << std::setprecision(3) << clamped;
    return "(() => { try { const fallback = " + oss.str() + R"JS(;
  const seen = new Set();
  const walk = root => {
    if (!root || seen.has(root)) return;
    seen.add(root);
    if (root.querySelectorAll) {
      root.querySelectorAll('video,audio').forEach(el => {
        try {
          if (typeof el.volume !== 'number' || !Number.isFinite(el.volume) || el.volume <= 0) {
            el.volume = fallback;
          }
          el.muted = false;
        } catch (_) {}
      });
      root.querySelectorAll('*').forEach(el => {
        if (el.shadowRoot) walk(el.shadowRoot);
      });
    }
  };
  walk(document);
} catch (_) {} })();)JS";
}

// Re-assigns active media element volume so Chromium/PipeWire re-syncs output gain after unmute or focus recovery.
inline std::string resync_volume_js() {
    return R"JS((() => {
  try {
    const seen = new Set();
    const walk = root => {
      if (!root || seen.has(root)) return;
      seen.add(root);
      if (root.querySelectorAll) {
        root.querySelectorAll('video,audio').forEach(el => {
          try {
            if (!el.paused && !el.ended && typeof el.volume === 'number' && el.volume > 0) {
              const v = el.volume;
              const nudged = v > 0.002 ? Math.min(1, v - 0.001) : Math.min(1, v + 0.001);
              el.volume = nudged;
              el.volume = v;
            }
          } catch (_) {}
        });
        root.querySelectorAll('*').forEach(el => {
          if (el.shadowRoot) walk(el.shadowRoot);
        });
      }
    };
    walk(document);
  } catch (_) {}
})();)JS";
}

// Returns a JS function definition checking whether any non-muted, non-zero-volume media is actively playing.
inline std::string media_playing_probe_js() {
    return "function anyPlaying(){try{const seen=new Set();const scan=root=>{if(!root||seen.has(root))return false;seen.add(root);if(root.querySelectorAll){for(const el of root.querySelectorAll('video,audio')){if(!el.paused&&!el.ended&&!el.muted&&(typeof el.volume!=='number'||el.volume>0))return true;}for(const el of root.querySelectorAll('*')){if(el.shadowRoot&&scan(el.shadowRoot))return true;}}return false;};return scan(document);}catch(_){return false;}}";
}

// Subframe-only playback monitor: reports audible play/pause/volumechange/pagehide transitions without page metadata.
inline std::string subframe_media_bridge_js() {
    return "(() => { if (window.__scenaSubframeMedia) return; " + media_playing_probe_js() +
           " let lastPlaying = false;"
           " const report = (forceFalse) => { try {"
           " const playing = forceFalse ? false : anyPlaying();"
           " if (playing === lastPlaying) return;"
           " lastPlaying = playing;"
           " if (window.scenaSubframeMediaReport) window.scenaSubframeMediaReport(JSON.stringify({playing}));"
           " } catch (_) {} };"
           " window.__scenaSubframeMedia = { report };"
           " document.addEventListener('play', () => setTimeout(() => report(false), 100), true);"
           " document.addEventListener('pause', () => setTimeout(() => report(false), 100), true);"
           " document.addEventListener('ended', () => setTimeout(() => report(false), 100), true);"
           " document.addEventListener('volumechange', () => setTimeout(() => report(false), 100), true);"
           " window.addEventListener('pagehide', () => report(true));"
           " report(false); })();";
}

// Aggregates audible playback across main frame and nested iframes so iframe-only playback is visible to MPRIS.
class FramePlaybackTracker {
public:
    // Updates playing state for frame_id and returns true iff the aggregate any_playing() result changed.
    bool set_frame_playing(const std::string& frame_id, bool playing) {
        if (frame_id.empty()) return false;
        const bool before = !playing_frames_.empty();
        if (playing) {
            playing_frames_.insert(frame_id);
        } else {
            playing_frames_.erase(frame_id);
        }
        return before != !playing_frames_.empty();
    }

    // Removes tracked frames no longer present in live_ids; returns true iff aggregate changed.
    bool prune_dead_frames(const std::vector<std::string>& live_ids) {
        const bool before = !playing_frames_.empty();
        std::unordered_set<std::string> live(live_ids.begin(), live_ids.end());
        for (auto it = playing_frames_.begin(); it != playing_frames_.end();) {
            if (live.find(*it) == live.end()) {
                it = playing_frames_.erase(it);
            } else {
                ++it;
            }
        }
        return before != !playing_frames_.empty();
    }

    bool any_playing() const { return !playing_frames_.empty(); }

    std::vector<std::string> playing_frame_ids() const {
        return std::vector<std::string>(playing_frames_.begin(), playing_frames_.end());
    }

    void reset() { playing_frames_.clear(); }

private:
    std::unordered_set<std::string> playing_frames_;
};

// Traverses document + open Shadow DOM roots to resume only Scena-paused media and suspended AudioContexts.
inline std::string resume_media_js() {
    return R"JS((() => {
  try {
    const seen = new Set();
    const walk = root => {
      if (!root || seen.has(root)) return;
      seen.add(root);
      if (root.querySelectorAll) {
        root.querySelectorAll('video,audio').forEach(el => {
          try {
            if (el.dataset.scenaPaused === '1') {
              delete el.dataset.scenaPaused;
              Promise.resolve(el.play()).catch(() => {});
            }
          } catch (_) {}
        });
        root.querySelectorAll('*').forEach(el => {
          if (el.shadowRoot) walk(el.shadowRoot);
        });
      }
    };
    walk(document);
    const list = window.__scenaAudioContexts;
    if (Array.isArray(list)) {
      for (const entry of list) {
        const ctx = entry && typeof entry.deref === 'function' ? entry.deref() : entry;
        if (!ctx || !ctx.__scenaSuspended) continue;
        delete ctx.__scenaSuspended;
        try {
          if (ctx.state === 'suspended' && typeof ctx.resume === 'function') {
            Promise.resolve(ctx.resume()).catch(() => {});
          }
        } catch (_) {}
      }
    }
  } catch (_) {}
})();)JS";
}

// Atomic main-frame PlayPause: resumes Scena-paused media/AudioContexts if present,
// otherwise toggles the first video/audio element across document and open Shadow DOM roots.
inline std::string toggle_play_pause_main_js() {
    return R"JS((() => {
  try {
    const media = [];
    const seen = new Set();
    const walk = root => {
      if (!root || seen.has(root)) return;
      seen.add(root);
      if (root.querySelectorAll) {
        root.querySelectorAll('video,audio').forEach(el => media.push(el));
        root.querySelectorAll('*').forEach(el => { if (el.shadowRoot) walk(el.shadowRoot); });
      }
    };
    walk(document);
    let resumed = false;
    for (const el of media) {
      if (el.dataset && el.dataset.scenaPaused === '1') {
        resumed = true;
        delete el.dataset.scenaPaused;
        try { Promise.resolve(el.play()).catch(() => {}); } catch (_) {}
      }
    }
    const list = window.__scenaAudioContexts;
    if (Array.isArray(list)) {
      for (const entry of list) {
        const ctx = entry && typeof entry.deref === 'function' ? entry.deref() : entry;
        if (!ctx || !ctx.__scenaSuspended) continue;
        resumed = true;
        delete ctx.__scenaSuspended;
        try {
          if (ctx.state === 'suspended' && typeof ctx.resume === 'function') {
            Promise.resolve(ctx.resume()).catch(() => {});
          }
        } catch (_) {}
      }
    }
    if (!resumed && media.length > 0) {
      const el = media[0];
      try { if (el.paused) Promise.resolve(el.play()).catch(() => {}); else el.pause(); } catch (_) {}
    }
  } catch (_) {}
})();)JS";
}

// Iterates all live frames whose string identifier is present in target_ids.
template <typename FrameID, typename Browser, typename Fn>
inline size_t for_each_frame_with_id(Browser* browser,
                                     const std::vector<std::string>& target_ids,
                                     Fn&& fn) {
    if (!browser || target_ids.empty()) return 0;
    std::unordered_set<std::string> wanted(target_ids.begin(), target_ids.end());
    std::vector<FrameID> ids;
    browser->GetFrameIdentifiers(ids);
    size_t count = 0;
    for (const auto& id : ids) {
        std::string id_str;
        if constexpr (std::is_same_v<FrameID, std::string>) {
            id_str = id;
        } else {
            id_str = id.ToString();
        }
        if (wanted.find(id_str) == wanted.end()) continue;
        if (auto f = browser->GetFrameByIdentifier(id)) {
            ++count;
            fn(f);
        }
    }
    return count;
}

// Iterates all live frames (main + nested iframes), falling back to GetMainFrame() if identifiers are empty.
template <typename FrameID, typename Browser, typename Fn>
inline size_t for_each_browser_frame(Browser* browser, Fn&& fn) {
    if (!browser) return 0;
    std::vector<FrameID> ids;
    browser->GetFrameIdentifiers(ids);
    size_t count = 0;
    for (const auto& id : ids) {
        if (auto f = browser->GetFrameByIdentifier(id)) {
            ++count;
            fn(f);
        }
    }
    if (count == 0) {
        if (auto f = browser->GetMainFrame()) {
            ++count;
            fn(f);
        }
    }
    return count;
}

}  // namespace scena::policy
