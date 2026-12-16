#!/usr/bin/env bash
# Build, Developer-ID sign (Hardened Runtime), notarize, staple, and package
# Aim-<version>-arm64.dmg, Aim-<version>-arm64.zip, and SHA256SUMS.txt.
#
# One-time credential setup (run once in your terminal):
#   xcrun notarytool store-credentials "aim-notary" \
#     --apple-id "<your-apple-id>" \
#     --team-id "GT4VYXYB63"
#
# Usage:
#   ./scripts/notarize-aim.sh [--skip-build] [--profile aim-notary]
#       [--key PATH --key-id ID --issuer UUID]
#       [--identity "Developer ID Application: ..."] [--keychain PATH]
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

SKIP_BUILD=0
NOTARY_PROFILE="${AIM_NOTARY_PROFILE:-aim-notary}"
NOTARY_KEY="${AIM_NOTARY_KEY:-}"
NOTARY_KEY_ID="${AIM_NOTARY_KEY_ID:-}"
NOTARY_ISSUER="${AIM_NOTARY_ISSUER:-}"
SIGN_IDENTITY="${AIM_SIGN_IDENTITY:-}"
KEYCHAIN="${AIM_KEYCHAIN:-}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-build) SKIP_BUILD=1; shift ;;
        --profile) NOTARY_PROFILE="$2"; shift 2 ;;
        --key) NOTARY_KEY="$2"; shift 2 ;;
        --key-id) NOTARY_KEY_ID="$2"; shift 2 ;;
        --issuer) NOTARY_ISSUER="$2"; shift 2 ;;
        --identity) SIGN_IDENTITY="$2"; shift 2 ;;
        --keychain) KEYCHAIN="$2"; shift 2 ;;
        -h|--help)
            sed -n '2,15p' "$0"
            exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [[ -z "$SIGN_IDENTITY" ]]; then
    if [[ -n "$KEYCHAIN" ]]; then
        SIGN_IDENTITY="$(security find-identity -v -p codesigning "$KEYCHAIN" | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -n 1)"
    else
        SIGN_IDENTITY="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -n 1)"
    fi
fi
if [[ -z "$SIGN_IDENTITY" ]]; then
    echo "ERROR: No 'Developer ID Application' certificate found in keychain." >&2
    exit 1
fi

NOTARY_AUTH_ARGS=()
if [[ -n "$NOTARY_KEY" ]]; then
    if [[ -z "$NOTARY_KEY_ID" || -z "$NOTARY_ISSUER" ]]; then
        echo "ERROR: --key requires --key-id and --issuer." >&2
        exit 2
    fi
    NOTARY_AUTH_ARGS=(--key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER")
    NOTARY_AUTH_DESC="App Store Connect API key ($NOTARY_KEY_ID)"
else
    NOTARY_AUTH_ARGS=(--keychain-profile "$NOTARY_PROFILE")
    NOTARY_AUTH_DESC="keychain profile ($NOTARY_PROFILE)"
fi

echo "==> Signing identity: $SIGN_IDENTITY"
if [[ -n "$KEYCHAIN" ]]; then
    echo "==> Keychain:         $KEYCHAIN"
fi
echo "==> Notary auth:      $NOTARY_AUTH_DESC"

BUILD_ARGS=(--sign-identity "$SIGN_IDENTITY")
if [[ -n "$KEYCHAIN" ]]; then
    BUILD_ARGS+=(--keychain "$KEYCHAIN")
fi
if [[ "$SKIP_BUILD" -eq 1 ]]; then
    BUILD_ARGS+=(--skip-build)
fi
./scripts/build-aim-app.sh "${BUILD_ARGS[@]}"

APP_PATH="$ROOT_DIR/build/Aim.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PATH/Contents/Info.plist")"
REL_DIR="$ROOT_DIR/build/release-$VERSION"
ZIP_PATH="$REL_DIR/Aim-$VERSION-arm64.zip"
DMG_PATH="$REL_DIR/Aim-$VERSION-arm64.dmg"
STAGE_DIR="/tmp/aim-notary-stage-$VERSION"

rm -rf "$REL_DIR" "$STAGE_DIR"
mkdir -p "$REL_DIR" "$STAGE_DIR"

echo "==> Creating temporary ZIP for Aim.app notarization..."
ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$ZIP_PATH"

echo "==> Submitting Aim.app to Apple notary service..."
xcrun notarytool submit "$ZIP_PATH" "${NOTARY_AUTH_ARGS[@]}" --wait

echo "==> Stapling notarization ticket onto Aim.app..."
xcrun stapler staple "$APP_PATH"
xcrun stapler validate "$APP_PATH"

echo "==> Re-creating distributable ZIP with stapled Aim.app..."
rm -f "$ZIP_PATH"
ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$ZIP_PATH"

echo "==> Creating signed & notarized DMG..."
cp -R "$APP_PATH" "$STAGE_DIR/Aim.app"
ln -s /Applications "$STAGE_DIR/Applications"
hdiutil create \
    -volname "Aim $VERSION" \
    -srcfolder "$STAGE_DIR" \
    -ov -format UDZO \
    "$DMG_PATH"
rm -rf "$STAGE_DIR"

DMG_SIGN_ARGS=(--force --timestamp --sign "$SIGN_IDENTITY")
if [[ -n "$KEYCHAIN" ]]; then
    DMG_SIGN_ARGS+=(--keychain "$KEYCHAIN")
fi
codesign "${DMG_SIGN_ARGS[@]}" "$DMG_PATH"
xcrun notarytool submit "$DMG_PATH" "${NOTARY_AUTH_ARGS[@]}" --wait
xcrun stapler staple "$DMG_PATH"
xcrun stapler validate "$DMG_PATH"

echo "==> Verifying Gatekeeper acceptance..."
spctl --assess --type execute --verbose=4 "$APP_PATH"
spctl --assess --type open --context context:primary-signature --verbose=4 "$DMG_PATH"

echo "==> Writing SHA256SUMS.txt..."
(cd "$REL_DIR" && shasum -a 256 "Aim-$VERSION-arm64.dmg" "Aim-$VERSION-arm64.zip" > SHA256SUMS.txt)
ls -lh "$REL_DIR"
cat "$REL_DIR/SHA256SUMS.txt"
