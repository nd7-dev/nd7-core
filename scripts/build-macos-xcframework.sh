#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROFILE="release"
UNIVERSAL=0

for arg in "$@"; do
    case "$arg" in
        --debug) PROFILE="debug" ;;
        --release) PROFILE="release" ;;
        --universal) UNIVERSAL=1 ;;
        -h|--help)
            echo "Usage: $0 [--release|--debug] [--universal]"
            echo "Builds libnd7_render.a and packages build/Nd7Render.xcframework."
            exit 0
            ;;
        *)
            echo "Unknown argument: $arg" >&2
            exit 2
            ;;
    esac
done

CARGO_FLAGS=(-p nd7-render)
if [[ "$PROFILE" == "release" ]]; then
    CARGO_FLAGS+=(--release)
fi

OUT_DIR="$ROOT_DIR/build"
XCFRAMEWORK="$OUT_DIR/Nd7Render.xcframework"
HEADERS_DIR="$ROOT_DIR/crates/nd7-render/include"
STAGE_DIR="$OUT_DIR/macos-lib"

mkdir -p "$STAGE_DIR"
rm -rf "$XCFRAMEWORK"

HOST_ARCH="$(uname -m)"
if [[ "$HOST_ARCH" == "arm64" ]]; then
    HOST_TARGET="aarch64-apple-darwin"
else
    HOST_TARGET="x86_64-apple-darwin"
fi

if [[ "$UNIVERSAL" -eq 1 ]]; then
    echo "==> Building nd7-render ($PROFILE) for aarch64-apple-darwin and x86_64-apple-darwin..."
    cargo build "${CARGO_FLAGS[@]}" --target aarch64-apple-darwin
    cargo build "${CARGO_FLAGS[@]}" --target x86_64-apple-darwin
    ARM_LIB="$ROOT_DIR/target/aarch64-apple-darwin/$PROFILE/libnd7_render.a"
    X64_LIB="$ROOT_DIR/target/x86_64-apple-darwin/$PROFILE/libnd7_render.a"
    LIB_PATH="$STAGE_DIR/libnd7_render.a"
    lipo -create "$ARM_LIB" "$X64_LIB" -output "$LIB_PATH"
else
    echo "==> Building nd7-render ($PROFILE) for $HOST_TARGET..."
    cargo build "${CARGO_FLAGS[@]}" --target "$HOST_TARGET"
    cp "$ROOT_DIR/target/$HOST_TARGET/$PROFILE/libnd7_render.a" "$STAGE_DIR/libnd7_render.a"
    LIB_PATH="$STAGE_DIR/libnd7_render.a"
fi

echo "==> Packaging $XCFRAMEWORK..."
xcodebuild -create-xcframework \
    -library "$LIB_PATH" \
    -headers "$HEADERS_DIR" \
    -output "$XCFRAMEWORK"

echo "==> Done:"
ls -lh "$LIB_PATH"
du -sh "$XCFRAMEWORK"
