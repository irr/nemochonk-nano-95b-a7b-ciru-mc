#!/usr/bin/env bash
#
# Start ciruai/Mistral-5-Nano-95B-A7B-Ciru-MASTERCLASS (Loom package) on 0.0.0.0:8000.
#
# Everything runs inside a local virtualenv (./.venv) created on first run.
# The model is downloaded (resumable) with `hf`, then served by the patched
# `+ciru.5` engine wheel shipped inside the package. Nothing is installed
# globally.
#
# Requirements:
#   - Linux x86-64, glibc >= 2.39, Python >= 3.12 (with venv/pip)
#   - AMD Strix Halo (gfx1151); ~55 GB free disk for the full package
#
# Overridable environment variables:
#   HOST=0.0.0.0 PORT=8000 MODEL_DIR=./mistral5-nano-masterclass VENV_DIR=./.venv
#   PRESET=masterclass-dsa-mtp2-1m-c8
#   MEMORY_BYTES=104000000000 DEVICE='amdgpu://?completion_spin_ns=4294967295'
#   REQUEST_BODY_BYTES=67108864
#   HRX_LOOM_VERSION=0.3.0 ENGINE_VERSION=0.3.0+ciru.5 FORCE_DOWNLOAD=1
#   REQUEST_LOGS=1 (0 disables request telemetry on stdout)
#   LOG_FILE=<path> (optional: persist server stdout to a file; default console only)
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VENV_DIR="${VENV_DIR:-$SCRIPT_DIR/.venv}"
MODEL_REPO="${MODEL_REPO:-ciruai/Mistral-5-Nano-95B-A7B-Ciru-MASTERCLASS}"
MODEL_DIR="${MODEL_DIR:-$SCRIPT_DIR/mistral5-nano-masterclass}"
LOG_FILE="${LOG_FILE:-}"
REQUEST_LOGS="${REQUEST_LOGS:-1}"
HOST="${HOST:-0.0.0.0}"
PORT="${PORT:-8000}"
# Reach the server through the address it actually listens on. A wildcard bind
# (0.0.0.0 / ::) is reached via loopback; a specific bind must use that host.
case "$HOST" in
  0.0.0.0|::|'[::]') CONNECT_HOST="127.0.0.1" ;;
  \[*\]) CONNECT_HOST="$HOST" ;;
  *:*) CONNECT_HOST="[$HOST]" ;;
  *) CONNECT_HOST="$HOST" ;;
esac
BASE_URL="${BASE_URL:-http://$CONNECT_HOST:$PORT}"
PRESET="${PRESET:-masterclass-dsa-mtp2-1m-c8}"
MEMORY_BYTES="${MEMORY_BYTES:-104000000000}"
POOL_BACKING="${POOL_BACKING:-elastic}"
REQUEST_BODY_BYTES="${REQUEST_BODY_BYTES:-67108864}"
DEVICE="${DEVICE:-amdgpu://?completion_spin_ns=4294967295}"
HRX_LOOM_VERSION="${HRX_LOOM_VERSION:-0.3.0}"
ENGINE_VERSION="${ENGINE_VERSION:-0.3.0+ciru.5}"
WHEEL="$MODEL_DIR/engine/hrx_loom-${ENGINE_VERSION}-py3-none-manylinux_2_39_x86_64.whl"
BASE_STAMP="$VENV_DIR/.hrx-loom-${HRX_LOOM_VERSION}-base"
MARKER="$MODEL_DIR/.download-complete"

log()  { printf '[run.sh] %s\n' "$*"; }
die()  { printf '[run.sh] ERROR: %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- preflight --
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 12) else 1)' 2>/dev/null \
  || die "Python >= 3.12 is required (found: $(python3 --version 2>&1 || echo none))."

if [ ! -x "$VENV_DIR/bin/activate" ]; then
  python3 -m venv --help >/dev/null 2>&1 \
    || die "python3 venv support is missing. Install it (e.g. 'sudo apt install python3-venv')."
fi

glibc="$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{print $2}')"
if [ -n "$glibc" ] && [ "$(printf '%s\n' 2.39 "$glibc" | sort -V | head -n1)" != "2.39" ]; then
  log "WARNING: glibc $glibc detected; the Loom wheel needs glibc >= 2.39 (Ubuntu 24.04+)."
fi

if [ "$REQUEST_LOGS" = "1" ] && ! command -v curl >/dev/null 2>&1; then
  log "WARNING: curl not found; disabling request logs (REQUEST_LOGS=0)."
  REQUEST_LOGS=0
fi

# -------------------------------------------------------------------- venv --
if [ ! -x "$VENV_DIR/bin/activate" ]; then
  log "Creating virtualenv in $VENV_DIR..."
  python3 -m venv "$VENV_DIR"
fi
# shellcheck disable=SC1091
. "$VENV_DIR/bin/activate"

