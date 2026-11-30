#!/bin/sh
set -eu

sudo /bin/launchctl bootout system/com.sidecar-x264.agent 2>/dev/null || true
sudo rm -f /Library/LaunchDaemons/com.sidecar-x264.agent.plist \
           /usr/local/libexec/sidecar-patch-agent.sh \
           /usr/local/lib/sidecar_x264_patch.dylib

uid=$(/usr/bin/stat -f '%u' /dev/console 2>/dev/null || echo "")
if test -n "$uid" && test "$uid" -gt 0 2>/dev/null; then
    for label in com.apple.videoconference.camera com.apple.sidecar-display-agent com.apple.sidecar-relay; do
        /bin/launchctl kickstart -k "gui/${uid}/${label}" 2>/dev/null || true
    done
fi

echo "Uninstalled com.sidecar-x264.agent and restarted stock Sidecar daemons."
