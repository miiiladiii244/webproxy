#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

MIN_PASS_LEN=12
OVERRIDE_FILE="docker-compose.override.yml"
CONTAINER_NAME="titanium-socks-proxy"

# CLI options
ACTION=""        # create | delete | apply | show (empty = interactive menu)
ACTION_TYPE=""   # socks5 | http | all
ARG_PORT=""
ARG_USER=""
ARG_PASS=""
NON_INTERACTIVE=0
NEW_LOGIN=0
FORCE_BUILD=0
BLOCK_HOST_IP=1

usage() {
  cat <<'EOF'
Usage: ./setup.sh [action] [options]

Manages up to two proxies on this server, sharing one login and one container:
  SOCKS5  for Firefox and most apps
  HTTP    for Chrome (Chrome cannot log in to SOCKS5 proxies)
Run without an action for an interactive menu.

Actions:
  --create TYPE       Create a proxy, or change its port: socks5 | http
  --delete TYPE       Delete a proxy: socks5 | http | all
  --apply             Re-apply the current configuration (pull image, recreate container)
  --show              Show proxies and connection details

Options:
  -p, --port PORT     Port for --create (default: current port, or random unused 20000-60000)
  -u, --user USER     Username for a new login (allowed: A-Z a-z 0-9 . _ -)
  -w, --pass PASS     Password for a new login (min 12 chars; allowed: A-Z a-z 0-9 . _ -)
  --new-login         Replace the login used by all proxies (--force is an alias)
  --build             Build the Docker image locally instead of pulling from GHCR
  --allow-host-ip     Do not add this server's public IP to BLOCKED_DESTINATIONS
  -y, --yes           Non-interactive: accept defaults and random values
  -h, --help          Show this help message

Without an action, -y creates a SOCKS5 proxy if none exists, otherwise re-applies.
EOF
}

die() { echo "Error: $*" >&2; exit 1; }

set_action() {
  [[ -z "$ACTION" ]] || die "Only one of --create, --delete, --apply, --show can be given."
  ACTION="$1"
  ACTION_TYPE="${2:-}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --create|--delete)
      [[ $# -ge 2 ]] || die "$1 requires a type."
      set_action "${1#--}" "$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"
      shift 2
      ;;
    --apply) set_action apply; shift ;;
    --show) set_action show; shift ;;
    -p|--port)
      [[ $# -ge 2 ]] || die "$1 requires a value."
      ARG_PORT="$2"; shift 2 ;;
    -u|--user)
      [[ $# -ge 2 ]] || die "$1 requires a value."
      ARG_USER="$2"; shift 2 ;;
    -w|--pass)
      [[ $# -ge 2 ]] || die "$1 requires a value."
      ARG_PASS="$2"; shift 2 ;;
    --new-login|-f|--force) NEW_LOGIN=1; shift ;;
    --build) FORCE_BUILD=1; shift ;;
    --allow-host-ip) BLOCK_HOST_IP=0; shift ;;
    -y|--yes) NON_INTERACTIVE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "Error: Unknown option '$1'." >&2
      usage >&2
      exit 1
      ;;
  esac
done

case "$ACTION:$ACTION_TYPE" in
  create:socks5|create:http|delete:socks5|delete:http|delete:all|apply:|show:|:) ;;
  create:*) die "--create type must be 'socks5' or 'http'." ;;
  delete:*) die "--delete type must be 'socks5', 'http' or 'all'." ;;
esac

if [[ -n "$ARG_USER" || -n "$ARG_PASS" ]]; then
  NEW_LOGIN=1
fi

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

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
    if [[ "$candidate" != "$SOCKS_PORT" && "$candidate" != "$HTTP_PORT" ]] && ! is_port_in_use "$candidate"; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  die "Could not find a free port; pass one with --port."
}

validate_port() {
  local port="$1"
  [[ "$port" =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 ))
}

validate_username() {
  local val="$1"
  # Safe subset: avoids .env $VAR expansion, quoting quirks, and URL breakage
  [[ -n "$val" && "${#val}" -le 64 && "$val" =~ ^[A-Za-z0-9._-]+$ ]]
}

validate_password() {
  local val="$1"
  [[ "${#val}" -ge "$MIN_PASS_LEN" && "${#val}" -le 128 && "$val" =~ ^[A-Za-z0-9._-]+$ ]]
}

