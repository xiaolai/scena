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
NOTARIZE_PROFILE="${SCENA_NOTARY_PROFILE:-${SCENA_NOTARIZE_PROFILE:-}}"
NOTARIZE_KEY_FILE="${SCENA_NOTARY_KEY_FILE:-}"
NOTARIZE_KEY_ID="${SCENA_NOTARY_KEY_ID:-}"
NOTARIZE_ISSUER="${SCENA_NOTARY_ISSUER:-}"
WANT_NOTARIZE=0
NO_NOTARIZE=0
RELEASE_MODE=0
BUNDLE_LIBMPV="${SCENA_BUNDLE_LIBMPV:-auto}"
LIBMPV_SOURCE="${SCENA_LIBMPV_SOURCE:-/opt/homebrew/lib/libmpv.2.dylib}"

if [[ -n "$NOTARIZE_PROFILE" || -n "$NOTARIZE_KEY_FILE" ]]; then
    WANT_NOTARIZE=1
fi

while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-sign)
            NO_SIGN="1"
            shift
            ;;
        --no-notarize)
            NO_NOTARIZE=1
            WANT_NOTARIZE=0
            NOTARIZE_PROFILE=""
            NOTARIZE_KEY_FILE=""
            NOTARIZE_KEY_ID=""
            NOTARIZE_ISSUER=""
            shift
            ;;
        --notarize)
            NO_NOTARIZE=0
            WANT_NOTARIZE=1
            if [[ $# -ge 2 && -n "$2" && "$2" != -* ]]; then
                NOTARIZE_PROFILE="$2"
                NOTARIZE_KEY_FILE=""
                NOTARIZE_KEY_ID=""
                NOTARIZE_ISSUER=""
                shift 2
            else
                shift
            fi
            ;;
        --notarize-key)
            if [[ $# -lt 2 || -z "$2" ]]; then
                echo "ERROR: --notarize-key requires a path to an App Store Connect .p8 key file." >&2
                exit 2
            fi
            NO_NOTARIZE=0
            WANT_NOTARIZE=1
            NOTARIZE_PROFILE=""
            NOTARIZE_KEY_FILE="$2"
            shift 2
            ;;
        --notarize-key-id)
            if [[ $# -lt 2 || -z "$2" ]]; then
                echo "ERROR: --notarize-key-id requires an App Store Connect Key ID." >&2
                exit 2
            fi
            NO_NOTARIZE=0
            WANT_NOTARIZE=1
            NOTARIZE_PROFILE=""
            NOTARIZE_KEY_ID="$2"
            shift 2
            ;;
        --notarize-issuer)
            if [[ $# -lt 2 || -z "$2" ]]; then
                echo "ERROR: --notarize-issuer requires an App Store Connect Issuer UUID." >&2
                exit 2
            fi
            NO_NOTARIZE=0
            WANT_NOTARIZE=1
            NOTARIZE_PROFILE=""
            NOTARIZE_ISSUER="$2"
            shift 2
            ;;
        --bundle-libmpv)
            BUNDLE_LIBMPV="1"
            shift
            ;;
        --no-bundle-libmpv)
            BUNDLE_LIBMPV="0"
            shift
            ;;
        --release)
            RELEASE_MODE=1
            shift
            ;;
        *)
            echo "ERROR: Unknown argument: $1 (supported: --release, --no-sign, --notarize [profile], --no-notarize, --notarize-key <path>, --notarize-key-id <id>, --notarize-issuer <uuid>, --bundle-libmpv, --no-bundle-libmpv)" >&2
            exit 2
            ;;
    esac
done

detect_notary_profile() {
    local prof
    while IFS= read -r prof; do
        [[ -n "$prof" ]] || continue
        if xcrun notarytool history --keychain-profile "$prof" >/dev/null 2>&1; then
            printf '%s\n' "$prof"
            return 0
        fi
    done < <(
        security dump-keychain 2>/dev/null \
            | sed -n 's/.*com\.apple\.gke\.notary\.tool\.saved-creds\.\([A-Za-z0-9._-]*\).*/\1/p' \
            | sort -u
    )
    return 1
}

NOTARY_ARGS=()
NOTARY_DESC=""
if [[ "$RELEASE_MODE" -eq 1 ]]; then
    if [[ "$NO_SIGN" == "1" ]]; then
        echo "ERROR: --release cannot be combined with --no-sign; Developer ID signing is required." >&2
        exit 2
    fi
    if [[ "$NO_NOTARIZE" -eq 1 ]]; then
        echo "ERROR: --release cannot be combined with --no-notarize; notarization, stapler validation, and Gatekeeper checks are required." >&2
        exit 2
    fi
    WANT_NOTARIZE=1
fi
if [[ "$NO_SIGN" == "1" && "$WANT_NOTARIZE" -eq 1 && "$NO_NOTARIZE" -eq 0 ]]; then
    echo "ERROR: --notarize cannot be combined with --no-sign (pass --no-notarize to skip notarization)." >&2
    exit 2
fi
if [[ "$NO_SIGN" != "1" && "$WANT_NOTARIZE" -eq 1 && "$NO_NOTARIZE" -eq 0 ]]; then
    if [[ -n "$NOTARIZE_PROFILE" ]]; then
        NOTARY_ARGS=(--keychain-profile "$NOTARIZE_PROFILE")
        NOTARY_DESC="profile: $NOTARIZE_PROFILE"
    elif [[ -n "$NOTARIZE_KEY_FILE" ]]; then
        if [[ ! -f "$NOTARIZE_KEY_FILE" ]]; then
            echo "ERROR: Notarization API key file not found: $NOTARIZE_KEY_FILE" >&2
            exit 2
        fi
        if [[ -z "$NOTARIZE_KEY_ID" || -z "$NOTARIZE_ISSUER" ]]; then
            echo "ERROR: API key notarization requires --notarize-key, --notarize-key-id, and --notarize-issuer (or SCENA_NOTARY_KEY_FILE/SCENA_NOTARY_KEY_ID/SCENA_NOTARY_ISSUER)." >&2
            exit 2
        fi
        NOTARY_ARGS=(
            --key "$NOTARIZE_KEY_FILE"
            --key-id "$NOTARIZE_KEY_ID"
            --issuer "$NOTARIZE_ISSUER"
        )
        NOTARY_DESC="API key id: $NOTARIZE_KEY_ID"
    elif [[ -n "$NOTARIZE_KEY_ID" || -n "$NOTARIZE_ISSUER" ]]; then
        echo "ERROR: Incomplete API key notarization flags; supply --notarize-key, --notarize-key-id, and --notarize-issuer." >&2
        exit 2
    else
        DETECTED_PROFILE="$(detect_notary_profile || true)"
        if [[ -n "$DETECTED_PROFILE" ]]; then
            NOTARY_ARGS=(--keychain-profile "$DETECTED_PROFILE")
            NOTARY_DESC="auto-detected profile: $DETECTED_PROFILE"
        else
            echo "ERROR: --notarize was requested, but no valid notarytool Keychain profile (com.apple.gke.notary.tool.saved-creds.*) or API key was found." >&2
            echo "Set SCENA_NOTARY_PROFILE or SCENA_NOTARY_KEY_FILE/SCENA_NOTARY_KEY_ID/SCENA_NOTARY_ISSUER, or pass --no-notarize." >&2
            exit 2
        fi
    fi
fi

SHOULD_BUNDLE_LIBMPV=0
case "$BUNDLE_LIBMPV" in
    1|true|yes)
        if [[ ! -e "$LIBMPV_SOURCE" ]]; then
            echo "ERROR: --bundle-libmpv requested, but source dylib not found: $LIBMPV_SOURCE" >&2
            exit 1
        fi
        SHOULD_BUNDLE_LIBMPV=1
        ;;
    0|false|no)
        SHOULD_BUNDLE_LIBMPV=0
        ;;
    auto)
        if [[ -e "$LIBMPV_SOURCE" ]]; then
            SHOULD_BUNDLE_LIBMPV=1
        fi
        ;;
    *)
        echo "ERROR: Invalid SCENA_BUNDLE_LIBMPV='$BUNDLE_LIBMPV' (expected auto, 1, or 0)." >&2
        exit 2
        ;;