if [ ! -f "$BASE_STAMP" ] || ! command -v loom-serve >/dev/null 2>&1; then
  log "Installing hrx-loom[hf]==${HRX_LOOM_VERSION}, huggingface_hub and hf_xet..."
  python -m pip install "hrx-loom[hf]==${HRX_LOOM_VERSION}" huggingface_hub hf_xet
  touch "$BASE_STAMP"
else
  log "Base runtime already installed in $VENV_DIR."
fi

# ----------------------------------------------------------------- download --
model_present() {
  [ -f "$MODEL_DIR/model.json" ] &&
  [ -f "$MODEL_DIR/tokenizer.json" ] &&
  [ -f "$MODEL_DIR/parameter/nemochonk-base.safetensors" ] &&
  [ -f "$MODEL_DIR/parameter/nemochonk-mx.safetensors" ] &&
  [ -f "$MODEL_DIR/parameter/nemochonk-masterclass-v2-dense.safetensors" ] &&
  [ -f "$MODEL_DIR/parameter/nemochonk-phead128k-g4.safetensors" ] &&
  [ -f "$MODEL_DIR/parameter/nemochonk-vision.safetensors" ] &&
  [ -f "$WHEEL" ]
}

if [ "${FORCE_DOWNLOAD:-0}" != "1" ] && model_present && [ -f "$MARKER" ]; then
  log "Model already present in $MODEL_DIR (set FORCE_DOWNLOAD=1 to re-check)."
else
  mkdir -p "$MODEL_DIR"
  parent="$(dirname "$MODEL_DIR")"
  free_kb="$(df -Pk "$parent" | awk 'NR==2 {print $4}')"
  need_kb=$((55 * 1024 * 1024))
  if [ -n "$free_kb" ] && [ "$free_kb" -lt "$need_kb" ]; then
    log "WARNING: only $((free_kb / 1024 / 1024)) GiB free in $parent; the package needs ~55 GiB."
  fi

  log "Checking/downloading $MODEL_REPO with hf (resumable)..."
  hf download "$MODEL_REPO" --local-dir "$MODEL_DIR" --max-workers 8

  model_present || die "download finished but expected model files are missing in $MODEL_DIR."
  touch "$MARKER"
  log "Download complete."
fi

# ------------------------------------------------------- patched engine -----
# Must happen AFTER the base install above, otherwise pip would overwrite the
# Ciru-patched runtime with the stock 0.3.0 wheel.
[ -f "$WHEEL" ] || die "patched engine wheel not found: $WHEEL"
log "Installing patched Ciru engine wheel..."
python -m pip install --force-reinstall --no-deps "$WHEEL"

# -------------------------------------------------------------------- serve --
if [ -n "$LOG_FILE" ]; then
  mkdir -p "$(dirname "$LOG_FILE")"
  log "Server output will also be written to $LOG_FILE"
fi

FOLLOWER_PID=""
cleanup() {
  trap - EXIT INT TERM
  if [ -n "$FOLLOWER_PID" ]; then
    kill "$FOLLOWER_PID" 2>/dev/null || true
    if command -v pkill >/dev/null 2>&1; then
      pkill -TERM -P "$FOLLOWER_PID" 2>/dev/null || true
    fi
    wait "$FOLLOWER_PID" 2>/dev/null || true
  fi
}

# loom-serve has no stdout access log: request events are model-scoped
# telemetry. Follow them by default and print only request_* events to stdout.
follow_requests() {
  local model="${MODEL:-}"
  while [ -z "$model" ]; do
    model="$(curl -sS --fail -m 2 "$BASE_URL/v1/models" 2>/dev/null |
      python3 -c 'import json, sys
try:
    data = json.load(sys.stdin).get("data") or []
    print(data[0]["id"] if data else "")
except Exception:
    print("")' 2>/dev/null || true)"
    [ -n "$model" ] || sleep 1
  done
  printf '[run.sh] Request logs enabled for %s\n' "$model"
  curl -sS -N --fail "$BASE_URL/logz/stream" -H "X-Loom-Model: $model" |
    sed -u -n 's/^data: //p' |
    grep --line-buffered -E '"event":"request_(begin|stats|end)"' |
    sed -u 's/^/[req] /'
}

if [ "$REQUEST_LOGS" = "1" ]; then
  follow_requests &
  FOLLOWER_PID=$!
  trap cleanup EXIT INT TERM
else
  log "Request logs disabled (REQUEST_LOGS=0)."
fi

serve() {
  cd "$MODEL_DIR"
  loom-serve --model=./model.json \
    "--preset=${PRESET}" \
    "--device=${DEVICE}" \
    "--memory_bytes=${MEMORY_BYTES}" \
    "--pool_backing=${POOL_BACKING}" \
    "--request_body_bytes=${REQUEST_BODY_BYTES}" \
    "--listen=${HOST}:${PORT}" \
    --heartbeat_ms=1000
}

log "Starting loom-serve on ${HOST}:${PORT} (preset: ${PRESET}, device: ${DEVICE})"
if [ -n "$LOG_FILE" ]; then
  serve 2>&1 | tee -a "$LOG_FILE"
else
  serve 2>&1
fi
