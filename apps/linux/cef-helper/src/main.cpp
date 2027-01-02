#include "browser_pool.hpp"
#include "ipc_protocol.hpp"
#include "policy.hpp"
#include "scena_app.hpp"
#include "scena_client.hpp"
#include "widevine_discovery.hpp"

#include "include/base/cef_callback.h"
#include "include/cef_app.h"
#include "include/cef_browser.h"
#include "include/cef_request_context.h"
#include "include/wrapper/cef_closure_task.h"

#include <atomic>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <mutex>
#include <string>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <thread>
#include <unistd.h>

namespace fs = std::filesystem;

namespace {

std::atomic<bool> g_running{true};
std::atomic<bool> g_shutdown_requested{false};
std::mutex g_send_mu;
std::mutex g_server_mu;
int g_server_fd = -1;
int g_client_fd = -1;
bool g_initial_dark_mode = true;
std::string g_active_store_uuid;
std::string g_active_widevine_arg;
CefRefPtr<CefRequestContext> g_active_req_ctx;

scena::cef::ChannelPolicy parse_channel_policy(const std::string& cmd) {
    scena::cef::ChannelPolicy policy;
    policy.channel_id = scena::ipc::extract_json_string(cmd, "channelID");
    policy.store_uuid = scena::ipc::extract_json_string(cmd, "storeUUID");
    policy.allowed_hosts = scena::ipc::extract_json_string_array(cmd, "allowedHosts");
    policy.auth_hosts = scena::ipc::extract_json_string_array(cmd, "authHosts");
    policy.extra_allowed_hosts = scena::ipc::extract_json_string_array(cmd, "extraAllowedHosts");
    policy.title_selectors = scena::ipc::extract_json_string_array(cmd, "titleSelectors");
    policy.sub_selectors = scena::ipc::extract_json_string_array(cmd, "subSelectors");
    policy.cover_selectors = scena::ipc::extract_json_string_array(cmd, "coverSelectors");
    policy.user_agent = scena::ipc::extract_json_string(cmd, "userAgent");
    policy.dark_theme_scheme = scena::ipc::extract_json_string(cmd, "darkThemeScheme");
    policy.dark_theme_storage_js = scena::ipc::extract_json_string(cmd, "darkThemeStorageJS");
    policy.cover_templates_json = scena::ipc::extract_json_string(cmd, "coverTemplatesJSON");
    policy.user_script = scena::ipc::extract_json_string(cmd, "userScript");
    policy.custom_css = scena::ipc::extract_json_string(cmd, "customCSS");
    return policy;
}

void close_server_fd() {
    std::lock_guard<std::mutex> lock(g_server_mu);
    if (g_server_fd >= 0) {
        ::shutdown(g_server_fd, SHUT_RDWR);
        ::close(g_server_fd);
        g_server_fd = -1;
    }
}

void emit_event(const std::string& json) {
    std::lock_guard<std::mutex> lock(g_send_mu);
    if (g_client_fd >= 0) {
        scena::ipc::write_frame(g_client_fd, json);
    }
}

void exit_fullscreen_on_main_frame(CefRefPtr<CefBrowser> browser) {
    if (!browser) return;
    if (auto f = browser->GetMainFrame()) {
        f->ExecuteJavaScript(
            "(() => { try { if (document.fullscreenElement && document.exitFullscreen) { const p = document.exitFullscreen(); if (p && typeof p.catch === 'function') p.catch(() => {}); } } catch (_) {} })();",
            f->GetURL(), 0);
    }
}

void request_graceful_shutdown_on_ui(CefRefPtr<scena::cef::ScenaClient> client) {
    g_running.store(false);
    if (g_shutdown_requested.exchange(true)) {
        return;
    }
    g_active_req_ctx = nullptr;
    if (!client->BeginShutdown()) {
        // Defer CefQuitMessageLoop() until OnBeforeClose whenever any pooled or popup browser is closing.
        CefQuitMessageLoop();
    }
}

void handle_command_on_ui(CefRefPtr<scena::cef::ScenaClient> client, const std::string& cmd) {
    std::string type = scena::pool::extract_command_type(cmd);
    if (type == "open") {
        // Fail closed BEFORE mutating policy or dimensions of a live channel context.
        if (client->GetBrowser() || client->PoolSize() > 0) {
            emit_event("{\"type\":\"error\",\"error\":\"Helper already bound to a channel context; use switch_channel or restart helper\"}");
            return;
        }
        scena::cef::ChannelPolicy policy = parse_channel_policy(cmd);
        if (!g_active_store_uuid.empty() && g_active_store_uuid != policy.store_uuid) {
            emit_event("{\"type\":\"error\",\"error\":\"Helper already bound to a different profile store UUID\"}");
            return;
        }
        int w = scena::ipc::extract_json_int(cmd, "width", 1024);
        int h = scena::ipc::extract_json_int(cmd, "height", 640);
        float scale = scena::policy::clamp_scale_factor(scena::ipc::extract_json_double(cmd, "scaleFactor", 1.0));
        std::string url = scena::ipc::extract_json_string(cmd, "url");
        std::string cache_path = scena::ipc::extract_json_string(cmd, "cachePath");
        bool dark = g_initial_dark_mode;
        (void)scena::ipc::has_json_bool(cmd, "darkMode", dark);

        g_active_store_uuid = policy.store_uuid;
        client->PreparePendingChannel(policy, true);
        client->SetColorScheme(dark);
        client->Resize(w, h, scale);

        if (!cache_path.empty()) {
            std::error_code ec;
            fs::create_directories(cache_path, ec);
        }
        if (!g_active_req_ctx) {
            CefRequestContextSettings ctx_settings;
            if (!cache_path.empty()) {
                CefString(&ctx_settings.cache_path) = cache_path;
            }
            ctx_settings.persist_session_cookies = 1;
            g_active_req_ctx = CefRequestContext::CreateContext(ctx_settings, nullptr);
        }

        CefWindowInfo win_info;
        win_info.SetAsWindowless(0);
        win_info.shared_texture_enabled = false;

        CefBrowserSettings browser_settings;
        browser_settings.windowless_frame_rate = 30;
        CefBrowserHost::CreateBrowser(win_info, client, url, browser_settings, nullptr, g_active_req_ctx);
        return;
    }

    if (type == "switch_channel") {
        scena::cef::ChannelPolicy policy = parse_channel_policy(cmd);
        std::string req_wv = scena::ipc::extract_json_string(cmd, "widevinePath");
        std::string url = scena::ipc::extract_json_string(cmd, "url");
        if (!scena::policy::can_switch_channel_in_place(
                g_active_store_uuid,
                g_active_widevine_arg,
                policy.store_uuid,
                req_wv,
                url,
                policy.allowed_hosts,
                policy.auth_hosts,
                policy.extra_allowed_hosts,
                policy.channel_id)) {
            emit_event("{\"type\":\"error\",\"error\":\"Incompatible profile/Widevine or disallowed URL for warm channel switch\"}");
            return;
        }
        int w = scena::ipc::extract_json_int(cmd, "width", 0);
        int h = scena::ipc::extract_json_int(cmd, "height", 0);
        float scale = static_cast<float>(scena::ipc::extract_json_double(cmd, "scaleFactor", 0.0));
        bool dark = g_initial_dark_mode;
        (void)scena::ipc::has_json_bool(cmd, "darkMode", dark);
        std::string ch_id = policy.channel_id;
        std::string prev_active_id = client->ActiveChannelID();
        if (!prev_active_id.empty() && prev_active_id != ch_id) {
            exit_fullscreen_on_main_frame(client->GetBrowser());
        }

        // Pool hit: activate existing live browser (preserving audio & SPA DOM state unless navigate/reload requested).
        std::string live_url;
        if (auto reused = client->SwitchToPooledChannel(ch_id, &policy, dark, w, h, scale, &live_url)) {
            if (scena::pool::should_navigate_on_switch(cmd, true) && !url.empty() && reused->GetMainFrame()) {
                reused->GetMainFrame()->LoadURL(url);
                live_url = url;
            }
            emit_event("{\"type\":\"channel_switched\",\"channelID\":\"" +
                       scena::ipc::json_escape(ch_id) + "\",\"url\":\"" +
                       scena::ipc::json_escape(live_url) + "\",\"reused\":true}");
            return;
        }

        // Pool miss: spawn a new live browser in the same RequestContext; LRU non-active entry evicts at cap 4.
        client->HideInactiveBrowsersExcept(ch_id);
        client->PreparePendingChannel(policy, true);
        if (w >= 128 && h >= 128) {
            client->Resize(w, h, scale);
        }
        if (!g_active_req_ctx) {
            std::string cache_path = scena::ipc::extract_json_string(cmd, "cachePath");
            if (!cache_path.empty()) {
                std::error_code ec;
                fs::create_directories(cache_path, ec);
            }
            CefRequestContextSettings ctx_settings;
            if (!cache_path.empty()) {
                CefString(&ctx_settings.cache_path) = cache_path;
            }
            ctx_settings.persist_session_cookies = 1;
            g_active_req_ctx = CefRequestContext::CreateContext(ctx_settings, nullptr);
        }
        CefWindowInfo win_info;
        win_info.SetAsWindowless(0);
        win_info.shared_texture_enabled = false;
        CefBrowserSettings browser_settings;
        browser_settings.windowless_frame_rate = 30;
        CefBrowserHost::CreateBrowser(win_info, client, url, browser_settings, nullptr, g_active_req_ctx);
        emit_event("{\"type\":\"channel_switched\",\"channelID\":\"" +
                   scena::ipc::json_escape(ch_id) + "\",\"url\":\"" +
                   scena::ipc::json_escape(url) + "\",\"reused\":false}");
        return;
    }

    if (type == "close_channel") {
        std::string ch_id = scena::ipc::extract_json_string(cmd, "channelID");
        if (ch_id.empty()) {
            emit_event("{\"type\":\"error\",\"error\":\"close_channel requires non-empty channelID\"}");
            return;
        }
        (void)client->CloseChannel(ch_id);
        return;
    }

    if (type == "shutdown") {
        request_graceful_shutdown_on_ui(client);
        return;
    }
    if (type == "resize") {
        float scale = static_cast<float>(scena::ipc::extract_json_double(cmd, "scaleFactor", 0.0));
        client->Resize(scena::ipc::extract_json_int(cmd, "width", 1024),
                       scena::ipc::extract_json_int(cmd, "height", 640),
                       scale);
        return;
    }
    if (type == "allow_host") {
        client->AddExtraAllowedHost(scena::ipc::extract_json_string(cmd, "host"));
        return;
    }
    if (type == "close_popup") {
        client->ClosePopup();
        return;
    }
    if (type == "set_theme") {
        bool dark = false;
        if (!scena::ipc::has_json_bool(cmd, "darkMode", dark)) {
            emit_event("{\"type\":\"error\",\"error\":\"set_theme requires explicit boolean darkMode\"}");
            return;
        }
        client->SetColorScheme(dark);
        return;
    }
    if (type == "mute") {
        bool muted = false;
        if (!scena::ipc::has_json_bool(cmd, "muted", muted)) {
            emit_event("{\"type\":\"error\",\"error\":\"mute requires explicit boolean muted\"}");
            return;
        }
        std::string target_ch = scena::ipc::extract_json_string(cmd, "channelID");
        auto b = target_ch.empty() ? client->GetBrowser() : client->GetChannelBrowser(target_ch);
        if (!b || !b->GetHost()) return;
        b->GetHost()->SetAudioMuted(muted);
        if (target_ch.empty()) {
            auto tgt = client->GetActiveInputBrowser();
            if (tgt && tgt->GetHost() && !tgt->IsSame(b)) {
                tgt->GetHost()->SetAudioMuted(muted);
            }
        }
        return;
    }
    if (type == "clear_host_data") {
        client->ClearHostData(scena::ipc::extract_json_string_array(cmd, "hosts"));
        return;
    }

    std::string target_ch = scena::ipc::extract_json_string(cmd, "channelID");
    if (type == "pause_media" || type == "resume_media" || type == "toggle_play_pause" ||
        type == "resume_audio_context" || type == "ensure_nonzero_volume" || type == "resync_volume" ||
        type == "exit_fullscreen") {
        auto scoped = target_ch.empty() ? client->GetBrowser() : client->GetChannelBrowser(target_ch);
        if (!scoped) return;
        if (type == "pause_media") {
            const std::string js = scena::policy::pause_media_js();
            scena::policy::for_each_browser_frame<CefString>(scoped.get(), [&js](CefRefPtr<CefFrame> f) {
                f->ExecuteJavaScript(js, f->GetURL(), 0);
            });
        } else if (type == "resume_media") {
            const std::string js = scena::policy::resume_media_js();
            scena::policy::for_each_browser_frame<CefString>(scoped.get(), [&js](CefRefPtr<CefFrame> f) {
                f->ExecuteJavaScript(js, f->GetURL(), 0);
            });
        } else if (type == "resume_audio_context") {
            const std::string js = scena::policy::resume_audio_context_js();
            scena::policy::for_each_browser_frame<CefString>(scoped.get(), [&js](CefRefPtr<CefFrame> f) {
                f->ExecuteJavaScript(js, f->GetURL(), 0);
            });
        } else if (type == "ensure_nonzero_volume") {
            double fallback = scena::ipc::extract_json_double(cmd, "fallbackVolume", 1.0);
            const std::string js = scena::policy::ensure_nonzero_volume_js(fallback);
            scena::policy::for_each_browser_frame<CefString>(scoped.get(), [&js](CefRefPtr<CefFrame> f) {
                f->ExecuteJavaScript(js, f->GetURL(), 0);
            });
        } else if (type == "resync_volume") {
            const std::string js = scena::policy::resync_volume_js();
            scena::policy::for_each_browser_frame<CefString>(scoped.get(), [&js](CefRefPtr<CefFrame> f) {
                f->ExecuteJavaScript(js, f->GetURL(), 0);
            });
        } else if (type == "toggle_play_pause") {
            const auto playing_ids = client->GetPlayingFrameIds(target_ch, scoped);
            if (!playing_ids.empty()) {
                const std::string js = scena::policy::pause_media_js();
                const size_t paused = scena::policy::for_each_frame_with_id<CefString>(
                    scoped.get(), playing_ids, [&js](CefRefPtr<CefFrame> f) {
                        f->ExecuteJavaScript(js, f->GetURL(), 0);
                    });
                if (paused == 0) {
                    scena::policy::for_each_browser_frame<CefString>(scoped.get(), [&js](CefRefPtr<CefFrame> f) {
                        f->ExecuteJavaScript(js, f->GetURL(), 0);
                    });
                }
            } else {
                const std::string main_js = scena::policy::toggle_play_pause_main_js();
                const std::string resume_js = scena::policy::resume_media_js();
                if (auto mf = scoped->GetMainFrame()) {
                    mf->ExecuteJavaScript(main_js, mf->GetURL(), 0);
                }
                scena::policy::for_each_browser_frame<CefString>(scoped.get(), [&resume_js](CefRefPtr<CefFrame> f) {
                    if (!f->IsMain()) {
                        f->ExecuteJavaScript(resume_js, f->GetURL(), 0);
                    }
                });
            }
        } else {
            exit_fullscreen_on_main_frame(scoped);
        }
        return;
    }

    auto browser = client->GetBrowser();
    if (!browser) return;
    auto target = client->GetActiveInputBrowser();
    if (!target) target = browser;

    if (type == "navigate") {
        std::string url = scena::ipc::extract_json_string(cmd, "url");
        if (!url.empty() && browser->GetMainFrame()) {
            browser->GetMainFrame()->LoadURL(url);
        }
    } else if (type == "reload") {
        browser->Reload();
    } else if (type == "back" && target->CanGoBack()) {
        target->GoBack();
    } else if (type == "forward" && target->CanGoForward()) {
        target->GoForward();
    } else if (type == "mouse_move") {
        CefMouseEvent ev;
        ev.x = scena::ipc::extract_json_int(cmd, "x", 0);
        ev.y = scena::ipc::extract_json_int(cmd, "y", 0);
        ev.modifiers = static_cast<uint32_t>(scena::ipc::extract_json_int(cmd, "modifiers", 0));
        target->GetHost()->SendMouseMoveEvent(ev, false);
    } else if (type == "mouse_click") {
        CefMouseEvent ev;
        ev.x = scena::ipc::extract_json_int(cmd, "x", 0);
        ev.y = scena::ipc::extract_json_int(cmd, "y", 0);
        ev.modifiers = static_cast<uint32_t>(scena::ipc::extract_json_int(cmd, "modifiers", 0));
        int btn = scena::ipc::extract_json_int(cmd, "button", 1);
        auto mbt = btn == 3 ? MBT_RIGHT : (btn == 2 ? MBT_MIDDLE : MBT_LEFT);
        bool up = scena::ipc::extract_json_bool(cmd, "mouseUp", false);
        int clicks = scena::ipc::extract_json_int(cmd, "clickCount", 1);
        target->GetHost()->SendMouseClickEvent(ev, mbt, up, clicks);
    } else if (type == "mouse_wheel") {
        CefMouseEvent ev;
        ev.x = scena::ipc::extract_json_int(cmd, "x", 0);
        ev.y = scena::ipc::extract_json_int(cmd, "y", 0);
        int dx = scena::ipc::extract_json_int(cmd, "deltaX", 0);
        int dy = scena::ipc::extract_json_int(cmd, "deltaY", 0);
        target->GetHost()->SendMouseWheelEvent(ev, dx, dy);
    } else if (type == "key") {
        int vk = scena::ipc::extract_json_int(cmd, "keyCode", 0);
        uint32_t mods = static_cast<uint32_t>(scena::ipc::extract_json_int(cmd, "modifiers", 0));
        CefKeyEvent ev;
        ev.windows_key_code = vk;
        ev.modifiers = mods;
        ev.type = KEYEVENT_RAWKEYDOWN;
        target->GetHost()->SendKeyEvent(ev);
        std::string txt = scena::ipc::extract_json_string(cmd, "text");
        if (!txt.empty()) {
            // Decode UTF-8 into UTF-16 code units so CJK and emoji transmit cleanly (P0-5).
            auto units = scena::policy::utf8_to_utf16(txt);
            for (char16_t u : units) {
                CefKeyEvent ch;
                ch.type = KEYEVENT_CHAR;
                ch.modifiers = mods;
                ch.windows_key_code = static_cast<int>(u);
                ch.character = u;
                ch.unmodified_character = u;
                target->GetHost()->SendKeyEvent(ch);
            }
        }
        ev.type = KEYEVENT_KEYUP;
        target->GetHost()->SendKeyEvent(ev);
    } else if (type == "ime_commit") {
        std::string txt = scena::ipc::extract_json_string(cmd, "text");
        if (!txt.empty()) {
            target->GetHost()->ImeCommitText(CefString(txt), CefRange::InvalidRange(), 0);
        }
    } else if (type == "find_in_page") {
        std::string q = scena::ipc::extract_json_string(cmd, "query");
        bool fwd = scena::ipc::extract_json_bool(cmd, "forward", true);
        bool match_case = scena::ipc::extract_json_bool(cmd, "matchCase", false);
        bool find_next = scena::ipc::extract_json_bool(cmd, "findNext", false);
        if (!q.empty()) {
            target->GetHost()->Find(CefString(q), fwd, match_case, find_next);
        } else {
            target->GetHost()->StopFinding(true);
        }
    } else if (type == "stop_finding") {
        target->GetHost()->StopFinding(true);
    } else if (type == "set_zoom") {
        double z = scena::ipc::extract_json_double(cmd, "zoomLevel", 0.0);
        if (z < -4.0) z = -4.0;
        if (z > 6.0) z = 6.0;
        target->GetHost()->SetZoomLevel(z);
    }
}

int create_unix_server(const std::string& sock_path) {
    ::unlink(sock_path.c_str());
    int fd = ::socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    if (sock_path.size() >= sizeof(addr.sun_path)) {
        ::close(fd);
        return -1;
    }
    std::strncpy(addr.sun_path, sock_path.c_str(), sizeof(addr.sun_path) - 1);
    if (::bind(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0) {
        ::close(fd);
        return -1;
    }
    if (::chmod(sock_path.c_str(), 0600) != 0) {
        ::close(fd);
        ::unlink(sock_path.c_str());
        return -1;
    }
    if (::listen(fd, 1) != 0) {
        ::close(fd);
        ::unlink(sock_path.c_str());
        return -1;
    }
    return fd;
}

}  // namespace

int main(int argc, char* argv[]) {
    std::string sock_path;
    std::string shm_path;
    std::string widevine_arg;
    std::string theme_arg = "dark";
    for (int i = 1; i < argc; ++i) {
        std::string a = argv[i];
        if (a == "--socket" && i + 1 < argc) sock_path = argv[++i];
        else if (a == "--shm" && i + 1 < argc) shm_path = argv[++i];
        else if (a == "--widevine" && i + 1 < argc) widevine_arg = argv[++i];
        else if (a == "--theme" && i + 1 < argc) theme_arg = argv[++i];
    }
    g_initial_dark_mode = (theme_arg != "light");

    const char* home = std::getenv("HOME");
    auto wv = scena::widevine::discover_cdm(widevine_arg, home ? home : "");
    g_active_widevine_arg = widevine_arg;

    CefMainArgs main_args(argc, argv);
    CefRefPtr<scena::cef::ScenaApp> app(new scena::cef::ScenaApp(wv.found ? wv.dir_path : "", g_initial_dark_mode));

    // Handle CEF child subprocesses (renderer/GPU/utility/zygote) first.
    int exit_code = CefExecuteProcess(main_args, app, nullptr);
    if (exit_code >= 0) {
        return exit_code;
    }

    if (sock_path.empty() || shm_path.empty()) {
        return 2;
    }

    int server_fd = create_unix_server(sock_path);
    if (server_fd < 0) {
        return 3;
    }

    {
        std::lock_guard<std::mutex> lock(g_server_mu);
        g_server_fd = server_fd;
    }

    CefSettings settings;
    settings.no_sandbox = !scena::cef::has_suid_sandbox();
    settings.windowless_rendering_enabled = true;
    settings.log_severity = LOGSEVERITY_ERROR;
    settings.multi_threaded_message_loop = false;
    // Derive root_cache_path from XDG_DATA_HOME so every profile cache_path is a strict child.
    const char* xdg_data = std::getenv("XDG_DATA_HOME");
    std::string data_base = (xdg_data && *xdg_data)
        ? std::string(xdg_data)
        : (std::string(home ? home : "/tmp") + "/.local/share");
    std::string root_cache = data_base + "/scena/webchannels";
    std::error_code ec;
    fs::create_directories(root_cache, ec);
    CefString(&settings.root_cache_path) = root_cache;

    // Locate CEF Resources & locales when helper binary isn't co-located with copied Resources/.
    std::string cef_root;
    if (const char* env_root = std::getenv("CEF_ROOT")) cef_root = env_root;
    else if (home) cef_root = std::string(home) + "/scena-deps/cef";
    if (!cef_root.empty() && fs::is_directory(cef_root + "/Resources", ec)) {
        CefString(&settings.resources_dir_path) = cef_root + "/Resources";
        CefString(&settings.locales_dir_path) = cef_root + "/Resources/locales";
    }

    if (!CefInitialize(main_args, settings, app, nullptr)) {
        close_server_fd();
        ::unlink(sock_path.c_str());
        return 4;
    }

    CefRefPtr<scena::cef::ScenaClient> client(
        new scena::cef::ScenaClient(shm_path, 1024, 640, emit_event));

    std::thread ipc_thread([client]() {
        int srv = -1;
        {
            std::lock_guard<std::mutex> lock(g_server_mu);
            srv = g_server_fd;
        }
        int conn_fd = (srv >= 0) ? ::accept(srv, nullptr, nullptr) : -1;
        close_server_fd();
        if (conn_fd < 0) {
            CefPostTask(TID_UI, base::BindOnce([]() { CefQuitMessageLoop(); }));
            return;
        }
        struct ucred cred {};
        socklen_t cred_len = sizeof(cred);
        if (::getsockopt(conn_fd, SOL_SOCKET, SO_PEERCRED, &cred, &cred_len) != 0 ||
            cred.uid != ::geteuid()) {
            ::close(conn_fd);
            CefPostTask(TID_UI, base::BindOnce([]() { CefQuitMessageLoop(); }));
            return;
        }
        {
            std::lock_guard<std::mutex> lock(g_send_mu);
            g_client_fd = conn_fd;
        }
        emit_event("{\"type\":\"ready\"}");

        std::string msg;
        while (g_running.load() && scena::ipc::read_frame(conn_fd, msg)) {
            std::string copy = msg;
            CefPostTask(TID_UI, base::BindOnce(&handle_command_on_ui, client, copy));
        }

        {
            std::lock_guard<std::mutex> lock(g_send_mu);
            ::close(conn_fd);
            g_client_fd = -1;
        }
        CefPostTask(TID_UI, base::BindOnce(&request_graceful_shutdown_on_ui, client));
    });

    CefRunMessageLoop();
    g_running.store(false);
    // Wake any blocking accept() or read() inside ipc_thread before joining.
    close_server_fd();
    {
        std::lock_guard<std::mutex> lock(g_send_mu);
        if (g_client_fd >= 0) {
            ::shutdown(g_client_fd, SHUT_RDWR);
        }
    }
    if (ipc_thread.joinable()) {
        ipc_thread.join();
    }
    CefShutdown();
    ::unlink(sock_path.c_str());
    return 0;
}
