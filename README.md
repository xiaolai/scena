# Scena

Native multi-platform modular media player and streaming stage with a typed Plugin System and unified Web Channels (`scenaplayer.com`, macOS bundle ID `com.scenaplayer.app`, version `0.1.2 (3)`).

- **macOS (`apps/apple/`):** Pure SwiftUI macOS 26/27 Liquid Glass shell (`AVFoundation` + optional `libmpv`, isolated `WKWebView` web channels). Signed with Developer ID (`XIAOLAI LI`).
- **Windows (`apps/windows/`):** Native Fluent 2 WinUI 3 (Windows App SDK 1.8) + `libmpv` + isolated per-channel **WebView2**. Distributed as self-signed `arm64` and `x64` packages.
- **Linux (`apps/linux/`):** Native GNOME GTK 4 / Libadwaita (`PureGoTK`, `CGO_ENABLED=0` Go) + `libmpv` + isolated **CEF helper** (zero bundled Widevine/CDM binaries). Distributed as a self-signed `x86_64` tarball.

Shared contracts live in `contracts/` and generate Swift/XCStrings, WinUI XAML/C#/RESW, GTK CSS/PO, and Rust defaults via Spina (`core/` holds the shared Rust kernel).

## Install

### macOS (Homebrew)

```sh
brew install --cask xiaolai/tap/scena
```

Requires macOS 26 (Tahoe) on Apple Silicon (`arm64`). Installs `Scena.app` and links the `scena` CLI.

### Linux (`x86_64`, self-signed)

Download `scena-0.1.2-linux-x86_64.tar.gz`, `scena-0.1.2-linux-x86_64.tar.gz.sig`, and `scena-0.1.2-linux-selfsigned.pub` from [GitHub Releases](https://github.com/xiaolai/scena/releases):

```sh
openssl dgst -sha256 -verify scena-0.1.2-linux-selfsigned.pub \
  -signature scena-0.1.2-linux-x86_64.tar.gz.sig \
  scena-0.1.2-linux-x86_64.tar.gz
tar -xzf scena-0.1.2-linux-x86_64.tar.gz
```

### Windows (`arm64` / `x64`, self-signed)

Download `Scena-0.1.2-windows-arm64.zip` (or `Scena-0.1.2-windows-x64.zip`) and `Scena-Windows-SelfSigned.cer` from [GitHub Releases](https://github.com/xiaolai/scena/releases). Verify the archive against `SHA256SUMS.txt` and optionally inspect the Authenticode signature against `Scena-Windows-SelfSigned.cer` before extracting and launching `Scena.Windows.exe`.

## Netflix bilingual subtitles on macOS

1. Enable **Settings → Channels → Netflix → Configure → Netflix Bilingual Subtitles**.
2. Open a title in Scena’s Netflix channel and select **Chinese** in Netflix’s **Audio & Subtitles** menu.
3. Scena places Netflix’s selected subtitles above the English track in two fixed rows. If you switched on the feature mid-episode and English is still missing, use **Reload** beside the status in Netflix’s configuration panel or reopen the episode.

The feature starts off on new installations. It uses the English captions available to the current Netflix session and does no machine translation. Both languages must be available for the title. If Scena cannot read the English track, Netflix’s own subtitles remain visible. Turning the option off restores Netflix’s normal display immediately. Scena keeps caption text in memory and does not save it to watch history.

## Architecture & Modules

- **`core/`** — shared Rust microkernel (`libscena_core`) for cross-platform navigation policy, history parsing, ratings, and defaults.
- **`apps/apple/`** —
  - **`ScenaDesignSystem`** — Spina-generated DTCG tokens, `en` / `zh-Hans` localization, and native macOS 26/27 Liquid Glass components.
  - **`ScenaEngine`** — playback microkernel (`AVFoundationBackend`, dynamic `LibMPVBackend`, audio DSP, output device routing, sleep timer, `.srt` / `.vtt` / `.ass` / `.ssa` subtitles, `WatchHistoryStore`).
  - **`ScenaPluginSDK`** — capability plugin host (`LibraryPlugin`, `PodcastsPlugin`, `TubeWallPlugin`, `WebChannelsPlugin`, `ExternalStdioPlugin` JSON-RPC 2.0 host).
  - **`WebChannelCore` / `StreamingChannelsPlugin`** — single canonical `WebChannelsPlugin` owning `WebChannelCatalogStore` (`channels-state.json`), `WebChannelSessionPool`, and `WebChannelPreferencesStore`, with one-time non-destructive migration from legacy `plugins-state.json`.
  - **`RatingsCore`** — local IMDb SQLite ratings index, cache store, opt-in Douban lookup, TMDb client, and streaming availability lookup.
  - **`ScenaApp`** — SwiftUI shell with split **Channels** and **Plugins** Settings tabs, AirPlay routing, `scena://route/<id>` deep links, and full CLI parity (`scena plugin`, `scena channel`, `--doctor --json`).
- **`apps/windows/`** — WinUI 3 client + `Scena.Windows.Tests`.
- **`apps/linux/`** — GTK 4 / Libadwaita Go client + `cef-helper`.
- **`plugins/`** — 29 public streaming/listening/reading channel manifests (`Watching`, `Listening`, `Reading`) plus the `yt-dlp` JSON-RPC stdio plugin.

## Common Commands

```sh
# Rust core & Swift tests
./scripts/test.sh
cargo test --manifest-path core/Cargo.toml

# Plugin manifest & helper tests
python3 -m unittest discover -s plugins/streaming/tests -v
python3 -m unittest discover -s plugins/yt-dlp/tests -v

# Build macOS app bundle (Developer ID + Hardened Runtime)
./scripts/build-app.sh

# Build Linux package & run headless smoke check
./scripts/build-linux.sh

# Verify Spina generated outputs
spina gen --check --dir .
```

## CLI Quick Reference

```sh
scena --version
scena --doctor --json
scena plugin list --json
scena channel list --json
scena channel enable <channel-id>
scena channel disable <channel-id>
```

## License

Licensed under the [MIT License](LICENSE).
