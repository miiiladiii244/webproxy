#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# Defaults / CLI options
ARG_PORT=""
ARG_USER=""
ARG_PASS=""
NON_INTERACTIVE=0
FORCE_BUILD=0
UFW_MODE="ask" # ask | yes | no

usage() {
  cat <<'EOF'
Usage: ./setup.sh [options]

Sets up a Dockerized Titanium Web Proxy SOCKS5 server with RFC 1929
username/password authentication, restart=always, and optional UFW rule.

Options:
  -p, --port <PORT>   TCP port to expose (default: random unused port 20000-60000)
  -u, --user <USER>   SOCKS5 username (default: random ASCII)
  -w, --pass <PASS>   SOCKS5 password (default: random ASCII)
  --build             Build the Docker image locally instead of pulling from GHCR
  --ufw               Open the configured TCP port in UFW without prompting
  --no-ufw            Skip UFW firewall configuration
  -y, --yes           Non-interactive mode (accept defaults/random values)
  -h, --help          Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -p|--port)
      [[ $# -ge 2 ]] || { echo "Error: $1 requires a value." >&2; exit 1; }
      ARG_PORT="$2"
      shift 2
      ;;
    -u|--user)
      [[ $# -ge 2 ]] || { echo "Error: $1 requires a value." >&2; exit 1; }
      ARG_USER="$2"
      shift 2
      ;;
    -w|--pass)
      [[ $# -ge 2 ]] || { echo "Error: $1 requires a value." >&2; exit 1; }
      ARG_PASS="$2"
      shift 2
      ;;
    --ufw)
      UFW_MODE="yes"
      shift
      ;;
    --build)
      FORCE_BUILD=1
      shift
      ;;
    --no-ufw)
      UFW_MODE="no"
      shift
      ;;
    -y|--yes)
      NON_INTERACTIVE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: Unknown option '$1'." >&2
      usage >&2
      exit 1
      ;;
  esac
done

run_privileged() {
  if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    "$@"
  elif command -v sudo >/dev/null 2>&1; then
    sudo "$@"
  else
    echo "Error: Root privileges or sudo are required to run: $*" >&2
    return 1
  fi
}

generate_random_alnum() {
  local length="$1"
  local out=""
  while [[ "${#out}" -lt "$length" ]]; do
    local chunk
    chunk="$(dd if=/dev/urandom bs=64 count=1 2>/dev/null | LC_ALL=C tr -dc 'A-Za-z0-9' || true)"
    out+="$chunk"
  done
  printf '%s' "${out:0:$length}"
}

is_port_in_use() {
  local port="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -lnt 2>/dev/null | awk '{print $4}' | grep -qE "(:|\\.)${port}$"
  elif command -v netstat >/dev/null 2>&1; then
    netstat -lnt 2>/dev/null | awk '{print $4}' | grep -qE "(:|\\.)${port}$"
  else
    return 1
  fi
}

pick_random_port() {
  local attempt candidate
  for attempt in $(seq 1 50); do
    if command -v shuf >/dev/null 2>&1; then
      candidate="$(shuf -i 20000-60000 -n 1)"
    else
      candidate="$(( 20000 + (RANDOM * 32768 + RANDOM) % 40001 ))"
    fi
    if ! is_port_in_use "$candidate"; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  printf '%s' "28443"
}

validate_port() {
  local port="$1"
  [[ "$port" =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 ))
}

validate_ascii_cred() {
  local val="$1"
  # Printable ASCII, no whitespace, max 255 bytes (RFC 1929 limit)
  [[ -n "$val" && "${#val}" -le 255 && "$val" =~ ^[!-~]+$ ]]
}

