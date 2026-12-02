#!/usr/bin/env bash
#
# stop.sh — stop call-transcribe services started by ./start.sh.
#
# Reads RUN_MODE from ./.env (default: local):
#   local   reads pidfiles from .data/run/, sends SIGTERM to each process tree,
#           waits up to ~10s per service, escalates to SIGKILL, removes pidfiles.
#   docker  runs `docker compose down` (never -v: the model-cache volume with
#           downloaded weights is preserved).
#
# Idempotent: safe to run when nothing is running; exit code is always 0.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"
RUN_DIR="$ROOT/.data/run"

RUN_MODE="local"
if [[ -f .env ]]; then
  set -a
  # shellcheck source=/dev/null
  source .env
  set +a
  RUN_MODE="${RUN_MODE:-local}"
fi

if [[ "$RUN_MODE" == "docker" ]]; then
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    echo "==> Stopping containers (docker compose down; the model-cache volume is preserved)"
    docker compose down || echo "    docker compose down reported an error"
    echo "All services stopped."
  else
    echo "==> Docker daemon unreachable — no containers to stop."
  fi
  exit 0
fi

# kill_tree <pid> <signal>: signal descendants first (pnpm spawns next-server
# as a grandchild; TERM to the pnpm pid alone would orphan it).
kill_tree() {
  local pid="$1" sig="${2:-TERM}" child
  for child in $(pgrep -P "$pid" 2>/dev/null || true); do
    kill_tree "$child" "$sig"
  done
  kill "-$sig" "$pid" 2>/dev/null || true
}

alive() { kill -0 "$1" 2>/dev/null; }

stopped_any=0
# Stop in reverse dependency order: web, api, worker.
for svc in web api worker; do
  pidfile="$RUN_DIR/$svc.pid"
  [[ -f "$pidfile" ]] || continue
  pid="$(cat "$pidfile")"
  if [[ -z "$pid" ]] || ! alive "$pid"; then
    echo "==> $svc not running (removing stale pidfile)"
    rm -f "$pidfile"
    continue
  fi

  echo "==> Stopping $svc (pid $pid) ..."
  kill_tree "$pid" TERM

  # Wait up to ~10s for graceful exit, then escalate to SIGKILL.
  for _ in $(seq 1 20); do
    alive "$pid" || break
    sleep 0.5
  done
  if alive "$pid"; then
    echo "    $svc did not exit after SIGTERM; sending SIGKILL"
    kill_tree "$pid" KILL
  fi
  rm -f "$pidfile"
  stopped_any=1
done

if [[ "$stopped_any" == "1" ]]; then
  echo "All services stopped."
else
  echo "No services were running."
fi
