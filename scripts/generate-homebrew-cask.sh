#!/usr/bin/env bash
# Generate a Homebrew Cask formula (Casks/aim.rb) for an Aim release DMG.
#
# Usage:
#   ./scripts/generate-homebrew-cask.sh \
#     --version 0.1.0-canary.6 \
#     --dmg build/release-0.1.0-canary.6/Aim-0.1.0-canary.6-arm64.dmg \
#     --output ../homebrew-tap/Casks/aim.rb
#
# Or pass --sha256 directly instead of --dmg.
set -euo pipefail

VERSION=""
DMG=""
SHA256=""
OUTPUT=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) VERSION="$2"; shift 2 ;;
        --dmg) DMG="$2"; shift 2 ;;
        --sha256) SHA256="$2"; shift 2 ;;
        --output) OUTPUT="$2"; shift 2 ;;
        -h|--help)
            sed -n '2,12p' "$0"
            exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
done

test -n "$VERSION" || { echo "ERROR: --version is required" >&2; exit 2; }
test -n "$OUTPUT" || { echo "ERROR: --output is required" >&2; exit 2; }

if [[ -z "$SHA256" ]]; then
    test -f "$DMG" || { echo "ERROR: pass --sha256 or an existing --dmg file" >&2; exit 1; }
    SHA256="$(shasum -a 256 "$DMG" | awk '{print $1}')"
fi

mkdir -p "$(dirname "$OUTPUT")"
cat > "$OUTPUT" <<RUBY
cask "aim" do
  version "$VERSION"
  sha256 "$SHA256"

  url "https://github.com/nd7-dev/aim/releases/download/v#{version}/Aim-#{version}-arm64.dmg",
      verified: "github.com/nd7-dev/aim/"
  name "Aim"
  desc "Native Metal macOS workspace for running AI coding agents"
  homepage "https://nd7.dev/aim"

  livecheck do
    url "https://nd7.dev/aim/appcast.xml"
    strategy :sparkle, &:short_version
  end

  auto_updates true
  depends_on arch: :arm64
  depends_on macos: ">= :tahoe"

  app "Aim.app"
  binary "#{appdir}/Aim.app/Contents/Resources/bin/aim"
  binary "#{appdir}/Aim.app/Contents/MacOS/nd7"

  zap trash: [
    "~/.config/aim",
    "~/.nd7",
    "~/Library/Application Support/dev.nd7.aim",
    "~/Library/Caches/dev.nd7.aim",
    "~/Library/Preferences/dev.nd7.aim.plist",
    "~/Library/Saved Application State/dev.nd7.aim.savedState",
  ]
end
RUBY

echo "Wrote Homebrew cask to $OUTPUT (version=$VERSION sha256=$SHA256)"
