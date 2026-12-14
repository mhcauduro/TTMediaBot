#!/bin/bash
set -euo pipefail

# YouTube responses can exceed Node's default 16 KiB response-header limit
# (e.g. m.youtube.com sends many large Set-Cookie headers). Raising the limit
# globally keeps the built-in fetch used by youtubei.js from failing with
# UND_ERR_HEADERS_OVERFLOW.
export NODE_OPTIONS="--max-http-header-size=1048576 ${NODE_OPTIONS:-}"

POT_PROVIDER_PORT=${POT_PROVIDER_PORT:-4416}
YOUTUBE_BRIDGE_PORT=${YOUTUBE_BRIDGE_PORT:-4417}
export POT_PROVIDER_URL=${POT_PROVIDER_URL:-http://127.0.0.1:${POT_PROVIDER_PORT}/get_pot}
export YOUTUBE_BRIDGE_HOST=${YOUTUBE_BRIDGE_HOST:-127.0.0.1}
export YOUTUBE_BRIDGE_PORT
export TTMEDIABOT_BOTS_ROOT=${TTMEDIABOT_BOTS_ROOT:-/bots}

# Both processes are supervised here: if one crashes (the PO-token provider can
# be killed under load), only that process is restarted instead of taking the
# whole container — and every bot's playback — down with it. A process that dies
# again right after starting backs off up to a minute so a broken build does not
# spin at full speed.
STABLE_UPTIME_SECONDS=60
POT_FAILS=0
BRIDGE_FAILS=0
POT_STARTED_AT=0
BRIDGE_STARTED_AT=0

POT_PID=""
BRIDGE_PID=""
RUNNING=1

start_pot() {
    POT_STARTED_AT=$(date +%s)
    node /opt/bgutil-provider/server/build/main.js --port "$POT_PROVIDER_PORT" &
    POT_PID=$!
}

start_bridge() {
    BRIDGE_STARTED_AT=$(date +%s)
    node /home/ttbot/TTMediaBot/youtube_bridge/server.mjs &
    BRIDGE_PID=$!
}

next_restart_delay() {
    # $1 = consecutive failures; 3s, 6s, 9s ... capped at 60s
    local delay=$((3 * $1))
    [ "$delay" -gt 60 ] && delay=60
    echo "$delay"
}

wait_for_signal_safe() {
    # Backgrounded sleep so a TERM/INT trap runs immediately instead of after
    # the whole delay.
    sleep "$1" &
    wait $! 2>/dev/null || true
}

cleanup() {
    [ -n "$BRIDGE_PID" ] && kill "$BRIDGE_PID" 2>/dev/null || true
    [ -n "$POT_PID" ] && kill "$POT_PID" 2>/dev/null || true
    wait "$BRIDGE_PID" "$POT_PID" 2>/dev/null || true
}

shutdown() {
    RUNNING=0
}

trap shutdown INT TERM
trap cleanup EXIT

start_pot
start_bridge

while [ "$RUNNING" = 1 ]; do
    if ! kill -0 "$POT_PID" 2>/dev/null; then
        wait "$POT_PID" 2>/dev/null || true
        if [ $(( $(date +%s) - POT_STARTED_AT )) -ge "$STABLE_UPTIME_SECONDS" ]; then
            POT_FAILS=0
        fi
        POT_FAILS=$((POT_FAILS + 1))
        DELAY=$(next_restart_delay "$POT_FAILS")
        echo "[youtube-services] POT provider exited; restarting in ${DELAY}s (consecutive failures: ${POT_FAILS})" >&2
        wait_for_signal_safe "$DELAY"
        [ "$RUNNING" = 1 ] || break
        start_pot
    fi
    if ! kill -0 "$BRIDGE_PID" 2>/dev/null; then
        wait "$BRIDGE_PID" 2>/dev/null || true
        if [ $(( $(date +%s) - BRIDGE_STARTED_AT )) -ge "$STABLE_UPTIME_SECONDS" ]; then
            BRIDGE_FAILS=0
        fi
        BRIDGE_FAILS=$((BRIDGE_FAILS + 1))
        DELAY=$(next_restart_delay "$BRIDGE_FAILS")
        echo "[youtube-services] bridge exited; restarting in ${DELAY}s (consecutive failures: ${BRIDGE_FAILS})" >&2
        wait_for_signal_safe "$DELAY"
        [ "$RUNNING" = 1 ] || break
        start_bridge
    fi
    wait_for_signal_safe 2
done
