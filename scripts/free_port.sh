#!/usr/bin/env bash
# Kill whatever listens on a TCP port, together with every process it
# spawned, and report whether they let go.
#
#   free_port.sh <port>
#
# Exits non-zero when the port is still held afterwards, or when one of
# the killed processes is still alive. The stop_*.sh scripts share this so
# the lookup lives in one place.
#
# The listener is not always the process that holds the resources: vLLM's
# VLLM::EngineCore child owns the GPU memory but not the socket. Killing
# only the API server reparents the engine to init, where it keeps its
# VRAM until someone kills it by hand, and the next start of the service
# then finds the card full.
#
# Linux `fuser -k PORT/tcp` would be the obvious tool, but macOS also
# ships a fuser -- a Perl script that rejects both -k and PORT/tcp --
# so a `command -v fuser` guard passes there and then kills nothing
# while reporting success. lsof exists on both and answers the same
# question, so it does the lookup here. When lsof is missing the port
# owner cannot be found at all, and saying so beats a false "freed".
set -u

PORT="${1:?usage: free_port.sh <port>}"

if ! command -v lsof >/dev/null 2>&1; then
    echo "[free_port] ERROR: lsof is required to find who holds $PORT" >&2
    exit 1
fi

# PIDs listening on the port, one per line.
listeners() {
    lsof -nP -iTCP:"$PORT" -sTCP:LISTEN -t 2>/dev/null
}

# Every descendant of the given PIDs, one per line. It has to be collected
# before the kill: a child whose parent is gone is reparented and no
# longer found this way.
descendants() {
    local pid child
    for pid in "$@"; do
        for child in $(pgrep -P "$pid" 2>/dev/null); do
            printf '%s\n' "$child"
            descendants "$child"
        done
    done
}

# The given PIDs that are still running. A zombie is not listed: it holds
# no memory and only waits for its parent to reap it.
alive() {
    local pid
    for pid in "$@"; do
        case "$(ps -o stat= -p "$pid" 2>/dev/null | tr -d ' ')" in
            ''|Z*) ;;
            *) printf '%s\n' "$pid" ;;
        esac
    done
}

victims=""
pids="$(listeners)"
if [ -n "$pids" ]; then
    # shellcheck disable=SC2086 # word splitting is the point here
    victims="$pids $(descendants $pids)"
    # SIGKILL, matching what fuser -k sent: these are servers being
    # recycled, not ones being asked to drain.
    # shellcheck disable=SC2086
    kill -9 $victims 2>/dev/null || true
    # GPU memory is only returned once the process has exited, and the
    # caller usually starts a service on that memory next.
    tries=0
    # shellcheck disable=SC2086
    while [ -n "$(alive $victims)" ] && [ "$tries" -lt 20 ]; do
        sleep 0.5
        tries=$((tries + 1))
    done
fi

if [ -n "$(listeners)" ]; then
    echo "[free_port] WARNING: something still listens on $PORT" >&2
    exit 1
fi
# shellcheck disable=SC2086
left="$(alive $victims | tr '\n' ' ')"
if [ -n "$left" ]; then
    echo "[free_port] WARNING: port $PORT is free but pid(s) ${left% } survived SIGKILL" >&2
    exit 1
fi
echo "[free_port] port $PORT free"
