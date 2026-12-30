#!/usr/bin/env bash
set -euo pipefail

# Build, sign (Developer ID + Hardened Runtime), and install Scena side-by-side.
SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
MAIN_DIR="$(dirname "$SCRIPT_DIR")"
APPLE_DIR="$MAIN_DIR/apps/apple"
ICON_BUNDLE="$APPLE_DIR/Resources/Scena.icon"
ENTITLEMENTS="$APPLE_DIR/Resources/Scena.entitlements"
SIGN_IDENTITY="${SCENA_SIGN_IDENTITY:-Developer ID Application: XIAOLAI LI (G5AR6VCNMA)}"
NO_SIGN="${SCENA_NO_SIGN:-0}"
for arg in "$@"; do
    case "$arg" in
        --no-sign) NO_SIGN="1" ;;
        *)
            echo "ERROR: Unknown argument: $arg (supported: --no-sign)" >&2
            exit 2
            ;;
    esac
done
OUT_APP="${SCENA_INSTALL_APP:-/Applications/Scena.app}"
OUT_BIN="${SCENA_INSTALL_BIN:-$HOME/.local/bin/scena}"
STAGE_DIR="$MAIN_DIR/build"
STAGE_APP="$STAGE_DIR/Scena.app"

echo "Building scena_core (release)..."
cargo build --release --manifest-path "$MAIN_DIR/core/Cargo.toml"
CORE_DYLIB="$MAIN_DIR/core/target/release/libscena_core.dylib"
if [[ ! -f "$CORE_DYLIB" ]]; then
    echo "ERROR: Missing built Rust core dylib: $CORE_DYLIB" >&2
    exit 1
fi

echo "Building scena (release)..."
swift build -c release --package-path "$APPLE_DIR"
BIN_PATH="$(swift build -c release --package-path "$APPLE_DIR" --show-bin-path)/scena"

rm -rf "$STAGE_APP"
mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Resources" "$STAGE_APP/Contents/Frameworks"
cp "$BIN_PATH" "$STAGE_APP/Contents/MacOS/scena"
chmod +x "$STAGE_APP/Contents/MacOS/scena"
cp "$CORE_DYLIB" "$STAGE_APP/Contents/Frameworks/libscena_core.dylib"
chmod 755 "$STAGE_APP/Contents/Frameworks/libscena_core.dylib"
install_name_tool -id @rpath/libscena_core.dylib "$STAGE_APP/Contents/Frameworks/libscena_core.dylib"

echo "Verifying Sparkle linkage and rpath..."
if ! otool -L "$STAGE_APP/Contents/MacOS/scena" | grep -q "@rpath/Sparkle.framework/Versions/B/Sparkle"; then
    echo "ERROR: scena binary does not link @rpath/Sparkle.framework/Versions/B/Sparkle" >&2
    exit 1
fi
if ! otool -l "$STAGE_APP/Contents/MacOS/scena" | grep -q "@executable_path/../Frameworks"; then
    echo "ERROR: scena binary is missing LC_RPATH @executable_path/../Frameworks" >&2
    exit 1
fi

SPARKLE_DIST="$("$SCRIPT_DIR/sparkle-tools.sh")"
echo "Embedding Sparkle.framework from $SPARKLE_DIST..."
ditto "$SPARKLE_DIST/Sparkle.framework" "$STAGE_APP/Contents/Frameworks/Sparkle.framework"
mkdir -p "$STAGE_APP/Contents/Resources/ThirdPartyNotices"
cp "$SPARKLE_DIST/LICENSE" "$STAGE_APP/Contents/Resources/ThirdPartyNotices/Sparkle-LICENSE.txt"

