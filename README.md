# Titanium SOCKS5 Proxy (Docker)

One-command Docker setup for a fast, authenticated **SOCKS5** proxy on Ubuntu servers powered by [Titanium.Web.Proxy](https://github.com/justcoding121/titanium-web-proxy) (.NET 10, chiseled non-root container) — ready for **FoxyProxy** and other SOCKS5 clients.

## Features

- **SOCKS5 with RFC 1929 username/password authentication** — unauthenticated SOCKS5 and all SOCKS4 connections are rejected; credentials are compared in constant time via SHA-256, passwords must be at least 12 characters, and failed logins are logged to `stderr`.
- **Internal network SSRF protection (on by default)** — blocks outbound connections to loopback, RFC 1918 private networks, Docker host bridges, and cloud metadata (`169.254.169.254`). Set `BLOCK_PRIVATE_DESTINATIONS=false` in `.env` if you intentionally want internal network access.
- **Server's own public IP blocked** — `setup.sh` adds it to `BLOCKED_DESTINATIONS`, so proxy users cannot reach other services published on this server (private-range blocking alone does not cover the public IP).
- **Resource limits for shared servers** — CPU, memory, process and open-file caps on the container, plus a cap on concurrent connections and a deadline for clients that never finish logging in. See [Configuration](#configuration).
- **End-to-end TLS passthrough** (`decryptSsl: false`) — no MITM or custom CA certificates needed in your browser.
- **Random unused port** (20000–60000) or any custom port you specify.
- **Random safe ASCII username & 24-character password** stored locally in `.env` (`chmod 600`, git-ignored).
- **`restart: always`** Docker Compose policy so the proxy survives reboots and crashes.
- **Hardened container:** Ubuntu chiseled .NET 10 runtime (no shell), non-root user, read-only root filesystem, `cap_drop: [ALL]`, `no-new-privileges`.

## Quick Start (Ubuntu Server)

```bash
git clone https://github.com/miiiladiii244/webproxy.git
cd webproxy
./setup.sh
```

`setup.sh` will:
1. Check for Docker & Docker Compose (offering to install Docker if missing).
2. Prompt for a port (press **Enter** for a random unused high port) and credentials (press **Enter** for random username & 24-char password; user-supplied values allow `A-Z`, `a-z`, `0-9`, `.`, `_`, `-` and passwords require at least 12 characters).
3. Save configuration to `.env` (`chmod 600`), pull the prebuilt multi-arch image from GHCR (or build locally if unavailable), and start the container with `restart: always`.
4. Print ready-to-paste **FoxyProxy** settings and a `curl` verification command.

### Non-Interactive / CLI Options

```bash
# Non-interactive: generates random port/credentials on first run,
# or preserves existing .env on subsequent runs so clients don't break
./setup.sh -y

# Force regenerating credentials and port in non-interactive mode
./setup.sh -y --force

# Custom port + random credentials
./setup.sh -y --port 31280

# Custom port, username, and password (password >= 12 chars)
./setup.sh -y --port 31280 --user myuser --pass MyStrongPass1234

# Force building from source locally instead of pulling from GHCR
./setup.sh --build
```

> **Forks / custom registries:** Set `PROXY_IMAGE=ghcr.io/<owner>/<repo>:latest` in `.env` (re-running `setup.sh` keeps it) or pass `--build` to build locally from source.

## Configuration

All settings live in `.env`. `setup.sh` only updates the keys it manages (`PROXY_PORT`, `PROXY_USER`, `PROXY_PASS`, and adding the server IP to `BLOCKED_DESTINATIONS`) and keeps everything else. Apply changes with `docker compose up -d --force-recreate`.

| Variable | Default | Purpose |
|---|---|---|
| `BLOCK_PRIVATE_DESTINATIONS` | `true` | Block loopback, private, link-local and cloud metadata destinations. |
| `BLOCKED_DESTINATIONS` | server's public IP | Extra comma-separated IPs or CIDRs to refuse, e.g. `203.0.113.7,198.51.100.0/24`. |
| `MAX_CONNECTIONS` | `512` | Maximum concurrent client connections; extra ones are closed immediately. |
| `HANDSHAKE_TIMEOUT_SECONDS` | `15` | Clients that have not logged in within this time are disconnected. |
| `PROXY_CPUS` | `1.0` | CPU cores the container may use. Must not exceed the server's core count. |
| `PROXY_MEMORY` | `512m` | Memory limit (no extra swap). .NET adapts its heap to this limit. |
| `PROXY_PIDS` | `256` | Maximum processes/threads in the container. |
| `PROXY_NOFILE` | `4096` | Open-file limit; each proxied connection uses two. Keep it above `2 × MAX_CONNECTIONS`. |
| `PROXY_IMAGE` | `ghcr.io/miiiladiii244/webproxy:latest` | Image to run. |

For a small VPS shared with other apps, `PROXY_CPUS=0.5` and `PROXY_MEMORY=256m` are reasonable starting points. **Bandwidth is not limited**: heavy proxy use can still saturate the server's network link. Use your provider's traffic controls or `tc` on the host if that matters.

Run `./setup.sh --help` for all options.

## Firewall Setup (Why UFW Is Not Used)

**Do not rely on UFW to open or restrict your proxy port.** Docker inserts its own `iptables`/`nftables` NAT and `FORWARD` rules *before* UFW's `INPUT` chain, which means **any port published by Docker (`ports:` in `docker-compose.yml`) bypasses UFW completely** — even if UFW is active and set to deny incoming traffic.

Instead, manage access to TCP port `<PROXY_PORT>` using:
1. **Your cloud / server provider firewall (recommended)** — e.g., Hetzner Cloud Firewall, DigitalOcean Cloud Firewall, AWS Security Group, Azure NSG, or Oracle Cloud Security List. Allow TCP `<PROXY_PORT>` only from your IP address(es) if you have a static IP, or open it there if your provider blocks inbound traffic by default.
2. **Docker's `DOCKER-USER` chain (host-level `iptables`)** — if you have no cloud firewall and want to restrict access on the host itself, add rules to the `DOCKER-USER` chain (which Docker evaluates before its own `DOCKER` chain).

## FoxyProxy Configuration

1. Open **FoxyProxy** → **Options** → **Proxies** → **Add**.
2. Set:
   - **Type:** `SOCKS5`
   - **Hostname:** `<your server IP>` (printed by `setup.sh`)
   - **Port:** `<your port>`
   - **Username / Password:** values printed by `setup.sh`
   - **Send DNS through SOCKS5 proxy:** Enabled
3. Save and select the proxy profile.

## Test from Your Local Machine

```bash
curl --socks5-hostname "<USER>:<PASS>@<SERVER_IP>:<PORT>" https://api.ipify.org
```

## Management

```bash
# View live logs (including failed auth attempts)
docker compose logs -f

# Restart proxy
docker compose restart

# Stop and remove container
docker compose down

# Show saved port and credentials
cat .env
```

> **Security note:** Standard SOCKS5 username/password auth (RFC 1929) is sent in plaintext over the TCP connection. Always use strong random credentials (24 characters by default), restrict access to your IP on your cloud/server firewall when possible, and avoid transmitting credentials over untrusted networks.
