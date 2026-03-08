#!/usr/bin/env bash
# macOS: Run the OpenClaw gateway in a rootless Podman container.
# Runs as your current user — no sudo or admin rights required.
# Requires a running Podman Machine (set up via setup-podman-mac.sh).
#
# Usage:
#   ./scripts/run-openclaw-podman-mac.sh launch           # Start gateway (detached)
#   ./scripts/run-openclaw-podman-mac.sh launch setup      # Onboarding wizard (interactive)
#
# On Linux (dedicated openclaw user), use scripts/run-openclaw-podman.sh instead.
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "This script targets macOS. On Linux, use scripts/run-openclaw-podman.sh instead." >&2
  exit 1
fi

CURRENT_HOME="${HOME:-/Users/$(id -un)}"
CONFIG_DIR="${OPENCLAW_CONFIG_DIR:-$CURRENT_HOME/.openclaw}"
ENV_FILE="${OPENCLAW_PODMAN_ENV:-$CONFIG_DIR/.env}"
WORKSPACE_DIR="${OPENCLAW_WORKSPACE_DIR:-$CONFIG_DIR/workspace}"
CONTAINER_NAME="${OPENCLAW_PODMAN_CONTAINER:-openclaw}"
OPENCLAW_IMAGE="${OPENCLAW_PODMAN_IMAGE:-openclaw:local}"
PODMAN_PULL="${OPENCLAW_PODMAN_PULL:-never}"
HOST_GATEWAY_PORT="${OPENCLAW_PODMAN_GATEWAY_HOST_PORT:-${OPENCLAW_GATEWAY_PORT:-18789}}"
HOST_BRIDGE_PORT="${OPENCLAW_PODMAN_BRIDGE_HOST_PORT:-${OPENCLAW_BRIDGE_PORT:-18790}}"

# Keep gateway local-only by default; set OPENCLAW_GATEWAY_BIND=lan to expose on LAN.
# Evaluated after sourcing ENV_FILE so settings in .env take effect.
GATEWAY_BIND_DEFAULT=loopback

upsert_env_var() {
  local file="$1" key="$2" value="$3"
  local tmp
  tmp="$(mktemp)"
  if [[ -f "$file" ]]; then
    awk -v k="$key" -v v="$value" '
      BEGIN { found = 0 }
      $0 ~ ("^" k "=") { print k "=" v; found = 1; next }
      { print }
      END { if (!found) print k "=" v }
    ' "$file" >"$tmp"
  else
    printf '%s=%s\n' "$key" "$value" >"$tmp"
  fi
  mv "$tmp" "$file"
  chmod 600 "$file" 2>/dev/null || true
}

generate_token_hex_32() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 32; return 0
  fi
  if command -v python3 >/dev/null 2>&1; then
    python3 -c "import secrets; print(secrets.token_hex(32))"; return 0
  fi
  echo "Missing dependency: need openssl or python3 to generate OPENCLAW_GATEWAY_TOKEN." >&2
  exit 1
}

# Require podman
if ! command -v podman >/dev/null 2>&1; then
  echo "podman not found. Install with: brew install podman" >&2
  exit 1
fi

# Ensure Podman Machine is running before attempting any container operations.
# On macOS all containers run inside a Podman Machine Linux VM.
ensure_machine_running() {
  local running
  running="$(podman machine list --format '{{.Running}}' 2>/dev/null | grep -ci "true" || true)"
  if [[ "$running" -eq 0 ]]; then
    local machine_count
    machine_count="$(podman machine list --format '{{.Name}}' 2>/dev/null | wc -l | tr -d ' ')"
    if [[ "$machine_count" -eq 0 ]]; then
      echo "No Podman Machine found. Run setup-podman-mac.sh first." >&2
      exit 1
    fi
    echo "Podman Machine is not running. Starting it now..." >&2
    podman machine start
  fi
}

# Handle "launch" subcommand
if [[ "${1:-}" == "launch" ]]; then
  shift
  ensure_machine_running
  # Fall through to container run with remaining args (e.g. "setup")
fi

# ---------------------------------------------------------------------------
# Prepare config and workspace
# ---------------------------------------------------------------------------
mkdir -p "$CONFIG_DIR" "$WORKSPACE_DIR"
mkdir -p "$CONFIG_DIR/canvas" "$CONFIG_DIR/cron"
chmod 700 "$CONFIG_DIR" 2>/dev/null || true