confirm() {
  local prompt="$1"
  local reply=""
  read -r -p "${prompt} [y/N]: " reply || true
  [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

read_env_value() {
  local key="$1"
  local file="$2"
  [[ -f "$file" ]] || return 0
  awk -F= -v k="$key" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$file"
}

# Update KEY=VALUE in .env in place (appending if missing); all other lines are preserved.
set_env_key() {
  local key="$1" value="$2" tmp
  tmp="$(umask 077 && mktemp "${SCRIPT_DIR}/.env.XXXXXX")"
  if [[ -f .env ]]; then
    awk -v k="$key" -v v="$value" -F= '
      $1 == k { if (!done) print k "=" v; done = 1; next }
      { print }
      END { if (!done) print k "=" v }
    ' .env > "$tmp"
  else
    printf '%s=%s\n' "$key" "$value" > "$tmp"
  fi
  chmod 600 "$tmp"
  mv -f "$tmp" .env
}

remove_env_key() {
  local key="$1" tmp
  [[ -f .env ]] || return 0
  tmp="$(umask 077 && mktemp "${SCRIPT_DIR}/.env.XXXXXX")"
  awk -v k="$key" -F= '$1 != k { print }' .env > "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" .env
}

# Set KEY only if .env does not define it yet (keeps user overrides).
ensure_env_key() {
  local key="$1" value="$2"
  if [[ ! -f .env ]] || ! grep -q "^${key}=" .env; then
    set_env_key "$key" "$value"
  fi
}

# Append an address to the comma-separated BLOCKED_DESTINATIONS list if not already present.
add_blocked_destination() {
  local addr="$1" current
  current="$(read_env_value "BLOCKED_DESTINATIONS" ".env")"
  if [[ ",${current}," == *",${addr},"* ]]; then
    return 0
  fi
  set_env_key "BLOCKED_DESTINATIONS" "${current:+${current},}${addr}"
  echo "Added this server's public IP (${addr}) to BLOCKED_DESTINATIONS so proxy users cannot reach services published on it."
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
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
      DOCKER_CMD=(docker)
    else
      DOCKER_CMD=(sudo docker)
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

SERVER_IP=""
SERVER_IP_DETECTED=0
detect_server_ip() {
  [[ "$SERVER_IP_DETECTED" -eq 1 ]] && return 0
  SERVER_IP_DETECTED=1
  if command -v curl >/dev/null 2>&1; then
    SERVER_IP="$(curl -fsS -4 --max-time 4 https://api.ipify.org 2>/dev/null || curl -fsS -4 --max-time 4 https://ifconfig.me 2>/dev/null || true)"
  fi
  if [[ ! "$SERVER_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
    SERVER_IP=""
  fi
}

# ---------------------------------------------------------------------------
# State (.env)
# ---------------------------------------------------------------------------

load_state() {
  # Migrate installs from before HTTP support: PROXY_PORT was the SOCKS5 port.
  if [[ -f .env ]] && grep -q '^PROXY_PORT=' .env; then
    if ! grep -q '^SOCKS_PORT=' .env; then
      set_env_key "SOCKS_PORT" "$(read_env_value PROXY_PORT .env)"
    fi
    remove_env_key "PROXY_PORT"
  fi
  SOCKS_PORT="$(read_env_value SOCKS_PORT .env)"
  HTTP_PORT="$(read_env_value HTTP_PORT .env)"
  PROXY_USER="$(read_env_value PROXY_USER .env)"
  PROXY_PASS="$(read_env_value PROXY_PASS .env)"
}

type_label() { [[ "$1" == socks5 ]] && echo "SOCKS5" || echo "HTTP"; }
port_of() { [[ "$1" == socks5 ]] && echo "$SOCKS_PORT" || echo "$HTTP_PORT"; }

print_status() {
  echo "Current proxies:"
  echo "  SOCKS5 : $([[ -n "$SOCKS_PORT" ]] && echo "port ${SOCKS_PORT}" || echo "not created")"
  echo "  HTTP   : $([[ -n "$HTTP_PORT" ]] && echo "port ${HTTP_PORT}" || echo "not created")"
}

# Make sure a valid login exists; create one if missing or if a new one was requested.
ensure_login() {
  if [[ "$NEW_LOGIN" -eq 0 ]] && validate_username "$PROXY_USER" && validate_password "$PROXY_PASS"; then
    return 0
  fi
  if [[ "$NEW_LOGIN" -eq 0 && -n "$PROXY_USER$PROXY_PASS" ]]; then
    echo "The saved login is invalid or too weak (password must be >= ${MIN_PASS_LEN} chars); creating a new one."
  fi

  local default_user default_pass input=""
  default_user="px$(generate_random_alnum 10)"
  default_pass="$(generate_random_alnum 24)"

  if [[ -n "$ARG_USER" ]]; then
    PROXY_USER="$ARG_USER"
  elif [[ "$NON_INTERACTIVE" -eq 1 ]]; then
    PROXY_USER="$default_user"
  else
    read -r -p "Username [Enter for ${default_user}]: " input || true
    PROXY_USER="${input:-$default_user}"
  fi
  validate_username "$PROXY_USER" || die "Username must be 1-64 characters using only A-Z, a-z, 0-9, '.', '_', or '-'."

  input=""
  if [[ -n "$ARG_PASS" ]]; then
    PROXY_PASS="$ARG_PASS"
  elif [[ "$NON_INTERACTIVE" -eq 1 ]]; then
    PROXY_PASS="$default_pass"
  else
    read -r -p "Password (min ${MIN_PASS_LEN} chars) [Enter to generate random]: " input || true
    PROXY_PASS="${input:-$default_pass}"
  fi
  validate_password "$PROXY_PASS" || die "Password must be ${MIN_PASS_LEN}-128 characters using only A-Z, a-z, 0-9, '.', '_', or '-'."

  set_env_key "PROXY_USER" "$PROXY_USER"
  set_env_key "PROXY_PASS" "$PROXY_PASS"
  echo "Saved login to ${SCRIPT_DIR}/.env (chmod 600). It applies to all proxies."
}

# ---------------------------------------------------------------------------
# Apply: write config, start/stop the container
# ---------------------------------------------------------------------------

write_override() {
  local tmp
  tmp="$(mktemp "${SCRIPT_DIR}/.override.XXXXXX")"
  {
    echo "# Generated by setup.sh: published ports for the proxies you created."
    echo "# Do not edit; run ./setup.sh to change."
    echo "services:"
    echo "  socks-proxy:"
    echo "    ports:"
    if [[ -n "$SOCKS_PORT" ]]; then echo "      - \"${SOCKS_PORT}:61080/tcp\""; fi
    if [[ -n "$HTTP_PORT" ]]; then echo "      - \"${HTTP_PORT}:61081/tcp\""; fi
  } > "$tmp"
  mv -f "$tmp" "$OVERRIDE_FILE"
}

apply_config() {
  echo
  if [[ -z "$SOCKS_PORT" && -z "$HTTP_PORT" ]]; then
    echo "No proxies left; stopping and removing the container..."
    if [[ -f .env ]]; then
      "${COMPOSE_CMD[@]}" down --remove-orphans || true
    fi
    rm -f "$OVERRIDE_FILE"
    echo "Done. The login stays in .env for next time (use --new-login to replace it)."
    return 0
  fi

  ensure_login
  set_env_key "SOCKS_ENABLED" "$([[ -n "$SOCKS_PORT" ]] && echo true || echo false)"
  set_env_key "HTTP_ENABLED" "$([[ -n "$HTTP_PORT" ]] && echo true || echo false)"
  ensure_env_key "BLOCK_PRIVATE_DESTINATIONS" "true"

  # Private-range blocking does not cover this server's public IP, which exposes
  # other containers' published ports; block it explicitly.
  detect_server_ip
  if [[ -n "$SERVER_IP" && "$BLOCK_HOST_IP" -eq 1 ]]; then
    add_blocked_destination "$SERVER_IP"
  elif [[ -z "$SERVER_IP" && "$BLOCK_HOST_IP" -eq 1 ]]; then
    echo "Warning: Could not detect this server's public IP; add it to BLOCKED_DESTINATIONS in .env manually." >&2
  fi

  write_override

  echo
  if [[ "$FORCE_BUILD" -eq 1 ]]; then
    echo "Building and starting the proxy container locally (restart: always)..."
    "${COMPOSE_CMD[@]}" up -d --build --force-recreate --remove-orphans
  else
    echo "Pulling prebuilt image from GHCR (falls back to local build if unavailable)..."
    if "${COMPOSE_CMD[@]}" pull 2>/dev/null; then
      "${COMPOSE_CMD[@]}" up -d --no-build --force-recreate --remove-orphans
    else
      echo "Prebuilt image unavailable; building locally from source..."
      "${COMPOSE_CMD[@]}" up -d --build --force-recreate --remove-orphans
    fi
  fi

  sleep 2
  if ! "${DOCKER_CMD[@]}" ps --filter "name=^/${CONTAINER_NAME}$" --filter "status=running" --format '{{.Names}}' | grep -q "$CONTAINER_NAME"; then
    echo "Error: Container failed to stay running. Recent logs:" >&2
    "${COMPOSE_CMD[@]}" logs --tail=30 >&2 || true
    exit 1
  fi

  print_details
}

print_details() {
  if [[ -z "$SOCKS_PORT" && -z "$HTTP_PORT" ]]; then
    echo "No proxies created yet. Run ./setup.sh and choose 'Create a proxy'."
    return 0
  fi
  detect_server_ip
  local host="${SERVER_IP:-<YOUR_SERVER_IP>}"
  local compose_display="${COMPOSE_CMD[*]:-docker compose}"

  echo
  echo "============================================================"
  echo " Titanium proxy is UP and running!"
  echo "============================================================"
  echo
  echo "Login (shared by all proxies):"
  echo "  Username : ${PROXY_USER}"
  echo "  Password : ${PROXY_PASS}"
  if [[ -n "$SOCKS_PORT" ]]; then
    echo
    echo "SOCKS5 proxy (Firefox, most apps):"
    echo "  FoxyProxy  : Type SOCKS5, Hostname ${host}, Port ${SOCKS_PORT}, enable \"Send DNS through SOCKS5 proxy\""
    echo "  Quick test : curl --socks5-hostname \"${PROXY_USER}:${PROXY_PASS}@${host}:${SOCKS_PORT}\" https://api.ipify.org"
  fi
  if [[ -n "$HTTP_PORT" ]]; then
    echo
    echo "HTTP proxy (Chrome):"
    echo "  FoxyProxy  : Type HTTP, Hostname ${host}, Port ${HTTP_PORT}, plus the username and password"
    echo "  Quick test : curl -x \"http://${PROXY_USER}:${PROXY_PASS}@${host}:${HTTP_PORT}\" https://api.ipify.org"
  fi
  cat <<EOF

Both proxies send the login unencrypted (SOCKS5 and HTTP Basic auth). HTTPS sites
stay end-to-end encrypted.

Firewall Notice (IMPORTANT):
  Restrict the proxy ports on your cloud / server-level firewall (e.g., AWS Security
  Group, Hetzner Firewall, DigitalOcean Cloud Firewall, or Docker's DOCKER-USER chain).
  Do NOT rely on UFW: Docker-published ports bypass UFW completely.

Useful commands on this server:
  Manage     : ./setup.sh
  View logs  : ${compose_display} logs -f
  Restart    : ${compose_display} restart
  Credentials: cat ${SCRIPT_DIR}/.env
============================================================
EOF
}

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

choose_port() {
  local type="$1" current other default input=""
  current="$(port_of "$type")"
  if [[ "$type" == socks5 ]]; then other="$HTTP_PORT"; else other="$SOCKS_PORT"; fi

  if [[ -n "$current" ]]; then default="$current"; else default="$(pick_random_port)"; fi
  if [[ -n "$ARG_PORT" ]]; then
    CHOSEN_PORT="$ARG_PORT"
  elif [[ "$NON_INTERACTIVE" -eq 1 ]]; then
    CHOSEN_PORT="$default"
  else
    read -r -p "$(type_label "$type") port [Enter for ${default}]: " input || true
    CHOSEN_PORT="${input:-$default}"
  fi

  validate_port "$CHOSEN_PORT" || die "Invalid port '$CHOSEN_PORT'. Must be an integer between 1 and 65535."
  [[ "$CHOSEN_PORT" != "$other" ]] || die "Port ${CHOSEN_PORT} is already used by the other proxy."
  if [[ "$CHOSEN_PORT" != "$SOCKS_PORT" && "$CHOSEN_PORT" != "$HTTP_PORT" ]] && is_port_in_use "$CHOSEN_PORT"; then
    echo "Warning: TCP port ${CHOSEN_PORT} appears to be in use already."
    if [[ "$NON_INTERACTIVE" -eq 0 ]] && ! confirm "Continue with port ${CHOSEN_PORT} anyway?"; then
      exit 1
    fi
  fi
}

create_proxy() {
  local type="$1" current
  current="$(port_of "$type")"
  if [[ -n "$current" && -z "$ARG_PORT" && "$NON_INTERACTIVE" -eq 0 ]]; then
    echo "The $(type_label "$type") proxy already exists on port ${current}."
    confirm "Change its port?" || { echo "Nothing changed."; exit 0; }
  fi

  choose_port "$type"
  if [[ "$type" == socks5 ]]; then
    SOCKS_PORT="$CHOSEN_PORT"
    set_env_key "SOCKS_PORT" "$SOCKS_PORT"
  else
    HTTP_PORT="$CHOSEN_PORT"
    set_env_key "HTTP_PORT" "$HTTP_PORT"
  fi
  apply_config
}

delete_proxy() {
  local type="$1"
  if [[ "$type" == socks5 || "$type" == all ]]; then
    SOCKS_PORT=""
    remove_env_key "SOCKS_PORT"
  fi
  if [[ "$type" == http || "$type" == all ]]; then
    HTTP_PORT=""
    remove_env_key "HTTP_PORT"
  fi
  echo "Deleted: $([[ "$type" == all ]] && echo "all proxies" || echo "$(type_label "$type") proxy")."
  apply_config
}

menu_create() {
  local choice=""
  echo
  echo "Proxy type:"
  echo "  1) SOCKS5  (Firefox, most apps)${SOCKS_PORT:+ [exists, port ${SOCKS_PORT}]}"
  echo "  2) HTTP    (Chrome)${HTTP_PORT:+ [exists, port ${HTTP_PORT}]}"
  read -r -p "Choose [1-2]: " choice || true
  case "$choice" in
    1) create_proxy socks5 ;;
    2) create_proxy http ;;
    *) die "Invalid choice '$choice'." ;;
  esac
}

menu_delete() {
  local options=() choice="" type
  if [[ -n "$SOCKS_PORT" ]]; then options+=(socks5); fi
  if [[ -n "$HTTP_PORT" ]]; then options+=(http); fi
  if [[ "${#options[@]}" -eq 0 ]]; then
    echo "There are no proxies to delete."
    exit 0
  fi
  if [[ "${#options[@]}" -eq 2 ]]; then options+=(all); fi

  echo
  echo "Delete which proxy?"
  local i=1
  for type in "${options[@]}"; do
    if [[ "$type" == all ]]; then
      echo "  ${i}) Both"
    else
      echo "  ${i}) $(type_label "$type") (port $(port_of "$type"))"
    fi
    i=$((i + 1))
  done
  read -r -p "Choose [1-${#options[@]}]: " choice || true
  [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#options[@]} )) || die "Invalid choice '$choice'."
  type="${options[$((choice - 1))]}"
  confirm "Delete $([[ "$type" == all ]] && echo "both proxies" || echo "the $(type_label "$type") proxy")? Clients using it will stop working." \
    || { echo "Nothing changed."; exit 0; }
  delete_proxy "$type"
}

menu() {
  local choice=""
  print_status
  echo
  echo "What do you want to do?"
  echo "  1) Create a proxy"
  echo "  2) Delete proxies"
  echo "  3) Show connection details"
  echo "  q) Quit"
  read -r -p "Choose [1-3, q]: " choice || true
  case "$choice" in
    1) menu_create ;;
    2) menu_delete ;;
    3) print_details ;;
    q|Q|"") echo "Bye." ;;
    *) die "Invalid choice '$choice'." ;;
  esac
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

echo "=== Titanium Web Proxy Setup ==="
echo

load_state

# Compatibility with the pre-menu CLI: -y / --port without an action.
if [[ -z "$ACTION" && ( "$NON_INTERACTIVE" -eq 1 || -n "$ARG_PORT" ) ]]; then
  if [[ -n "$ARG_PORT" || -z "$SOCKS_PORT$HTTP_PORT" ]]; then
    ACTION="create"
    ACTION_TYPE="${ACTION_TYPE:-socks5}"
  else
    ACTION="apply"
  fi
fi

if [[ "$ACTION" == "show" ]]; then
  print_status
  print_details
  exit 0
fi

ensure_docker

case "$ACTION" in
  create) create_proxy "$ACTION_TYPE" ;;
  delete) delete_proxy "$ACTION_TYPE" ;;
  apply)
    [[ -n "$SOCKS_PORT$HTTP_PORT" ]] || die "No proxies configured yet; use --create socks5|http."
    apply_config
    ;;
  "") menu ;;
esac
