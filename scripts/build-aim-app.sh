#!/usr/bin/env bash
# Package the macOS SwiftPM shell as build/Aim.app with Info.plist, Aim.icns,
# bundled aim + aimd + nd7 + nd7-exec binaries, and the Nd7Shell resource bundle.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PKG_DIR="$ROOT_DIR/apps/macos-shell"
OUT_APP="$ROOT_DIR/build/Aim.app"
SKIP_BUILD=0
SIGN_IDENTITY="${AIM_SIGN_IDENTITY:--}"
KEYCHAIN="${AIM_KEYCHAIN:-}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-build) SKIP_BUILD=1; shift ;;
        --output) OUT_APP="$2"; shift 2 ;;
        --sign-identity) SIGN_IDENTITY="$2"; shift 2 ;;
        --keychain) KEYCHAIN="$2"; shift 2 ;;
        -h|--help)
            cat <<'USAGE'
Usage: scripts/build-aim-app.sh [options]
  --skip-build            reuse existing release builds for Aim, aimd, and nd7
  --output PATH           destination .app bundle path (default build/Aim.app)
  --sign-identity IDENT   codesign identity (default: "-" ad-hoc, or $AIM_SIGN_IDENTITY)
  --keychain PATH         keychain path for codesign (optional, or $AIM_KEYCHAIN)
USAGE
            exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [[ ! -d "$ROOT_DIR/build/Nd7Render.xcframework" ]]; then
    echo "Missing build/Nd7Render.xcframework — run ./scripts/build-macos-xcframework.sh first." >&2
    exit 1
fi

SWIFT_BUILD_FLAGS=()
if [[ -n "${ND7_SESSION:-}${ND7_BLOCK:-}${ND7_SOCKET:-}" ]]; then
    SWIFT_BUILD_FLAGS+=(--disable-sandbox)
fi

if [[ "$SKIP_BUILD" -eq 0 ]]; then
    cargo build --release --manifest-path "$ROOT_DIR/Cargo.toml" -p aimd --bin aimd
    cargo build --release --manifest-path "$ROOT_DIR/Cargo.toml" --bin aim --bin nd7 --bin nd7-exec
    swift build ${SWIFT_BUILD_FLAGS[@]+"${SWIFT_BUILD_FLAGS[@]}"} -c release --package-path "$PKG_DIR"
fi

BIN_DIR="$(swift build ${SWIFT_BUILD_FLAGS[@]+"${SWIFT_BUILD_FLAGS[@]}"} -c release --package-path "$PKG_DIR" --show-bin-path)"
EXECUTABLE="$BIN_DIR/Nd7App"
MENUBAR_EXECUTABLE="$BIN_DIR/AimMenuBar"
RESOURCE_BUNDLE="$BIN_DIR/nd7-macos-shell_Nd7Shell.bundle"
ICON_SRC="$ROOT_DIR/assets/brand/Aim.icns"
AIMD_BIN="$ROOT_DIR/target/release/aimd"
AIM_CLI_BIN="$ROOT_DIR/target/release/aim"
ND7_BIN="$ROOT_DIR/target/release/nd7"
ND7_EXEC_BIN="$ROOT_DIR/target/release/nd7-exec"

test -x "$EXECUTABLE" || { echo "Missing executable at $EXECUTABLE" >&2; exit 1; }
test -x "$MENUBAR_EXECUTABLE" || { echo "Missing menu bar executable at $MENUBAR_EXECUTABLE" >&2; exit 1; }
test -f "$ICON_SRC" || { echo "Missing icon at $ICON_SRC" >&2; exit 1; }
test -x "$AIMD_BIN" || { echo "Missing aimd binary at $AIMD_BIN" >&2; exit 1; }
test -x "$AIM_CLI_BIN" || { echo "Missing aim CLI binary at $AIM_CLI_BIN" >&2; exit 1; }
test -x "$ND7_BIN" || { echo "Missing nd7 binary at $ND7_BIN" >&2; exit 1; }
test -x "$ND7_EXEC_BIN" || { echo "Missing nd7-exec binary at $ND7_EXEC_BIN" >&2; exit 1; }

rm -rf "$OUT_APP"
mkdir -p "$OUT_APP/Contents/MacOS" "$OUT_APP/Contents/Frameworks" "$OUT_APP/Contents/Resources/bin"
MENUBAR_APP="$OUT_APP/Contents/Helpers/Aim Menu Bar.app"
mkdir -p "$MENUBAR_APP/Contents/MacOS" "$MENUBAR_APP/Contents/Resources"

SPARKLE_SRC=""
for candidate in \
    "$BIN_DIR/Sparkle.framework" \
    "$PKG_DIR/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
do
    if [[ -d "$candidate" ]]; then
        SPARKLE_SRC="$candidate"
        break
    fi
done
test -n "$SPARKLE_SRC" || { echo "Missing Sparkle.framework in $BIN_DIR or $PKG_DIR/.build/artifacts" >&2; exit 1; }
ditto "$SPARKLE_SRC" "$OUT_APP/Contents/Frameworks/Sparkle.framework"

