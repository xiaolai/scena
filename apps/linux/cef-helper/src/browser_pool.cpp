#include "browser_pool.hpp"
#include "ipc_protocol.hpp"
#include "scena_client.hpp"

#include <sstream>

namespace scena::cef {

namespace {

class ScenaPoolDevToolsObserver : public CefDevToolsMessageObserver {
public:
    explicit ScenaPoolDevToolsObserver(CefRefPtr<ScenaClient> owner) : owner_(std::move(owner)) {}

    void OnDevToolsMethodResult(CefRefPtr<CefBrowser> browser,
                                int message_id,
                                bool success,
                                const void* result,
                                size_t result_size) override {
        if (owner_) {
            owner_->OnDevToolsResult(browser, message_id, success, result, result_size);
        }
    }

private:
    CefRefPtr<ScenaClient> owner_;
    IMPLEMENT_REFCOUNTING(ScenaPoolDevToolsObserver);
};

}  // namespace

std::string ScenaClient::LookupChannelForBrowserLocked(const CefRefPtr<CefBrowser>& browser) const {
    if (!browser) return {};
    return pool_.find_channel_by_browser(browser, CefBrowserEq{});
}

void ScenaClient::SyncActiveSlotLocked() {
    browser_ = pool_.active_handle();
    const std::string& active_id = pool_.active_channel_id();
    if (!active_id.empty()) {
        if (auto it = slots_.find(active_id); it != slots_.end()) {
            policy_ = it->second.policy;
        }
    }
}

void ScenaClient::PreparePendingChannel(ChannelPolicy policy, bool make_active) {
    std::lock_guard<std::mutex> lock(mu_);
    std::string ch_id = policy.channel_id;
    if (ch_id.empty()) {
        ch_id = "__default__";
        policy.channel_id = ch_id;
    }
    policy_ = policy;
    if (make_active) {
        desired_active_channel_id_ = ch_id;
    }
    CancelPendingChannelLocked(ch_id);
    PendingCreate pending;
    pending.channel_id = ch_id;
    pending.policy = std::move(policy);
    pending.make_active = make_active;
    pending_creates_.push_back(std::move(pending));
}

void ScenaClient::CancelPendingChannelLocked(const std::string& channel_id) {
    for (auto& p : pending_creates_) {
        if (p.channel_id == channel_id) {
            p.cancelled = true;
        }
    }
}

CefRefPtr<CefBrowser> ScenaClient::GetChannelBrowser(const std::string& channel_id) {
    std::lock_guard<std::mutex> lock(mu_);
    if (channel_id.empty()) {
        return browser_;
    }
    return pool_.find(channel_id);
}

std::string ScenaClient::ActiveChannelID() {
    std::lock_guard<std::mutex> lock(mu_);
    return pool_.active_channel_id();
}

size_t ScenaClient::PoolSize() {
    std::lock_guard<std::mutex> lock(mu_);
    return pool_.size();
}

void ScenaClient::HideInactiveBrowsersExcept(const std::string& active_channel_id) {
    std::vector<CefRefPtr<CefBrowser>> to_hide;
    {
        std::lock_guard<std::mutex> lock(mu_);
        for (const auto& entry : pool_.entries()) {
            if (entry.channel_id != active_channel_id && entry.browser) {
                to_hide.push_back(entry.browser);
            }
        }
    }
    for (auto& b : to_hide) {
        if (b && b->GetHost()) {
            b->GetHost()->WasHidden(true);
        }
    }
}

CefRefPtr<CefBrowser> ScenaClient::SwitchToPooledChannel(const std::string& channel_id,
                                                         const ChannelPolicy* updated_policy,
                                                         bool dark_mode,
                                                         int width,
                                                         int height,
                                                         float scale_factor,
                                                         std::string* out_url) {
    CefRefPtr<CefBrowser> prev;
    CefRefPtr<CefBrowser> next;
    bool scale_changed = false;
    {
        std::lock_guard<std::mutex> lock(mu_);
        prev = browser_;
        next = pool_.activate(channel_id);
        if (!next) {
            return nullptr;
        }
        desired_active_channel_id_ = channel_id;
        dark_mode_ = dark_mode;
        if (updated_policy) {
            auto& slot = slots_[channel_id];
            slot.policy = *updated_policy;
            if (slot.policy.channel_id.empty()) {
                slot.policy.channel_id = channel_id;
            }
        }
        if (width >= 128 && height >= 128) {
            width_ = width;
            height_ = height;
        }
        if (scale_factor > 0.0f) {
            float clamped = scena::policy::clamp_scale_factor(scale_factor);
            if (clamped != scale_factor_) {
                scale_factor_ = clamped;
                scale_changed = true;
            }
        }
        SyncActiveSlotLocked();
        if (out_url && next->GetMainFrame()) {
            *out_url = next->GetMainFrame()->GetURL().ToString();
        }
    }
    if (prev && !prev->IsSame(next) && prev->GetHost()) {
        prev->GetHost()->WasHidden(true);
    }
    if (next->GetHost()) {
        next->GetHost()->WasHidden(false);
        if (scale_changed) {
            next->GetHost()->NotifyScreenInfoChanged();
        }
        next->GetHost()->WasResized();
        next->GetHost()->Invalidate(PET_VIEW);
    }
    ApplyColorScheme(next, dark_mode);
    EmitNavState(next);
    return next;
}

bool ScenaClient::CloseChannel(const std::string& channel_id) {
    if (channel_id.empty()) return false;
    CefRefPtr<CefBrowser> victim;
    bool cancelled_pending = false;
    {
        std::lock_guard<std::mutex> lock(mu_);
        for (auto& p : pending_creates_) {
            if (p.channel_id == channel_id && !p.cancelled) {
                p.cancelled = true;
                cancelled_pending = true;
            }
        }
        victim = pool_.remove_channel(channel_id);
        slots_.erase(channel_id);
        if (desired_active_channel_id_ == channel_id) {
            desired_active_channel_id_.clear();
        }
        SyncActiveSlotLocked();
        if (victim) {
            closing_browsers_.push_back(victim);
        }
    }
    if (victim && victim->GetHost()) {
        victim->GetHost()->CloseBrowser(true);
    }
    if (emit_ && (victim || cancelled_pending)) {
        emit_("{\"type\":\"channel_closed\",\"channelID\":\"" +
              scena::ipc::json_escape(channel_id) + "\"}");
    }
    return victim != nullptr || cancelled_pending;
}

void ScenaClient::ApplyColorSchemeAll(bool dark_mode) {
    std::vector<CefRefPtr<CefBrowser>> all;
    {
        std::lock_guard<std::mutex> lock(mu_);
        dark_mode_ = dark_mode;
        for (const auto& entry : pool_.entries()) {
            if (entry.browser) {
                all.push_back(entry.browser);
            }
        }
    }
    for (auto& b : all) {
        ApplyColorScheme(b, dark_mode);
    }
}

void ScenaClient::OnPooledBrowserCreated(CefRefPtr<CefBrowser> browser) {
    bool is_popup = browser && browser->IsPopup();
    bool closing = false;
    bool dark = true;
    bool make_active = true;
    std::string ch_id;
    std::string active_ch_id;
    CefRefPtr<CefBrowser> prev_active;
    CefRefPtr<CefBrowser> displaced;
    std::vector<scena::pool::PooledBrowserEntry<CefRefPtr<CefBrowser>>> evicted;
    {
        std::lock_guard<std::mutex> lock(mu_);
        if (shutting_down_) {
            closing = true;
            if (browser) {
                closing_browsers_.push_back(browser);
            }
        } else if (is_popup) {
            popup_stack_.push(browser);
            active_ch_id = pool_.active_channel_id();
        } else if (browser) {
            PendingCreate pending;
            bool has_pending = false;
            if (!pending_creates_.empty()) {
                pending = std::move(pending_creates_.front());
                pending_creates_.pop_front();
                has_pending = true;
            }
            if (has_pending && pending.cancelled) {
                closing = true;
                closing_browsers_.push_back(browser);
            } else {
                prev_active = browser_;
                ChannelPolicy slot_policy = has_pending ? std::move(pending.policy) : policy_;
                ch_id = slot_policy.channel_id.empty() ? std::string("__default__") : slot_policy.channel_id;
                slot_policy.channel_id = ch_id;
                make_active = desired_active_channel_id_.empty() || desired_active_channel_id_ == ch_id;

                auto& slot = slots_[ch_id];
                slot.policy = std::move(slot_policy);
                slot.devtools_reg = nullptr;
                slot.docstart_tracker.reset();

                evicted = pool_.insert_or_activate(ch_id, browser, make_active, &displaced);
                if (displaced && !CefBrowserEq{}(displaced, browser)) {
                    closing_browsers_.push_back(displaced);
                }
                for (auto& ev : evicted) {
                    slots_.erase(ev.channel_id);
                    if (ev.browser) {
                        closing_browsers_.push_back(ev.browser);
                    }
                }
                SyncActiveSlotLocked();
                dark = dark_mode_;
            }
        }
    }
    if (closing && browser && browser->GetHost()) {
        browser->GetHost()->CloseBrowser(true);
        return;
    }
    if (is_popup) {
        if (emit_) {
            std::string url = browser->GetMainFrame() ? browser->GetMainFrame()->GetURL().ToString() : "";
            std::ostringstream oss;
            oss << "{\"type\":\"popup_open\",\"channelID\":\"" << scena::ipc::json_escape(active_ch_id)
                << "\",\"url\":\"" << scena::ipc::json_escape(url) << "\"}";
            emit_(oss.str());
        }
        return;
    }
    if (!browser) return;

    CefRefPtr<CefRegistration> reg;
    if (browser->GetHost()) {
        CefRefPtr<CefDevToolsMessageObserver> obs = new ScenaPoolDevToolsObserver(this);
        reg = browser->GetHost()->AddDevToolsMessageObserver(obs);
    }
    {
        std::lock_guard<std::mutex> lock(mu_);
        if (auto it = slots_.find(ch_id); it != slots_.end()) {
            it->second.devtools_reg = reg;
        }
    }
    if (make_active && prev_active && !prev_active->IsSame(browser) && prev_active->GetHost()) {
        prev_active->GetHost()->WasHidden(true);
    }
    if (!make_active && browser->GetHost()) {
        browser->GetHost()->WasHidden(true);
    }
    if (displaced && !CefBrowserEq{}(displaced, browser) && displaced->GetHost()) {
        displaced->GetHost()->CloseBrowser(true);
    }
    for (auto& ev : evicted) {
        if (emit_) {
            emit_("{\"type\":\"channel_evicted\",\"channelID\":\"" +
                  scena::ipc::json_escape(ev.channel_id) + "\"}");
        }
        if (ev.browser && ev.browser->GetHost()) {
            ev.browser->GetHost()->CloseBrowser(true);
        }
    }
    ApplyColorScheme(browser, dark);
}

void ScenaClient::OnPooledBrowserBeforeClose(CefRefPtr<CefBrowser> browser, bool* out_should_quit) {
    bool should_quit = false;
    bool was_popup = false;
    bool popups_empty = false;
    CefRefPtr<CefBrowser> next_active;
    CefRefPtr<CefBrowser> main_ref;
    std::string closed_channel_id;
    {
        std::lock_guard<std::mutex> lock(mu_);
        bool removed_closing = false;
        for (auto it = closing_browsers_.begin(); it != closing_browsers_.end(); ++it) {
            if (*it && browser && (*it)->IsSame(browser)) {
                closing_browsers_.erase(it);
                removed_closing = true;
                break;
            }
        }
        if (removed_closing) {
            should_quit = shutting_down_ && pool_.empty() && popup_stack_.empty() && closing_browsers_.empty();
        } else if (popup_stack_.remove_matching(browser, CefBrowserEq{})) {
            was_popup = true;
            popups_empty = popup_stack_.empty();
            next_active = popup_stack_.top(browser_);
            main_ref = browser_;
            should_quit = shutting_down_ && pool_.empty() && popup_stack_.empty() && closing_browsers_.empty();
        } else {
            auto [removed_pool, ch_id] = pool_.remove_browser(browser, CefBrowserEq{});
            if (removed_pool) {
                closed_channel_id = ch_id;
                slots_.erase(ch_id);
                SyncActiveSlotLocked();
            }
            should_quit = shutting_down_ && pool_.empty() && popup_stack_.empty() && closing_browsers_.empty();
        }
    }
    if (out_should_quit) {
        *out_should_quit = should_quit;
    }
    if (was_popup && !should_quit) {
        if (popups_empty) {
            if (emit_) emit_("{\"type\":\"popup_closed\"}");
            if (main_ref) EmitNavState(main_ref);
        }
        if (next_active && next_active->GetHost()) {
            next_active->GetHost()->Invalidate(PET_VIEW);
        }
    }
}

void ScenaClient::DrainPoolForShutdown() {
    std::vector<CefRefPtr<CefBrowser>> to_close;
    {
        std::lock_guard<std::mutex> lock(mu_);
        shutting_down_ = true;
        for (auto& p : pending_creates_) {
            p.cancelled = true;
        }
        auto popups = popup_stack_.drain();
        for (auto& p : popups) {
            if (p) {
                closing_browsers_.push_back(p);
                to_close.push_back(std::move(p));
            }
        }
        auto pooled = pool_.drain();
        slots_.clear();
        browser_ = nullptr;
        for (auto& entry : pooled) {
            if (entry.browser) {
                closing_browsers_.push_back(entry.browser);
                to_close.push_back(std::move(entry.browser));
            }
        }
    }
    for (auto& b : to_close) {
        if (b && b->GetHost()) {
            b->GetHost()->CloseBrowser(true);
        }
    }
}

}  // namespace scena::cef
