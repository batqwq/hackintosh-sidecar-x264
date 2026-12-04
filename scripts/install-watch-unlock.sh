#!/bin/sh
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DYLIB_SRC="$ROOT/build/watch_unlock_bt_patch.dylib"
DYLIB_DST="/usr/local/lib/watch_unlock_bt_patch.dylib"
AGENT_SRC="$ROOT/scripts/watch-unlock-agent.sh"
AGENT_DST="/usr/local/libexec/watch-unlock-agent.sh"
PLIST_SRC="$ROOT/scripts/com.sidecar-x264.watch-unlock.plist"
PLIST_DST="/Library/LaunchDaemons/com.sidecar-x264.watch-unlock.plist"

if test ! -f "$DYLIB_SRC"; then
    echo "Missing $DYLIB_SRC — run 'make' first." >&2
    exit 1
fi

console_user=$(/usr/bin/stat -f '%Su' /dev/console 2>/dev/null || echo "")
if test -z "$console_user" || test "$console_user" = "root"; then
    echo "No logged-in console user detected; skipping com.apple.sharingd defaults." >&2
else
    echo "Configuring sharingd ranging-skip defaults for user '$console_user':"
    echo "  phoneAutoUnlockSkipRanging = YES"
    echo "  DisableRanging = YES"
    echo "Note: This skips Wi-Fi 802.11az/FTM physical-distance ranging; Watch unlock"
    echo "      remains gated by wrist/unlock state, BLE encryption, and AKS crypto."
    sudo -u "$console_user" defaults write com.apple.sharingd phoneAutoUnlockSkipRanging -bool YES
    sudo -u "$console_user" defaults write com.apple.sharingd DisableRanging -bool YES
    sudo -u "$console_user" killall sharingd 2>/dev/null || true
fi

sudo mkdir -p /usr/local/lib /usr/local/libexec
sudo install -m 0755 "$DYLIB_SRC" "$DYLIB_DST"
sudo install -m 0755 "$AGENT_SRC" "$AGENT_DST"
sudo install -m 0644 "$PLIST_SRC" "$PLIST_DST"

sudo /bin/launchctl bootout system/com.sidecar-x264.watch-unlock 2>/dev/null || true
sudo /bin/launchctl bootstrap system "$PLIST_DST"
sudo /bin/launchctl kickstart -k system/com.sidecar-x264.watch-unlock

echo "Installed $DYLIB_DST and started system/com.sidecar-x264.watch-unlock."
