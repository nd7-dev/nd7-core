#!/usr/bin/env bash
# Install build/Aim.app into /Applications/Aim.app, refresh the Aim Menu Bar
# LaunchAgent, and launch the newly installed Aim.app.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_APP="$ROOT_DIR/build/Aim.app"
DEST_APP="/Applications/Aim.app"
DO_BUILD=0
RESTART_DAEMON=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --build) DO_BUILD=1; shift ;;
        --restart-daemon) RESTART_DAEMON=1; shift ;;
        -h|--help)
            cat <<'USAGE'
Usage: scripts/install-aim-app.sh [options]
  --build           rebuild build/Aim.app via scripts/build-aim-app.sh first
  --restart-daemon  gracefully restart aimd after install (sessions are saved & restored automatically)
USAGE
            exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [[ "$DO_BUILD" -eq 1 ]]; then
    "$ROOT_DIR/scripts/build-aim-app.sh"
fi

if [[ ! -d "$SRC_APP" ]]; then
    echo "Missing $SRC_APP — run ./scripts/build-aim-app.sh first (or pass --build)." >&2
    exit 1
fi

NEW_VER="$(defaults read "$SRC_APP/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo unknown)"
echo "Installing Aim $NEW_VER -> $DEST_APP"

# 1. Gracefully quit any running Aim.app GUI.
if pgrep -x Aim >/dev/null 2>&1; then
    osascript -e 'tell application "Aim" to quit' >/dev/null 2>&1 || true
    for _ in $(seq 1 30); do
        pgrep -x Aim >/dev/null 2>&1 || break
        sleep 0.15
    done
fi

# 2. Unload any existing Aim Menu Bar helper so launchd picks up the new bundle.
UID_NUM="$(id -u)"
launchctl bootout "gui/$UID_NUM/dev.nd7.aim.menubar" >/dev/null 2>&1 || true

# 3. Optionally stop any running aimd (or legacy nd7d) so the new aimd binary starts fresh.
if [[ "$RESTART_DAEMON" -eq 1 ]]; then
    if [[ -x "$DEST_APP/Contents/Resources/bin/aim" ]]; then
        "$DEST_APP/Contents/Resources/bin/aim" server stop >/dev/null 2>&1 || true
    elif [[ -x "$DEST_APP/Contents/MacOS/nd7" ]]; then
        "$DEST_APP/Contents/MacOS/nd7" server stop >/dev/null 2>&1 || true
    fi
    # Clean up any legacy launchd job from before the nd7d -> aimd rename.
    for label in $(launchctl list | awk '$3 ~ /^dev\.nd7\.(nd7d|aimd)\./ { print $3 }'); do
        launchctl bootout "gui/$UID_NUM/$label" >/dev/null 2>&1 || true
    done
    sleep 0.3
fi

# 4. Replace /Applications/Aim.app preserving codesign and bundle metadata.
rm -rf "$DEST_APP"
ditto "$SRC_APP" "$DEST_APP"
xattr -dr com.apple.quarantine "$DEST_APP" >/dev/null 2>&1 || true

# 5. Refresh ~/.local/bin symlinks (if ~/.local/bin exists) so `aim`, `aimd`,
#    `nd7`, and `nd7-exec` resolve cleanly without exposing Contents/MacOS/Aim.
if [[ -d "$HOME/.local/bin" ]]; then
    ln -sf "$DEST_APP/Contents/Resources/bin/aim" "$HOME/.local/bin/aim"
    ln -sf "$DEST_APP/Contents/MacOS/aimd" "$HOME/.local/bin/aimd"
    ln -sf "$DEST_APP/Contents/MacOS/nd7" "$HOME/.local/bin/nd7"
    ln -sf "$DEST_APP/Contents/MacOS/nd7-exec" "$HOME/.local/bin/nd7-exec"
    if [[ -L "$HOME/.local/bin/nd7d" ]]; then
        rm -f "$HOME/.local/bin/nd7d"
    fi
fi

# 6. Launch the new Aim.app (auto-bootstraps aimd + Aim Menu Bar via launchd).
open "$DEST_APP"
sleep 1.2

echo "Installed Aim $NEW_VER at $DEST_APP."
echo "Active launchd jobs:"
launchctl list | grep "dev\.nd7\." || echo "  (none yet — give Aim a second to finish launching)"
