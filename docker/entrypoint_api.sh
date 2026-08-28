#!/usr/bin/env bash

# Entrypoint for the API-only image (Dockerfile.api). Starts api/ragflow_server.py,
# and optionally task executor workers in the same container (--workers=N). The
# slim image carries the venv and the deepdoc ONNX weights, so the standard
# parsers work in-process; what it lacks vs the full image -- tika (legacy
# .doc / .ppt fallback), texlive, chrome -- degrades with a warning instead of
# breaking. No nginx, no data sync. Those still live in full-image containers
# if you need them.

set -e

echo "Start RAGFlow API server, version: "
cat /ragflow/VERSION

# -----------------------------------------------------------------------------
# Usage and command-line argument parsing
# -----------------------------------------------------------------------------
function usage() {
    echo "Usage: $0 [--init-superuser] [--skip-db-init] [--enable-mcpserver] [--workers=<num>]"
    echo
    echo "  --init-superuser                Initializes the superuser."
    echo "  --skip-db-init                  Skips table creation (for extra replicas)."
    echo "  --enable-mcpserver              Enables the MCP server alongside the API server."
    echo "  --workers=<num>                 Also run <num> task executor(s) in this container"
    echo "                                  (default 0 -- executor duties stay external)."
    echo
    echo "Examples:"
    echo "  $0"
    echo "  $0 --skip-db-init"
    echo "  $0 --enable-mcpserver --mcp-host=0.0.0.0"
    echo "  $0 --workers=1"
    exit 1
}

INIT_SUPERUSER_ARGS="" # Default to not initialize superuser
SKIP_DB_INIT=${SKIP_DB_INIT:-0}
ENABLE_MCP_SERVER=0
WORKERS=0

MCP_HOST="127.0.0.1"
MCP_PORT=9382
MCP_BASE_URL="http://127.0.0.1:9380"
MCP_SCRIPT_PATH="/ragflow/mcp/server/server.py"
MCP_MODE="self-host"
MCP_HOST_API_KEY=""
MCP_TRANSPORT_SSE_FLAG="--transport-sse-enabled"
MCP_TRANSPORT_STREAMABLE_HTTP_FLAG="--transport-streamable-http-enabled"
MCP_JSON_RESPONSE_FLAG="--json-response"

# Parse arguments
for arg in "$@"; do
  case $arg in
    --init-superuser)
      INIT_SUPERUSER_ARGS="--init-superuser"
      shift
      ;;
    --skip-db-init)
      SKIP_DB_INIT=1
      shift
      ;;
    --enable-mcpserver)
      ENABLE_MCP_SERVER=1
      shift
      ;;
    --workers=*)
      WORKERS="${arg#*=}"
      shift
      ;;
    --mcp-host=*)
      MCP_HOST="${arg#*=}"
      shift
      ;;
    --mcp-port=*)
      MCP_PORT="${arg#*=}"
      shift
      ;;
    --mcp-base-url=*)
      MCP_BASE_URL="${arg#*=}"
      shift
      ;;
    --mcp-mode=*)
      MCP_MODE="${arg#*=}"
      shift
      ;;
    --mcp-host-api-key=*)
      MCP_HOST_API_KEY="${arg#*=}"
      shift
      ;;
    --mcp-script-path=*)
      MCP_SCRIPT_PATH="${arg#*=}"
      shift
      ;;
    --no-transport-sse-enabled)
      MCP_TRANSPORT_SSE_FLAG="--no-transport-sse-enabled"
      shift
      ;;
    --no-transport-streamable-http-enabled)
      MCP_TRANSPORT_STREAMABLE_HTTP_FLAG="--no-transport-streamable-http-enabled"
      shift
      ;;
    --no-json-response)
      MCP_JSON_RESPONSE_FLAG="--no-json-response"
      shift
      ;;
    *)
      usage
      ;;
  esac
done

