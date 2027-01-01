#!/usr/bin/env bash
set -euo pipefail

# Download, verify, and install a pinned official CEF Linux runtime (x86_64 or arm64) for Scena.
# Zero proprietary binaries are distributed by Scena; optional Widevine CDM linking
# only symlinks an existing browser installation on the user's own machine.

DEFAULT_CEF_VERSION="150.0.26+g3457369+chromium-150.0.7871.323"
DEFAULT_CHROMIUM_VERSION="150.0.7871.323"
DEFAULT_CEF_ARCHIVE_X64="cef_binary_${DEFAULT_CEF_VERSION}_linux64_minimal.tar.xz"
DEFAULT_CEF_SHA256_X64="dfe9a76588cbefa17a7d0fed37481eed933cb527a91cac844aa8995d6b055d86"
DEFAULT_CEF_SHA1_X64="8653327ec3e8addc6b8fbbf649001002c58046e2"
DEFAULT_CEF_SIZE_BYTES_X64=246128720
DEFAULT_CEF_ARCHIVE_ARM64="cef_binary_${DEFAULT_CEF_VERSION}_linuxarm64_minimal.tar.xz"
DEFAULT_CEF_SHA256_ARM64="20c23398b2c8b7c4cd2a0922ee1730ec63810037acb824c8959d1cb273e58450"
DEFAULT_CEF_SHA1_ARM64="eecd5c6c97a326c36b2d9664a8ab9381e424d807"
DEFAULT_CEF_SIZE_BYTES_ARM64=294465436
CDN_BASE="https://cef-builds.spotifycdn.com"

DEST_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/scena/cef"
WIDEVINE_LINK="${XDG_DATA_HOME:-$HOME/.local/share}/scena/widevine"
CEF_VERSION="$DEFAULT_CEF_VERSION"
REQUESTED_ARCH=""
EXPECTED_SHA256=""
LOCAL_ARCHIVE=""
DRY_RUN=0
VERIFY_ONLY=0
PRINT_MANIFEST=0
LINK_WIDEVINE=1

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Download, verify (SHA-256), and install the pinned official CEF Linux binary
runtime (linux64 / linuxarm64) from cef-builds.spotifycdn.com into a local
Scena directory.

Options:
  --dest <dir>       Install directory (default: \${XDG_DATA_HOME:-\$HOME/.local/share}/scena/cef)
  --arch <arch>      Target architecture: x86_64 (linux64) or arm64 (linuxarm64);
                     also accepts amd64 / aarch64. Defaults to auto-detected uname -m
                     on Linux, or x86_64 on non-Linux hosts.
  --version <ver>    CEF version string (default: ${DEFAULT_CEF_VERSION})
  --sha256 <hex>     Expected archive SHA-256 (required for custom offline archives;
                     overrides official .sha256 sidecar fetch for custom --version)
  --archive <path>   Use a local tarball instead of downloading
  --no-widevine      Skip optional symlinking of a locally installed Widevine CDM
  --dry-run          Print planned actions without downloading or modifying files
  --verify-only      Verify installed runtime in --dest (or --archive SHA-256) and exit
  --print-manifest   Print pinned CEF manifest metadata as JSON and exit
  --help, -h         Show this help text

Legal notice:
  Widevine CDM is proprietary software owned by Google LLC and is NOT included
  with Scena. When enabled, this script only creates a local symlink to a copy
  already installed by Chrome, Chromium, Brave, Vivaldi, or Firefox on this host.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dest)
            [[ $# -ge 2 && -n "$2" ]] || { echo "ERROR: --dest requires a directory path." >&2; exit 2; }
            DEST_DIR="$2"
            shift 2
            ;;
        --arch)
            [[ $# -ge 2 && -n "$2" ]] || { echo "ERROR: --arch requires x86_64 or arm64." >&2; exit 2; }
            REQUESTED_ARCH="$2"
            shift 2
            ;;
        --version)
            [[ $# -ge 2 && -n "$2" ]] || { echo "ERROR: --version requires a CEF version string." >&2; exit 2; }
            CEF_VERSION="$2"
            shift 2
            ;;
        --sha256)
            [[ $# -ge 2 && -n "$2" ]] || { echo "ERROR: --sha256 requires a 64-character hex digest." >&2; exit 2; }
            EXPECTED_SHA256="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"
            shift 2
            ;;
        --archive)
            [[ $# -ge 2 && -n "$2" ]] || { echo "ERROR: --archive requires a file path." >&2; exit 2; }
            LOCAL_ARCHIVE="$2"
            shift 2
            ;;
        --no-widevine)
            LINK_WIDEVINE=0
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --verify-only)
            VERIFY_ONLY=1
            shift
            ;;
        --print-manifest)
            PRINT_MANIFEST=1
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: Unknown option: $1 (try --help)" >&2
            exit 2
            ;;
    esac
done

normalize_arch() {
    local raw
    raw="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    case "$raw" in
        x86_64|amd64)
            printf 'x86_64\n'
            ;;
        arm64|aarch64)
            printf 'arm64\n'
            ;;
        *)
            return 1
            ;;
    esac
}

