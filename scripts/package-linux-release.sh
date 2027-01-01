#!/usr/bin/env bash
set -euo pipefail

# Package a clean, signed Linux release tarball for Scena.
# Refuses to ship CEF or Widevine/CDM binaries. Requires either a persistent
# RSA/PEM signing key (SCENA_LINUX_SIGN_KEY / --sign-key) or explicit
# --ephemeral-selfsign opt-in for dry-runs/CI.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
BUILD_DIR="${SCENA_LINUX_OUT:-$ROOT/apps/linux/build}"
OUT_DIR="${SCENA_LINUX_RELEASE_OUT:-$ROOT/build/release-linux}"
VERSION=""
ARCH="$(uname -m)"
SIGN_KEY="${SCENA_LINUX_SIGN_KEY:-}"
EPHEMERAL_SELFSIGN=0
SKIP_BUILD=0
PUB_NAME=""

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Package and sign the Linux release tarball from build-linux.sh output.

Options:
  --build-dir <dir>      Source build directory (default: apps/linux/build)
  --out-dir <dir>        Destination release directory (default: build/release-linux)
  --version <X.Y.Z>      Release version (default: parsed from core/Cargo.toml)
  --arch <arch>          Target architecture label (default: \$(uname -m))
  --sign-key <path>      Persistent PEM private signing key (default: \$SCENA_LINUX_SIGN_KEY)
  --pub-name <filename>  Public key filename (default: scena-<version>-linux-selfsigned.pub)
  --ephemeral-selfsign   Explicitly generate an ephemeral RSA-3072 keypair (non-production)
  --skip-build           Package existing --build-dir without running build-linux.sh
  --help, -h             Show this help text
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --build-dir)
            [[ $# -ge 2 && -n "$2" ]] || { echo "ERROR: --build-dir requires a directory." >&2; exit 2; }
            BUILD_DIR="$2"
            shift 2
            ;;
        --out-dir)
            [[ $# -ge 2 && -n "$2" ]] || { echo "ERROR: --out-dir requires a directory." >&2; exit 2; }
            OUT_DIR="$2"
            shift 2
            ;;
        --version)
            [[ $# -ge 2 && -n "$2" ]] || { echo "ERROR: --version requires X.Y.Z." >&2; exit 2; }
            VERSION="$2"
            shift 2
            ;;
        --arch)
            [[ $# -ge 2 && -n "$2" ]] || { echo "ERROR: --arch requires a value." >&2; exit 2; }
            ARCH="$2"
            shift 2
            ;;
        --sign-key)
            [[ $# -ge 2 && -n "$2" ]] || { echo "ERROR: --sign-key requires a PEM file path." >&2; exit 2; }
            SIGN_KEY="$2"
            shift 2
            ;;
        --pub-name)
            [[ $# -ge 2 && -n "$2" ]] || { echo "ERROR: --pub-name requires a filename." >&2; exit 2; }
            PUB_NAME="$2"
            shift 2
            ;;
        --ephemeral-selfsign)
            EPHEMERAL_SELFSIGN=1
            shift
            ;;
        --skip-build)
            SKIP_BUILD=1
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

if [[ -z "$VERSION" ]]; then
    VERSION="$(python3 - "$ROOT/core/Cargo.toml" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r'(?ms)^\[package\]\s*.*?^version\s*=\s*"([0-9]+\.[0-9]+\.[0-9]+)"', text)
if not m:
    sys.exit(1)
print(m.group(1))
PY
)"
fi

if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "ERROR: Invalid --version '$VERSION' (expected X.Y.Z)." >&2
    exit 2
fi
if [[ ! "$ARCH" =~ ^[A-Za-z0-9_.-]+$ ]]; then
    echo "ERROR: Invalid --arch '$ARCH'." >&2
    exit 2
fi
if [[ -n "$SIGN_KEY" && "$EPHEMERAL_SELFSIGN" -eq 1 ]]; then
    echo "ERROR: --sign-key / SCENA_LINUX_SIGN_KEY cannot be combined with --ephemeral-selfsign." >&2
    exit 2
fi
if [[ -z "$SIGN_KEY" && "$EPHEMERAL_SELFSIGN" -eq 0 ]]; then
    echo "ERROR: No Linux signing key provided. Set SCENA_LINUX_SIGN_KEY or pass --sign-key <pem> (or pass --ephemeral-selfsign explicitly for non-production runs)." >&2
    exit 2
fi
if [[ -n "$SIGN_KEY" && ! -r "$SIGN_KEY" ]]; then
    echo "ERROR: Signing key is not readable: $SIGN_KEY" >&2
    exit 2
fi

if [[ -z "$PUB_NAME" ]]; then
    PUB_NAME="scena-${VERSION}-linux-selfsigned.pub"
fi
if [[ "$PUB_NAME" == */* || "$PUB_NAME" == *\\* || "$PUB_NAME" == *..* ]]; then
    echo "ERROR: Invalid --pub-name '$PUB_NAME'." >&2
    exit 2
fi

if ! command -v openssl >/dev/null 2>&1; then
    echo "ERROR: openssl is required to sign the Linux release tarball." >&2
    exit 1
fi

if [[ "$SKIP_BUILD" -eq 0 ]]; then
    SCENA_LINUX_OUT="$BUILD_DIR" "$ROOT/scripts/build-linux.sh"
fi

for req in scena-gtk libscena_core.so scena-install-cef plugins/streaming/channels; do
    if [[ ! -e "$BUILD_DIR/$req" ]]; then
        echo "ERROR: Missing required Linux build artifact '$req' in $BUILD_DIR" >&2
        exit 1
    fi
done

STAGE_TMP="$(mktemp -d "${TMPDIR:-/tmp}/scena-linux-pkg-XXXXXX")"
cleanup() {
    rm -rf "$STAGE_TMP"
}
trap cleanup EXIT

PKG_NAME="scena-${VERSION}-linux-${ARCH}"
TARBALL_NAME="${PKG_NAME}.tar.gz"
SIG_NAME="${TARBALL_NAME}.sig"
PKG_DIR="$STAGE_TMP/$PKG_NAME"
mkdir -p "$PKG_DIR/plugins/streaming"

cp -a "$BUILD_DIR/scena-gtk" "$PKG_DIR/scena-gtk"
ln -sf scena-gtk "$PKG_DIR/scena-linux"
cp -a "$BUILD_DIR/libscena_core.so" "$PKG_DIR/libscena_core.so"
cp -a "$BUILD_DIR/scena-install-cef" "$PKG_DIR/scena-install-cef"
chmod +x "$PKG_DIR/scena-gtk" "$PKG_DIR/scena-install-cef"
if [[ -f "$BUILD_DIR/scena-cef-helper" ]]; then
    cp -a "$BUILD_DIR/scena-cef-helper" "$PKG_DIR/scena-cef-helper"
    chmod +x "$PKG_DIR/scena-cef-helper"
fi
cp -a "$BUILD_DIR/plugins/streaming/channels" "$PKG_DIR/plugins/streaming/channels"
find "$PKG_DIR" \( -name '__pycache__' -o -name '*.pyc' -o -name '*.pyo' \) -exec rm -rf {} + 2>/dev/null || true

mkdir -p "$OUT_DIR"
TARBALL_STAGE="$STAGE_TMP/$TARBALL_NAME"
tar -C "$STAGE_TMP" -czf "$TARBALL_STAGE" "$PKG_NAME"

# Fail closed if any CEF/Widevine artifact or unsafe path leaked into the tarball.
python3 - "$TARBALL_STAGE" <<'PY'
import re, sys, tarfile

tarball = sys.argv[1]
forbidden_re = re.compile(
    r"(?:^|/)(?:libcef\.so|libwidevinecdm\.so|widevine|icudtl\.dat|"
    r"v8_context_snapshot\.bin|libvk_swiftshader\.so|vk_swiftshader_icd\.json|"
    r"chrome-sandbox|locales(?:/|$)|[^/]+\.pak$)",
    re.IGNORECASE,
)
with tarfile.open(tarball, "r:gz") as tf:
    members = tf.getmembers()
    if not members:
        print("ERROR: Generated tarball is empty.", file=sys.stderr)
        sys.exit(1)
    for m in members:
        name = m.name
        if name.startswith("/") or ".." in name.split("/"):
            print(f"ERROR: Unsafe tarball entry path: {name}", file=sys.stderr)
            sys.exit(1)
        if forbidden_re.search(name):
            print(f"ERROR: Refusing tarball containing forbidden CEF/Widevine artifact: {name}", file=sys.stderr)
            sys.exit(1)
print(f"OK: Clean tarball audit passed ({len(members)} entries, zero CEF/Widevine artifacts).")
PY

KEY_PATH="$SIGN_KEY"
if [[ "$EPHEMERAL_SELFSIGN" -eq 1 ]]; then
    echo "WARNING: Using ephemeral self-signed RSA-3072 key (--ephemeral-selfsign). Not suitable for persistent trust." >&2
    KEY_PATH="$STAGE_TMP/ephemeral-rsa.pem"
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$KEY_PATH" >/dev/null 2>&1
    chmod 600 "$KEY_PATH"
fi

PUB_STAGE="$STAGE_TMP/$PUB_NAME"
SIG_STAGE="$STAGE_TMP/$SIG_NAME"
openssl pkey -in "$KEY_PATH" -pubout -out "$PUB_STAGE"
openssl dgst -sha256 -sign "$KEY_PATH" -out "$SIG_STAGE" "$TARBALL_STAGE"
openssl dgst -sha256 -verify "$PUB_STAGE" -signature "$SIG_STAGE" "$TARBALL_STAGE"

mv "$TARBALL_STAGE" "$OUT_DIR/$TARBALL_NAME"
mv "$SIG_STAGE" "$OUT_DIR/$SIG_NAME"
mv "$PUB_STAGE" "$OUT_DIR/$PUB_NAME"

python3 - "$OUT_DIR" "$TARBALL_NAME" "$SIG_NAME" "$PUB_NAME" <<'PY'
import hashlib
from pathlib import Path
import sys

out_dir = Path(sys.argv[1])
names = sys.argv[2:]
lines = []
for name in names:
    h = hashlib.sha256()
    with (out_dir / name).open("rb") as fh:
        for chunk in iter(lambda: fh.read(1048576), b""):
            h.update(chunk)
    lines.append(f"{h.hexdigest()}  {name}")
(out_dir / "SHA256SUMS.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")
PY

echo "OK: Packaged Linux release in $OUT_DIR:"
echo "  $TARBALL_NAME"
echo "  $SIG_NAME"
echo "  $PUB_NAME"
echo "  SHA256SUMS.txt"
