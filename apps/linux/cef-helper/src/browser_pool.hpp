#pragma once

#include "ipc_protocol.hpp"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <string>
#include <utility>
#include <vector>

namespace scena::pool {

constexpr size_t kDefaultMaxLiveBrowsers = 4;

template <typename Handle>
struct PooledBrowserEntry {
    std::string channel_id;
    Handle browser{};
    uint64_t last_used_seq = 0;
};

// Bounded LRU pool of live CEF channel browsers keyed by channelID.
// Active channel is strictly protected from eviction.
// Pure C++20 header with zero CEF dependency so it can be unit-tested directly.
template <typename Handle, typename Equals>
class BrowserPool {
public:
    explicit BrowserPool(size_t max_cap = kDefaultMaxLiveBrowsers)
        : max_cap_(max_cap < 1 ? 1 : max_cap) {}

    size_t max_capacity() const { return max_cap_; }
    size_t size() const { return entries_.size(); }
    bool empty() const { return entries_.empty(); }
    const std::string& active_channel_id() const { return active_channel_id_; }
    const std::vector<PooledBrowserEntry<Handle>>& entries() const { return entries_; }

    Handle active_handle() const {
        if (active_channel_id_.empty()) {
            return Handle{};
        }
        return find(active_channel_id_);
    }

    Handle find(const std::string& channel_id) const {
        for (const auto& entry : entries_) {
            if (entry.channel_id == channel_id) {
                return entry.browser;
            }
        }
        return Handle{};
    }

    std::string find_channel_by_browser(const Handle& h, Equals eq) const {
        for (const auto& entry : entries_) {
            if (eq(entry.browser, h)) {
                return entry.channel_id;
            }
        }
        return {};
    }

    bool contains_browser(const Handle& h, Equals eq) const {
        return !find_channel_by_browser(h, eq).empty();
    }

    // Inserts or updates channel_id's handle and optionally makes it active.
    // If replacing an existing handle for channel_id, stores the old handle in *displaced
    // (without adding it to evicted, since the slot remains alive for channel_id).
    // Returns any LRU non-active entries evicted to keep size() <= max_capacity().
    std::vector<PooledBrowserEntry<Handle>> insert_or_activate(const std::string& channel_id,
                                                               Handle h,
                                                               bool make_active = true,
                                                               Handle* displaced = nullptr) {
        if (channel_id.empty()) {
            return {};
        }
        uint64_t next_seq = ++seq_;
        bool updated = false;
        for (auto& entry : entries_) {
            if (entry.channel_id == channel_id) {
                if (displaced) {
                    *displaced = std::move(entry.browser);
                }
                entry.browser = std::move(h);
                entry.last_used_seq = next_seq;
                updated = true;
                break;
            }
        }
        if (!updated) {
            entries_.push_back(PooledBrowserEntry<Handle>{channel_id, std::move(h), next_seq});
        }
        if (make_active || active_channel_id_.empty()) {
            active_channel_id_ = channel_id;
        }
        return evict_lru_non_active(max_cap_);
    }

    // Activates an existing pooled channel and refreshes its LRU recency.
    // Returns the handle if found, or Handle{} if absent.
    Handle activate(const std::string& channel_id) {
        for (auto& entry : entries_) {
            if (entry.channel_id == channel_id) {
                entry.last_used_seq = ++seq_;
                active_channel_id_ = channel_id;
                return entry.browser;
            }
        }
        return Handle{};
    }

    // Evicts least-recently-used entries whose channel_id != active_channel_id_
    // until size() <= target_size (or only the active entry remains).
    std::vector<PooledBrowserEntry<Handle>> evict_lru_non_active(size_t target_size) {
        std::vector<PooledBrowserEntry<Handle>> evicted;
        while (entries_.size() > target_size) {
            auto victim = entries_.end();
            for (auto it = entries_.begin(); it != entries_.end(); ++it) {
                if (it->channel_id == active_channel_id_) {
                    continue;
                }
                if (victim == entries_.end() || it->last_used_seq < victim->last_used_seq) {
                    victim = it;
                }
            }
            if (victim == entries_.end()) {
                break;
            }
            evicted.push_back(std::move(*victim));
            entries_.erase(victim);
        }
        return evicted;
    }

    // Removes channel_id from the pool. Clears active_channel_id_ if it matched.
    Handle remove_channel(const std::string& channel_id) {
        for (auto it = entries_.begin(); it != entries_.end(); ++it) {
            if (it->channel_id == channel_id) {
                Handle removed = std::move(it->browser);
                entries_.erase(it);
                if (active_channel_id_ == channel_id) {
                    active_channel_id_.clear();
                }
                return removed;
            }
        }
        return Handle{};
    }

    // Removes the entry matching browser handle h. Returns {removed, channel_id}.
    std::pair<bool, std::string> remove_browser(const Handle& h, Equals eq) {
        for (auto it = entries_.begin(); it != entries_.end(); ++it) {
            if (eq(it->browser, h)) {
                std::string ch = it->channel_id;
                entries_.erase(it);
                if (active_channel_id_ == ch) {
                    active_channel_id_.clear();
                }
                return {true, std::move(ch)};
            }
        }
        return {false, {}};
    }

    std::vector<PooledBrowserEntry<Handle>> drain() {
        std::vector<PooledBrowserEntry<Handle>> out;
        out.swap(entries_);
        active_channel_id_.clear();
        return out;
    }

private:
    size_t max_cap_ = kDefaultMaxLiveBrowsers;
    uint64_t seq_ = 0;
    std::string active_channel_id_;
    std::vector<PooledBrowserEntry<Handle>> entries_;
};

// Reads top-level command verb from "type", falling back to "cmd" for compatibility.
inline std::string extract_command_type(const std::string& cmd_json) {
    std::string type = scena::ipc::extract_json_string(cmd_json, "type");
    if (type.empty()) {
        type = scena::ipc::extract_json_string(cmd_json, "cmd");
    }
    return type;
}

// Reused pooled browsers preserve live DOM & audio unless navigate/reload is explicitly requested.
inline bool should_navigate_on_switch(const std::string& cmd_json, bool reused) {
    if (!reused) {
        return true;
    }
    return scena::ipc::extract_json_bool(cmd_json, "navigate", false) ||
           scena::ipc::extract_json_bool(cmd_json, "reload", false);
}

}  // namespace scena::pool