if [[ -n "$REQUESTED_ARCH" ]]; then
    if ! CEF_ARCH="$(normalize_arch "$REQUESTED_ARCH")"; then
        echo "ERROR: Unsupported --arch '$REQUESTED_ARCH' (supported: x86_64, arm64, aarch64)." >&2
        exit 2
    fi
elif [[ "$(uname -s)" == "Linux" ]]; then
    HOST_MACHINE="$(uname -m)"
    if ! CEF_ARCH="$(normalize_arch "$HOST_MACHINE")"; then
        echo "ERROR: Unsupported Linux architecture '$HOST_MACHINE' (supported: x86_64, aarch64, arm64; override with --arch)." >&2
        exit 2
    fi
else
    CEF_ARCH="x86_64"
fi

case "$CEF_ARCH" in
    x86_64)
        CEF_PLATFORM="linux64"
        CEF_DISPLAY_ARCH="x64"
        WIDEVINE_SUBDIR="linux_x64"
        ;;
    arm64)
        CEF_PLATFORM="linuxarm64"
        CEF_DISPLAY_ARCH="arm64"
        WIDEVINE_SUBDIR="linux_arm64"
        ;;
esac

if ! python3 - "$CEF_VERSION" <<'PY'
import sys

ver = sys.argv[1]
if (
    not ver
    or "/" in ver
    or "\\" in ver
    or ".." in ver
    or any(ch.isspace() or ord(ch) < 32 or 127 <= ord(ch) <= 159 for ch in ver)
):
    sys.exit(1)
PY
then
    echo "ERROR: Invalid --version '$CEF_VERSION' (must not contain '/', '\\', '..', whitespace, or control characters)." >&2
    exit 2
fi

if [[ "$CEF_VERSION" == "$DEFAULT_CEF_VERSION" ]]; then
    CHROMIUM_VERSION="$DEFAULT_CHROMIUM_VERSION"
    if [[ "$CEF_PLATFORM" == "linux64" ]]; then
        CEF_ARCHIVE="$DEFAULT_CEF_ARCHIVE_X64"
        DEFAULT_FOR_VERSION_SHA256="$DEFAULT_CEF_SHA256_X64"
        DEFAULT_FOR_VERSION_SHA1="$DEFAULT_CEF_SHA1_X64"
        SIZE_BYTES="$DEFAULT_CEF_SIZE_BYTES_X64"
    else
        CEF_ARCHIVE="$DEFAULT_CEF_ARCHIVE_ARM64"
        DEFAULT_FOR_VERSION_SHA256="$DEFAULT_CEF_SHA256_ARM64"
        DEFAULT_FOR_VERSION_SHA1="$DEFAULT_CEF_SHA1_ARM64"
        SIZE_BYTES="$DEFAULT_CEF_SIZE_BYTES_ARM64"
    fi
else
    CEF_ARCHIVE="cef_binary_${CEF_VERSION}_${CEF_PLATFORM}_minimal.tar.xz"
    CHROMIUM_VERSION=""
    if [[ "$CEF_VERSION" == *+chromium-* ]]; then
        CHROMIUM_VERSION="${CEF_VERSION##*+chromium-}"
    fi
    DEFAULT_FOR_VERSION_SHA256=""
    DEFAULT_FOR_VERSION_SHA1=""
    SIZE_BYTES=0