if [[ -f "$ENV_FILE" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "$ENV_FILE" 2>/dev/null || true
  set +a
fi

# Evaluated after sourcing ENV_FILE so OPENCLAW_GATEWAY_BIND in .env is respected.
GATEWAY_BIND="${OPENCLAW_GATEWAY_BIND:-$GATEWAY_BIND_DEFAULT}"

if [[ -z "${OPENCLAW_GATEWAY_TOKEN:-}" ]]; then
  export OPENCLAW_GATEWAY_TOKEN="$(generate_token_hex_32)"
  mkdir -p "$(dirname "$ENV_FILE")"
  upsert_env_var "$ENV_FILE" "OPENCLAW_GATEWAY_TOKEN" "$OPENCLAW_GATEWAY_TOKEN"
  echo "Generated OPENCLAW_GATEWAY_TOKEN and wrote it to $ENV_FILE." >&2
fi

# Minimal openclaw.json so the gateway starts without running the wizard.
CONFIG_JSON="$CONFIG_DIR/openclaw.json"
if [[ ! -f "$CONFIG_JSON" ]]; then
  echo '{ gateway: { mode: "local" } }' >"$CONFIG_JSON"
  chmod 600 "$CONFIG_JSON" 2>/dev/null || true
  echo "Created $CONFIG_JSON (minimal gateway.mode=local)." >&2
fi

# ---------------------------------------------------------------------------
# User-namespace and user args
# On macOS, --userns=keep-id maps the container UID to the calling user's UID
# inside the Podman Machine VM, keeping volume permissions aligned.
# ---------------------------------------------------------------------------
PODMAN_USERNS="${OPENCLAW_PODMAN_USERNS:-keep-id}"
USERNS_ARGS=()
RUN_USER_ARGS=()
case "$PODMAN_USERNS" in
  ""|auto) ;;
  keep-id)
    USERNS_ARGS=(--userns=keep-id)
    RUN_USER_ARGS=(--user "$(id -u):$(id -g)")
    ;;
  host) USERNS_ARGS=(--userns=host) ;;
  *)
    echo "Unsupported OPENCLAW_PODMAN_USERNS=$PODMAN_USERNS (expected: keep-id, auto, host)." >&2
    exit 2
    ;;
esac

ENV_FILE_ARGS=()
[[ -f "$ENV_FILE" ]] && ENV_FILE_ARGS+=(--env-file "$ENV_FILE")

# ---------------------------------------------------------------------------
# Run the container
# ---------------------------------------------------------------------------
RUN_SETUP=false
if [[ "${1:-}" == "setup" || "${1:-}" == "onboard" ]]; then
  RUN_SETUP=true
  shift
fi

if [[ "$RUN_SETUP" == true ]]; then
  exec podman run --pull="$PODMAN_PULL" --rm -it \
    --init \
    "${USERNS_ARGS[@]}" "${RUN_USER_ARGS[@]}" \
    -e HOME=/home/node -e TERM=xterm-256color -e BROWSER=echo \
    -e OPENCLAW_GATEWAY_TOKEN="$OPENCLAW_GATEWAY_TOKEN" \
    -v "$CONFIG_DIR:/home/node/.openclaw:rw" \
    -v "$WORKSPACE_DIR:/home/node/.openclaw/workspace:rw" \
    "${ENV_FILE_ARGS[@]}" \
    "$OPENCLAW_IMAGE" \
    node dist/index.js onboard "$@"
fi

podman run --pull="$PODMAN_PULL" -d --replace \
  --name "$CONTAINER_NAME" \
  --init \
  "${USERNS_ARGS[@]}" "${RUN_USER_ARGS[@]}" \
  -e HOME=/home/node -e TERM=xterm-256color \
  -e OPENCLAW_GATEWAY_TOKEN="$OPENCLAW_GATEWAY_TOKEN" \
  "${ENV_FILE_ARGS[@]}" \
  -v "$CONFIG_DIR:/home/node/.openclaw:rw" \
  -v "$WORKSPACE_DIR:/home/node/.openclaw/workspace:rw" \
  -p "${HOST_GATEWAY_PORT}:18789" \
  -p "${HOST_BRIDGE_PORT}:18790" \
  "$OPENCLAW_IMAGE" \
  node dist/index.js gateway --bind "$GATEWAY_BIND" --port 18789

echo "Container $CONTAINER_NAME started. Dashboard: http://127.0.0.1:${HOST_GATEWAY_PORT}/"
echo "Logs: podman logs -f $CONTAINER_NAME"
echo "Stop: podman stop $CONTAINER_NAME"
echo "For auto-start on login: ./setup-podman-mac.sh --launchd"
