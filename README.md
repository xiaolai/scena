# Scena

Native multi-platform modular media player and streaming stage with a typed Plugin System and unified Web Channels (`scenaplayer.com`, macOS bundle ID `com.scenaplayer.app`, version `0.1.3 (4)`).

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

Download `scena-0.1.3-linux-x86_64.tar.gz`, `scena-0.1.3-linux-x86_64.tar.gz.sig`, and `scena-0.1.3-linux-selfsigned.pub` from [GitHub Releases](https://github.com/xiaolai/scena/releases):

```sh
openssl dgst -sha256 -verify scena-0.1.3-linux-selfsigned.pub \
  -signature scena-0.1.3-linux-x86_64.tar.gz.sig \
  scena-0.1.3-linux-x86_64.tar.gz
tar -xzf scena-0.1.3-linux-x86_64.tar.gz
```

### Windows (`arm64` / `x64`, self-signed)

Download `Scena-0.1.3-windows-arm64.zip` (or `Scena-0.1.3-windows-x64.zip`) and `Scena-Windows-SelfSigned.cer` from [GitHub Releases](https://github.com/xiaolai/scena/releases). Verify the archive against `SHA256SUMS.txt` and optionally inspect the Authenticode signature against `Scena-Windows-SelfSigned.cer` before extracting and launching `Scena.Windows.exe`.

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

## Netflix poster ratings on macOS

1. In **Settings → General → IMDb Ratings Index**, select **Download IMDb Ratings** if the index is missing.
2. Open **Settings → Channels → Netflix → Configure** and enable **Show IMDb Ratings on Posters**.

IMDb scores and vote counts stay visible on posters and featured banners without hovering. A red check marks a verified match. A dark question mark marks an unconfirmed match. Hover or focus a badge to see the matched title and year when available. Details and playback use Scena’s existing toolbar rating.

- Click a score to open IMDb. **No match** means Scena couldn’t identify the title reliably. **No score yet** means the local index has no rating for it. Click either to search IMDb.
- Use the pencil or right-click a badge to confirm or change the match. Paste an IMDb title URL or an ID such as `tt1375666`. Scena remembers the choice for that Netflix ID across launches. Choose **Use Automatic Match** to remove it. Editing requires a Netflix ID.
- Scena retries temporary errors and rate limits automatically. Already matched titles can use the local index while Scena refreshes their matches.

The option starts off and pauses in Secret mode. No API key is needed. Posters use Scena’s IMDb matcher, saved title matches and local ratings index. For titles near the screen, Scena can request IMDb suggestions and public Netflix title information without sharing signed-in cookies. Browsing does not request TMDb or Douban ratings. Netflix title aliases and your corrections stay on this Mac, separate from watch history.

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
