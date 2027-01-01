# Scena Packaging Recipes

Distribution manifests for Linux and Windows releases of Scena (`v0.2.1`).
macOS is distributed via Developer ID `.dmg` and Homebrew (`brew install --cask xiaolai/tap/scena`).

All Linux checksums and Windows checksums in these manifests match the published
`SHA256SUMS.txt` from [GitHub Releases](https://github.com/xiaolai/scena/releases/tag/v0.2.1).
No proprietary CEF or Widevine CDM binaries are bundled in any Linux package;
users run `scena-install-cef` (supports `--arch x86_64|arm64`) to fetch and
SHA-256-verify the official CEF runtime locally.

## Linux

Shared desktop integration assets live in-tree and are referenced directly:

- `apps/linux/packaging/com.scenaplayer.app.desktop`
- `apps/linux/packaging/com.scenaplayer.app.metainfo.xml`
- `apps/linux/assets/icons/hicolor/`

### `.deb` and `.rpm` (`packaging/linux/nfpm.yaml`)

Build Linux binaries into `apps/linux/build/` first via `./scripts/build-linux.sh`,
then package from the repository root:

```sh
mkdir -p dist
nfpm package -f packaging/linux/nfpm.yaml -p deb -t dist/
nfpm package -f packaging/linux/nfpm.yaml -p rpm -t dist/
```

Note: `scena-cef-helper` is optional in `apps/linux/build/`; when built with
`CEF_ROOT`, include it via an nFPM drop-in or package the release tarball.
For future `arm64` releases, override `arch: arm64` once `linux-arm64` binaries
are built and published.

### Flatpak (`packaging/linux/com.scenaplayer.app.yml`)

Targets `x86_64` using the verified `v0.2.1` release tarball and repo desktop
assets. Run from `packaging/linux/`:

```sh
flatpak-builder --user --install --force-clean build-dir com.scenaplayer.app.yml
```

Align `runtime-version` with the current Flathub GNOME runtime before submission.

### AppImage (`packaging/linux/AppImageBuilder.yml`)

Stage the extracted `scena-0.2.1-linux-x86_64.tar.gz` bundle into
`packaging/linux/AppDir/usr/lib/scena/`, symlink
`AppDir/usr/bin/scena-linux` and `AppDir/usr/bin/scena-install-cef`, copy the
`.desktop` file, `.metainfo.xml`, and `apps/linux/assets/icons/hicolor/`, then
run from `packaging/linux/`:

```sh
appimage-builder --recipe AppImageBuilder.yml --skip-tests
```

### Arch Linux AUR (`packaging/linux/PKGBUILD`)

Template for the `scena-bin` AUR package (`x86_64`). Before publishing a release:

1. Verify the tarball signature offline with `openssl dgst -sha256 -verify scena-<ver>-linux-selfsigned.pub -signature scena-<ver>-linux-x86_64.tar.gz.sig scena-<ver>-linux-x86_64.tar.gz`.
2. Update `pkgver`, `sha256sums_x86_64`, and asset checksums in `sha256sums`.
3. Add `source_aarch64` / `sha256sums_aarch64` only after an official `scena-<ver>-linux-aarch64.tar.gz` asset is published.
4. Regenerate `.SRCINFO` with `makepkg --printsrcinfo > .SRCINFO`.

## Windows

Current Windows releases (`Scena-0.2.1-windows-x64.zip` and
`Scena-0.2.1-windows-arm64.zip`) are self-contained, self-signed archives whose
root contains `Scena.Windows.exe`. See `README.md` for Authenticode inspection
against `Scena-Windows-SelfSigned.cer`.

### WinGet (`packaging/windows/winget/`)

Validate with `winget validate --manifest packaging/windows/winget/` on Windows.
When cutting a new release:

1. Update `PackageVersion` in all three YAML files.
2. Update `InstallerUrl`, uppercase `InstallerSha256`, and `ReleaseDate` in `xiaolai.Scena.installer.yaml`.
3. Update `ReleaseNotesUrl` in `xiaolai.Scena.locale.en-US.yaml`.

Note: WinGet community repository submissions typically require a publicly
trusted Authenticode certificate or explicit exception review; self-signed
releases should be noted in any submission PR.

### Scoop (`packaging/windows/scoop/scena.json`)

Install locally from a checkout with:

```powershell
scoop install .\packaging\windows\scoop\scena.json
```

`checkver` tracks GitHub Releases and `autoupdate` resolves `SHA256SUMS.txt`
automatically on future releases.

## Release Update Checklist

When bumping past `v0.2.1`, update version strings and SHA-256 digests strictly
from the published `SHA256SUMS.txt` (never fabricate placeholder hashes). Run
`python3 -m unittest discover -s scripts -p 'test_*.py' -v` to validate YAML,
JSON, and shell syntax across all manifests.
