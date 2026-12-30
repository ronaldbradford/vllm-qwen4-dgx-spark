#!/bin/bash
# Start the vLLM container (detached) and the usage dashboard, then wait until ready.
#   ./start.sh             # start both
#   ./start.sh --build     # rebuild the image first (needed after a git pull)
#   ./start.sh --stop      # stop both
# Any run.sh setting still applies, e.g. GPU_MEM_UTIL=0.70 ./start.sh
# SPARK_HOST is the name you type in the browser (default: this machine's name).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
NAME="${NAME:-qwen4}"
PORT="${PORT:-8000}"
DASHBOARD_PORT="${DASHBOARD_PORT:-8080}"
DASHBOARD_BIND="${DASHBOARD_BIND:-0.0.0.0}"
READY_TIMEOUT="${READY_TIMEOUT:-900}"
SPARK_HOST="$(printf '%s' "${SPARK_HOST:-$(hostname -s)}" | tr '[:upper:]' '[:lower:]')"
PID_FILE="$HERE/logs/dashboard.pid"
ORIGIN="http://$SPARK_HOST:$DASHBOARD_PORT"

stop_dashboard() {
  [[ -f "$PID_FILE" ]] || return 0
  local pid
  pid="$(cat "$PID_FILE")"
  # only kill the process if it is still the web server we started
  if ps -p "$pid" -o args= 2>/dev/null | grep -q 'http\.server'; then kill "$pid"; fi
  rm -f "$PID_FILE"
}

dashboard_up() {
  curl -fs --max-time 2 "http://127.0.0.1:$DASHBOARD_PORT/" 2>/dev/null | grep 'vLLM usage dashboard' >/dev/null
}

start_dashboard() {
  if dashboard_up; then echo "dashboard already running on port $DASHBOARD_PORT"; return; fi
  mkdir -p "$HERE/logs"
  nohup python3 -m http.server "$DASHBOARD_PORT" --bind "$DASHBOARD_BIND" -d "$HERE/dashboard" \
    >"$HERE/logs/dashboard.log" 2>&1 &
  echo $! >"$PID_FILE"
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    if dashboard_up; then return; fi
    sleep 0.5
  done
  echo "dashboard did not start; see $HERE/logs/dashboard.log" >&2
  exit 1
}

wait_for_vllm() {
  echo "waiting for vLLM on port $PORT (takes a few minutes)..."
  local deadline=$((SECONDS + READY_TIMEOUT))
  until curl -fs --max-time 2 "http://127.0.0.1:$PORT/v1/models" >/dev/null 2>&1; do
    if [[ "$(docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null)" != "true" ]]; then
      echo "container '$NAME' stopped; see: docker logs $NAME" >&2
      exit 1
    fi
    if ((SECONDS >= deadline)); then
      echo "not ready after ${READY_TIMEOUT}s; follow with: docker logs -f $NAME" >&2
      exit 1
    fi
    sleep 5
  done
}

if [[ "${1:-}" == "--stop" ]]; then
  stop_dashboard
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  echo "stopped"
  exit 0
fi

export VLLM_USE_RUST_FRONTEND="${VLLM_USE_RUST_FRONTEND:-0}"
if [[ -z "${ALLOWED_ORIGINS:-}" ]]; then
  ALLOWED_ORIGINS="[\"$ORIGIN\",\"http://localhost:$DASHBOARD_PORT\"]"
fi
export ALLOWED_ORIGINS NAME PORT

start_dashboard
"$HERE/run-fast.sh" -d "$@"
wait_for_vllm

# an image built before ALLOWED_ORIGINS existed ignores it without any error
if ! curl -fs --max-time 5 -D - -o /dev/null -H "Origin: $ORIGIN" "http://127.0.0.1:$PORT/metrics" |
    grep -i '^access-control-allow-origin' >/dev/null; then
  echo "warning: vLLM does not allow $ORIGIN, so live charts will fail. Try: ./start.sh --build" >&2
fi

echo "ready"
echo "  dashboard: $ORIGIN"
echo "  vLLM API:  http://$SPARK_HOST:$PORT"