# Hard post-build assertion: verify macOS 26+ SDK linkage (LC_BUILD_VERSION sdk >= 26.0)
echo "Checking LC_BUILD_VERSION SDK linkage..."
python3 - "$STAGE_APP/Contents/MacOS/scena" <<'PY'
import re, subprocess, sys
bin_path = sys.argv[1]
out = subprocess.check_output(["otool", "-l", bin_path], text=True)
blocks = re.findall(r"cmd LC_BUILD_VERSION(.*?)(?=Load command |\Z)", out, re.S)
if not blocks:
    print(f"ERROR: Missing LC_BUILD_VERSION in {bin_path}", file=sys.stderr)
    sys.exit(1)
block = blocks[0]
minos_m = re.search(r"\bminos\s+([0-9.]+)", block)
sdk_m = re.search(r"\bsdk\s+([0-9.]+)", block)
if not minos_m or not sdk_m:
    print(f"ERROR: Could not parse minos/sdk from LC_BUILD_VERSION in {bin_path}", file=sys.stderr)
    sys.exit(1)
minos_str, sdk_str = minos_m.group(1), sdk_m.group(1)
def parse_ver(v):
    parts = [int(p) for p in v.split(".")]
    while len(parts) < 2:
        parts.append(0)
    return tuple(parts[:2])
minos = parse_ver(minos_str)
sdk = parse_ver(sdk_str)
print(f"Verified LC_BUILD_VERSION: minos {minos_str}, sdk {sdk_str}")
if sdk < (26, 0):
    print(f"ERROR: SDK {sdk_str} < 26.0; macOS 26/27 Liquid Glass chrome would be disabled.", file=sys.stderr)
    sys.exit(1)
if minos < (26, 0):
    print(f"ERROR: minos {minos_str} < 26.0; expected macOS 26.0+ deployment target.", file=sys.stderr)
    sys.exit(1)
PY

if [[ -f "$APPLE_DIR/Generated/Localizable.xcstrings" ]]; then
    cp "$APPLE_DIR/Generated/Localizable.xcstrings" "$STAGE_APP/Contents/Resources/"
    echo "Compiling Localizable.xcstrings into .lproj/Localizable.strings..."
    python3 - "$APPLE_DIR/Generated/Localizable.xcstrings" "$STAGE_APP/Contents/Resources" <<'PY'
import json, os, sys
xcstrings_path, res_dir = sys.argv[1], sys.argv[2]
doc = json.load(open(xcstrings_path, encoding="utf-8"))
by_locale = {}
for key, entry in sorted(doc.get("strings", {}).items()):
    for loc, payload in entry.get("localizations", {}).items():
        val = (payload.get("stringUnit") or {}).get("value")
        if val is None:
            continue
        by_locale.setdefault(loc, []).append((key, val))
def esc(s):
    return s.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\r", "\\r")
for loc, pairs in sorted(by_locale.items()):
    lproj = os.path.join(res_dir, f"{loc}.lproj")
    os.makedirs(lproj, exist_ok=True)
    out_path = os.path.join(lproj, "Localizable.strings")
    with open(out_path, "w", encoding="utf-8") as fh:
        for k, v in pairs:
            fh.write(f'"{esc(k)}" = "{esc(v)}";\n')
    print(f"  wrote {loc}.lproj/Localizable.strings ({len(pairs)} strings)")
PY
fi

DESIGN_BUNDLE="$(dirname "$BIN_PATH")/Scena_ScenaDesignSystem.bundle"
if [[ -d "$DESIGN_BUNDLE" ]]; then
    rm -rf "$STAGE_APP/Contents/Resources/Scena_ScenaDesignSystem.bundle"
    cp -R "$DESIGN_BUNDLE" "$STAGE_APP/Contents/Resources/Scena_ScenaDesignSystem.bundle"
else
    echo "ERROR: Missing required SwiftPM resource bundle: $DESIGN_BUNDLE" >&2
    exit 1
fi

STREAMING_BUNDLE="$(dirname "$BIN_PATH")/Scena_StreamingChannelsPlugin.bundle"
if [[ ! -s "$STREAMING_BUNDLE/Contents/Resources/NetflixPosterRatings.js" ]]; then
    echo "ERROR: Missing Netflix poster script in $STREAMING_BUNDLE" >&2
    exit 1