confirm() {
  local prompt="$1"
  local reply=""
  read -r -p "${prompt} [y/N]: " reply || true
  [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

ensure_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    echo "Docker is not installed."
    if [[ "$NON_INTERACTIVE" -eq 1 ]]; then
      echo "Please install Docker first (https://docs.docker.com/engine/install/ubuntu/) and re-run." >&2
      exit 1
    fi
    if confirm "Install Docker now using the official get.docker.com script?"; then
      curl -fsSL https://get.docker.com | run_privileged sh
      if command -v systemctl >/dev/null 2>&1; then
        run_privileged systemctl enable --now docker
      fi
    else
      echo "Aborting. Install Docker and re-run ./setup.sh." >&2
      exit 1
    fi
  fi

  if docker info >/dev/null 2>&1; then
    DOCKER_CMD=(docker)
  elif run_privileged docker info >/dev/null 2>&1; then
    DOCKER_CMD=(sudo docker)
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
      DOCKER_CMD=(docker)
    fi
  else
    echo "Error: Docker daemon is not running or not accessible." >&2
    exit 1
  fi

  if "${DOCKER_CMD[@]}" compose version >/dev/null 2>&1; then
    COMPOSE_CMD=("${DOCKER_CMD[@]}" compose)
  elif command -v docker-compose >/dev/null 2>&1; then
    if [[ "${DOCKER_CMD[0]}" == "sudo" ]]; then
      COMPOSE_CMD=(sudo docker-compose)
    else
      COMPOSE_CMD=(docker-compose)
    fi
  else
    echo "Error: Docker Compose plugin ('docker compose') is not installed." >&2
    echo "On Ubuntu, install it with: sudo apt-get update && sudo apt-get install -y docker-compose-plugin" >&2
    exit 1
  fi
}

echo "=== Titanium Web Proxy (SOCKS5) Setup ==="
echo

ensure_docker

# Warn before overwriting existing .env in interactive mode
if [[ -f ".env" && "$NON_INTERACTIVE" -eq 0 ]]; then
  echo "Notice: Existing .env found in $SCRIPT_DIR."
  if ! confirm "Overwrite existing configuration and regenerate credentials?"; then
    echo "Aborted. Existing proxy configuration left untouched."
    exit 0
  fi
  echo
fi

# 1. Port selection
DEFAULT_PORT="$(pick_random_port)"
if [[ -n "$ARG_PORT" ]]; then
  PROXY_PORT="$ARG_PORT"
elif [[ "$NON_INTERACTIVE" -eq 1 ]]; then
  PROXY_PORT="$DEFAULT_PORT"
else
  read -r -p "SOCKS5 Port [Enter for random: ${DEFAULT_PORT}]: " INPUT_PORT || true
  PROXY_PORT="${INPUT_PORT:-$DEFAULT_PORT}"
fi

if ! validate_port "$PROXY_PORT"; then
  echo "Error: Invalid port '$PROXY_PORT'. Must be an integer between 1 and 65535." >&2
  exit 1
fi

if is_port_in_use "$PROXY_PORT"; then
  echo "Warning: TCP port ${PROXY_PORT} appears to be in use already."
  if [[ "$NON_INTERACTIVE" -eq 0 ]] && ! confirm "Continue with port ${PROXY_PORT} anyway?"; then
    exit 1
  fi
fi

# 2. Username selection
DEFAULT_USER="px$(generate_random_alnum 10)"
if [[ -n "$ARG_USER" ]]; then
  PROXY_USER="$ARG_USER"
elif [[ "$NON_INTERACTIVE" -eq 1 ]]; then
  PROXY_USER="$DEFAULT_USER"
else
  read -r -p "SOCKS5 Username [Enter for random: ${DEFAULT_USER}]: " INPUT_USER || true
  PROXY_USER="${INPUT_USER:-$DEFAULT_USER}"
fi

if ! validate_ascii_cred "$PROXY_USER"; then
  echo "Error: Username must be 1-255 printable ASCII characters without spaces." >&2
  exit 1
fi

# 3. Password selection
DEFAULT_PASS="$(generate_random_alnum 24)"
if [[ -n "$ARG_PASS" ]]; then
  PROXY_PASS="$ARG_PASS"
elif [[ "$NON_INTERACTIVE" -eq 1 ]]; then
  PROXY_PASS="$DEFAULT_PASS"
else
  read -r -p "SOCKS5 Password [Enter for random]: " INPUT_PASS || true
  PROXY_PASS="${INPUT_PASS:-$DEFAULT_PASS}"
fi

if ! validate_ascii_cred "$PROXY_PASS"; then
  echo "Error: Password must be 1-255 printable ASCII characters without spaces." >&2
  exit 1
fi

# 4. Write .env with strict permissions (0600)
(
  umask 077
  cat > .env <<EOF
PROXY_PORT=${PROXY_PORT}
PROXY_USER=${PROXY_USER}
PROXY_PASS=${PROXY_PASS}
EOF
)
chmod 600 .env
echo
echo "Saved configuration to ${SCRIPT_DIR}/.env (chmod 600)."

# 5. Pull prebuilt image (fast) or build locally, then start container
echo
if [[ "$FORCE_BUILD" -eq 1 ]]; then
  echo "Building and starting Titanium SOCKS5 proxy container locally (restart: always)..."
  "${COMPOSE_CMD[@]}" up -d --build --force-recreate
else
  echo "Pulling prebuilt image from GHCR (falls back to local build if unavailable)..."
  if "${COMPOSE_CMD[@]}" pull 2>/dev/null; then
    "${COMPOSE_CMD[@]}" up -d --no-build --force-recreate
  else
    echo "Prebuilt image unavailable; building locally from source..."
    "${COMPOSE_CMD[@]}" up -d --build --force-recreate
  fi
fi

# 6. Wait briefly and verify container status
sleep 2
if ! "${DOCKER_CMD[@]}" ps --filter "name=^/titanium-socks-proxy$" --filter "status=running" --format '{{.Names}}' | grep -q "titanium-socks-proxy"; then
  echo "Error: Container failed to stay running. Recent logs:" >&2
  "${COMPOSE_CMD[@]}" logs --tail=30 >&2 || true
  exit 1
fi

# 7. Optional UFW firewall rule
echo
handle_ufw() {
  if ! command -v ufw >/dev/null 2>&1; then
    echo "UFW is not installed on this server; skipping firewall configuration."
    return 0
  fi

  local do_open=0
  if [[ "$UFW_MODE" == "yes" ]]; then
    do_open=1
  elif [[ "$UFW_MODE" == "ask" && "$NON_INTERACTIVE" -eq 0 ]]; then
    if confirm "Open TCP port ${PROXY_PORT} in UFW firewall?"; then
      do_open=1
    fi
  fi

  if [[ "$do_open" -eq 1 ]]; then
    run_privileged ufw allow "${PROXY_PORT}/tcp" comment "Titanium SOCKS5 Proxy"
    local ufw_state
    ufw_state="$(run_privileged ufw status 2>/dev/null | head -n 1 || true)"
    echo "UFW rule added for ${PROXY_PORT}/tcp (${ufw_state})."
    if [[ "$ufw_state" == *"inactive"* ]]; then
      echo "Note: UFW is currently inactive. Remember to allow SSH before enabling UFW."
    fi
  else
    echo "Skipped UFW configuration. If your firewall is active, remember to allow ${PROXY_PORT}/tcp."
  fi
}

if [[ "$UFW_MODE" != "no" ]]; then
  handle_ufw
fi

# 8. Detect public IP for convenience
SERVER_IP=""
if command -v curl >/dev/null 2>&1; then
  SERVER_IP="$(curl -fsS -4 --max-time 4 https://api.ipify.org 2>/dev/null || curl -fsS -4 --max-time 4 https://ifconfig.me 2>/dev/null || true)"
fi
if [[ -z "$SERVER_IP" ]]; then
  SERVER_IP="<YOUR_SERVER_IP>"
fi

cat <<EOF

============================================================
 Titanium SOCKS5 Proxy is UP and running!
============================================================

FoxyProxy Configuration:
  Proxy Type : SOCKS5
  Hostname   : ${SERVER_IP}
  Port       : ${PROXY_PORT}
  Username   : ${PROXY_USER}
  Password   : ${PROXY_PASS}
  DNS        : Enable "Send DNS through SOCKS5 proxy"

Quick test command (run from your local machine):
  curl --socks5-hostname "${PROXY_USER}:${PROXY_PASS}@${SERVER_IP}:${PROXY_PORT}" https://api.ipify.org

Useful commands on this server:
  View logs  : docker compose logs -f
  Restart    : docker compose restart
  Stop/Remove: docker compose down
  Credentials: cat ${SCRIPT_DIR}/.env
============================================================
EOF
