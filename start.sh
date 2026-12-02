#!/usr/bin/env bash
#
# start.sh — launch call-transcribe (worker → api → web).
#
# Reads configuration from ./.env (created by ./setup.sh) and branches on
# RUN_MODE (default: local):
#
#   local   native background processes on 127.0.0.1 only:
#             worker  uvicorn worker.server:app         http://127.0.0.1:${WORKER_PORT}
#             api     node api/dist/main.js             http://127.0.0.1:${API_PORT}
#             web     corepack pnpm@<pin> --dir web start  http://127.0.0.1:${WEB_PORT}
#           Logs:     .data/logs/{worker,api,web}.log (truncated on each start)
#           Pidfiles: .data/run/{worker,api,web}.pid
#           Health-wait timeout: 60s per service (override with HEALTH_TIMEOUT).
#           ENGINE=cuda: cuBLAS/cuDNN pip-wheel dirs inside worker/.venv are
#           exported via LD_LIBRARY_PATH for the worker process.
#
#   docker  `docker compose up -d`, then waits for
#           http://127.0.0.1:${WEB_PORT}/api/health
#           (timeout: DOCKER_HEALTH_TIMEOUT, default 300s).
#
# Stop everything with ./stop.sh.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

log()  { printf '\033[1m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
die()  { printf '\033[31mstart.sh: %s\033[0m\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
[[ -f .env ]] || die "no .env found — run ./setup.sh first to configure the project"
set -a
# shellcheck source=/dev/null
source .env
set +a

RUN_MODE="${RUN_MODE:-local}"
WEB_PORT="${WEB_PORT:-3000}"

# Privacy: the only intended outbound traffic is public model weights.
# Disable Hugging Face / Next.js telemetry for every service started here.
export HF_HUB_DISABLE_TELEMETRY=1
export NEXT_TELEMETRY_DISABLED=1

# ---------------------------------------------------------------------------
# Docker mode: compose owns the process lifecycle; no pidfiles here.
# ---------------------------------------------------------------------------
if [[ "$RUN_MODE" == "docker" ]]; then
  DOCKER_HEALTH_TIMEOUT="${DOCKER_HEALTH_TIMEOUT:-300}"
  command -v docker >/dev/null 2>&1 || die "docker CLI not found — run ./setup.sh (RUN_MODE=docker) first"
  docker info >/dev/null 2>&1 || die "docker daemon is unreachable — start Docker first (macOS: open Docker Desktop; Linux: sudo systemctl start docker)"

  log "Run mode: docker — starting containers (docker compose up -d)"
  docker compose up -d

  url="http://127.0.0.1:${WEB_PORT}/api/health"
  log "Waiting for ${url} (up to ${DOCKER_HEALTH_TIMEOUT}s) ..."
  deadline=$(( $(date +%s) + DOCKER_HEALTH_TIMEOUT ))
  until curl -fsS -m 3 -o /dev/null "$url" 2>/dev/null; do
    if (( $(date +%s) >= deadline )); then
      echo
      docker compose ps >&2 || true
      die "services did not become healthy within ${DOCKER_HEALTH_TIMEOUT}s — inspect: docker compose logs --tail 50"
    fi
    sleep 3
  done

  echo
  log "All services are up (docker)."
  info "Open the app:  http://127.0.0.1:${WEB_PORT}"
  info "Logs: docker compose logs -f worker   Stop: ./stop.sh"
  exit 0
fi

# ---------------------------------------------------------------------------
# Local mode
# ---------------------------------------------------------------------------
API_PORT="${API_PORT:-3001}"
WORKER_PORT="${WORKER_PORT:-8765}"
# Fallbacks mirror worker/app.py: MLX only on Apple Silicon macOS, and the
# per-engine default model size (setup.sh always writes both into .env).
if [[ -z "${ENGINE:-}" ]]; then
  if [[ "$(uname -s)" == "Darwin" && "$(uname -m)" == "arm64" ]]; then ENGINE="mlx"; else ENGINE="cpu"; fi
fi
if [[ -z "${MODEL_SIZE:-}" ]]; then
  if [[ "$ENGINE" == "mlx" ]]; then MODEL_SIZE="large-v3-turbo"; else MODEL_SIZE="small"; fi
fi
WHISPER_LANGUAGE="${WHISPER_LANGUAGE:-ru}"
WORK_DIR="${WORK_DIR:-$ROOT/.data/jobs}"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-60}"

RUN_DIR="$ROOT/.data/run"
LOG_DIR="$ROOT/.data/logs"
mkdir -p "$RUN_DIR" "$LOG_DIR" "$WORK_DIR"

# ---------------------------------------------------------------------------
# Precondition checks
# ---------------------------------------------------------------------------
have() { command -v "$1" >/dev/null 2>&1; }

[[ -x worker/.venv/bin/python ]] || die "worker/.venv missing — run ./setup.sh first"
[[ -f api/dist/main.js ]]        || die "api/dist/main.js missing — run ./setup.sh first"
[[ -d web/.next ]]               || die "web/.next missing — run ./setup.sh first"
have node || die "node not found on PATH"

# pnpm runner: bare `pnpm`/corepack shims can refuse the packageManager pin in
# web/package.json (pnpm@10.18.1), so invoke corepack explicitly with the
# pinned version (same approach as setup.sh).
export COREPACK_ENABLE_DOWNLOAD_PROMPT=0
if have corepack; then
  PNPM_VERSION="$(node -p "require('./web/package.json').packageManager?.split('@')[1] ?? ''" 2>/dev/null || true)"
  [[ -n "${PNPM_VERSION:-}" ]] || PNPM_VERSION="10.18.1"
  PNPM=(corepack "pnpm@${PNPM_VERSION}")
elif have pnpm; then
  PNPM=(pnpm)
else
  die "neither corepack nor pnpm available"
fi

# CUDA engine (Linux + NVIDIA): cuBLAS/cuDNN come from pip wheels inside the
# venv; NVIDIA's torch build does not locate them without LD_LIBRARY_PATH.
if [[ "$ENGINE" == "cuda" ]]; then
  NVIDIA_LIB_PATHS="$("$ROOT/worker/.venv/bin/python" -c "import glob; print(':'.join(glob.glob('$ROOT/worker/.venv/lib/python*/site-packages/nvidia/cublas/lib') + glob.glob('$ROOT/worker/.venv/lib/python*/site-packages/nvidia/cudnn/lib')))" 2>/dev/null || true)"
  if [[ -n "$NVIDIA_LIB_PATHS" ]]; then
    export LD_LIBRARY_PATH="${NVIDIA_LIB_PATHS}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
    info "cuda: LD_LIBRARY_PATH -> ${NVIDIA_LIB_PATHS}"
  else
    info "cuda: no nvidia cublas/cudnn lib dirs found in the venv; relying on system libraries"
  fi
fi

# Refuse to double-start: a live pidfile means the service is already running.
for svc in worker api web; do
  pidfile="$RUN_DIR/$svc.pid"
  [[ -f "$pidfile" ]] || continue
  pid="$(cat "$pidfile")"
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
    die "$svc is already running (pid $pid). Use ./stop.sh first."
  fi
  info "removing stale pidfile for $svc (pid $pid not running)"
  rm -f "$pidfile"
done

# ---------------------------------------------------------------------------
# Launch helpers
# ---------------------------------------------------------------------------
# kill_tree <pid> <signal>: signal the whole descendant tree (pnpm spawns
# next-server as a grandchild; TERM to the pnpm pid alone would orphan it).
kill_tree() {
  local pid="$1" sig="${2:-TERM}" child
  for child in $(pgrep -P "$pid" 2>/dev/null || true); do
    kill_tree "$child" "$sig"
  done
  kill "-$sig" "$pid" 2>/dev/null || true
}

start_svc() { # start_svc <name> <command...> ; cwd must be $ROOT
  local name="$1"; shift
  log "Starting $name ..."
  "$@" > "$LOG_DIR/$name.log" 2>&1 &
  echo $! > "$RUN_DIR/$name.pid"
  info "$name: pid $(cat "$RUN_DIR/$name.pid"), log $LOG_DIR/$name.log"
}

# wait_http <name> <url> : poll until HTTP 2xx (curl -f) or failure. Fails fast
# if the recorded process dies. On failure, tails the log, stops everything
# this script started (via stop.sh — all pidfiles are from this run) and exits.
wait_http() {
  local name="$1" url="$2"
  local pid logfile deadline
  pid="$(cat "$RUN_DIR/$name.pid")"
  logfile="$LOG_DIR/$name.log"
  deadline=$(( $(date +%s) + HEALTH_TIMEOUT ))
  until curl -fsS -m 2 -o /dev/null "$url" 2>/dev/null; do
    if ! kill -0 "$pid" 2>/dev/null; then
      echo
      printf '\033[31m%s exited before becoming healthy. Last 40 log lines (%s):\033[0m\n' "$name" "$logfile" >&2
      tail -n 40 "$logfile" >&2 || true
      info "stopping services started by this run ..."
      "$ROOT/stop.sh" >/dev/null 2>&1 || true
      exit 1
    fi
    if (( $(date +%s) >= deadline )); then
      echo
      printf '\033[31m%s did not answer %s within %ss. Last 40 log lines (%s):\033[0m\n' "$name" "$url" "$HEALTH_TIMEOUT" "$logfile" >&2
      tail -n 40 "$logfile" >&2 || true
      info "stopping services started by this run ..."
      "$ROOT/stop.sh" >/dev/null 2>&1 || true
      exit 1
    fi
    sleep 1
  done
  info "$name healthy at $url"
}

# ---------------------------------------------------------------------------
# Start services (worker first: api proxies to it; web proxies to api)
# ---------------------------------------------------------------------------
start_svc worker \
  env ENGINE="$ENGINE" MODEL_SIZE="$MODEL_SIZE" WHISPER_LANGUAGE="$WHISPER_LANGUAGE" WORK_DIR="$WORK_DIR" \
  "$ROOT/worker/.venv/bin/python" -m uvicorn worker.server:app --host 127.0.0.1 --port "$WORKER_PORT"
wait_http worker "http://127.0.0.1:$WORKER_PORT/health"

start_svc api \
  env PORT="$API_PORT" HOST=127.0.0.1 \
      WORKER_URL="http://127.0.0.1:$WORKER_PORT" \
      WEB_ORIGIN="http://127.0.0.1:$WEB_PORT" \
  node "$ROOT/api/dist/main.js"
wait_http api "http://127.0.0.1:$API_PORT/health"

start_svc web "${PNPM[@]}" --dir "$ROOT/web" start --port "$WEB_PORT" --hostname 127.0.0.1
wait_http web "http://127.0.0.1:$WEB_PORT/"

echo
log "All services are up."
info "Open the app:  http://127.0.0.1:$WEB_PORT"
info "Logs: $LOG_DIR/{worker,api,web}.log   Stop: ./stop.sh"