fi
CEF_URL="${CDN_BASE}/${CEF_ARCHIVE}"

if [[ -z "$EXPECTED_SHA256" ]]; then
    EXPECTED_SHA256="$DEFAULT_FOR_VERSION_SHA256"
fi

if [[ -n "$EXPECTED_SHA256" && ! "$EXPECTED_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
    echo "ERROR: Invalid SHA-256 digest '$EXPECTED_SHA256' (expected 64 lowercase hex characters)." >&2
    exit 2
fi

sha256_file() {
    local target="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$target" | awk '{print tolower($1)}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$target" | awk '{print tolower($1)}'
    else
        python3 -c 'import hashlib, sys; h=hashlib.sha256(); f=open(sys.argv[1],"rb"); [h.update(c) for c in iter(lambda: f.read(1048576), b"")]; print(h.hexdigest())' "$target"
    fi
}

detect_widevine_dir() {
    local candidates=(
        "/opt/google/chrome/WidevineCdm"
        "/opt/brave.com/brave/WidevineCdm"
        "/opt/vivaldi/WidevineCdm"
        "/usr/lib/chromium/WidevineCdm"
        "/usr/lib/chromium-browser/WidevineCdm"
    )
    local dir
    for dir in "${candidates[@]}"; do
        if [[ -s "$dir/libwidevinecdm.so" || -s "$dir/_platform_specific/${WIDEVINE_SUBDIR}/libwidevinecdm.so" ]]; then
            printf '%s\n' "$dir"
            return 0
        fi
    done

    local profile_bases=(
        "$HOME/.config/google-chrome/WidevineCdm"
        "$HOME/.config/chromium/WidevineCdm"
        "$HOME/.config/BraveSoftware/Brave-Browser/WidevineCdm"
        "$HOME/.config/vivaldi/WidevineCdm"
    )
    local base sub
    for base in "${profile_bases[@]}"; do
        if [[ -s "$base/libwidevinecdm.so" || -s "$base/_platform_specific/${WIDEVINE_SUBDIR}/libwidevinecdm.so" ]]; then
            printf '%s\n' "$base"
            return 0
        fi
        if [[ -d "$base" ]]; then
            for sub in "$base"/*; do
                [[ -d "$sub" ]] || continue
                if [[ -s "$sub/libwidevinecdm.so" || -s "$sub/_platform_specific/${WIDEVINE_SUBDIR}/libwidevinecdm.so" ]]; then
                    printf '%s\n' "$sub"
                    return 0
                fi
            done
        fi
    done

    if [[ -d "$HOME/.mozilla/firefox" ]]; then
        local prof ver
        for prof in "$HOME/.mozilla/firefox"/*; do
            [[ -d "$prof/gmp-widevinecdm" ]] || continue
            for ver in "$prof/gmp-widevinecdm"/*; do
                [[ -d "$ver" ]] || continue
                if [[ -s "$ver/libwidevinecdm.so" ]]; then
                    printf '%s\n' "$ver"
                    return 0
                fi
            done
        done
    fi
    return 1
}

verify_installed_dir() {
    local dir="$1"
    local missing=()
    local required=(
        "libcef.so"
        "icudtl.dat"
        "v8_context_snapshot.bin"
    )
    local item
    for item in "${required[@]}"; do
        [[ -s "$dir/$item" ]] || missing+=("$item")
    done
    [[ -d "$dir/locales" ]] || missing+=("locales/")
    local pak_count=0
    local p
    shopt -s nullglob
    for p in "$dir"/*.pak; do
        pak_count=$((pak_count + 1))
    done
    shopt -u nullglob
    if [[ "$pak_count" -eq 0 ]]; then
        missing+=("*.pak")
    fi
    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "ERROR: CEF runtime in '$dir' is incomplete; missing: ${missing[*]}" >&2
        return 1
    fi
    echo "OK: Verified CEF runtime in '$dir' (${pak_count} .pak file(s), locales/, libcef.so, icudtl.dat, v8_context_snapshot.bin)."
    return 0
}

if [[ "$PRINT_MANIFEST" -eq 1 ]]; then
    python3 - "$CEF_PLATFORM" "$CEF_ARCH" "$CEF_VERSION" "$CHROMIUM_VERSION" "$CEF_ARCHIVE" "$CEF_URL" "$EXPECTED_SHA256" "$DEFAULT_FOR_VERSION_SHA1" "$SIZE_BYTES" "$DEST_DIR" "$WIDEVINE_LINK" <<'PY'
import json, sys
platform, arch, ver, chromium, archive, url, sha256, sha1, size_bytes, dest, wv = sys.argv[1:12]
manifest = {
    "schema_version": 1,
    "platform": platform,
    "arch": arch,
    "distribution": "minimal",
    "cef_version": ver,
    "chromium_version": chromium or None,
    "archive": archive,
    "url": url,
    "sha256": sha256 or None,
    "sha1": sha1 or None,
    "size_bytes": int(size_bytes) if int(size_bytes) > 0 else None,
    "default_dest": dest,
    "runtime_files": [
        "libcef.so",
        "*.pak",
        "icudtl.dat",
        "locales/",
        "v8_context_snapshot.bin",
        "libvk_swiftshader.so",
        "libvulkan.so.1",
        "vk_swiftshader_icd.json",
    ],
    "widevine_link": wv,
    "widevine_policy": "optional-local-symlink-only-never-bundled",
    "license_notice": (
        "CEF is distributed by the Chromium Embedded Framework project under the BSD license. "
        "Widevine CDM is proprietary software owned by Google LLC and is never bundled by Scena."
    ),
}
print(json.dumps(manifest, indent=2))
PY
    exit 0
fi

if [[ "$VERIFY_ONLY" -eq 1 ]]; then
    if [[ -n "$LOCAL_ARCHIVE" ]]; then
        if [[ ! -f "$LOCAL_ARCHIVE" ]]; then
            echo "ERROR: Local archive not found: $LOCAL_ARCHIVE" >&2
            exit 1
        fi
        if [[ -z "$EXPECTED_SHA256" ]]; then
            echo "ERROR: --verify-only with --archive requires --sha256 when using a custom --version." >&2
            exit 2
        fi
        ACTUAL_SHA256="$(sha256_file "$LOCAL_ARCHIVE")"
        if [[ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]]; then
            echo "ERROR: SHA-256 mismatch for '$LOCAL_ARCHIVE' (expected $EXPECTED_SHA256, got $ACTUAL_SHA256)." >&2
            exit 1
        fi
        echo "OK: Verified archive SHA-256 ($ACTUAL_SHA256): $LOCAL_ARCHIVE"
        exit 0
    fi
    verify_installed_dir "$DEST_DIR"
    exit $?
fi

DETECTED_WV="$(detect_widevine_dir || true)"

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "DRY RUN: CEF Linux ${CEF_DISPLAY_ARCH} installer"
    echo "  arch:         $CEF_ARCH"
    echo "  platform:     $CEF_PLATFORM"
    echo "  version:      $CEF_VERSION"
    echo "  archive:      $CEF_ARCHIVE"
    if [[ -n "$LOCAL_ARCHIVE" ]]; then
        echo "  source:       local:$LOCAL_ARCHIVE"
    else
        echo "  source:       $CEF_URL"
    fi
    if [[ -n "$EXPECTED_SHA256" ]]; then
        echo "  sha256:       $EXPECTED_SHA256"
    else
        echo "  sha256:       fetch ${CEF_URL}.sha256 (or supply --sha256)"
    fi
    echo "  dest:         $DEST_DIR"
    echo "  runtime:      libcef.so, *.pak, icudtl.dat, locales/, v8_context_snapshot.bin, SwiftShader"
    if [[ "$LINK_WIDEVINE" -eq 1 ]]; then
        if [[ -n "$DETECTED_WV" ]]; then
            echo "  widevine:     would symlink $WIDEVINE_LINK -> $DETECTED_WV"
        else
            echo "  widevine:     no local browser Widevine CDM detected (optional, skipped)"
        fi
    else
        echo "  widevine:     disabled (--no-widevine)"
    fi
    echo "  notice:       Widevine CDM is proprietary (Google LLC) and is never bundled by Scena."
    exit 0
fi

WORK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/scena-cef-XXXXXX")"
STAGE_DEST=""
cleanup() {
    if [[ -n "${STAGE_DEST:-}" && -e "$STAGE_DEST" ]]; then
        rm -rf "$STAGE_DEST"
    fi
    if [[ -n "${WORK_TMP:-}" && -e "$WORK_TMP" ]]; then
        rm -rf "$WORK_TMP"
    fi
}
trap cleanup EXIT

if [[ -n "$LOCAL_ARCHIVE" ]]; then
    if [[ ! -f "$LOCAL_ARCHIVE" ]]; then
        echo "ERROR: Local archive not found: $LOCAL_ARCHIVE" >&2
        exit 1
    fi
    ARCHIVE_PATH="$LOCAL_ARCHIVE"
else
    ARCHIVE_PATH="$WORK_TMP/$CEF_ARCHIVE"
    if [[ -z "$EXPECTED_SHA256" ]]; then
        echo "Fetching official SHA-256 sidecar: ${CEF_URL}.sha256"
        SIDE_SHA="$(curl --fail --location --proto '=https' --tlsv1.2 --silent --show-error --retry 2 "${CEF_URL}.sha256" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
        if [[ ! "$SIDE_SHA" =~ ^[0-9a-f]{64}$ ]]; then
            echo "ERROR: Could not parse a valid SHA-256 from ${CEF_URL}.sha256 (pass --sha256 to pin explicitly)." >&2
            exit 1
        fi
        EXPECTED_SHA256="$SIDE_SHA"
    fi
    echo "Downloading CEF ${CEF_VERSION}..."
    curl --fail --location --proto '=https' --tlsv1.2 --retry 2 --progress-bar "$CEF_URL" -o "$ARCHIVE_PATH"
fi

if [[ -z "$EXPECTED_SHA256" ]]; then
    echo "ERROR: Refusing to extract unverified archive without --sha256 (or matching pinned --version)." >&2
    exit 2
fi

echo "Verifying SHA-256 checksum..."
ACTUAL_SHA256="$(sha256_file "$ARCHIVE_PATH")"
if [[ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]]; then
    echo "ERROR: SHA-256 mismatch for '$ARCHIVE_PATH' (expected $EXPECTED_SHA256, got $ACTUAL_SHA256)." >&2
    exit 1
fi
echo "OK: SHA-256 verified ($ACTUAL_SHA256)"

DEST_PARENT="$(dirname "$DEST_DIR")"
mkdir -p "$DEST_PARENT"
EXTRACT_DIR="$WORK_TMP/extract"
STAGE_DEST="$(mktemp -d "$DEST_PARENT/.scena-cef-stage-XXXXXX")"
mkdir -p "$EXTRACT_DIR"

echo "Extracting CEF archive..."
tar -xf "$ARCHIVE_PATH" -C "$EXTRACT_DIR"

python3 - "$EXTRACT_DIR" "$STAGE_DEST" "$CEF_PLATFORM" "$CEF_ARCH" "$CEF_VERSION" "$CEF_ARCHIVE" "$ACTUAL_SHA256" <<'PY'
import datetime as dt
import json
import os
from pathlib import Path
import shutil
import sys

extract_dir = Path(sys.argv[1]).resolve()
stage_dest = Path(sys.argv[2]).resolve()
cef_platform, cef_arch, cef_version, cef_archive, sha256 = sys.argv[3:8]

def assert_within_extract_dir(path: Path) -> Path:
    real_path = path.resolve()
    if not str(real_path).startswith(str(extract_dir) + os.sep):
        print(f"ERROR: Refusing symlink escape outside extract dir: {path}", file=sys.stderr)
        sys.exit(1)
    return real_path

def copy_safe_tree(src_dir: Path, dst_dir: Path) -> None:
    real_root = assert_within_extract_dir(src_dir)
    dst_dir.mkdir(parents=True, exist_ok=True)
    for entry in sorted(real_root.iterdir()):
        real_entry = assert_within_extract_dir(entry)
        target = dst_dir / entry.name
        if entry.is_symlink() and real_entry.is_dir():
            print(f"ERROR: Refusing directory symlink inside locales/: {entry}", file=sys.stderr)
            sys.exit(1)
        if real_entry.is_dir():
            copy_safe_tree(real_entry, target)
        elif real_entry.is_file():
            shutil.copy2(real_entry, target)

entries = [p for p in extract_dir.iterdir() if p.is_dir()]
src_root = entries[0] if len(entries) == 1 else extract_dir
release_dir = src_root / "Release"
resources_dir = src_root / "Resources"

if not release_dir.is_dir() or not resources_dir.is_dir():
    print(f"ERROR: Unexpected CEF archive layout under {src_root} (expected Release/ and Resources/)", file=sys.stderr)
    sys.exit(1)

release_items = [
    "libcef.so",
    "v8_context_snapshot.bin",
    "libvk_swiftshader.so",
    "libvulkan.so.1",
    "vk_swiftshader_icd.json",
    "libEGL.so",
    "libGLESv2.so",
    "chrome-sandbox",
]

copied = []
for name in release_items:
    src = release_dir / name
    if src.is_file() or src.is_symlink():
        real_src = assert_within_extract_dir(src)
        shutil.copy2(real_src, stage_dest / name)
        copied.append(name)

for src in sorted(resources_dir.iterdir()):
    if src.name == "locales" and (src.is_dir() or src.is_symlink()):
        real_locales = assert_within_extract_dir(src)
        if real_locales.is_dir():
            copy_safe_tree(real_locales, stage_dest / "locales")
            copied.append("locales/")
    elif (src.is_file() or src.is_symlink()) and (src.suffix == ".pak" or src.name == "icudtl.dat"):
        real_src = assert_within_extract_dir(src)
        if real_src.is_file():
            shutil.copy2(real_src, stage_dest / src.name)
            copied.append(src.name)

required_check = ["libcef.so", "icudtl.dat", "v8_context_snapshot.bin"]
missing = [r for r in required_check if not (stage_dest / r).is_file()]
if not (stage_dest / "locales").is_dir():
    missing.append("locales/")
if not any(p.suffix == ".pak" for p in stage_dest.iterdir()):
    missing.append("*.pak")
if missing:
    print(f"ERROR: Extracted CEF runtime is missing required files: {', '.join(missing)}", file=sys.stderr)
    sys.exit(1)

manifest = {
    "schema_version": 1,
    "platform": cef_platform,
    "arch": cef_arch,
    "cef_version": cef_version,
    "archive": cef_archive,
    "sha256": sha256,
    "installed_at": dt.datetime.now(tz=dt.timezone.utc).isoformat(),
    "files": copied,
}
(stage_dest / "cef-manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
PY

if [[ -e "$DEST_DIR" && -d "$DEST_DIR" ]]; then
    BACKUP_DIR="${DEST_DIR}.bak.$$"
    mv "$DEST_DIR" "$BACKUP_DIR"
    if mv "$STAGE_DEST" "$DEST_DIR"; then
        STAGE_DEST=""
        rm -rf "$BACKUP_DIR"
    else
        mv "$BACKUP_DIR" "$DEST_DIR" || true
        echo "ERROR: Failed to replace $DEST_DIR" >&2
        exit 1
    fi
else
    mv "$STAGE_DEST" "$DEST_DIR"
    STAGE_DEST=""
fi

verify_installed_dir "$DEST_DIR"

if [[ "$LINK_WIDEVINE" -eq 1 ]]; then
    if [[ -n "$DETECTED_WV" ]]; then
        mkdir -p "$(dirname "$WIDEVINE_LINK")"
        if [[ -L "$WIDEVINE_LINK" || ! -e "$WIDEVINE_LINK" ]]; then
            ln -sfn "$DETECTED_WV" "$WIDEVINE_LINK"
            echo "NOTE: Symlinked local Widevine CDM ($WIDEVINE_LINK -> $DETECTED_WV)."
            echo "      Widevine CDM is proprietary software owned by Google LLC and is NOT distributed by Scena."
        else
            echo "NOTE: Leaving existing non-symlink path untouched at $WIDEVINE_LINK."
        fi
    else
        echo "NOTE: No locally installed Widevine CDM detected (optional; DRM playback requires Chrome/Chromium/Firefox)."
    fi
fi

echo "Installed CEF runtime into: $DEST_DIR"
