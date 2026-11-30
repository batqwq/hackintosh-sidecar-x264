#!/bin/sh
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DYLIB_SRC="$ROOT/build/sidecar_x264_patch.dylib"
DYLIB_DST="/usr/local/lib/sidecar_x264_patch.dylib"
AGENT_SRC="$ROOT/scripts/sidecar-patch-agent.sh"
AGENT_DST="/usr/local/libexec/sidecar-patch-agent.sh"
PLIST_SRC="$ROOT/scripts/com.sidecar-x264.agent.plist"
PLIST_DST="/Library/LaunchDaemons/com.sidecar-x264.agent.plist"

if test ! -f "$DYLIB_SRC"; then
    echo "Missing $DYLIB_SRC — run 'make' first." >&2
    exit 1
fi

sudo mkdir -p /usr/local/lib /usr/local/libexec
sudo install -m 0755 "$DYLIB_SRC" "$DYLIB_DST"
sudo install -m 0755 "$AGENT_SRC" "$AGENT_DST"
sudo install -m 0644 "$PLIST_SRC" "$PLIST_DST"

sudo /bin/launchctl bootout system/com.sidecar-x264.agent 2>/dev/null || true
sudo /bin/launchctl bootstrap system "$PLIST_DST"
sudo /bin/launchctl kickstart -k system/com.sidecar-x264.agent

echo "Installed $DYLIB_DST and started system/com.sidecar-x264.agent."
