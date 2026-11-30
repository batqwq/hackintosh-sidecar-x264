#!/bin/sh
set -eu

DYLIB="/usr/local/lib/sidecar_x264_patch.dylib"
LOG="/var/log/sidecar-x264-agent.log"

logmsg() {
    printf '[%s] %s\n' "$(/bin/date '+%Y-%m-%d %H:%M:%S')" "$1" >>"$LOG"
}

if test ! -r "$DYLIB"; then
    logmsg "missing $DYLIB; exiting"
    exit 0
fi

if test -n "$(/bin/launchctl getenv DYLD_INSERT_LIBRARIES || true)"; then
    logmsg "global DYLD_INSERT_LIBRARIES is non-empty; refusing"
    exit 1
fi

console_uid() {
    /usr/bin/stat -f '%u' /dev/console 2>/dev/null || echo ""
}

service_pid() {
    /usr/bin/awk '/^[[:space:]]*pid = / { print $3; exit }'
}

ensure_service() {
    uid="$1"
    label="$2"
    plist="$3"
    svc="gui/${uid}/${label}"

    state=$(/bin/launchctl print "$svc" 2>/dev/null) || {
        /bin/launchctl bootstrap "gui/${uid}" "$plist" >/dev/null 2>&1 || return 0
        state=$(/bin/launchctl print "$svc" 2>/dev/null) || return 0
    }
    pid=$(printf '%s\n' "$state" | service_pid)
    if test -n "$pid"; then
        if /usr/bin/vmmap -w "$pid" 2>/dev/null | /usr/bin/grep -Fq "$DYLIB"; then
            return 0
        fi
    fi

    rc=0
    /bin/launchctl debug "$svc" --environment "DYLD_INSERT_LIBRARIES=$DYLIB" >/dev/null 2>&1 || rc=$?
    if test "$rc" -ne 0 && test "$rc" -ne 37; then
        logmsg "$svc launchctl debug failed rc=$rc"
        return 0
    fi
    if test -n "$pid"; then
        /bin/launchctl kickstart -k "$svc" >/dev/null 2>&1 && \
            logmsg "$svc restarted unpatched pid $pid"
    fi
}

while :; do
    uid=$(console_uid)
    if test -n "$uid" && test "$uid" -gt 0 2>/dev/null; then
        ensure_service "$uid" "com.apple.videoconference.camera" "/System/Library/LaunchAgents/com.apple.avconferenced.plist"
        ensure_service "$uid" "com.apple.sidecar-display-agent" "/System/Library/LaunchAgents/com.apple.sidecar-hid-relay.plist"
        ensure_service "$uid" "com.apple.sidecar-relay" "/System/Library/LaunchAgents/com.apple.sidecar-relay.plist"
    fi
    /bin/sleep 10
done
