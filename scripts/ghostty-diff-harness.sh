#!/usr/bin/env bash
# Ghostty-calibrated behavioral parity harness for Aim & nd7-core.
#
# Runs:
#   1. Rust PTY & protocol behavioral parity suite (`crates/aimd/tests/behavioral_parity_e2e.rs`)
#   2. Swift AppKit/input/paste/scroll/notification parity suite (`GhosttyBehavioralParityTests`)
#   3. Headless Metal rendering parity suite (`crates/nd7-render/tests/ghostty_parity.rs`)
#   4. Optional live Ghostty side-by-side reference probe when Ghostty is installed
#      (`brew install --cask ghostty`).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "=== [1/4] Rust PTY & protocol Ghostty behavioral parity (aimd) ==="
cargo test -p aimd --test behavioral_parity_e2e

echo ""
echo "=== [2/4] Swift input / Kitty CSI-u / paste / scroll / exit parity ==="
CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/aim-clang-cache}" \
  swift test --disable-sandbox --package-path apps/macos-shell \
  --filter GhosttyBehavioralParityTests

echo ""
echo "=== [3/4] Headless Metal rendering parity vs Ghostty ==="
cargo test -p nd7-render --test ghostty_parity

echo ""
echo "=== [4/4] Live Ghostty reference check ==="
GHOSTTY_BIN=""
if command -v ghostty >/dev/null 2>&1; then
    GHOSTTY_BIN="$(command -v ghostty)"
elif [[ -x "/Applications/Ghostty.app/Contents/MacOS/ghostty" ]]; then
    GHOSTTY_BIN="/Applications/Ghostty.app/Contents/MacOS/ghostty"
fi

if [[ -n "$GHOSTTY_BIN" ]]; then
    echo "Found Ghostty reference binary: $GHOSTTY_BIN"
    "$GHOSTTY_BIN" +version || true
    echo "Verifying Ghostty terminfo & default keybind baseline..."
    "$GHOSTTY_BIN" +list-keybinds --default >/dev/null && echo "  ghostty +list-keybinds: ok"
else
    echo "Ghostty is not installed yet. To enable side-by-side local Ghostty reference checks:"
    echo "  brew install --cask ghostty"
fi

echo ""
echo "Ghostty behavioral parity harness passed."
