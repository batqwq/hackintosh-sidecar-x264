#!/bin/sh
set -eu

DYLIB="/usr/local/lib/watch_unlock_bt_patch.dylib"
LOG="/var/log/sidecar-x264-watch-unlock.log"
BT_SERVICE="${WATCH_UNLOCK_BT_SERVICE:-system/com.apple.bluetoothd}"
BT_PLIST="${WATCH_UNLOCK_BT_PLIST:-/System/Library/LaunchDaemons/com.apple.bluetoothd.plist}"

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

service_pid() {
    /usr/bin/awk '/^[[:space:]]*pid = / { print $3; exit }'
}

ensure_bluetoothd() {
    state=$(/bin/launchctl print "$BT_SERVICE" 2>/dev/null) || {
        if test -f "$BT_PLIST"; then
            /bin/launchctl bootstrap system "$BT_PLIST" >/dev/null 2>&1 || return 0
            state=$(/bin/launchctl print "$BT_SERVICE" 2>/dev/null) || return 0
        else
            return 0
        fi
    }

    pid=$(printf '%s\n' "$state" | service_pid)
    if test -n "$pid"; then
        if /usr/bin/vmmap -w "$pid" 2>/dev/null | /usr/bin/grep -Fq "$DYLIB"; then
            return 0
        fi
    fi

    rc=0
    /bin/launchctl debug "$BT_SERVICE" --environment "DYLD_INSERT_LIBRARIES=$DYLIB" >/dev/null 2>&1 || rc=$?
    if test "$rc" -ne 0 && test "$rc" -ne 37; then
        logmsg "$BT_SERVICE launchctl debug failed rc=$rc"
        return 0
    fi

    if test -n "$pid"; then
        /bin/launchctl kickstart -k "$BT_SERVICE" >/dev/null 2>&1 && \
            logmsg "$BT_SERVICE restarted unpatched pid $pid"
    fi
}

while :; do
    ensure_bluetoothd
    /bin/sleep 10
done
