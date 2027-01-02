#pragma once

#include "browser_pool.hpp"
#include "policy.hpp"

#include "include/cef_client.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_display_handler.h"
#include "include/cef_download_handler.h"
#include "include/cef_life_span_handler.h"
#include "include/cef_load_handler.h"
#include "include/cef_render_handler.h"
#include "include/cef_request_handler.h"

#include <atomic>
#include <cstdint>
#include <deque>
#include <functional>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

namespace scena::cef {

struct ChannelPolicy {
    std::string channel_id;
    std::string store_uuid;
    std::vector<std::string> allowed_hosts;
    std::vector<std::string> auth_hosts;
    std::vector<std::string> extra_allowed_hosts;
    std::vector<std::string> title_selectors;
    std::vector<std::string> sub_selectors;
    std::vector<std::string> cover_selectors;
    std::string user_agent;
    std::string dark_theme_scheme;
    std::string dark_theme_storage_js;
    std::string cover_templates_json;
    std::string user_script;
    std::string custom_css;
};

class ScenaClient : public CefClient,
                    public CefRenderHandler,
                    public CefRequestHandler,
                    public CefDisplayHandler,
                    public CefDownloadHandler,
                    public CefLoadHandler,
                    public CefLifeSpanHandler {
public:
    using EventCallback = std::function<void(const std::string& json)>;

    ScenaClient(std::string shm_path, int width, int height, EventCallback emit);
    ~ScenaClient() override;

    CefRefPtr<CefRenderHandler> GetRenderHandler() override { return this; }
    CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
    CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
    CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }
    CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }

    // CefDownloadHandler
    bool CanDownload(CefRefPtr<CefBrowser> browser,
                     const CefString& url,
                     const CefString& request_method) override;
    bool OnBeforeDownload(CefRefPtr<CefBrowser> browser,
                          CefRefPtr<CefDownloadItem> download_item,
                          const CefString& suggested_name,
                          CefRefPtr<CefBeforeDownloadCallback> callback) override;

    // CefDisplayHandler
    void OnAddressChange(CefRefPtr<CefBrowser> browser,
                         CefRefPtr<CefFrame> frame,
                         const CefString& url) override;
    void OnLoadingProgressChange(CefRefPtr<CefBrowser> browser,
                                 double progress) override;
    void OnFullscreenModeChange(CefRefPtr<CefBrowser> browser,
                                bool fullscreen) override;

    bool OnProcessMessageReceived(CefRefPtr<CefBrowser> browser,
                                  CefRefPtr<CefFrame> frame,
                                  CefProcessId source_process,
                                  CefRefPtr<CefProcessMessage> message) override;

    // CefRenderHandler
    void GetViewRect(CefRefPtr<CefBrowser> browser, CefRect& rect) override;
    bool GetScreenInfo(CefRefPtr<CefBrowser> browser, CefScreenInfo& screen_info) override;
    void OnPaint(CefRefPtr<CefBrowser> browser,
                 PaintElementType type,
                 const RectList& dirtyRects,
                 const void* buffer,
                 int width,
                 int height) override;

    // CefRequestHandler
    bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefFrame> frame,
                        CefRefPtr<CefRequest> request,
                        bool user_gesture,
                        bool is_redirect) override;

    // CefLoadHandler
    void OnLoadEnd(CefRefPtr<CefBrowser> browser,
                   CefRefPtr<CefFrame> frame,
                   int httpStatusCode) override;
    void OnLoadError(CefRefPtr<CefBrowser> browser,
                     CefRefPtr<CefFrame> frame,
                     ErrorCode errorCode,
                     const CefString& errorText,
                     const CefString& failedUrl) override;

    // CefLifeSpanHandler
    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override;
    void OnBeforeClose(CefRefPtr<CefBrowser> browser) override;
    bool OnBeforePopup(CefRefPtr<CefBrowser> browser,
                       CefRefPtr<CefFrame> frame,
                       int popup_id,
                       const CefString& target_url,
                       const CefString& target_frame_name,
                       CefLifeSpanHandler::WindowOpenDisposition target_disposition,
                       bool user_gesture,
                       const CefPopupFeatures& popupFeatures,
                       CefWindowInfo& windowInfo,
                       CefRefPtr<CefClient>& client,
                       CefBrowserSettings& settings,
                       CefRefPtr<CefDictionaryValue>& extra_info,
                       bool* no_javascript_access) override;

    void SetPolicy(ChannelPolicy policy);
    void AddExtraAllowedHost(const std::string& host);
    void PreparePendingChannel(ChannelPolicy policy, bool make_active = true);
    CefRefPtr<CefBrowser> SwitchToPooledChannel(const std::string& channel_id,
                                                const ChannelPolicy* updated_policy,
                                                bool dark_mode,
                                                int width,
                                                int height,
                                                float scale_factor,
                                                std::string* out_url = nullptr);
    bool CloseChannel(const std::string& channel_id);
    CefRefPtr<CefBrowser> GetChannelBrowser(const std::string& channel_id);
    std::string ActiveChannelID();
    size_t PoolSize();
    void HideInactiveBrowsersExcept(const std::string& active_channel_id);
    void Resize(int width, int height, float scale_factor = 0.0f);
    bool BeginShutdown();
    void ClosePopup();
    CefRefPtr<CefBrowser> GetBrowser();
    CefRefPtr<CefBrowser> GetActiveInputBrowser();
    void ClearHostData(const std::vector<std::string>& hosts);
    void SetColorScheme(bool dark_mode);
    void ApplyColorSchemeAll(bool dark_mode);
    void InstallDocumentStartDarkTheme(CefRefPtr<CefBrowser> browser, bool dark_mode);
    void OnDevToolsResult(CefRefPtr<CefBrowser> browser,
                          int message_id,
                          bool success,
                          const void* result,
                          size_t result_size);
    std::string BuildMediaIdentityJS() const;
    std::vector<std::string> GetPlayingFrameIds(const std::string& channel_id, CefRefPtr<CefBrowser> browser) {
        std::lock_guard<std::mutex> lock(mu_);
        std::string ch = channel_id.empty() ? LookupChannelForBrowserLocked(browser) : channel_id;
        auto it = slots_.find(ch);
        if (it == slots_.end()) return {};
        return it->second.playback_tracker.playing_frame_ids();
    }

