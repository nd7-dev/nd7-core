#!/usr/bin/env bash
# Package the macOS SwiftPM shell as build/Aim.app with Info.plist, Aim.icns,
# bundled nd7d + nd7 binaries, and the Nd7Shell resource bundle.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PKG_DIR="$ROOT_DIR/apps/macos-shell"
OUT_APP="$ROOT_DIR/build/Aim.app"
SKIP_BUILD=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-build) SKIP_BUILD=1; shift ;;
        --output) OUT_APP="$2"; shift 2 ;;
        -h|--help)
            cat <<'USAGE'
Usage: scripts/build-aim-app.sh [options]
  --skip-build      reuse existing release builds for Aim, nd7d, and nd7
  --output PATH     destination .app bundle path (default build/Aim.app)
USAGE
            exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [[ ! -d "$ROOT_DIR/build/Nd7Render.xcframework" ]]; then
    echo "Missing build/Nd7Render.xcframework — run ./scripts/build-macos-xcframework.sh first." >&2
    exit 1
fi

if [[ "$SKIP_BUILD" -eq 0 ]]; then
    cargo build --release --manifest-path "$ROOT_DIR/Cargo.toml" -p nd7d --bin nd7d
    cargo build --release --manifest-path "$ROOT_DIR/Cargo.toml" --bin nd7 --bin nd7-exec
    swift build -c release --package-path "$PKG_DIR"
fi

BIN_DIR="$(swift build -c release --package-path "$PKG_DIR" --show-bin-path)"
EXECUTABLE="$BIN_DIR/Nd7App"
RESOURCE_BUNDLE="$BIN_DIR/nd7-macos-shell_Nd7Shell.bundle"
ICON_SRC="$ROOT_DIR/assets/brand/Aim.icns"
ND7D_BIN="$ROOT_DIR/target/release/nd7d"
ND7_BIN="$ROOT_DIR/target/release/nd7"
ND7_EXEC_BIN="$ROOT_DIR/target/release/nd7-exec"

test -x "$EXECUTABLE" || { echo "Missing executable at $EXECUTABLE" >&2; exit 1; }
test -f "$ICON_SRC" || { echo "Missing icon at $ICON_SRC" >&2; exit 1; }
test -x "$ND7D_BIN" || { echo "Missing nd7d binary at $ND7D_BIN" >&2; exit 1; }
test -x "$ND7_BIN" || { echo "Missing nd7 binary at $ND7_BIN" >&2; exit 1; }
test -x "$ND7_EXEC_BIN" || { echo "Missing nd7-exec binary at $ND7_EXEC_BIN" >&2; exit 1; }

rm -rf "$OUT_APP"
mkdir -p "$OUT_APP/Contents/MacOS" "$OUT_APP/Contents/Resources"

cp "$EXECUTABLE" "$OUT_APP/Contents/MacOS/Aim"
cp "$ND7D_BIN" "$OUT_APP/Contents/MacOS/nd7d"
cp "$ND7_BIN" "$OUT_APP/Contents/MacOS/nd7"
cp "$ND7_EXEC_BIN" "$OUT_APP/Contents/MacOS/nd7-exec"
chmod +x "$OUT_APP/Contents/MacOS/Aim" "$OUT_APP/Contents/MacOS/nd7d" "$OUT_APP/Contents/MacOS/nd7" "$OUT_APP/Contents/MacOS/nd7-exec"
cp "$ICON_SRC" "$OUT_APP/Contents/Resources/Aim.icns"

if [[ -d "$RESOURCE_BUNDLE" ]]; then
    cp -R "$RESOURCE_BUNDLE" "$OUT_APP/Contents/Resources/"
fi

cat > "$OUT_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Aim</string>
    <key>CFBundleExecutable</key>
    <string>Aim</string>
    <key>CFBundleIconFile</key>
    <string>Aim</string>
    <key>CFBundleIdentifier</key>
    <string>dev.nd7.aim</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Aim</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0-canary.3</string>
    <key>CFBundleVersion</key>
    <string>3</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$OUT_APP" >/dev/null
echo "Built $OUT_APP (with bundled nd7d + nd7 + nd7-exec)"
