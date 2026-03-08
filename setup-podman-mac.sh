#!/usr/bin/env bash
# One-time macOS setup for rootless OpenClaw in Podman.
# Runs as your current user — no sudo or admin rights required.
# Podman Machine (a lightweight Linux VM bundled with Podman Desktop/Homebrew)
# handles rootless namespacing internally; no /etc/subuid or system users needed.
#
# Usage: ./setup-podman-mac.sh [--launchd]
#   --launchd  Install a launchd Launch Agent for auto-start on login (optional)
#   Or set OPENCLAW_PODMAN_LAUNCHD=1 to enable without a flag.
#
# After setup, start the gateway:
#   ./scripts/run-openclaw-podman-mac.sh launch
#   ./scripts/run-openclaw-podman-mac.sh launch setup   # onboarding wizard
#
# For the equivalent Linux (dedicated-user) setup, use setup-podman.sh instead.
set -euo pipefail

# macOS-only guard
if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "This script targets macOS. On Linux, use setup-podman.sh instead." >&2
  exit 1
fi

REPO_PATH="${OPENCLAW_REPO_PATH:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
RUN_SCRIPT_SRC="$REPO_PATH/scripts/run-openclaw-podman-mac.sh"
LAUNCHD_PLIST_TEMPLATE="$REPO_PATH/scripts/podman/openclaw.gateway.plist.in"

CURRENT_USER="$(id -un)"
CURRENT_HOME="${HOME:-/Users/$CURRENT_USER}"
OPENCLAW_CONFIG="${OPENCLAW_CONFIG_DIR:-$CURRENT_HOME/.openclaw}"

# --launchd: opt-in via flag or env var
INSTALL_LAUNCHD=false
for arg in "$@"; do
  case "$arg" in
    --launchd) INSTALL_LAUNCHD=true ;;
  esac
done
if [[ -n "${OPENCLAW_PODMAN_LAUNCHD:-}" ]]; then
  case "${OPENCLAW_PODMAN_LAUNCHD,,}" in
    1|yes|true) INSTALL_LAUNCHD=true ;;
    0|no|false) INSTALL_LAUNCHD=false ;;
  esac
fi

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing dependency: $1" >&2
    if [[ "$1" == "podman" ]]; then
      echo "  Install via Homebrew: brew install podman" >&2
      echo "  Or install Podman Desktop from https://podman-desktop.io" >&2
    fi
    exit 1
  fi
}

generate_token_hex_32() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 32
    return 0
  fi
  if command -v python3 >/dev/null 2>&1; then
    python3 -c "import secrets; print(secrets.token_hex(32))"
    return 0
  fi
  echo "Missing dependency: need openssl or python3 to generate OPENCLAW_GATEWAY_TOKEN." >&2
  exit 1
}

escape_sed_replacement_pipe_delim() {
  # Escape replacement metacharacters for sed "s|...|...|g" replacement text.
  printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'
}

require_cmd podman

if [[ ! -f "$REPO_PATH/Dockerfile" ]]; then
  echo "Dockerfile not found at $REPO_PATH. Set OPENCLAW_REPO_PATH to the repo root." >&2
  exit 1
fi
if [[ ! -f "$RUN_SCRIPT_SRC" ]]; then
  echo "Launch script not found at $RUN_SCRIPT_SRC." >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Podman Machine: ensure a VM is initialized and running.
# On macOS, all Podman containers run inside a lightweight Linux VM.
# This requires no admin rights — the VM image is stored in ~/.local/share/containers.
# ---------------------------------------------------------------------------
echo "Checking Podman Machine..."

MACHINE_COUNT="$(podman machine list --format '{{.Name}}' 2>/dev/null | wc -l | tr -d ' ')"
if [[ "$MACHINE_COUNT" -eq 0 ]]; then
  echo "No Podman Machine found. Initializing default machine (downloads VM image ~700 MB)..."
  podman machine init
fi

MACHINE_RUNNING="$(podman machine list --format '{{.Running}}' 2>/dev/null | grep -ci "true" || true)"
if [[ "$MACHINE_RUNNING" -eq 0 ]]; then
  echo "Starting Podman Machine..."
  podman machine start
fi

echo "Podman Machine is ready."

# ---------------------------------------------------------------------------
# Config directory and workspace
# ---------------------------------------------------------------------------
echo "Creating $OPENCLAW_CONFIG and workspace..."
mkdir -p "$OPENCLAW_CONFIG/workspace" "$OPENCLAW_CONFIG/canvas" "$OPENCLAW_CONFIG/cron"
chmod 700 "$OPENCLAW_CONFIG"

# Generate gateway token if missing
ENV_FILE="$OPENCLAW_CONFIG/.env"
if [[ -f "$ENV_FILE" ]]; then
  if ! grep -q '^OPENCLAW_GATEWAY_TOKEN=' "$ENV_FILE" 2>/dev/null; then
    TOKEN="$(generate_token_hex_32)"
    printf 'OPENCLAW_GATEWAY_TOKEN=%s\n' "$TOKEN" >> "$ENV_FILE"
    echo "Added OPENCLAW_GATEWAY_TOKEN to $ENV_FILE."
  fi
  chmod 600 "$ENV_FILE"
