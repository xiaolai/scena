#pragma once

#include "include/cef_app.h"
#include "include/cef_v8.h"

#include <string>

namespace scena::cef {

bool has_suid_sandbox();
bool has_userns_sandbox();

class ScenaV8Handler : public CefV8Handler {
public:
    ScenaV8Handler(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame);

    bool Execute(const CefString& name,
                 CefRefPtr<CefV8Value> object,
                 const CefV8ValueList& arguments,
                 CefRefPtr<CefV8Value>& retval,
                 CefString& exception) override;

private:
    CefRefPtr<CefBrowser> browser_;
    CefRefPtr<CefFrame> frame_;
    IMPLEMENT_REFCOUNTING(ScenaV8Handler);
};

class ScenaApp : public CefApp,
                 public CefBrowserProcessHandler,
                 public CefRenderProcessHandler {
public:
    ScenaApp(std::string widevine_dir, bool dark_mode);

    CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return this; }
    CefRefPtr<CefRenderProcessHandler> GetRenderProcessHandler() override { return this; }

    void OnBeforeCommandLineProcessing(const CefString& process_type,
                                       CefRefPtr<CefCommandLine> command_line) override;

    void OnContextCreated(CefRefPtr<CefBrowser> browser,
                          CefRefPtr<CefFrame> frame,
                          CefRefPtr<CefV8Context> context) override;

private:
    std::string widevine_dir_;
    bool dark_mode_;
    IMPLEMENT_REFCOUNTING(ScenaApp);
};

}  // namespace scena::cef
