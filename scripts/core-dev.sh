#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"
MANIFEST="$REPO_ROOT/core/Cargo.toml"

usage() {
    cat <<'EOF'
Usage: scripts/core-dev.sh <command>

Commands:
  fmt        Format Rust core sources with rustfmt
  fmt-check  Verify Rust core formatting without modifying files
  clippy     Run cargo clippy --all-targets with -D warnings
  test       Run Rust core tests (prefers cargo nextest when installed)
  deny       Run cargo-deny advisories, licenses, bans, and sources checks
  audit      Run cargo-audit vulnerability scan against core/Cargo.lock
  abi        Build release C-ABI cdylib/staticlib and print artifact SHA-256
  check      Run fmt-check + clippy + test
  all        Run check + deny + audit + abi
EOF
}

run_fmt() {
    cargo fmt --manifest-path "$MANIFEST"
}

run_fmt_check() {
    cargo fmt --manifest-path "$MANIFEST" --check
}

run_clippy() {
    cargo clippy --manifest-path "$MANIFEST" --all-targets -- -D warnings
}

run_test() {
    if cargo nextest --version >/dev/null 2>&1; then
        cargo nextest run --manifest-path "$MANIFEST"
    else
        cargo test --manifest-path "$MANIFEST"
    fi
}

run_deny() {
    if ! cargo deny --version >/dev/null 2>&1; then
        echo "ERROR: cargo-deny is not installed." >&2
        exit 1
    fi
    cargo deny --manifest-path "$MANIFEST" check
}

run_audit() {
    if ! cargo audit --version >/dev/null 2>&1; then
        echo "ERROR: cargo-audit is not installed." >&2
        exit 1
    fi
    cargo audit --file "$REPO_ROOT/core/Cargo.lock"
}

run_abi() {
    cargo build --release --manifest-path "$MANIFEST"
    local target_dir="${CARGO_TARGET_DIR:-$REPO_ROOT/core/target}"
    local found=0
    for ext in dylib so dll a lib; do
        local candidate="$target_dir/release/libscena_core.$ext"
        if [ ! -f "$candidate" ]; then
            candidate="$target_dir/release/scena_core.$ext"
        fi
        if [ -f "$candidate" ]; then
            found=1
            if command -v shasum >/dev/null 2>&1; then
                echo "ABI artifact: $(shasum -a 256 "$candidate")"
            elif command -v sha256sum >/dev/null 2>&1; then
                echo "ABI artifact: $(sha256sum "$candidate")"
            else
                echo "ABI artifact: $candidate"
            fi
        fi
    done
    if [ "$found" -eq 0 ]; then
        echo "ERROR: No built scena_core artifact found in $target_dir/release" >&2
        exit 1
    fi
}

cmd="${1:-check}"
case "$cmd" in
    fmt) run_fmt ;;
    fmt-check) run_fmt_check ;;
    clippy) run_clippy ;;
    test) run_test ;;
    deny) run_deny ;;
    audit) run_audit ;;
    abi) run_abi ;;
    check)
        run_fmt_check
        run_clippy
        run_test
        ;;
    all)
        run_fmt_check
        run_clippy
        run_test
        run_deny
        run_audit
        run_abi
        ;;
    -h|--help|help)
        usage
        ;;
    *)
        echo "ERROR: Unknown command '$cmd'" >&2
        usage >&2
        exit 2
        ;;
esac