esac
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

if [[ "$SHOULD_BUNDLE_LIBMPV" -eq 1 ]]; then
    echo "Bundling libmpv and transitive Homebrew dylibs from $LIBMPV_SOURCE..."
    python3 "$SCRIPT_DIR/bundle-libmpv.py" \
        --source "$LIBMPV_SOURCE" \
        --frameworks-dir "$STAGE_APP/Contents/Frameworks"
else
    echo "Skipping libmpv bundling (pass --bundle-libmpv when $LIBMPV_SOURCE is available)."
fi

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

if [[ -f "$APPLE_DIR/Resources/ScenaReelFrames.png" ]]; then
    cp "$APPLE_DIR/Resources/ScenaReelFrames.png" "$STAGE_APP/Contents/Resources/ScenaReelFrames.png"
else
    echo "ERROR: Missing required rolling icon sprite strip: $APPLE_DIR/Resources/ScenaReelFrames.png" >&2
    exit 1
fi
if [[ -f "$APPLE_DIR/Resources/ScenaTrayShimmerFrames.png" ]]; then
    cp "$APPLE_DIR/Resources/ScenaTrayShimmerFrames.png" "$STAGE_APP/Contents/Resources/ScenaTrayShimmerFrames.png"
else
    echo "ERROR: Missing required tray shimmer sprite strip: $APPLE_DIR/Resources/ScenaTrayShimmerFrames.png" >&2
    exit 1
