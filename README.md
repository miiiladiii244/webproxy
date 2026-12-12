# Titanium Proxy: SOCKS5 + HTTP (Docker)

One-command Docker setup for fast, authenticated **SOCKS5** and **HTTP** proxies on Ubuntu servers, powered by [Titanium.Web.Proxy](https://github.com/justcoding121/titanium-web-proxy) (.NET 10, chiseled non-root container). Ready for **FoxyProxy** in Firefox and Chrome.

| Proxy | Use it for | Why |
|---|---|---|
| **SOCKS5** | Firefox, most apps | Works with any TCP traffic. |
| **HTTP** | Chrome | Chrome cannot log in to SOCKS5 proxies, but supports logins for HTTP proxies. |

You can run one or both. They share one login, one container and one set of limits.

## Features

- **Login required** — SOCKS5 with RFC 1929 username/password, HTTP with Basic auth. Unauthenticated connections and SOCKS4 are rejected. Credentials are compared in constant time, passwords must be at least 12 characters, and failed logins are logged.
- **Internal network protection (on by default)** — blocks connections to loopback, private networks, Docker bridges and cloud metadata (`169.254.169.254`). Set `BLOCK_PRIVATE_DESTINATIONS=false` in `.env` if you intentionally want internal network access.
- **Server's own public IP blocked** — `setup.sh` adds it to `BLOCKED_DESTINATIONS`, so proxy users cannot reach other services published on this server (private-range blocking alone does not cover the public IP).
- **Resource limits for shared servers** — CPU, memory, process and open-file caps on the container, plus a cap on concurrent connections and a deadline for clients that never finish logging in. See [Configuration](#configuration).
- **TLS passthrough** — HTTPS sites stay end-to-end encrypted; no certificates to install in your browser.
- **Random unused ports** (20000–60000), random username and 24-character password, stored in `.env` (`chmod 600`, git-ignored).
- **`restart: always`** so the proxies survive reboots and crashes.
- **Hardened container:** Ubuntu chiseled .NET 10 runtime (no shell), non-root user, read-only root filesystem, `cap_drop: [ALL]`, `no-new-privileges`.

## Quick Start (Ubuntu Server)

```bash
git clone https://github.com/miiiladiii244/webproxy.git
cd webproxy
./setup.sh
```

`setup.sh` checks for Docker (offering to install it), then shows a menu:

```
Current proxies:
  SOCKS5 : port 54925
  HTTP   : not created

What do you want to do?
  1) Create a proxy
  2) Delete proxies
  3) Show connection details
  q) Quit
```

- **Create a proxy** — pick SOCKS5 or HTTP, then a port (Enter for a random unused one). The first proxy also creates the login (Enter for a random username and password). Choosing a type that already exists lets you change its port.
- **Delete proxies** — remove SOCKS5, HTTP or both. Deleting both stops the container; the login stays in `.env`.
- **Show connection details** — prints FoxyProxy settings and a `curl` test command for each proxy.

Run `./setup.sh` again any time to add, change or delete proxies.

### Non-Interactive / CLI Options

```bash
# Create proxies (random port unless --port is given)
./setup.sh -y --create socks5
./setup.sh -y --create http --port 31280

# Delete one or both
./setup.sh --delete http
./setup.sh --delete all

# Show proxies and connection details
./setup.sh --show

# Re-apply the current configuration (e.g. after git pull: pull image, recreate container)
./setup.sh -y --apply

# Replace the login used by all proxies (random, or your own; password >= 12 chars)
./setup.sh -y --apply --new-login
./setup.sh -y --apply --user myuser --pass MyStrongPass1234

# Build from source instead of pulling from GHCR
./setup.sh -y --apply --build
```

`./setup.sh -y` without an action creates a SOCKS5 proxy if none exists, otherwise re-applies the current configuration. Run `./setup.sh --help` for all options.

> **Upgrading from an older version:** run `git pull && ./setup.sh -y`. Your existing SOCKS5 port (`PROXY_PORT`) and login are migrated automatically.

> **Forks / custom registries:** Set `PROXY_IMAGE=ghcr.io/<owner>/<repo>:latest` in `.env` (re-running `setup.sh` keeps it) or pass `--build` to build locally from source.

## Configuration

All settings live in `.env`. `setup.sh` manages the proxy ports (`SOCKS_PORT`, `HTTP_PORT`, `SOCKS_ENABLED`, `HTTP_ENABLED`), the login (`PROXY_USER`, `PROXY_PASS`) and adds the server IP to `BLOCKED_DESTINATIONS`; it keeps everything else. It also generates `docker-compose.override.yml` with the published ports. After editing `.env` by hand, run `./setup.sh -y --apply`.

| Variable | Default | Purpose |
|---|---|---|
| `BLOCK_PRIVATE_DESTINATIONS` | `true` | Block loopback, private, link-local and cloud metadata destinations. |
| `BLOCKED_DESTINATIONS` | server's public IP | Extra comma-separated IPs or CIDRs to refuse, e.g. `203.0.113.7,198.51.100.0/24`. |
| `MAX_CONNECTIONS` | `512` | Maximum concurrent client connections (both proxies together); extra ones are closed immediately. |
| `HANDSHAKE_TIMEOUT_SECONDS` | `15` | Clients that have not logged in within this time are disconnected. |
| `PROXY_CPUS` | `1.0` | CPU cores the container may use. Must not exceed the server's core count. |
| `PROXY_MEMORY` | `512m` | Memory limit (no extra swap). .NET adapts its heap to this limit. |
| `PROXY_PIDS` | `256` | Maximum processes/threads in the container. |
| `PROXY_NOFILE` | `4096` | Open-file limit; each proxied connection uses two. Keep it above `2 × MAX_CONNECTIONS`. |
| `PROXY_IMAGE` | `ghcr.io/miiiladiii244/webproxy:latest` | Image to run. |

For a small VPS shared with other apps, `PROXY_CPUS=0.5` and `PROXY_MEMORY=256m` are reasonable starting points. **Bandwidth is not limited**: heavy proxy use can still saturate the server's network link. Use your provider's traffic controls or `tc` on the host if that matters.

## Firewall Setup (Why UFW Is Not Used)

**Do not rely on UFW to open or restrict your proxy ports.** Docker inserts its own `iptables`/`nftables` NAT and `FORWARD` rules *before* UFW's `INPUT` chain, which means **any port published by Docker bypasses UFW completely**, even if UFW is active and set to deny incoming traffic.

Instead, manage access to your proxy ports using:
1. **Your cloud / server provider firewall (recommended)** — e.g., Hetzner Cloud Firewall, DigitalOcean Cloud Firewall, AWS Security Group, Azure NSG, or Oracle Cloud Security List. Allow the proxy ports only from your IP address(es) if you have a static IP, or open them there if your provider blocks inbound traffic by default.
2. **Docker's `DOCKER-USER` chain (host-level `iptables`)** — if you have no cloud firewall and want to restrict access on the host itself, add rules to the `DOCKER-USER` chain (which Docker evaluates before its own `DOCKER` chain).

## FoxyProxy Configuration

1. Open **FoxyProxy** → **Options** → **Proxies** → **Add**.
2. Set:
   - **Type:** `SOCKS5` in Firefox, or `HTTP` in Chrome (Chrome disables the username and password fields for SOCKS5)
   - **Hostname:** `<your server IP>` (printed by `setup.sh`)
   - **Port:** the port of that proxy type
   - **Username / Password:** values printed by `setup.sh`
   - **Proxy DNS / Send DNS through SOCKS5 proxy:** Enabled (SOCKS5 only)
3. Save and select the proxy profile.

## Test from Your Local Machine

```bash
# SOCKS5
curl --socks5-hostname "<USER>:<PASS>@<SERVER_IP>:<SOCKS_PORT>" https://api.ipify.org

# HTTP
curl -x "http://<USER>:<PASS>@<SERVER_IP>:<HTTP_PORT>" https://api.ipify.org
```

## Management

```bash
# Add, change or delete proxies
./setup.sh

# View live logs (including failed logins)
docker compose logs -f

# Restart the proxies
docker compose restart

# Show ports and login
./setup.sh --show
```

> **Security note:** Both proxy types send the login unencrypted (SOCKS5 RFC 1929 and HTTP Basic auth), and anyone watching the connection can see which sites you visit. HTTPS sites themselves stay encrypted. Always use strong random credentials (24 characters by default), restrict access to your IP on your cloud/server firewall when possible, and avoid untrusted networks. An encrypted HTTPS proxy is being investigated in [#1](https://github.com/miiiladiii244/webproxy/issues/1).
