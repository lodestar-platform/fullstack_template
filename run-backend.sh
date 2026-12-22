#!/usr/bin/env bash
# your-service-name — adaptable service template (see wiki/getting-started.md)
# =============================================
# Backend Runner (FastAPI)
# =============================================
# Behavior:
# - Creates/uses a local venv (.venv)
# - Loads .env if present
# - Runs the database migrations before serving (the app never migrates itself)
# - Developer launcher: the same launcher as the image, `python -m your_service_name.backend.serve`
#   (Uvicorn with hot reload by default, BACKEND_RELOAD=false to turn it off; serves the metrics on METRICS_PORT)
# ---------------------------------------------
# Usage: run-backend.sh [--host ADDRESS]   (from any directory: it works from the repository root)
#   --host ADDRESS   the address to listen on (default 127.0.0.1; 0.0.0.0 listens on all interfaces)
# Env (via .env or defaults):
#   APP="your_service_name.backend.main:app"
#   BACKEND_BIND / BACKEND_HOST   the address; the order is --host, then BACKEND_BIND, then BACKEND_HOST, then 127.0.0.1
#   BACKEND_PORT=8000
#   CUDA_VISIBLE_DEVICES (optional; unset by default)
# =============================================
# If not running under bash (e.g., /bin/sh), re-exec with bash.
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
set -euo pipefail

# Every path below is relative to the repository root, wherever the script is run from.
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

host_flag=""
host_value() {
  [ -n "$1" ] || {
    echo "run-backend.sh: --host needs a value (try --help)" >&2; exit 2
  }
  host_flag="$1"
}
while [ "$#" -gt 0 ]; do
  case "$1" in
    --host=*) host_value "${1#--host=}" ;;
    --host)
      [ "$#" -ge 2 ] || {
        echo "run-backend.sh: --host needs a value (try --help)" >&2; exit 2
      }
      host_value "$2"; shift
      ;;
    -h | --help)
      sed -n '/^# Usage:/,/^#   BACKEND_BIND/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0
      ;;
  esac
  shift
done

echo "Starting Backend..."
echo "=========================================="

# --- venv bootstrap: the locked dependencies (uv.lock), once ---
if [ ! -f ".venv/.deps_installed" ]; then
  echo "Installing the locked dependencies..."
  # the pinned uv (scripts/tools.sh install uv) when present, else the one on PATH
  if [ -x .tools/bin/uv ]; then PATH="${PWD}/.tools/bin:${PATH}"; fi
  uv sync --locked
  touch .venv/.deps_installed
fi

# --- load .env if present ---
if [ -f ".env" ]; then
  set -a
  # shellcheck source=/dev/null
  . ./.env
  set +a
fi

# --- config defaults ---
API_VERSION="${API_VERSION:-v1}"
BACKEND_ENTRY="${BACKEND_ENTRY:-your_service_name.backend.main:app}"
BACKEND_HOST="${BACKEND_HOST:-127.0.0.1}"
BACKEND_BIND="${host_flag:-${BACKEND_BIND:-${BACKEND_HOST}}}"
BACKEND_PORT="${BACKEND_PORT:-8000}"

# Optional GPU env (don't force on non-GPU hosts)
export CUDA_VISIBLE_DEVICES="${CUDA_VISIBLE_DEVICES:-}"

# --- activate venv ---
echo "Activating virtual environment..."
# shellcheck disable=SC1091
source .venv/bin/activate

# The app does not migrate at startup: bring the database to head first (a no-op when current).
echo "Applying database migrations..."
python -m your_service_name.backend.db.run_migrations

echo "Host: ${BACKEND_BIND} | Port: ${BACKEND_PORT} | Metrics: ${METRICS_PORT:-9102}"

echo "▶️  Starting backend (the serve module) at http://localhost:${BACKEND_PORT}"
echo "🔗 API base : http://localhost:${BACKEND_PORT}/api/${API_VERSION}"
echo "🔗 Docs     : http://localhost:${BACKEND_PORT}/api/docs"
echo "🔗 Health   : http://localhost:${BACKEND_PORT}/api/${API_VERSION}/health"
echo "Press Ctrl+C to stop the server (hot reload: ${BACKEND_RELOAD:-true})"

# The same launcher as the image (python -m your_service_name.backend.serve): the fixed Uvicorn
# options, the graceful timeout and the Prometheus metrics server (METRICS_PORT). It reads its
# settings from the environment.
# Hot reload is on by default here (a developer option of the serve module; BACKEND_RELOAD=false
# turns it off; the module refuses it when ENV is production).
BACKEND_RELOAD="${BACKEND_RELOAD:-true}"
export BACKEND_ENTRY BACKEND_PORT BACKEND_RELOAD
export BACKEND_BIND
exec python -m your_service_name.backend.serve