private:
    struct CefBrowserEq {
        bool operator()(const CefRefPtr<CefBrowser>& a, const CefRefPtr<CefBrowser>& b) const {
            return a && b && a->IsSame(b);
        }
    };
    struct ChannelSlot {
        ChannelPolicy policy;
        CefRefPtr<CefRegistration> devtools_reg;
        scena::policy::DocStartScriptTracker docstart_tracker;
        scena::policy::FramePlaybackTracker playback_tracker;
    };
    struct PendingCreate {
        std::string channel_id;
        ChannelPolicy policy;
        bool make_active = true;
        bool cancelled = false;
    };

    bool IsHostAllowedForPolicy(const ChannelPolicy& pol, const std::string& url, bool is_main_frame) const;
    bool EnsureShmMapped(size_t bytes);
    std::string BuildBridgeJS(const ChannelPolicy& pol) const;
    void EmitNavState(CefRefPtr<CefBrowser> browser);
    void ApplyColorScheme(CefRefPtr<CefBrowser> browser, bool dark_mode);
    void ApplyChannelHints(CefRefPtr<CefBrowser> browser, bool dark_mode, const ChannelPolicy& pol);
    int NextDevToolsIdLocked();
    std::string LookupChannelForBrowserLocked(const CefRefPtr<CefBrowser>& browser) const;
    void SyncActiveSlotLocked();
    void CancelPendingChannelLocked(const std::string& channel_id);
    void OnPooledBrowserCreated(CefRefPtr<CefBrowser> browser);
    void OnPooledBrowserBeforeClose(CefRefPtr<CefBrowser> browser, bool* out_should_quit);
    void DrainPoolForShutdown();

    std::mutex mu_;
    std::string shm_path_;
    int shm_fd_ = -1;
    void* shm_ptr_ = nullptr;
    size_t shm_size_ = 0;

    int width_;
    int height_;
    float scale_factor_ = 1.0f;
    bool shutting_down_ = false;
    bool dark_mode_ = true;
    int next_devtools_id_ = 10;
    std::atomic<uint64_t> frame_seq_{0};
    ChannelPolicy policy_;
    std::string desired_active_channel_id_;
    std::unordered_map<std::string, ChannelSlot> slots_;
    std::deque<PendingCreate> pending_creates_;
    scena::pool::BrowserPool<CefRefPtr<CefBrowser>, CefBrowserEq> pool_{scena::pool::kDefaultMaxLiveBrowsers};

    CefRefPtr<CefBrowser> browser_;
    scena::policy::PopupStack<CefRefPtr<CefBrowser>, CefBrowserEq> popup_stack_;
    std::vector<CefRefPtr<CefBrowser>> closing_browsers_;
    EventCallback emit_;

    IMPLEMENT_REFCOUNTING(ScenaClient);
};

}  // namespace scena::cef