cp "$EXECUTABLE" "$OUT_APP/Contents/MacOS/Aim"
cp "$AIMD_BIN" "$OUT_APP/Contents/MacOS/aimd"
cp "$ND7_BIN" "$OUT_APP/Contents/MacOS/nd7"
cp "$ND7_EXEC_BIN" "$OUT_APP/Contents/MacOS/nd7-exec"
chmod +x "$OUT_APP/Contents/MacOS/Aim" "$OUT_APP/Contents/MacOS/aimd" "$OUT_APP/Contents/MacOS/nd7" "$OUT_APP/Contents/MacOS/nd7-exec"

# Dedicated CLI bin dir (keeps lowercase `aim` isolated from `Contents/MacOS/Aim`
# so macOS case-insensitive APFS never launches the GUI binary from shell PATH).
cp "$AIM_CLI_BIN" "$OUT_APP/Contents/Resources/bin/aim"
chmod +x "$OUT_APP/Contents/Resources/bin/aim"
ln -sf ../../MacOS/nd7 "$OUT_APP/Contents/Resources/bin/nd7"
ln -sf ../../MacOS/nd7-exec "$OUT_APP/Contents/Resources/bin/nd7-exec"
ln -sf ../../MacOS/aimd "$OUT_APP/Contents/Resources/bin/aimd"

cp "$ICON_SRC" "$OUT_APP/Contents/Resources/Aim.icns"

cp "$MENUBAR_EXECUTABLE" "$MENUBAR_APP/Contents/MacOS/AimMenuBar"
chmod +x "$MENUBAR_APP/Contents/MacOS/AimMenuBar"
cp "$ICON_SRC" "$MENUBAR_APP/Contents/Resources/Aim.icns"

cat > "$MENUBAR_APP/Contents/Info.plist" <<'MENUBAR_PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Aim Menu Bar</string>
    <key>CFBundleExecutable</key>
    <string>AimMenuBar</string>
    <key>CFBundleIconFile</key>
    <string>Aim</string>
    <key>CFBundleIdentifier</key>
    <string>dev.nd7.aim.menubar</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Aim Menu Bar</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0-canary.17</string>
    <key>CFBundleVersion</key>
    <string>17</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
MENUBAR_PLIST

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
    <string>0.1.0-canary.17</string>
    <key>CFBundleVersion</key>
    <string>17</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>SUFeedURL</key>
    <string>https://nd7.dev/aim/appcast.xml</string>
    <key>SUPublicEDKey</key>
    <string>3i2jGx2pnZDwp19v1DrDLAiWHdXEsCR+LmhkN071PFA=</string>
    <key>SUEnableAutomaticChecks</key>
    <true/>
</dict>
</plist>
PLIST

ENTITLEMENTS="$PKG_DIR/Aim.entitlements"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    codesign --force --sign - "$OUT_APP/Contents/Resources/bin/aim" >/dev/null
    codesign --force --deep --sign - "$OUT_APP" >/dev/null
    echo "Built $OUT_APP (ad-hoc signed; bundled aim + aimd + nd7 + nd7-exec + Aim Menu Bar.app)"
else
    # Apple notarization requires explicit inside-out signing of every nested
    # framework, XPC service, binary, and helper bundle with Hardened Runtime
    # and a secure timestamp.
    SIGN_ARGS=(--force --options runtime --timestamp --sign "$SIGN_IDENTITY")
    if [[ -n "$KEYCHAIN" ]]; then
        SIGN_ARGS+=(--keychain "$KEYCHAIN")
    fi
    SPARKLE_FW="$OUT_APP/Contents/Frameworks/Sparkle.framework"
    codesign "${SIGN_ARGS[@]}" "$SPARKLE_FW/Versions/B/XPCServices/Downloader.xpc"
    codesign "${SIGN_ARGS[@]}" "$SPARKLE_FW/Versions/B/XPCServices/Installer.xpc"
    codesign "${SIGN_ARGS[@]}" "$SPARKLE_FW/Versions/B/Updater.app"
    codesign "${SIGN_ARGS[@]}" "$SPARKLE_FW/Versions/B/Autoupdate"
    codesign "${SIGN_ARGS[@]}" "$SPARKLE_FW"
    codesign "${SIGN_ARGS[@]}" "$OUT_APP/Contents/MacOS/aimd"
    codesign "${SIGN_ARGS[@]}" "$OUT_APP/Contents/MacOS/nd7"
    codesign "${SIGN_ARGS[@]}" "$OUT_APP/Contents/MacOS/nd7-exec"
    codesign "${SIGN_ARGS[@]}" "$OUT_APP/Contents/Resources/bin/aim"
    codesign "${SIGN_ARGS[@]}" "$MENUBAR_APP/Contents/MacOS/AimMenuBar"
    codesign "${SIGN_ARGS[@]}" "$MENUBAR_APP"
    codesign "${SIGN_ARGS[@]}" --entitlements "$ENTITLEMENTS" "$OUT_APP/Contents/MacOS/Aim"
    codesign "${SIGN_ARGS[@]}" --entitlements "$ENTITLEMENTS" "$OUT_APP"
    codesign --verify --deep --strict --verbose=2 "$OUT_APP"
    echo "Built $OUT_APP (Developer ID signed with Hardened Runtime + Sparkle 2: $SIGN_IDENTITY)"
fi