fi
cp -R "$STREAMING_BUNDLE" "$STAGE_APP/Contents/Resources/"

if [[ -f "$APPLE_DIR/Resources/ScenaReelFrames.png" ]]; then
    cp "$APPLE_DIR/Resources/ScenaReelFrames.png" "$STAGE_APP/Contents/Resources/ScenaReelFrames.png"
else
    echo "ERROR: Missing required rolling icon sprite strip: $APPLE_DIR/Resources/ScenaReelFrames.png" >&2
    exit 1
fi

if [[ -d "$ICON_BUNDLE" ]]; then
    if ! command -v xcrun >/dev/null 2>&1 || ! xcrun --find actool >/dev/null 2>&1; then
        echo "ERROR: $ICON_BUNDLE exists but xcrun actool is unavailable; refusing to ship an iconless app." >&2
        exit 1
    fi
    echo "Compiling Scena.icon with actool..."
    ACTOOL_PLIST="$STAGE_DIR/actool-partial.plist"
    xcrun actool "$ICON_BUNDLE" \
        --compile "$STAGE_APP/Contents/Resources" \
        --output-format human-readable-text \
        --app-icon Scena \
        --enable-on-demand-resources NO \
        --development-region en \
        --target-device mac \
        --minimum-deployment-target 26.0 \
        --platform macosx \
        --output-partial-info-plist "$ACTOOL_PLIST"
    if [[ ! -f "$STAGE_APP/Contents/Resources/Assets.car" || ! -f "$STAGE_APP/Contents/Resources/Scena.icns" ]]; then
        echo "ERROR: actool did not emit both Assets.car and Scena.icns" >&2
        exit 1
    fi
    cp -R "$ICON_BUNDLE" "$STAGE_APP/Contents/Resources/Scena.icon"
fi

APP_VERSION="$(python3 -c 'import re, sys; s=open(sys.argv[1]).read(); m=re.search(r"enum ScenaVersion\s*\{[^}]*number\s*=\s*\"([^\"]+)\"", s, re.S); print(m.group(1) if m else "0.1.3")' "$APPLE_DIR/Sources/ScenaApp/CLIRunner.swift")"
APP_BUILD="$(python3 -c 'import re, sys; s=open(sys.argv[1]).read(); m=re.search(r"enum ScenaVersion\s*\{[^}]*build\s*=\s*\"([^\"]+)\"", s, re.S); print(m.group(1) if m else "4")' "$APPLE_DIR/Sources/ScenaApp/CLIRunner.swift")"