else
  TOKEN="$(generate_token_hex_32)"
  printf 'OPENCLAW_GATEWAY_TOKEN=%s\n' "$TOKEN" > "$ENV_FILE"
  chmod 600 "$ENV_FILE"
  echo "Created $ENV_FILE with new token."
fi

# Minimal openclaw.json so the gateway starts without running the wizard.
OPENCLAW_JSON="$OPENCLAW_CONFIG/openclaw.json"
if [[ ! -f "$OPENCLAW_JSON" ]]; then
  printf '%s\n' '{ gateway: { mode: "local" } }' > "$OPENCLAW_JSON"
  chmod 600 "$OPENCLAW_JSON"
  echo "Created $OPENCLAW_JSON (minimal gateway.mode=local)."
fi

# ---------------------------------------------------------------------------
# Build image
# ---------------------------------------------------------------------------
BUILD_ARGS=()
[[ -n "${OPENCLAW_DOCKER_APT_PACKAGES:-}" ]] && BUILD_ARGS+=(--build-arg "OPENCLAW_DOCKER_APT_PACKAGES=${OPENCLAW_DOCKER_APT_PACKAGES}")
[[ -n "${OPENCLAW_EXTENSIONS:-}" ]] && BUILD_ARGS+=(--build-arg "OPENCLAW_EXTENSIONS=${OPENCLAW_EXTENSIONS}")

echo "Building image from $REPO_PATH..."
podman build ${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"} -t openclaw:local -f "$REPO_PATH/Dockerfile" "$REPO_PATH"
echo "Image openclaw:local built."

# ---------------------------------------------------------------------------
# Optional: launchd Launch Agent for auto-start on login
# Requires no admin rights — LaunchAgents in ~/Library/LaunchAgents are
# managed entirely by the current user.
# ---------------------------------------------------------------------------
LAUNCHD_PLIST_DIR="$CURRENT_HOME/Library/LaunchAgents"
LAUNCHD_PLIST="$LAUNCHD_PLIST_DIR/ai.openclaw.gateway.plist"

if [[ "$INSTALL_LAUNCHD" == true ]]; then
  echo "Installing launchd Launch Agent for auto-start..."
  mkdir -p "$LAUNCHD_PLIST_DIR"

  if [[ -f "$LAUNCHD_PLIST_TEMPLATE" ]]; then
    # Use template with placeholder substitution
    RUN_SCRIPT_SED="$(escape_sed_replacement_pipe_delim "$RUN_SCRIPT_SRC")"
    CURRENT_HOME_SED="$(escape_sed_replacement_pipe_delim "$CURRENT_HOME")"
    sed -e "s|{{RUN_SCRIPT}}|$RUN_SCRIPT_SED|g" \
        -e "s|{{CURRENT_HOME}}|$CURRENT_HOME_SED|g" \
        "$LAUNCHD_PLIST_TEMPLATE" > "$LAUNCHD_PLIST"
  else
    # Inline fallback — template not found
    cat > "$LAUNCHD_PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>ai.openclaw.gateway</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$RUN_SCRIPT_SRC</string>
    <string>launch</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <false/>
  <key>StandardOutPath</key>
  <string>$CURRENT_HOME/Library/Logs/openclaw-gateway.log</string>
  <key>StandardErrorPath</key>
  <string>$CURRENT_HOME/Library/Logs/openclaw-gateway.log</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOME</key>
    <string>$CURRENT_HOME</string>
    <key>PATH</key>
    <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
  </dict>
</dict>
</plist>
PLIST_EOF
  fi

  chmod 644 "$LAUNCHD_PLIST"
  # Load the agent (start it now and register for future logins)
  launchctl load "$LAUNCHD_PLIST" 2>/dev/null || true
  echo "Launchd agent installed: $LAUNCHD_PLIST"
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo ""
echo "Setup complete."
echo ""
echo "Start the gateway:"
echo "  $RUN_SCRIPT_SRC launch"
echo "  $RUN_SCRIPT_SRC launch setup   # onboarding wizard"
echo ""
TOKEN_DISPLAY="$(grep '^OPENCLAW_GATEWAY_TOKEN=' "$ENV_FILE" 2>/dev/null | cut -d= -f2 || true)"
if [[ -n "${TOKEN_DISPLAY:-}" ]]; then
  echo "Gateway token: $TOKEN_DISPLAY"
fi
echo "Dashboard: http://127.0.0.1:18789/"

if [[ "$INSTALL_LAUNCHD" == true ]]; then
  echo ""
  echo "Launchd agent manages auto-start. Control with:"
  echo "  launchctl start ai.openclaw.gateway"
  echo "  launchctl stop ai.openclaw.gateway"
  echo "  launchctl unload \"$LAUNCHD_PLIST\"    # remove auto-start"
  echo "Logs: $CURRENT_HOME/Library/Logs/openclaw-gateway.log"
else
  echo ""
  echo "To install auto-start on login (launchd): $0 --launchd"
fi
