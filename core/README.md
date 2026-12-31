# `scena_core` — Shared Rust Core

`scena_core` is Scena's shared cross-platform domain engine linked into the native macOS (SwiftUI/AppKit), Windows 11 (WinUI 3), and Linux (GTK 4 / Go) shells over a stable 7-symbol C-ABI.

## Rust-First Thin-Shell Contract

- Domain logic, parsing, state persistence, validation, policy evaluation, CLI argument parsing, and HTTP request/response transformation live in `core/src/*.rs`.
- Native shells (`apps/apple/`, `apps/windows/`, `apps/linux/`) stay thin: UI rendering, platform audio/video engines (`AVFoundation`/`libmpv`), WebView hosting (`WKWebView`/WebView2/CEF), Keychain/Credential storage, and executing outbound HTTP requests prepared by Rust.
- `#![deny(unsafe_code)]` is enforced crate-wide; `unsafe` is confined strictly to `src/ffi.rs` with `unsafe_op_in_unsafe_fn = "deny"`.
- Target-scoped static MSVC CRT (`+crt-static`) is configured in `core/.cargo/config.toml` for Windows targets.
- Keep modules cohesive and under 800 LOC.

## Sans-I/O Boundary

Pure domain modules perform zero network I/O and zero UI calls:

- `ratings_http`: builds canonical TMDb / Douban / IMDb suggestion HTTPS URLs + header specs and parses JSON / JSON-LD responses (including Douban CAPTCHA detection). Shells execute the HTTP transfer and feed raw response bodies back into `ratings_http.parse_response`.
- `ratings_match`, `ratings_cache*`, `ratings_db*`: matching, SQLite cache/index persistence, and IMDb TSV import.
- `webchannel*`, `webchannel_pool`, `channels_state`: manifest validation, navigation policy, watch URL parsing, cover resolution, LRU session pool state machine, and channel state persistence.
- `plugins`: external stdio/web-channel manifest discovery, atomic registry persistence, and JSON-RPC 2.0 framing/parsing.
- `wall`, `wall_stores`, `wall_feeds`: frame layout presets (`stageRail`, `spotlight`, `1x2`, `2x2`, `2x3`, `grid`), pagination, deterministic shuffling, Director pacing/heatmaps, crossfade/trim math, folder scanning, `yt-dlp` argv building, keep-days pruning, and multi-dialect store persistence.
- `library`, `media*`, `watch_history*`: local folder scanning, filename/NFO parsing, TV/Movie/Audio grouping, sidecar artwork lookup (`poster`/`fanart`/`thumb`), and canonical watch history.
- `podcast*`, `podcast_store`: RSS/Atom/OPML/Xiaoyuzhou parsing, atomic subscription persistence, episode delta merge, and playback progress/played transitions.
- `cli`: unified headless CLI parser and canonical `--doctor` JSON envelope builder.
- `preferences`, `deeplink`, `playback_policy`, `audio_dsp`, `subtitle*`: validation + atomic persistence, URI routing, EOF/sleep-fade policy, lavfi EQ filters, and subtitle decoding/parsing.

## C-ABI JSON Dispatch Envelope

The 7 exported C-ABI symbols (`spina_kernel_abi_version`, `spina_kernel_open`, `spina_kernel_dispatch`, `spina_kernel_snapshot`, `spina_kernel_poll_effects`, `spina_kernel_close`, `spina_buf_free`) exchange UTF-8 JSON envelopes:

Request:

```json
{
  "op": "namespace.action",
  "payload": {}
}
```

Success response (status `0`):

```json
{
  "ok": true,
  "data": {}
}
```

Error response (status `2` bad envelope, `3` domain error):

```json
{
  "ok": false,
  "code": "invalidPayload",
  "message": "..."
}
```

Canonical op registration lives in `contracts/dispatch_ops.json` and routes through `core/src/dispatch.rs`.

## Developer Commands

Run via `just` (preferred) or `scripts/core-dev.sh`:

```bash
just core-fmt       # cargo fmt
just core-clippy    # cargo clippy --all-targets -- -D warnings
just core-test      # cargo nextest run (falls back to cargo test)
just core-deny      # cargo-deny advisories, licenses, bans, sources
just core-audit     # cargo-audit vulnerability scan
just core-check     # fmt-check + clippy + test
just core-abi       # build release cdylib/staticlib + print SHA-256
just spina-gen      # regenerate Spina artifacts from contracts/
just spina-check    # gen --check + abi verify + spina check
just gate           # core-check + spina-check
```

Direct script invocation:

```bash
./scripts/core-dev.sh check
./scripts/core-dev.sh all
```
