#!/usr/bin/env bash
# Start ASR on the ASR port (the one after the orchestrator's; see
# scripts/ports.sh), in the foreground.
#
# ASR_BACKEND picks the runtime:
#   vllm      Qwen3-ASR-1.7B through vLLM. CUDA only: vLLM has no Metal
#             backend, so this is unavailable on Apple Silicon.
#   llamacpp  the same recogniser as a GGUF through llama.cpp, which
#             covers macOS. scripts/llama_qwen3_asr.sh holds the details.
#
# vLLM backend: ASR_GPU_UTIL bounds the pool vLLM grabs for weights plus
# KV cache; on a 12G card it has to leave room for the LLM and TTS.
#
# Prefers qwen-asr-serve, which registers Qwen3ASR with the vLLM model
# registry before delegating to `vllm serve`, and falls back to plain
# vllm. MAX_JOBS=4 bounds flashinfer JIT ninja parallelism (unbounded JIT
# OOM-killed the dev host on 2026-08-20).
set -euo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname -- "$(dirname -- "$SCRIPT_DIR")")"
# shellcheck source=../../scripts/ports.sh
. "$REPO_ROOT/scripts/ports.sh"

ASR_BACKEND="${ASR_BACKEND:-vllm}"
case "$ASR_BACKEND" in
    llamacpp)
        exec "$REPO_ROOT/scripts/llama_qwen3_asr.sh"
        ;;
    vllm)
        ;;
    *)
        echo "[start_asr] ERROR: ASR_BACKEND must be vllm or llamacpp, got '$ASR_BACKEND'." >&2
        exit 1
        ;;
esac

# The venv is machine-local (it holds vLLM), so it comes from local.env;
# ASR_BIN can point at a specific binary instead.
ASR_VENV="${ASR_VENV:-}"
MODEL_ROOT="${TALKNEST_MODEL_ROOT:-$(dirname -- "$REPO_ROOT")/model}"
ASR_MODEL="${ASR_MODEL:-$MODEL_ROOT/Qwen3-ASR-1.7B}"
# Fraction of *total* VRAM, so it needs retuning per card: on a 12G card
# 0.50 leaves bf16 weights a KV cache of ~7500 tokens. The smallest pool
# that still starts is set by ASR_MAX_LEN below.
ASR_GPU_UTIL="${ASR_GPU_UTIL:-0.50}"
# Longest request, in tokens. vLLM refuses to start unless the KV cache
# left in the pool holds one request of this length, and that cache is
# what remains after weights and activations, which moves with whatever
# else allocates on the card while vLLM profiles. An utterance is capped
# at 20 s (vad.max_speech_ms in server/config.yaml) and Qwen3-ASR spends
# 13 audio tokens per second, so a request stays under 500 tokens with
# its prompt and transcript; a longer limit only narrows the margin.
ASR_MAX_LEN="${ASR_MAX_LEN:-2048}"
# Batching bounds the activation peak vLLM profiles for; voice duty is one
# short utterance at a time, so the defaults only waste VRAM.
ASR_MAX_BATCHED="${ASR_MAX_BATCHED:-2048}"
ASR_MAX_SEQS="${ASR_MAX_SEQS:-2}"
# Quantization of the weights, e.g. fp8 to halve them and hand the freed
# VRAM to the LLM; unset keeps the checkpoint's own dtype. Weights are
# only half of the pool, so pair it with a lower ASR_GPU_UTIL to
# actually free memory.
ASR_QUANT="${ASR_QUANT:-}"

ASR_BIN="${ASR_BIN:-}"
if [ -z "$ASR_BIN" ] && [ -n "$ASR_VENV" ]; then
    for cand in "$ASR_VENV/bin/qwen-asr-serve" "$ASR_VENV/bin/vllm"; do
        if [ -x "$cand" ]; then
            ASR_BIN="$cand"
            break
        fi
    done
fi
if [ -z "$ASR_BIN" ]; then
    echo "[start_asr] ERROR: no qwen-asr-serve or vllm in ${ASR_VENV:-<unset venv>}." >&2
    echo "[start_asr] Set ASR_VENV (or ASR_BIN) in local.env." >&2
    exit 1
fi

# qwen-asr-serve injects the "serve" subcommand itself.
case "$(basename -- "$ASR_BIN")" in
    qwen-asr-serve) ASR_CMD=("$ASR_BIN" "$ASR_MODEL") ;;
    *) ASR_CMD=("$ASR_BIN" serve "$ASR_MODEL") ;;
esac

export MAX_JOBS="${MAX_JOBS:-4}"
export HF_HOME="${HF_HOME:-$MODEL_ROOT/.cache/hf}"
ARGS=(
    --served-model-name Qwen3-ASR-1.7B --host 127.0.0.1 --port "$ASR_PORT"
    --max-model-len "$ASR_MAX_LEN" --gpu-memory-utilization "$ASR_GPU_UTIL"
    --max-num-batched-tokens "$ASR_MAX_BATCHED" --max-num-seqs "$ASR_MAX_SEQS"
)
if [ -n "$ASR_QUANT" ]; then
    ARGS+=( --quantization "$ASR_QUANT" )
fi
exec "${ASR_CMD[@]}" "${ARGS[@]}"
