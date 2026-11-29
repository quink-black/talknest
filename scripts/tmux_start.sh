#!/usr/bin/env bash
# Start talknest services in one tmux session, one window per service.
# scripts/start.sh starts the same services without tmux; this helper is
# here when you want each one in its own window.
#
# The service scripts themselves know nothing about tmux: each one just
# runs its service in the foreground, so it can equally be started from a
# plain shell, systemd, or a container entrypoint. This helper and
# scripts/start.sh are the only places that decide how those processes are
# supervised, and both share the tables in scripts/lib/services.sh.
#
# Usage: scripts/tmux_start.sh [asr|tts|llm|web ...]
# No argument starts every service and waits for each to answer on its
# health URL before starting the next; LLM comes last so llama.cpp -fit
# sees the VRAM that ASR and TTS already took. Re-running a service
# replaces its window. Only the session named by TALKNEST_SESSION is ever
# touched -- other sessions and the tmux server are left alone.
set -euo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/services.sh
. "$SCRIPT_DIR/lib/services.sh"

SESSION="${TALKNEST_SESSION:-talknest}"

# Whatever order the names were typed in, the services start in the
# dependency order, and an unknown name is rejected, exactly as in
# scripts/start.sh: -fit sizes the LLM offload to the VRAM that is free
# when the LLM starts, so the LLM has to come after ASR and TTS.
tn_resolve_services "$@" || exit 2
tn_add_dependents
SERVICES=("${TN_REQUESTED[@]}")

# A tmux window closes as soon as the service pipeline exits, so the
# window's existence, not a PID, says whether the service is still coming
# up. This overrides the PID check in lib/services.sh. A here-string
# rather than a pipe: under `set -o pipefail`, grep -q exiting early can
# otherwise make a live window look dead.
tn_service_alive() {
    local name="$1" windows
    windows="$(tmux list-windows -t "$SESSION" -F '#{window_name}' 2>/dev/null || true)"
    grep -qx "$name" <<< "$windows"
}

# A tmux window inherits the tmux server's environment, not the caller's,
# so overrides given on the command line would be dropped whenever the
# session already exists. The list is the tunable prefixes plus the few
# standalone names a service script reads; a variable outside it has to
# come from local.env, which every service sources for itself.
TMUX_ENV=()
while IFS='=' read -r name value; do
    TMUX_ENV+=( -e "$name=$value" )
# The three names without a prefix are anchored to `=`, so a variable
# that merely starts with one of them is not forwarded by accident.
done < <(env | grep -E '^(TALKNEST_|ASR_|TTS_|LLM_|TN9B_|QWEN38_|TLS_|RUN_QWEN38=|HF_HOME=|PYTORCH_CUDA_ALLOC_CONF=)' || true)

tn_check_gpu "${SERVICES[@]}" || exit 1

# Every service about to be started is stopped first, all of them before
# the first one starts, as in scripts/start.sh: a running instance would
# otherwise still hold its VRAM while the services before it in the order
# size their pools. stop.sh closes the services' windows in this session,
# frees their ports whoever started them, and stops their systemd units.
# Only the services being started are stopped: replacing one window must
# not pull the others down.
if ! "$SCRIPT_DIR/stop.sh" "${SERVICES[@]}" >/dev/null; then
    tn_log "ERROR: nothing was started, because a running instance could not be stopped" >&2
    exit 1
fi

start_one() {
    local name="$1" script log cmd
    script="$(tn_start_script "$name")"
    if [ ! -x "$script" ]; then
        tn_log "ERROR: $script is missing or not executable" >&2
        return 1
    fi

    log="$(tn_log_path "$name")"
    cmd="'$script' 2>&1 | tee '$log'"
    if ! tmux has-session -t "$SESSION" 2>/dev/null; then
        tmux new-session -d -s "$SESSION" -n "$name" -c "$REPO_ROOT" \
            "${TMUX_ENV[@]}" "$cmd"
    else
        tmux new-window -t "$SESSION" -n "$name" -c "$REPO_ROOT" \
            "${TMUX_ENV[@]}" "$cmd"
    fi
    tn_log "$SESSION:$name <- $script (log: $log)"
    tn_wait_ready "$name"
}

# Block until the service answers, so the next one starts against the
# memory the previous one actually took. A service that never comes up
# stops the sequence instead: continuing would hand the LLM an empty card.
for name in "${SERVICES[@]}"; do
    start_one "$name" || exit 1
done
echo "[tmux_start] attach with: tmux attach -t $SESSION"
