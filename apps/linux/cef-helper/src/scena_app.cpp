#include "scena_app.hpp"
#include "policy.hpp"

#include <cerrno>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <sched.h>
#include <string>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#include <utility>

namespace fs = std::filesystem;

namespace scena::cef {

namespace {

bool has_dri_render_node() {
    std::error_code ec;
    if (!fs::is_directory("/dev/dri", ec)) return false;
    for (const auto& entry : fs::directory_iterator("/dev/dri", ec)) {
        std::string name = entry.path().filename().string();
        if (name.rfind("renderD", 0) == 0) {
            return true;
        }
    }
    return false;
}

}  // namespace

bool has_suid_sandbox() {
    const char* exe = "/proc/self/exe";
    std::error_code ec;
    auto bin = fs::read_symlink(exe, ec);
    if (ec) return false;
    auto helper = bin.parent_path() / "chrome-sandbox";
    struct stat st {};
    if (::stat(helper.c_str(), &st) != 0) return false;
    return (st.st_uid == 0) && ((st.st_mode & S_ISUID) != 0);
}

bool has_userns_sandbox() {
    std::ifstream clone_flag("/proc/sys/kernel/unprivileged_userns_clone");
    if (clone_flag.is_open()) {
        int val = 1;
        if ((clone_flag >> val) && val == 0) {
            return false;
        }
    }
    pid_t pid = ::fork();
    if (pid < 0) {
        return false;
    }
    if (pid == 0) {
        int rc = ::unshare(CLONE_NEWUSER);
        ::_exit(rc == 0 ? 0 : 1);
    }
    int status = 0;
    while (::waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            return false;
        }
    }
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

ScenaV8Handler::ScenaV8Handler(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame)
    : browser_(std::move(browser)),
      frame_(std::move(frame)) {}

bool ScenaV8Handler::Execute(const CefString& name,
                             CefRefPtr<CefV8Value> /*object*/,
                             const CefV8ValueList& arguments,
                             CefRefPtr<CefV8Value>& retval,
                             CefString& /*exception*/) {
    if (name == "scenaSubframeMediaReport" && !arguments.empty() && arguments[0]->IsString() && frame_ && frame_->IsValid()) {
        std::string payload = arguments[0]->GetStringValue().ToString();
        if (payload.size() > scena::policy::kMaxMediaPayloadBytes) {
            retval = CefV8Value::CreateBool(false);
            return true;
        }
        auto msg = CefProcessMessage::Create("scenaSubframeMediaReport");
        msg->GetArgumentList()->SetString(0, payload);
        frame_->SendProcessMessage(PID_BROWSER, msg);
        retval = CefV8Value::CreateBool(true);
        return true;
    }
    if (name == "scenaMediaReport" && !arguments.empty() && arguments[0]->IsString() && browser_) {
        std::string payload = arguments[0]->GetStringValue().ToString();
        if (payload.size() > scena::policy::kMaxMediaPayloadBytes) {
            retval = CefV8Value::CreateBool(false);
            return true;
        }
        auto msg = CefProcessMessage::Create("scenaMediaReport");
        msg->GetArgumentList()->SetString(0, payload);
        browser_->GetMainFrame()->SendProcessMessage(PID_BROWSER, msg);
        retval = CefV8Value::CreateBool(true);
        return true;
    }
    if (name == "scenaMediaIdentity" && !arguments.empty() && arguments[0]->IsString() && browser_) {
        std::string payload = arguments[0]->GetStringValue().ToString();
        if (payload.size() > scena::policy::kMaxMediaPayloadBytes) {
            retval = CefV8Value::CreateBool(false);
            return true;
        }
        auto msg = CefProcessMessage::Create("scenaMediaIdentity");
        msg->GetArgumentList()->SetString(0, payload);
        browser_->GetMainFrame()->SendProcessMessage(PID_BROWSER, msg);
        retval = CefV8Value::CreateBool(true);
        return true;
    }
    return false;
}

ScenaApp::ScenaApp(std::string widevine_dir, bool dark_mode)
    : widevine_dir_(std::move(widevine_dir)),
      dark_mode_(dark_mode) {}

void ScenaApp::OnBeforeCommandLineProcessing(const CefString& /*process_type*/,
                                             CefRefPtr<CefCommandLine> command_line) {
    const char* wayland = std::getenv("WAYLAND_DISPLAY");
    const char* x11 = std::getenv("DISPLAY");
    const char* force_sw_env = std::getenv("SCENA_CEF_FORCE_SOFTWARE");
    bool has_wayland = (wayland && *wayland);
    bool has_x11 = (x11 && *x11);
    bool force_sw = (force_sw_env && std::string(force_sw_env) == "1");
    bool use_sw = scena::policy::should_use_swiftshader(has_wayland, has_x11, has_dri_render_node(), force_sw);

    if (use_sw) {
        // Headless/software fallback when no GPU/EGL display is available.
        command_line->AppendSwitchWithValue("ozone-platform", "headless");
        command_line->AppendSwitch("disable-gpu-compositing");
        command_line->AppendSwitchWithValue("use-gl", "angle");
        command_line->AppendSwitchWithValue("use-angle", "swiftshader-webgl");
        command_line->AppendSwitch("enable-unsafe-swiftshader");
    } else {
        // Native GPU/EGL display path (Wayland preferred when active).
        command_line->AppendSwitchWithValue("ozone-platform", has_wayland ? "wayland" : "x11");
        command_line->AppendSwitchWithValue("use-gl", "angle");
        command_line->AppendSwitchWithValue("use-angle", "gl-egl");
        command_line->AppendSwitch("ignore-gpu-blocklist");
    }
    if (!has_suid_sandbox() && !has_userns_sandbox()) {
        std::cerr << "[scena-cef-helper] WARNING: neither SUID chrome-sandbox nor unprivileged user namespaces are available; falling back to --no-sandbox\n";
        command_line->AppendSwitch("no-sandbox");
    }
    command_line->AppendSwitch("disable-dev-shm-usage");
    command_line->AppendSwitchWithValue("autoplay-policy", "no-user-gesture-required");
    if (dark_mode_) {
        command_line->AppendSwitch("force-dark-mode");
        command_line->AppendSwitchWithValue("blink-settings", "preferredColorScheme=0");
    } else {
        command_line->AppendSwitchWithValue("blink-settings", "preferredColorScheme=1");
    }
    // Only pass user-discovered runtime Widevine CDM path (NEVER bundled).
    if (!widevine_dir_.empty()) {
        command_line->AppendSwitchWithValue("widevine-cdm-path", widevine_dir_);
    }
}

void ScenaApp::OnContextCreated(CefRefPtr<CefBrowser> browser,
                                CefRefPtr<CefFrame> frame,
                                CefRefPtr<CefV8Context> context) {
    if (!frame) return;
    if (context) {
        CefRefPtr<CefV8Value> rv;
        CefRefPtr<CefV8Exception> exc;
        (void)context->Eval(scena::policy::audio_context_tracker_js(), CefString(), 0, rv, exc);
    }
    CefRefPtr<CefV8Value> global = context->GetGlobal();
    CefRefPtr<CefV8Handler> handler = new ScenaV8Handler(browser, frame);
    if (!frame->IsMain()) {
        CefRefPtr<CefV8Value> subFn = CefV8Value::CreateFunction("scenaSubframeMediaReport", handler);
        global->SetValue("scenaSubframeMediaReport", subFn, V8_PROPERTY_ATTRIBUTE_READONLY);
        return;
    }
    CefRefPtr<CefV8Value> fn = CefV8Value::CreateFunction("scenaMediaReport", handler);
    global->SetValue("scenaMediaReport", fn, V8_PROPERTY_ATTRIBUTE_READONLY);
    CefRefPtr<CefV8Value> idFn = CefV8Value::CreateFunction("scenaMediaIdentity", handler);
    global->SetValue("scenaMediaIdentity", idFn, V8_PROPERTY_ATTRIBUTE_READONLY);
}

}  // namespace scena::cef
