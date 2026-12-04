#!/bin/sh
set -eu

sudo /bin/launchctl bootout system/com.sidecar-x264.watch-unlock 2>/dev/null || true
sudo rm -f /Library/LaunchDaemons/com.sidecar-x264.watch-unlock.plist \
           /usr/local/libexec/watch-unlock-agent.sh \
           /usr/local/lib/watch_unlock_bt_patch.dylib

console_user=$(/usr/bin/stat -f '%Su' /dev/console 2>/dev/null || echo "")
if test -n "$console_user" && test "$console_user" != "root"; then
    sudo -u "$console_user" defaults delete com.apple.sharingd phoneAutoUnlockSkipRanging 2>/dev/null || true
    sudo -u "$console_user" defaults delete com.apple.sharingd DisableRanging 2>/dev/null || true
    sudo -u "$console_user" killall sharingd 2>/dev/null || true
fi

sudo /bin/launchctl kickstart -k system/com.apple.bluetoothd 2>/dev/null || true

echo "Uninstalled com.sidecar-x264.watch-unlock and restored stock bluetoothd/sharingd."
