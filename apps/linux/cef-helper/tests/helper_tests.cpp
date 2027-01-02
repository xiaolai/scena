#include "../src/browser_pool.hpp"
#include "../src/ipc_protocol.hpp"
#include "../src/policy.hpp"
#include "../src/widevine_discovery.hpp"

#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <map>
#include <memory>

namespace fs = std::filesystem;

#define CHECK(cond)                                                                                \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            std::cerr << "FAIL line " << __LINE__ << ": " #cond << std::endl;                      \
            return 1;                                                                              \
        }                                                                                          \
    } while (0)

int main() {
    // 1. IPC frame encode/decode round-trip (always active even with -DNDEBUG).
    std::string payload = R"({"type":"open","url":"https://www.youtube.com/watch?v=dQw4w9WgXcQ\u0026t=42s","width":1280,"height":720})";
    std::vector<uint8_t> frame;
    CHECK(scena::ipc::encode_frame(payload, frame));
    CHECK(frame.size() == 4 + payload.size());
    uint32_t decoded_len = 0;
    CHECK(scena::ipc::decode_frame_header(frame.data(), decoded_len));
    CHECK(decoded_len == payload.size());
    CHECK(scena::ipc::extract_json_string(payload, "type") == "open");
    // \u0026 must decode cleanly to '&'.
    CHECK(scena::ipc::extract_json_string(payload, "url") == "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42s");
    CHECK(scena::ipc::extract_json_int(payload, "width") == 1280);

    // 2. Plain '&' without HTML escaping also round-trips cleanly.
    std::string raw_amp = R"({"url":"https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42s"})";
    CHECK(scena::ipc::extract_json_string(raw_amp, "url") == "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42s");

    // 3. Reject zero / oversized IPC frames.
    uint8_t zero_hdr[4] = {0, 0, 0, 0};
    CHECK(!scena::ipc::decode_frame_header(zero_hdr, decoded_len));
    uint8_t huge_hdr[4] = {0x7F, 0x00, 0x00, 0x00};
    CHECK(!scena::ipc::decode_frame_header(huge_hdr, decoded_len));

    // 4. Array & bool extraction including escaped unicode.
    std::string arr_json = R"({"allowedHosts":["youtube.com","ytimg.com"],"mouseUp":true})";
    auto hosts = scena::ipc::extract_json_string_array(arr_json, "allowedHosts");
    CHECK(hosts.size() == 2 && hosts[0] == "youtube.com" && hosts[1] == "ytimg.com");
    CHECK(scena::ipc::extract_json_bool(arr_json, "mouseUp", false) == true);

    // 5. Widevine discovery: empty temp dir fails cleanly (zero bundled CDM).
    fs::path tmp = fs::temp_directory_path() / "scena-wv-test-dir";
    fs::remove_all(tmp);
    fs::create_directories(tmp);
    auto miss = scena::widevine::validate_cdm_dir(tmp.string(), "test");
    CHECK(!miss.found);

    // 6. Synthetic placeholder test dir verifies manifest/version parsing only (removed after test).
    {
        std::ofstream so(tmp / "libwidevinecdm.so");
        so << "stub";
    }
    {
        std::ofstream mf(tmp / "manifest.json");
        mf << R"({"version":"4.10.2891.0"})";
    }
    auto hit = scena::widevine::validate_cdm_dir(tmp.string(), "User configured");
    CHECK(hit.found);
    CHECK(hit.version == "4.10.2891.0");
    CHECK(hit.source == "User configured");
    fs::remove_all(tmp);

    // 7. Host allowlist userinfo bypass regression checks.
    std::string evil1 = scena::ipc::extract_host("https://allowed.com:x@evil.com/");
    CHECK(evil1 == "evil.com");
    CHECK(!scena::ipc::host_matches(evil1, "allowed.com"));
    std::string evil2 = scena::ipc::extract_host("https://allowed.com@sub@evil.org/watch?v=1");
    CHECK(evil2 == "evil.org");
    CHECK(!scena::ipc::host_matches(evil2, "allowed.com"));
    CHECK(scena::ipc::extract_host("https://sub.allowed.com:8443/path") == "sub.allowed.com");
    CHECK(scena::ipc::host_matches("sub.allowed.com", "allowed.com"));
    CHECK(scena::ipc::extract_host("https://[::1]:8080/x") == "::1");
    // Backslash authority delimiter prevents non-GURL userinfo/host confusion.
    std::string evil_bs = scena::ipc::extract_host(R"(https://evil.com\@allowed.com/)");
    CHECK(evil_bs == "evil.com");
    CHECK(!scena::ipc::host_matches(evil_bs, "allowed.com"));
    CHECK(scena::ipc::extract_host(R"(https://allowed.com\@evil.com/)") == "allowed.com");
    CHECK(scena::ipc::extract_host(R"(https://allowed.com\path)") == "allowed.com");

    // 8. P0-4 navigation policy: empty allowlist fails closed, chrome: blocked, COMMON_AUTH_HOSTS allowed.
    CHECK(!scena::policy::is_host_allowed("https://example.com/", true, {}, {}, {}));
    CHECK(!scena::policy::is_host_allowed("chrome://settings/", true, {"youtube.com"}, {}, {}));
    CHECK(!scena::policy::is_host_allowed("file:///etc/passwd", true, {"youtube.com"}, {}, {}));
    CHECK(scena::policy::is_host_allowed("about:blank", true, {"youtube.com"}, {}, {}));
    CHECK(!scena::policy::is_host_allowed("data:text/html,hi", false, {"youtube.com"}, {}, {}));
    CHECK(!scena::policy::is_host_allowed("data:text/html,hi", true, {"youtube.com"}, {}, {}));
    CHECK(scena::policy::is_host_allowed("blob:https://www.youtube.com/123", false, {"youtube.com"}, {}, {}));
    CHECK(scena::policy::common_auth_hosts().size() == 17);
    const std::vector<std::string> expected_auth_hosts = {
        "accounts.google.com", "accounts.youtube.com", "apis.google.com",
        "gds.google.com", "consent.google.com", "myaccount.google.com",
        "oauth2.googleapis.com", "ssl.gstatic.com", "gstatic.com",
        "appleid.apple.com", "idmsa.apple.com", "login.microsoftonline.com",
        "login.live.com", "graph.qq.com", "open.weixin.qq.com",
        "ptlogin2.qq.com", "xui.ptlogin2.qq.com",
    };
    CHECK(scena::policy::common_auth_hosts() == expected_auth_hosts);
    for (const auto& ah : expected_auth_hosts) {
        CHECK(scena::policy::is_host_allowed("https://" + ah + "/", true, {"youtube.com"}, {}, {}));
    }
    CHECK(scena::policy::kMaxMediaPayloadBytes == 65536);
    CHECK(scena::policy::is_host_allowed("https://accounts.google.com/o/oauth2/auth", true, {"youtube.com"}, {}, {}));
    CHECK(scena::policy::is_host_allowed("https://oauth2.googleapis.com/token", true, {"youtube.com"}, {}, {}));
    CHECK(scena::policy::is_host_allowed("https://custom.example.org/", true, {"youtube.com"}, {}, {"custom.example.org"}));
    CHECK(!scena::policy::is_host_allowed("https://evil.example/", true, {"youtube.com"}, {}, {}));

    // 9. P0-4 OAuth popup detection preserving window.opener / postMessage (tightened).
    CHECK(scena::policy::is_auth_popup_url("https://accounts.google.com/signin/oauth", true, {}));
    CHECK(scena::policy::is_auth_popup_url("https://open.weixin.qq.com/connect/qrconnect", true, {}));
    CHECK(scena::policy::is_auth_popup_url("https://open.douyin.com/platform/oauth/connect", true, {}));
    CHECK(scena::policy::is_auth_popup_url("https://open.weibo.com/oauth2/authorize", true, {}));
    CHECK(!scena::policy::is_auth_popup_url("https://open.evil.example/popup", true, {}));
    CHECK(!scena::policy::is_auth_popup_url("https://evil.example/login", true, {}));
    CHECK(scena::policy::is_auth_popup_url("https://ptlogin2.qq.com/xlogin", true, {}));
    CHECK(scena::policy::is_auth_popup_url("about:blank", true, {}));
    CHECK(!scena::policy::is_auth_popup_url("about:blank", false, {}));
    CHECK(!scena::policy::is_auth_popup_url("https://ads.evil.example/popup", true, {}));

    // 10. P0-5 UTF-8 -> UTF-16 decoding (ASCII, CJK BMP, emoji surrogate pair).
    auto u_ascii = scena::policy::utf8_to_utf16("A");
    CHECK(u_ascii.size() == 1 && u_ascii[0] == u'A');
    auto u_cjk = scena::policy::utf8_to_utf16("中");
    CHECK(u_cjk.size() == 1 && u_cjk[0] == 0x4E2D);
    auto u_emoji = scena::policy::utf8_to_utf16("\xF0\x9F\x8E\xAC"); // U+1F3AC clapper board
    CHECK(u_emoji.size() == 2 && u_emoji[0] == 0xD83C && u_emoji[1] == 0xDFAC);

    // 11. Explicit JSON bool presence check (missing fails closed, false succeeds).
    bool parsed_b = true;
    CHECK(!scena::ipc::has_json_bool(R"({"type":"mute"})", "muted", parsed_b));
    CHECK(scena::ipc::has_json_bool(R"({"type":"mute","muted":false})", "muted", parsed_b) && parsed_b == false);
    CHECK(scena::ipc::has_json_bool(R"({"type":"set_theme","darkMode":false})", "darkMode", parsed_b) && parsed_b == false);

    // 12. ClearHostData storage origin guard (never wipe SSO/unrelated origins, even under owned parent apex).
    CHECK(scena::policy::should_clear_origin_storage("https://www.youtube.com/watch?v=1", {"youtube.com"}));
    CHECK(!scena::policy::should_clear_origin_storage("https://accounts.google.com/signin", {"youtube.com"}));
    CHECK(!scena::policy::should_clear_origin_storage("https://accounts.youtube.com/accounts/CheckConnection", {"youtube.com"}));
    CHECK(!scena::policy::should_clear_origin_storage("https://www.primevideo.com/", {"youtube.com"}));
    CHECK(!scena::policy::should_clear_origin_storage("https://www.youtube.com/", {}));

    // 13. Nested popup stack & main-browser nav filtering.
    // Note: full Chromium runtime window.opener/postMessage OAuth popup verification awaits an unlocked X11/Wayland display;
    // these assertions cover the production policy.hpp helpers and PopupStack used directly by ScenaClient.
    scena::policy::PopupStack<int, std::equal_to<int>> pstack;
    CHECK(pstack.top(1) == 1);
    pstack.push(10);
    pstack.push(20);
    CHECK(pstack.size() == 2 && pstack.top(1) == 20);
    CHECK(pstack.remove_matching(10, std::equal_to<int>{}) && pstack.top(1) == 20);
    CHECK(pstack.remove_matching(20, std::equal_to<int>{}) && pstack.empty() && pstack.top(1) == 1);
    CHECK(scena::policy::should_emit_main_nav(true, true));
    CHECK(!scena::policy::should_emit_main_nav(false, true));
    CHECK(!scena::policy::should_emit_main_nav(true, false));

    // 14. HiDPI scale factor & GPU vs SwiftShader selection.
    CHECK(scena::ipc::extract_json_double(R"({"scaleFactor":2.5})", "scaleFactor", 1.0) == 2.5);
    CHECK(scena::policy::clamp_scale_factor(0.0) == 1.0f);
    CHECK(scena::policy::clamp_scale_factor(2.0) == 2.0f);
    CHECK(scena::policy::clamp_scale_factor(8.0) == 4.0f);
    CHECK(!scena::policy::should_use_swiftshader(true, false, true, false));
    CHECK(!scena::policy::should_use_swiftshader(false, true, true, false));
    CHECK(scena::policy::should_use_swiftshader(true, false, true, true));
    CHECK(scena::policy::should_use_swiftshader(false, false, true, false));
    CHECK(scena::policy::should_use_swiftshader(true, false, false, false));
    // Verify mouse_move held-button modifier bitmask parses cleanly (EVENTFLAG_LEFT_MOUSE_BUTTON = 16).
    CHECK(scena::ipc::extract_json_int(R"({"type":"mouse_move","x":120,"y":80,"modifiers":16})", "modifiers", 0) == 16);

    // 15. Wave C2 IPC fields: find_in_page, set_zoom, load_progress, and media_identity payloadJSON.
    std::string find_cmd = R"({"type":"find_in_page","query":"Arrival","forward":true,"matchCase":false,"findNext":true})";
    CHECK(scena::ipc::extract_json_string(find_cmd, "type") == "find_in_page");
    CHECK(scena::ipc::extract_json_string(find_cmd, "query") == "Arrival");
    CHECK(scena::ipc::extract_json_bool(find_cmd, "forward", false) == true);
    CHECK(scena::ipc::extract_json_bool(find_cmd, "matchCase", true) == false);
    CHECK(scena::ipc::extract_json_bool(find_cmd, "findNext", false) == true);
    CHECK(scena::ipc::extract_json_double(R"({"type":"set_zoom","zoomLevel":1.5})", "zoomLevel", 0.0) == 1.5);
    CHECK(scena::ipc::extract_json_double(R"({"type":"load_progress","progress":0.42})", "progress", 0.0) == 0.42);
    CHECK(scena::ipc::extract_json_string(R"({"type":"media_identity","url":"https://www.imdb.com/title/tt2543164/","payloadJSON":"{\"title\":\"Arrival\"}"})", "payloadJSON") == R"({"title":"Arrival"})");

    // 16. DocStartScriptTracker lifecycle: initial dark install, dedup, dark->light removal,
    // stale async reply removal, and storage JS replacement.
    {
        scena::policy::DocStartScriptTracker tracker;
        auto p1 = tracker.plan(true, "localStorage.theme='dark';");
        CHECK(p1.remove_id.empty() && p1.add_needed);
        tracker.record_add_sent(10, "localStorage.theme='dark';");

        // Repeated OnLoadEnd while pending does not queue a duplicate.
        auto p2 = tracker.plan(true, "localStorage.theme='dark';");
        CHECK(p2.remove_id.empty() && !p2.add_needed);

        CHECK(tracker.on_add_result(10, "script-1").empty());
        CHECK(tracker.installed_id() == "script-1");

        // Repeated OnLoadEnd once installed is a no-op.
        auto p3 = tracker.plan(true, "localStorage.theme='dark';");
        CHECK(p3.remove_id.empty() && !p3.add_needed);

        // Storage JS change replaces old ID.
        auto p4 = tracker.plan(true, "localStorage.theme='amoled';");
        CHECK(p4.remove_id == "script-1" && p4.add_needed);
        tracker.record_add_sent(11, "localStorage.theme='amoled';");

        // Switching to light BEFORE reply 11 arrives removes script-2 immediately upon reply.
        auto p5 = tracker.plan(false, "localStorage.theme='amoled';");
        CHECK(p5.remove_id.empty() && !p5.add_needed);
        CHECK(tracker.on_add_result(11, "script-2") == "script-2");
        CHECK(tracker.installed_id().empty());

        // Switching back to dark then light removes installed ID cleanly.
        auto p6 = tracker.plan(true, "");
        CHECK(p6.remove_id.empty() && p6.add_needed);
        tracker.record_add_sent(12, "");
        CHECK(tracker.on_add_result(12, "script-3").empty());
        auto p7 = tracker.plan(false, "");
        CHECK(p7.remove_id == "script-3" && !p7.add_needed);
        CHECK(tracker.installed_id().empty());

        // Superseded add reply (13 replaced by 14) removes 13 immediately without overwriting 14.
        auto p8 = tracker.plan(true, "a");
        CHECK(p8.add_needed);
        tracker.record_add_sent(13, "a");
        auto p9 = tracker.plan(true, "b");
        CHECK(p9.add_needed);
        tracker.record_add_sent(14, "b");
        CHECK(tracker.on_add_result(13, "script-stale") == "script-stale");
        CHECK(tracker.pending_msg_id() == 14);
        CHECK(tracker.on_add_result(14, "script-fresh").empty());
        CHECK(tracker.installed_id() == "script-fresh");
    }

    // 17. Top-level JSON tokenizer ignores keys embedded in string literals and nested objects/arrays.
    {
        std::string nested = R"({"jsonLDBlocks":["{\"href\":\"https://evil.example/\",\"matchCase\":true}"],"nested":{"href":"https://nested.example/","matchCase":true,"width":999},"href":"https://www.imdb.com/title/tt2543164/","query":"\"matchCase\":true","width":640,"bufferIndex":1})";
        CHECK(scena::ipc::extract_json_string(nested, "href") == "https://www.imdb.com/title/tt2543164/");
        CHECK(scena::ipc::extract_json_int(nested, "width", -1) == 640);
        CHECK(scena::ipc::extract_json_int(nested, "bufferIndex", -1) == 1);
        bool mc = true;
        CHECK(!scena::ipc::has_json_bool(nested, "matchCase", mc));
        std::string bool_boundary = R"({"flag":trueish,"ok":false})";
        CHECK(!scena::ipc::has_json_bool(bool_boundary, "flag", mc));
        CHECK(scena::ipc::has_json_bool(bool_boundary, "ok", mc) && mc == false);
        std::string nested_arr = R"({"meta":{"allowedHosts":["evil.example"]},"allowedHosts":["real.example"]})";
        auto real_hosts = scena::ipc::extract_json_string_array(nested_arr, "allowedHosts");
        CHECK(real_hosts.size() == 1 && real_hosts[0] == "real.example");
        // Ensure escaped quotes inside string values do not confuse depth tracking.
        std::string esc_str = R"({"text":"hello \" } ] {\"href\":\"https://bad/\"}","href":"https://good.example/"})";
        CHECK(scena::ipc::extract_json_string(esc_str, "href") == "https://good.example/");
    }

    // 18. Scoped Amazon auth/Prime Video allowlist & trailing-dot/wildcard host_matches.
    {
        CHECK(scena::ipc::host_matches("www.example.com.", "*.example.com."));
        CHECK(scena::ipc::host_matches("example.com.", ".example.com"));
        CHECK(!scena::ipc::host_matches("notexample.com", "*.example.com"));

        std::vector<std::string> prime_allowed = {"primevideo.com", "amazonvideo.com"};
        std::vector<std::string> prime_auth = {"signin.aws.amazon.com", "ap.amazon.com"};
        const std::string prime_id = "com.scenaplayer.plugin.primevideo";
        // Scoped auth gateways allowed for Amazon SSO channels.
        CHECK(scena::policy::is_scoped_amazon_auth_parsed("https://www.amazon.com/ap/signin?openid=1", prime_auth));
        CHECK(scena::policy::is_scoped_amazon_auth_parsed("https://www.amazon.co.jp./ax/claim", prime_auth));
        CHECK(!scena::policy::is_scoped_amazon_auth_parsed("https://www.amazon.com/dp/B0123456", prime_auth));
        CHECK(!scena::policy::is_scoped_amazon_auth_parsed("http://www.amazon.com/ap/signin", prime_auth));
        CHECK(!scena::policy::is_scoped_amazon_auth_parsed("https://www.amazon.com/ap/../dp/B0123", prime_auth));
        CHECK(!scena::policy::is_scoped_amazon_auth_parsed("https://www.amazon.com/ap/%2e%2e/dp/B0123", prime_auth));
        CHECK(!scena::policy::is_scoped_amazon_auth_parsed("https://www.amazon.com/ap/signin", {"netflix.com"}));

        // Scoped Prime Video routes allowed strictly for Prime Video channel ID.
        CHECK(scena::policy::is_scoped_prime_video_amazon_parsed("https://www.amazon.com/gp/video", prime_id));
        CHECK(scena::policy::is_scoped_prime_video_amazon_parsed("https://www.amazon.co.jp/gp/video/detail/B01", prime_id));
        CHECK(scena::policy::is_scoped_prime_video_amazon_parsed("https://www.amazon.de/detail/0ABC", prime_id));
        CHECK(!scena::policy::is_scoped_prime_video_amazon_parsed("https://www.amazon.com/dp/B0123456", prime_id));
        CHECK(!scena::policy::is_scoped_prime_video_amazon_parsed("https://www.amazon.com/gp/video/../dp/B01", prime_id));
        CHECK(!scena::policy::is_scoped_prime_video_amazon_parsed("https://www.amazon.com/gp/video", "com.scenaplayer.plugin.imdb"));

        // Integrated is_host_allowed check.
        CHECK(scena::policy::is_host_allowed("https://www.amazon.com/gp/video/storefront", true, prime_allowed, prime_auth, {}, prime_id));
        CHECK(scena::policy::is_host_allowed("https://www.amazon.co.uk/ap/signin", true, prime_allowed, prime_auth, {}, prime_id));
        CHECK(!scena::policy::is_host_allowed("https://www.amazon.com/dp/B0123456", true, prime_allowed, prime_auth, {}, prime_id));
    }

    // 19. Warm CEF helper reuse policy (switch_channel) enforces profile UUID, Widevine, and URL allowlist.
    {
        CHECK(scena::policy::can_switch_channel_in_place(
            "prof-default", "", "prof-default", "", "https://www.youtube.com/watch?v=1", {"youtube.com"}, {}, {}));
        CHECK(!scena::policy::can_switch_channel_in_place(
            "prof-default", "", "prof-secret", "", "https://www.youtube.com/watch?v=1", {"youtube.com"}, {}, {}));
        CHECK(!scena::policy::can_switch_channel_in_place(
            "prof-default", "", "prof-default", "/opt/widevine", "https://www.youtube.com/watch?v=1", {"youtube.com"}, {}, {}));
        CHECK(!scena::policy::can_switch_channel_in_place(
            "", "", "", "", "https://www.youtube.com/watch?v=1", {"youtube.com"}, {}, {}));
        CHECK(!scena::policy::can_switch_channel_in_place(
            "prof-default", "", "prof-default", "", "https://evil.example/", {"youtube.com"}, {}, {}));
        std::string sw_cmd = R"({"type":"switch_channel","channelID":"com.scenaplayer.plugin.bilibili","storeUUID":"prof-default","widevinePath":""})";
        CHECK(scena::ipc::extract_json_string(sw_cmd, "type") == "switch_channel");
        CHECK(scena::ipc::extract_json_string(sw_cmd, "storeUUID") == "prof-default");
    }

    // 20. Fullscreen event and exit_fullscreen command IPC payloads.
    {
        std::string fs_enter = R"({"type":"fullscreen","fullscreen":true,"channelID":"com.scenaplayer.plugin.youtube"})";
        bool fs_val = false;
        CHECK(scena::ipc::extract_json_string(fs_enter, "type") == "fullscreen");
        CHECK(scena::ipc::has_json_bool(fs_enter, "fullscreen", fs_val) && fs_val == true);
        CHECK(scena::ipc::extract_json_string(fs_enter, "channelID") == "com.scenaplayer.plugin.youtube");

        std::string fs_exit = R"({"type":"fullscreen","fullscreen":false,"channelID":"com.scenaplayer.plugin.youtube"})";
        CHECK(scena::ipc::has_json_bool(fs_exit, "fullscreen", fs_val) && fs_val == false);

        std::string exit_cmd = R"({"type":"exit_fullscreen"})";
        CHECK(scena::ipc::extract_json_string(exit_cmd, "type") == "exit_fullscreen");
    }

    // 21. Wave 5.2 D05-A: Multi-browser live CEF pool (LRU cap 4, active protection, close_channel JSON).
    {
        scena::pool::BrowserPool<int, std::equal_to<int>> pool(4);
        CHECK(pool.max_capacity() == 4);
        CHECK(pool.empty());

        CHECK(pool.insert_or_activate("ch-a", 101).empty());
        CHECK(pool.insert_or_activate("ch-b", 102).empty());
        CHECK(pool.insert_or_activate("ch-c", 103).empty());
        CHECK(pool.insert_or_activate("ch-d", 104).empty());
        CHECK(pool.size() == 4 && pool.active_channel_id() == "ch-d" && pool.active_handle() == 104);

        // Re-activating ch-a refreshes its recency so ch-b becomes LRU.
        CHECK(pool.activate("ch-a") == 101);
        CHECK(pool.active_channel_id() == "ch-a");
        auto ev1 = pool.insert_or_activate("ch-e", 105);
        CHECK(ev1.size() == 1 && ev1[0].channel_id == "ch-b" && ev1[0].browser == 102);
        CHECK(pool.size() == 4 && pool.find("ch-b") == 0 && pool.find("ch-a") == 101);
        CHECK(pool.find_channel_by_browser(105, std::equal_to<int>{}) == "ch-e");

        // Active protection: even when inserting a non-active entry at cap 4, active is never evicted.
        auto ev2 = pool.insert_or_activate("ch-f", 106, false);
        CHECK(ev2.size() == 1 && ev2[0].channel_id == "ch-c");
        CHECK(pool.active_channel_id() == "ch-e" && pool.find("ch-e") == 105);

        // close_channel removes background browser cleanly without disturbing active.
        CHECK(pool.remove_channel("ch-a") == 101);
        CHECK(pool.size() == 3 && pool.active_channel_id() == "ch-e");
        // close_channel on active clears active_channel_id_ (never guesses a background channel).
        CHECK(pool.remove_channel("ch-e") == 105);
        CHECK(pool.size() == 2 && pool.active_channel_id().empty() && pool.active_handle() == 0);

        auto drained = pool.drain();
        CHECK(drained.size() == 2 && pool.empty());

        // close_channel JSON parsing supports both "cmd" and "type", plus switch navigate flag.
        std::string cc_cmd = R"({"cmd":"close_channel","channelID":"com.scenaplayer.plugin.youtube"})";
        CHECK(scena::pool::extract_command_type(cc_cmd) == "close_channel");
        CHECK(scena::ipc::extract_json_string(cc_cmd, "channelID") == "com.scenaplayer.plugin.youtube");

        std::string cc_type = R"({"type":"close_channel","channelID":"com.scenaplayer.plugin.bilibili"})";
        CHECK(scena::pool::extract_command_type(cc_type) == "close_channel");
        CHECK(scena::ipc::extract_json_string(cc_type, "channelID") == "com.scenaplayer.plugin.bilibili");

        std::string sw_keep = R"({"type":"switch_channel","channelID":"ch-a","navigate":false})";
        CHECK(!scena::pool::should_navigate_on_switch(sw_keep, true));
        CHECK(scena::pool::should_navigate_on_switch(sw_keep, false));
        std::string sw_nav = R"({"type":"switch_channel","channelID":"ch-a","navigate":true})";
        CHECK(scena::pool::should_navigate_on_switch(sw_nav, true));

        // Duplicate insert for an existing channel returns the displaced handle without evicting the slot.
        scena::pool::BrowserPool<int, std::equal_to<int>> dup_pool(4);
        int displaced = 0;
        CHECK(dup_pool.insert_or_activate("netflix", 201, true, &displaced).empty() && displaced == 0);
        auto dup_ev = dup_pool.insert_or_activate("netflix", 202, true, &displaced);
        CHECK(dup_ev.empty());
        CHECK(displaced == 201);
        CHECK(dup_pool.size() == 1 && dup_pool.active_channel_id() == "netflix" && dup_pool.active_handle() == 202);
    }

    // 22. Unified Audio Session: all-frame iteration, Shadow DOM pause/resume, AudioContext tracking, playing flag.
    {
        struct FakeFrame {
            std::string id;
            std::string url;
        };
        struct FakeBrowser {
            std::vector<std::string> ids;
            std::map<std::string, std::shared_ptr<FakeFrame>> frames;
            std::shared_ptr<FakeFrame> main;
            void GetFrameIdentifiers(std::vector<std::string>& out) const { out = ids; }
            std::shared_ptr<FakeFrame> GetFrameByIdentifier(const std::string& id) const {
                auto it = frames.find(id);
                return it == frames.end() ? nullptr : it->second;
            }
            std::shared_ptr<FakeFrame> GetMainFrame() const { return main; }
        };

        auto f_main = std::make_shared<FakeFrame>(FakeFrame{"main", "https://example.com/"});
        auto f_sub1 = std::make_shared<FakeFrame>(FakeFrame{"sub-1", "https://player.example.com/embed"});
        auto f_sub2 = std::make_shared<FakeFrame>(FakeFrame{"sub-2", "https://ads.example.com/frame"});
        FakeBrowser b;
        b.main = f_main;
        b.ids = {"main", "sub-1", "missing", "sub-2"};
        b.frames = {{"main", f_main}, {"sub-1", f_sub1}, {"sub-2", f_sub2}};

        std::vector<std::string> visited;
        size_t n = scena::policy::for_each_browser_frame<std::string>(&b, [&visited](const std::shared_ptr<FakeFrame>& f) {
            visited.push_back(f->id);
        });
        CHECK(n == 3);
        CHECK(visited.size() == 3 && visited[0] == "main" && visited[1] == "sub-1" && visited[2] == "sub-2");

        // Empty identifier list falls back to GetMainFrame().
        FakeBrowser fallback;
        fallback.main = f_main;
        std::vector<std::string> fb_visited;
        size_t fb_n = scena::policy::for_each_browser_frame<std::string>(&fallback, [&fb_visited](const std::shared_ptr<FakeFrame>& f) {
            fb_visited.push_back(f->id);
        });
        CHECK(fb_n == 1 && fb_visited.size() == 1 && fb_visited[0] == "main");

        // Null browser is safe no-op.
        CHECK(scena::policy::for_each_browser_frame<std::string>(static_cast<FakeBrowser*>(nullptr), [](const std::shared_ptr<FakeFrame>&) {}) == 0);

        // Verify pause/resume/AudioContext tracker scripts cover Shadow DOM and Web Audio without mutating mute authority.
        const std::string pause_js = scena::policy::pause_media_js();
        CHECK(pause_js.find("shadowRoot") != std::string::npos);
        CHECK(pause_js.find("video,audio") != std::string::npos);
        CHECK(pause_js.find("scenaPaused") != std::string::npos);
        CHECK(pause_js.find("__scenaAudioContexts") != std::string::npos);
        CHECK(pause_js.find(".suspend()") != std::string::npos);
        CHECK(pause_js.find(".muted") == std::string::npos);
        // Finding #10: pause_media_js must mutate __scenaAudioContexts in place instead of reassigning array reference.
        CHECK(pause_js.find("window.__scenaAudioContexts = keep") == std::string::npos);
        CHECK(pause_js.find("list.length = 0") != std::string::npos);

        const std::string resume_js = scena::policy::resume_media_js();
        CHECK(resume_js.find("shadowRoot") != std::string::npos);
        CHECK(resume_js.find("scenaPaused") != std::string::npos);
        CHECK(resume_js.find("__scenaSuspended") != std::string::npos);
        CHECK(resume_js.find(".resume()") != std::string::npos);

        // Findings #11/#16: AudioContext resume, non-zero volume restore, and volume resync scripts.
        const std::string resume_ctx_js = scena::policy::resume_audio_context_js();
        CHECK(resume_ctx_js.find("__scenaSuspended") != std::string::npos);
        CHECK(resume_ctx_js.find(".resume()") != std::string::npos);
        CHECK(resume_ctx_js.find(".play()") == std::string::npos);
        const std::string nonzero_js = scena::policy::ensure_nonzero_volume_js(0.75);
        CHECK(nonzero_js.find("0.750") != std::string::npos);
        CHECK(nonzero_js.find("el.muted = false") != std::string::npos);
        CHECK(scena::policy::ensure_nonzero_volume_js(0.0).find("1.000") != std::string::npos);
        CHECK(scena::policy::ensure_nonzero_volume_js(0.01).find("0.050") != std::string::npos);
        CHECK(scena::ipc::extract_json_double(R"({"type":"ensure_nonzero_volume","fallbackVolume":0.7})", "fallbackVolume", 1.0) == 0.7);
        const std::string resync_js = scena::policy::resync_volume_js();
        CHECK(resync_js.find("0.001") != std::string::npos);
        CHECK(resync_js.find("el.volume = nudged") != std::string::npos);
        CHECK(resync_js.find("el.volume = v") != std::string::npos);

        const std::string toggle_main_js = scena::policy::toggle_play_pause_main_js();
        CHECK(toggle_main_js.find("scenaPaused") != std::string::npos);
        CHECK(toggle_main_js.find("shadowRoot") != std::string::npos);
        CHECK(toggle_main_js.find("media[0]") != std::string::npos);

        // Finding #12: muted and zero-volume media are excluded from audible playback probe.
        const std::string probe_js = scena::policy::media_playing_probe_js();
        CHECK(probe_js.find("!el.muted") != std::string::npos);
        CHECK(probe_js.find("el.volume>0") != std::string::npos);

        // Finding #13: subframe playback bridge + FramePlaybackTracker aggregation & stale-frame pruning.
        const std::string sub_js = scena::policy::subframe_media_bridge_js();
        CHECK(sub_js.find("scenaSubframeMediaReport") != std::string::npos);
        CHECK(sub_js.find("volumechange") != std::string::npos);
        CHECK(sub_js.find("pagehide") != std::string::npos);
        CHECK(sub_js.find("!el.muted") != std::string::npos);
        CHECK(sub_js.find("scenaMediaIdentity") == std::string::npos);

        scena::policy::FramePlaybackTracker fpt;
        CHECK(!fpt.any_playing());
        CHECK(fpt.set_frame_playing("sub-1", true));
        CHECK(fpt.any_playing());
        CHECK(fpt.playing_frame_ids().size() == 1 && fpt.playing_frame_ids()[0] == "sub-1");
        std::vector<std::string> sub_hit;
        CHECK(scena::policy::for_each_frame_with_id<std::string>(&b, fpt.playing_frame_ids(), [&sub_hit](const std::shared_ptr<FakeFrame>& f) {
            sub_hit.push_back(f->id);
        }) == 1 && sub_hit[0] == "sub-1");
        CHECK(!fpt.set_frame_playing("sub-1", true));
        CHECK(!fpt.set_frame_playing("main", true));
        CHECK(!fpt.set_frame_playing("main", false));
        CHECK(fpt.any_playing());
        CHECK(fpt.prune_dead_frames({"main"}));
        CHECK(!fpt.any_playing());
        fpt.set_frame_playing("sub-2", true);
        CHECK(fpt.set_frame_playing("sub-2", false));
        CHECK(!fpt.any_playing());

        const std::string tracker_js = scena::policy::audio_context_tracker_js();
        CHECK(tracker_js.find("AudioContext") != std::string::npos);
        CHECK(tracker_js.find("webkitAudioContext") != std::string::npos);
        CHECK(tracker_js.find("__scenaAudioContexts") != std::string::npos);
        CHECK(tracker_js.find("WeakRef") != std::string::npos);

        // Verify explicit playing bool extraction on media events.
        bool is_playing = true;
        CHECK(scena::ipc::has_json_bool(R"({"type":"media","url":"https://www.netflix.com/browse","playing":false})", "playing", is_playing) && !is_playing);
        CHECK(scena::ipc::has_json_bool(R"({"type":"media","url":"https://open.spotify.com/","playing":true})", "playing", is_playing) && is_playing);
    }

    std::cout << "OK: scena_cef_helper_tests passed (22/22 CHECK groups, NDEBUG-safe)." << std::endl;
    return 0;
}