fi

STREAMING_CHANNELS_SRC="$MAIN_DIR/plugins/streaming/channels"
YTDLP_SRC="$MAIN_DIR/plugins/yt-dlp"
if [[ ! -d "$STREAMING_CHANNELS_SRC" ]]; then
    echo "ERROR: Missing streaming channels directory: $STREAMING_CHANNELS_SRC" >&2
    exit 1
fi
if [[ ! -d "$YTDLP_SRC" ]]; then
    echo "ERROR: Missing yt-dlp plugin directory: $YTDLP_SRC" >&2
    exit 1
fi
echo "Bundling plugins into $STAGE_APP/Contents/Resources/Plugins/..."
mkdir -p "$STAGE_APP/Contents/Resources/Plugins/streaming/channels" "$STAGE_APP/Contents/Resources/Plugins/yt-dlp"
rsync -a --exclude='__pycache__' --exclude='*.pyc' \
    "$STREAMING_CHANNELS_SRC/" "$STAGE_APP/Contents/Resources/Plugins/streaming/channels/"
rsync -a --exclude='__pycache__' --exclude='*.pyc' --exclude='/tests' --exclude='/tests/' --exclude='.gitignore' \
    "$YTDLP_SRC/" "$STAGE_APP/Contents/Resources/Plugins/yt-dlp/"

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

APP_VERSION="$(python3 - "$APPLE_DIR/Sources/ScenaApp/CLIRunner.swift" <<'PY'
import re, sys
s = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r"enum ScenaVersion\s*\{[^}]*\bnumber\s*=\s*\"([^\"]+)\"", s, re.S)
if not m or not m.group(1).strip():
    print(f"ERROR: Failed to parse ScenaVersion.number from {sys.argv[1]}", file=sys.stderr)
    sys.exit(1)
print(m.group(1).strip())
PY
)"
APP_BUILD="$(python3 - "$APPLE_DIR/Sources/ScenaApp/CLIRunner.swift" <<'PY'
import re, sys
s = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r"enum ScenaVersion\s*\{[^}]*\bbuild\s*=\s*\"([^\"]+)\"", s, re.S)
if not m or not m.group(1).strip():
    print(f"ERROR: Failed to parse ScenaVersion.build from {sys.argv[1]}", file=sys.stderr)
    sys.exit(1)
print(m.group(1).strip())
PY
)"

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
                <string>com.apple.m4v-video</string>
                <string>org.matroska.mkv</string>
                <string>org.webmproject.webm</string>
                <string>public.avi</string>
                <string>public.mpeg-2-transport-stream</string>
                <string>com.adobe.flash.video</string>
                <string>com.microsoft.windows-media-wmv</string>
                <string>public.avchd-mpeg-2-transport-stream</string>
                <string>org.xiph.ogg-video</string>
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
plutil -lint "$STAGE_APP/Contents/Info.plist"