# -----------------------------------------------------------------------------
# Replace env variables in the service_conf.yaml file
# (kept byte-for-byte in sync with docker/entrypoint.sh)
# -----------------------------------------------------------------------------
CONF_DIR="/ragflow/conf"
TEMPLATE_FILE="${CONF_DIR}/service_conf.yaml.template"
CONF_FILE="${CONF_DIR}/service_conf.yaml"

rm -f "${CONF_FILE}"
DEF_ENV_VALUE_PATTERN="\$\{([^:]+):-([^}]+)\}"
while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ DEF_ENV_VALUE_PATTERN ]]; then
        varname="${BASH_REMATCH[1]}"
        default="${BASH_REMATCH[2]}"

        if [ -n "${!varname}" ]; then
            eval "echo \"$line"\" >> "${CONF_FILE}"
        else
            echo "$line" | sed -E "s/\\\$\{[^:]+:-([^}]+)\}/\1/g" >> "${CONF_FILE}"
        fi
    else
        eval "echo \"$line\"" >> "${CONF_FILE}"
    fi
done < "${TEMPLATE_FILE}"

export LD_LIBRARY_PATH="/usr/lib/x86_64-linux-gnu/"
PY=python3

# -----------------------------------------------------------------------------
# Function(s)
# -----------------------------------------------------------------------------

function ensure_db_init() {
    if [[ "${SKIP_DB_INIT}" -eq 1 ]]; then
        echo "Skipping database table initialization."
        return 0
    fi
    echo "Initializing database tables..."
    "$PY" -c "from api.db.db_models import init_database_tables as init_web_db; init_web_db()"
    echo "Database tables initialized."
}

function start_mcp_server() {
    echo "Starting MCP Server on ${MCP_HOST}:${MCP_PORT} with base URL ${MCP_BASE_URL}..."
    "$PY" "${MCP_SCRIPT_PATH}" \
        --host="${MCP_HOST}" \
        --port="${MCP_PORT}" \
        --base-url="${MCP_BASE_URL}" \
        --mode="${MCP_MODE}" \
        --api-key="${MCP_HOST_API_KEY}" \
        "${MCP_TRANSPORT_SSE_FLAG}" \
        "${MCP_TRANSPORT_STREAMABLE_HTTP_FLAG}" \
        "${MCP_JSON_RESPONSE_FLAG}" &
}

# Mirrors task_exe() in docker/entrypoint.sh: one while-true loop per worker so
# a crashed executor restarts without taking the API server down. No jemalloc
# LD_PRELOAD -- the slim image does not ship it; parsing-heavy tenants should
# stay on full-image executor containers instead. Docker container hostnames
# are short and unique, so they serve as the host id in the consumer name.
function start_task_executors() {
    local host_id
    host_id="$(hostname)"
    if [[ ${#host_id} -gt 32 ]]; then
        host_id="$(echo -n "${host_id}" | md5sum | cut -d' ' -f1)"
    fi
    for (( i=0; i<WORKERS; i++ ))
    do
        echo "Starting task executor ${host_id}_${i}..."
        (
            while true; do
                "$PY" rag/svr/task_executor.py "${host_id}_${i}"
                sleep 1
            done
        ) &
    done
}

# -----------------------------------------------------------------------------
# Start the API server
# -----------------------------------------------------------------------------
ensure_db_init

if [[ "${ENABLE_MCP_SERVER}" -eq 1 ]]; then
    start_mcp_server
fi

if [[ "${WORKERS}" -gt 0 ]]; then
    start_task_executors
fi

# exec, so the server owns PID 1: signals reach it and a crash exits the
# container instead of being papered over by a retry loop. Executor workers are
# children of this shell-turned-server: they stop with the container, and any
# in-flight task is recovered from the Redis pending list after restart.
echo "Starting RAGFlow python server..."
exec "$PY" api/ragflow_server.py ${INIT_SUPERUSER_ARGS}
