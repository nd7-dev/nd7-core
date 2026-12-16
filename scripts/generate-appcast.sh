#!/usr/bin/env bash
# Generate a Sparkle 2 EdDSA-signed appcast.xml for an Aim release archive.
#
# Intended to run on the personal release machine (Jupiter) where the Sparkle
# EdDSA private key (~/.aim-signing/sparkle_eddsa.key) lives.
#
# Usage:
#   ./scripts/generate-appcast.sh \
#     --archive build/release-0.1.0-canary.6/Aim-0.1.0-canary.6-arm64.zip \
#     --version 0.1.0-canary.6 \
#     --build 6 \
#     --ed-key-file ~/.aim-signing/sparkle_eddsa.key \
#     --output ../nd7-site/public/aim/appcast.xml
set -euo pipefail

ARCHIVE=""
VERSION=""
BUILD_NUM=""
ED_KEY_FILE="${AIM_SPARKLE_KEY_FILE:-$HOME/.aim-signing/sparkle_eddsa.key}"
SIGN_UPDATE="${AIM_SPARKLE_SIGN_UPDATE:-$HOME/.aim-signing/sparkle-tools/bin/sign_update}"
OUTPUT=""
MIN_OS="26.0"
DOWNLOAD_BASE="https://github.com/nd7-dev/aim/releases/download"
NOTES_BASE="https://github.com/nd7-dev/aim/releases/tag"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --archive) ARCHIVE="$2"; shift 2 ;;
        --version) VERSION="$2"; shift 2 ;;
        --build) BUILD_NUM="$2"; shift 2 ;;
        --ed-key-file) ED_KEY_FILE="$2"; shift 2 ;;
        --sign-update) SIGN_UPDATE="$2"; shift 2 ;;
        --output) OUTPUT="$2"; shift 2 ;;
        --min-os) MIN_OS="$2"; shift 2 ;;
        -h|--help)
            sed -n '2,15p' "$0"
            exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
done

test -f "$ARCHIVE" || { echo "ERROR: missing archive: $ARCHIVE" >&2; exit 1; }
test -n "$VERSION" || { echo "ERROR: --version is required" >&2; exit 2; }
test -n "$BUILD_NUM" || { echo "ERROR: --build is required" >&2; exit 2; }
test -n "$OUTPUT" || { echo "ERROR: --output is required" >&2; exit 2; }
test -f "$ED_KEY_FILE" || { echo "ERROR: missing EdDSA key file: $ED_KEY_FILE" >&2; exit 1; }
test -x "$SIGN_UPDATE" || { echo "ERROR: missing sign_update binary: $SIGN_UPDATE" >&2; exit 1; }

ARCHIVE_NAME="$(basename "$ARCHIVE")"
FILE_LEN="$(stat -f%z "$ARCHIVE")"
ED_SIG="$("$SIGN_UPDATE" --ed-key-file "$ED_KEY_FILE" -p "$ARCHIVE")"
"$SIGN_UPDATE" --ed-key-file "$ED_KEY_FILE" --verify "$ARCHIVE" "$ED_SIG"

PUB_DATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"
DOWNLOAD_URL="$DOWNLOAD_BASE/v$VERSION/$ARCHIVE_NAME"
NOTES_URL="$NOTES_BASE/v$VERSION"

mkdir -p "$(dirname "$OUTPUT")"
cat > "$OUTPUT" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>Aim Updates</title>
    <link>https://nd7.dev/aim</link>
    <description>Signed macOS updates for Aim — Agent Interface Multiplexer.</description>
    <language>en</language>
    <item>
      <title>Aim $VERSION</title>
      <pubDate>$PUB_DATE</pubDate>
      <sparkle:version>$BUILD_NUM</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$MIN_OS</sparkle:minimumSystemVersion>
      <sparkle:releaseNotesLink>$NOTES_URL</sparkle:releaseNotesLink>
      <enclosure
        url="$DOWNLOAD_URL"
        sparkle:edSignature="$ED_SIG"
        length="$FILE_LEN"
        type="application/octet-stream"
        sparkle:os="macos" />
    </item>
  </channel>
</rss>
XML

echo "Wrote signed Sparkle appcast to $OUTPUT (version=$VERSION build=$BUILD_NUM length=$FILE_LEN)"