cat > "$STAGE_APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>zh-Hans</string>
    </array>
    <key>CFBundleDisplayName</key>
    <string>Scena</string>
    <key>CFBundleExecutable</key>
    <string>scena</string>
    <key>CFBundleIconFile</key>
    <string>Scena</string>
    <key>CFBundleIconName</key>
    <string>Scena</string>
    <key>CFBundleIdentifier</key>
    <string>com.scenaplayer.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Scena</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_BUILD}</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>SUFeedURL</key>
    <string>https://github.com/xiaolai/scena/releases/latest/download/appcast.xml</string>
    <key>SUPublicEDKey</key>
    <string>vY8CN1wHqhQWc3B16IUr/5DTXJjU4+GY4Moaw6aHN3M=</string>
    <key>SUEnableAutomaticChecks</key>
    <true/>
    <key>SUAllowsAutomaticUpdates</key>
    <true/>
    <key>SUScheduledCheckInterval</key>
    <integer>86400</integer>
    <key>SUEnableSystemProfiling</key>
    <false/>
    <key>SURequireSignedFeed</key>
    <true/>
    <key>SUVerifyUpdateBeforeExtraction</key>
    <true/>
    <key>SUAllowsPackageUpdates</key>
    <false/>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Video</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.movie</string>
                <string>public.mpeg-4</string>
                <string>com.apple.quicktime-movie</string>
            </array>
        </dict>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Audio</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.audio</string>
                <string>public.mp3</string>
                <string>public.mpeg-4-audio</string>
                <string>org.xiph.flac</string>
                <string>com.apple.m4a-audio</string>
                <string>com.microsoft.waveform-audio</string>
                <string>public.aiff-audio</string>
            </array>
        </dict>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Subtitle</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>com.scenaplayer.subtitle.srt</string>
                <string>com.scenaplayer.subtitle.vtt</string>
                <string>com.scenaplayer.subtitle.ass</string>
                <string>com.scenaplayer.subtitle.ssa</string>
            </array>
        </dict>
    </array>
    <key>UTImportedTypeDeclarations</key>
    <array>
        <dict>
            <key>UTTypeIdentifier</key>
            <string>com.scenaplayer.subtitle.srt</string>
            <key>UTTypeDescription</key>
            <string>SubRip Subtitle</string>
            <key>UTTypeConformsTo</key>
            <array><string>public.plain-text</string></array>
            <key>UTTypeTagSpecification</key>
            <dict>
                <key>public.filename-extension</key>
                <array><string>srt</string></array>
            </dict>
        </dict>
        <dict>
            <key>UTTypeIdentifier</key>
            <string>com.scenaplayer.subtitle.vtt</string>
            <key>UTTypeDescription</key>
            <string>WebVTT Subtitle</string>
            <key>UTTypeConformsTo</key>
            <array><string>public.plain-text</string></array>
            <key>UTTypeTagSpecification</key>
            <dict>
                <key>public.filename-extension</key>
                <array><string>vtt</string></array>
            </dict>
        </dict>
        <dict>
            <key>UTTypeIdentifier</key>
            <string>com.scenaplayer.subtitle.ass</string>
            <key>UTTypeDescription</key>
            <string>Advanced SubStation Alpha Subtitle</string>
            <key>UTTypeConformsTo</key>
            <array><string>public.plain-text</string></array>
            <key>UTTypeTagSpecification</key>
            <dict>
                <key>public.filename-extension</key>
                <array><string>ass</string></array>
            </dict>
        </dict>
        <dict>
            <key>UTTypeIdentifier</key>
            <string>com.scenaplayer.subtitle.ssa</string>
            <key>UTTypeDescription</key>
            <string>SubStation Alpha Subtitle</string>
            <key>UTTypeConformsTo</key>
            <array><string>public.plain-text</string></array>
            <key>UTTypeTagSpecification</key>
            <dict>
                <key>public.filename-extension</key>
                <array><string>ssa</string></array>
            </dict>
        </dict>
    </array>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>CFBundleURLName</key>
            <string>com.scenaplayer.app</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>scena</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST

if [[ "$NO_SIGN" == "1" ]]; then
    echo "Skipping code signing (--no-sign); applying ad-hoc signature to edited dylib..."
    codesign --force --sign - "$STAGE_APP/Contents/Frameworks/libscena_core.dylib"
