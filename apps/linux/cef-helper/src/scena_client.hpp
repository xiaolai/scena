#pragma once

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
#include <functional>
#include <mutex>
#include <string>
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
    void Resize(int width, int height, float scale_factor = 0.0f);
    void BeginShutdown();
    void ClosePopup();
    CefRefPtr<CefBrowser> GetBrowser();
    CefRefPtr<CefBrowser> GetActiveInputBrowser();
    void ClearHostData(const std::vector<std::string>& hosts);
    void SetColorScheme(bool dark_mode);
    void InstallDocumentStartDarkTheme(CefRefPtr<CefBrowser> browser, bool dark_mode);
    void OnDevToolsResult(CefRefPtr<CefBrowser> browser,
                          int message_id,
                          bool success,
                          const void* result,
                          size_t result_size);
    std::string BuildMediaIdentityJS() const;

private:
    bool IsHostAllowed(const std::string& url, bool is_main_frame) const;
    bool EnsureShmMapped(size_t bytes);
    std::string BuildBridgeJS() const;
    void EmitNavState(CefRefPtr<CefBrowser> browser);
    void ApplyColorScheme(CefRefPtr<CefBrowser> browser, bool dark_mode);
    void ApplyChannelHints(CefRefPtr<CefBrowser> browser, bool dark_mode);
    int NextDevToolsIdLocked();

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
    scena::policy::DocStartScriptTracker docstart_tracker_;
    struct CefBrowserEq {
        bool operator()(const CefRefPtr<CefBrowser>& a, const CefRefPtr<CefBrowser>& b) const {
            return a && b && a->IsSame(b);
        }
    };

    CefRefPtr<CefBrowser> browser_;
    CefRefPtr<CefRegistration> devtools_reg_;
    scena::policy::PopupStack<CefRefPtr<CefBrowser>, CefBrowserEq> popup_stack_;
    std::vector<CefRefPtr<CefBrowser>> closing_popups_;
    EventCallback emit_;

    IMPLEMENT_REFCOUNTING(ScenaClient);
};

}  // namespace scena::cef
