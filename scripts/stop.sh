#!/usr/bin/env bash
# Stop talknest services however they were started: stop the systemd unit,
# drop the tmux window, then free the port. Each step is a no-op for a
# service that is not running that way, so one command covers services
# started by scripts/start.sh, by tmux, or by hand.
#
# Usage: scripts/stop.sh [asr|tts|llm|web ...]   (default: every service)
#
# Exits non-zero when a port, or a process spawned by its listener, is
# still held afterwards.
#
# The unit comes first on purpose: killing the listener of a running unit
# would only trigger its Restart=on-failure and race the restart for the
# port.
set -uo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/services.sh
. "$SCRIPT_DIR/lib/services.sh"

# Resolve the names through the shared table, which rejects an unknown
# one. It used to be reported as stopped: tn_stop_script printed nothing,
# so the loop ran an empty command word, `|| true` swallowed the
# "command not found", and the run still ended with "<name> stopped" and
# exit 0.
tn_resolve_services "$@" || exit 2
SERVICES=("${TN_REQUESTED[@]}")

# Reverse of the start order: the orchestrator goes first, so no new
# session is handed to a backend whose port is about to be freed.
ORDER=()
for (( i = ${#SERVICES[@]} - 1; i >= 0; i-- )); do
    ORDER+=("${SERVICES[i]}")
done
SERVICES=("${ORDER[@]}")

tn_stop_systemd_units "${SERVICES[@]}"

if command -v tmux >/dev/null 2>&1; then
    SESSION="${TALKNEST_SESSION:-talknest}"
    if tmux has-session -t "$SESSION" 2>/dev/null; then
        for name in "${SERVICES[@]}"; do
            tmux kill-window -t "$SESSION:$name" 2>/dev/null || true
        done
    fi
fi

FAILED=()
for name in "${SERVICES[@]}"; do
    if "$(tn_stop_script "$name")"; then
        tn_log "$name stopped"
    else
        FAILED+=("$name")
    fi
done
if [ "${#FAILED[@]}" -gt 0 ]; then
    tn_log "ERROR: could not stop: ${FAILED[*]}" >&2
    exit 1
fi