else
    if [[ "$(basename "$STAGE_APP")" != "Scena.app" ]]; then
        echo "ERROR: Refusing to sign unexpected bundle name: $STAGE_APP (expected Scena.app)" >&2
        exit 1
    fi
    if [[ ! -f "$ENTITLEMENTS" ]]; then
        echo "ERROR: Missing entitlements plist: $ENTITLEMENTS" >&2
        exit 1
    fi
    echo "Signing $STAGE_APP/Contents/Frameworks/libscena_core.dylib with $SIGN_IDENTITY (Hardened Runtime)..."
    codesign --force --options runtime --timestamp \
        --sign "$SIGN_IDENTITY" \
        "$STAGE_APP/Contents/Frameworks/libscena_core.dylib"
    SPARKLE_FW="$STAGE_APP/Contents/Frameworks/Sparkle.framework"
    echo "Signing Sparkle.framework inside-out with $SIGN_IDENTITY (Hardened Runtime)..."
    codesign --force --options runtime --timestamp --preserve-metadata=entitlements \
        --sign "$SIGN_IDENTITY" \
        "$SPARKLE_FW/Versions/Current/XPCServices/Downloader.xpc"
    codesign --force --options runtime --timestamp \
        --sign "$SIGN_IDENTITY" \
        "$SPARKLE_FW/Versions/Current/XPCServices/Installer.xpc"
    codesign --force --options runtime --timestamp \
        --sign "$SIGN_IDENTITY" \
        "$SPARKLE_FW/Versions/Current/Autoupdate"
    codesign --force --options runtime --timestamp \
        --sign "$SIGN_IDENTITY" \
        "$SPARKLE_FW/Versions/Current/Updater.app"
    codesign --force --options runtime --timestamp \
        --sign "$SIGN_IDENTITY" \
        "$SPARKLE_FW"
    codesign --verify --deep --strict --verbose=2 "$SPARKLE_FW"
    echo "Signing $STAGE_APP with $SIGN_IDENTITY (Hardened Runtime)..."
    codesign --force --options runtime --timestamp \
        --entitlements "$ENTITLEMENTS" \
        --sign "$SIGN_IDENTITY" \
        "$STAGE_APP"
    codesign --verify --deep --strict --verbose=2 "$STAGE_APP"
    codesign -dv --verbose=4 "$STAGE_APP"
fi

if [[ "${SCENA_SKIP_INSTALL:-0}" == "1" ]]; then
    echo "Staged app at $STAGE_APP (install skipped)."
    exit 0
fi

# Safety: only allow installing to a Scena.app bundle so legacy apps are never overwritten.
if [[ "$(basename "$OUT_APP")" != "Scena.app" ]]; then
    echo "ERROR: Refusing to install to unexpected bundle name: $OUT_APP (expected Scena.app)" >&2
    exit 1
fi

mkdir -p "$(dirname "$OUT_APP")" "$(dirname "$OUT_BIN")"
INSTALL_STAGE="${OUT_APP}.staging.$$"
INSTALL_OLD="${OUT_APP}.old.$$"
SWAP_ACTIVE=0
rm -rf "$INSTALL_STAGE" "$INSTALL_OLD"
cleanup_install() {
    local rc=$?
    if [[ "$SWAP_ACTIVE" == "1" && ! -e "$OUT_APP" && -e "$INSTALL_OLD" ]]; then
        mv "$INSTALL_OLD" "$OUT_APP" || true
    fi
    rm -rf "$INSTALL_STAGE"
    return "$rc"
}
trap cleanup_install EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
ditto "$STAGE_APP" "$INSTALL_STAGE"
if [[ "$NO_SIGN" != "1" ]]; then
    codesign --verify --deep --strict --verbose=2 "$INSTALL_STAGE"
fi
if [[ -e "$OUT_APP" ]]; then
    SWAP_ACTIVE=1
    mv "$OUT_APP" "$INSTALL_OLD"
fi
if ! mv "$INSTALL_STAGE" "$OUT_APP"; then
    if [[ "$SWAP_ACTIVE" == "1" && -e "$INSTALL_OLD" && ! -e "$OUT_APP" ]]; then
        mv "$INSTALL_OLD" "$OUT_APP" || true
    fi
    echo "ERROR: Atomic install swap failed for $OUT_APP" >&2
    exit 1
fi
SWAP_ACTIVE=0
rm -rf "$INSTALL_OLD"
trap - EXIT INT TERM
ln -sf "$OUT_APP/Contents/MacOS/scena" "$OUT_BIN"
touch "$OUT_APP" "$OUT_APP/Contents/Info.plist"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "$LSREGISTER" ]]; then
    "$LSREGISTER" -f "$OUT_APP" >/dev/null 2>&1 || true
fi

echo "Installed app: $OUT_APP"
echo "Installed CLI: $OUT_BIN -> $OUT_APP/Contents/MacOS/scena"