if [[ "$NO_SIGN" == "1" ]]; then
    echo "Skipping code signing (--no-sign); applying ad-hoc signature to edited dylibs..."
    codesign --force --sign - "$STAGE_APP/Contents/Frameworks/libscena_core.dylib"
    if [[ "$SHOULD_BUNDLE_LIBMPV" -eq 1 && -f "$STAGE_APP/Contents/Frameworks/libmpv.2.dylib" ]]; then
        shopt -s nullglob
        for dep in "$STAGE_APP/Contents/Frameworks/libmpv"/*.dylib; do
            codesign --force --sign - "$dep"
        done
        shopt -u nullglob
        codesign --force --sign - "$STAGE_APP/Contents/Frameworks/libmpv.2.dylib"
    fi
    echo "NOTE: Notarization skipped (--no-sign)."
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
    if [[ "$SHOULD_BUNDLE_LIBMPV" -eq 1 && -f "$STAGE_APP/Contents/Frameworks/libmpv.2.dylib" ]]; then
        echo "Signing bundled libmpv dylibs inside-out with $SIGN_IDENTITY (Hardened Runtime)..."
        shopt -s nullglob
        for dep in "$STAGE_APP/Contents/Frameworks/libmpv"/*.dylib; do
            codesign --force --options runtime --timestamp \
                --sign "$SIGN_IDENTITY" \
                "$dep"
            codesign --verify --strict "$dep"
        done
        shopt -u nullglob
        codesign --force --options runtime --timestamp \
            --sign "$SIGN_IDENTITY" \
            "$STAGE_APP/Contents/Frameworks/libmpv.2.dylib"
        codesign --verify --strict "$STAGE_APP/Contents/Frameworks/libmpv.2.dylib"
    fi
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
    if [[ ${#NOTARY_ARGS[@]} -gt 0 ]]; then
        NOTARY_ZIP="$STAGE_DIR/Scena-notarize.zip"
        rm -f "$NOTARY_ZIP"
        trap 'rm -f "$NOTARY_ZIP"' EXIT
        echo "Zipping and submitting $STAGE_APP for notarization (${NOTARY_DESC})..."
        ditto -c -k --keepParent "$STAGE_APP" "$NOTARY_ZIP"
        xcrun notarytool submit "$NOTARY_ZIP" "${NOTARY_ARGS[@]}" --no-s3-acceleration --wait
        rm -f "$NOTARY_ZIP"
        trap - EXIT
        xcrun stapler staple "$STAGE_APP"
        xcrun stapler validate "$STAGE_APP"
        codesign --verify --deep --strict --verbose=2 "$STAGE_APP"
        spctl -a -vv --type execute "$STAGE_APP"
    elif [[ "$RELEASE_MODE" -eq 1 ]]; then
        echo "ERROR: --release requires notarization, xcrun stapler validate, and spctl verification." >&2
        exit 1
    else
        echo "NOTE: Notarization skipped (pass --release, --notarize [profile], --notarize-key/--notarize-key-id/--notarize-issuer, or set SCENA_NOTARY_* for release builds)."
    fi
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
RUNNING_PIDS="$(ps -axo pid=,comm= | python3 -c 'import sys; exe=sys.argv[1]; print(" ".join(line.strip().split(None, 1)[0] for line in sys.stdin if len(line.strip().split(None, 1))==2 and line.strip().split(None, 1)[1]==exe))' "$OUT_APP/Contents/MacOS/scena")"
if [[ -n "$RUNNING_PIDS" ]]; then
    echo "WARNING: Running Scena.app detected (PID(s): $RUNNING_PIDS); relaunch Scena to use the updated bundle." >&2
fi

if [[ -e "$OUT_APP" ]]; then
    SWAP_MODE="$(python3 - "$INSTALL_STAGE" "$OUT_APP" <<'PY'
import ctypes, errno, os, sys
src, dst = os.fsencode(sys.argv[1]), os.fsencode(sys.argv[2])
try:
    libc = ctypes.CDLL("/usr/lib/libc.dylib", use_errno=True)
    renamex_np = libc.renamex_np
except (OSError, AttributeError):
    print("fallback")
    sys.exit(0)
renamex_np.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
renamex_np.restype = ctypes.c_int
RENAME_SWAP = 0x00000002
rc = renamex_np(src, dst, RENAME_SWAP)
if rc == 0:
    print("swapped")
    sys.exit(0)
err = ctypes.get_errno()
if err in (errno.EXDEV, errno.ENOTSUP, errno.EOPNOTSUPP):
    print("fallback")
    sys.exit(0)
print(f"ERROR: renamex_np RENAME_SWAP failed ({os.strerror(err)})", file=sys.stderr)
sys.exit(1)
PY
)"
    if [[ "$SWAP_MODE" == "swapped" ]]; then
        rm -rf "$INSTALL_STAGE"
    else
        SWAP_ACTIVE=1
        mv "$OUT_APP" "$INSTALL_OLD"
        if ! mv "$INSTALL_STAGE" "$OUT_APP"; then
            if [[ -e "$INSTALL_OLD" && ! -e "$OUT_APP" ]]; then
                mv "$INSTALL_OLD" "$OUT_APP" || true
            fi
            echo "ERROR: Atomic install swap failed for $OUT_APP" >&2
            exit 1
        fi
        SWAP_ACTIVE=0
        rm -rf "$INSTALL_OLD"
    fi
else
    if ! mv "$INSTALL_STAGE" "$OUT_APP"; then
        echo "ERROR: Install move failed for $OUT_APP" >&2
        exit 1
    fi
fi
trap - EXIT INT TERM
ln -sf "$OUT_APP/Contents/MacOS/scena" "$OUT_BIN"
touch "$OUT_APP" "$OUT_APP/Contents/Info.plist"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "$LSREGISTER" ]]; then
    "$LSREGISTER" -f "$OUT_APP" >/dev/null 2>&1 || true
fi

echo "Installed app: $OUT_APP"
echo "Installed CLI: $OUT_BIN -> $OUT_APP/Contents/MacOS/scena"
