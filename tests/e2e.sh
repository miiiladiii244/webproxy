#!/usr/bin/env bash
# End-to-end security tests for the proxy image.
# Usage: tests/e2e.sh [IMAGE]   (default: titanium-socks-proxy:test)
# Every "must be blocked" check is paired with a positive control through a proxy
# that allows the same destination, so a check cannot pass for an unrelated reason.
set -euo pipefail

IMG="${1:-titanium-socks-proxy:test}"
PY="${PYTHON:-python3}"
PROBE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/socks5_probe.py"
# Git Bash on Windows: hand a native path to a Windows Python.
if command -v cygpath >/dev/null 2>&1; then PROBE="$(cygpath -m "$PROBE")"; fi
USER_="ciUser123"
PASS_="ciSecretPass987654"
AUTH="${USER_}:${PASS_}"
LINKLOCAL_NET="socks-ci-linklocal"
METADATA_IP="169.254.170.254"
CONTAINERS=(socks-ci-test socks-ci-open socks-ci-limits socks-ci-httponly socks-ci-target socks-ci-meta socks-ci-startup)

remove_fixtures() {
  docker rm -f "${CONTAINERS[@]}" >/dev/null 2>&1 || true
  docker network rm "$LINKLOCAL_NET" >/dev/null 2>&1 || true
}
cleanup() {
  if [[ "${PASSED:-0}" -ne 1 ]]; then
    for c in socks-ci-test socks-ci-open socks-ci-limits socks-ci-httponly; do
      echo "--- logs: $c" >&2
      docker logs "$c" 2>&1 | tail -40 >&2 || true
    done
  fi
  remove_fixtures
}
remove_fixtures
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

# start_proxy NAME SOCKS_HOST_PORT HTTP_HOST_PORT [extra docker args...]
# Both proxy types are enabled unless the extra args say otherwise.
start_proxy() {
  local name="$1" socks_port="$2" http_port="$3"
  shift 3
  docker run -d --name "$name" -p "127.0.0.1:${socks_port}:61080" -p "127.0.0.1:${http_port}:61081" \
    -e PROXY_USER="$USER_" -e PROXY_PASS="$PASS_" -e HTTP_ENABLED=true \
    --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges:true \
    "$@" "$IMG" >/dev/null
  docker network connect "$LINKLOCAL_NET" "$name"
}

wait_ready() {
  for _ in $(seq 1 60); do
    docker logs "$1" 2>&1 | grep -q "Titanium proxy listening" && return 0
    sleep 0.5
  done
  fail "$1 did not start"
}

# expect_startup_failure DESCRIPTION EXPECTED_MESSAGE [docker args...]
# Requires exit code 1 and the validation message; a hang or crash is a failure.
expect_startup_failure() {
  local desc="$1" msg="$2" out rc=0
  shift 2
  out="$(timeout 30 docker run --rm --name socks-ci-startup "$@" "$IMG" 2>&1)" || rc=$?
  docker rm -f socks-ci-startup >/dev/null 2>&1 || true
  if [[ "$rc" -ne 1 ]] || ! grep -qF "$msg" <<<"$out"; then
    echo "$out" >&2
    fail "$desc (exit code $rc, expected 1 with '$msg')"
  fi
  pass "$desc"
}

# get_via PORT URL: succeeds only if the request through the SOCKS5 proxy returns 2xx.
get_via() {
  curl -fsS --max-time 8 --socks5-hostname "${AUTH}@127.0.0.1:$1" "$2" >/dev/null 2>&1
}

# http_get_via PORT URL: same through the HTTP proxy (absolute-URI request).
http_get_via() {
  curl -fsS --max-time 8 -x "http://${AUTH}@127.0.0.1:$1" "$2" >/dev/null 2>&1
}

# http_tunnel_via PORT URL: same, forcing a CONNECT tunnel (how browsers reach HTTPS sites).
http_tunnel_via() {
  curl -fsS --max-time 8 -p -x "http://${AUTH}@127.0.0.1:$1" "$2" >/dev/null 2>&1
}

echo "Starting fixtures..."
docker network create --subnet 169.254.170.0/24 "$LINKLOCAL_NET" >/dev/null
HTTPD='mkdir -p /w && echo ok > /w/index.html && exec httpd -f -p 8080 -h /w'
# Targets listen on 8080 on purpose: a common web port must stay reachable with both
# proxy types enabled (regression test for Titanium's listening-port loop guard).
# Private-IP target on the default bridge (172.16.0.0/12).
docker run -d --name socks-ci-target busybox:1.37 sh -c "$HTTPD" >/dev/null
# Stand-in for a cloud metadata service on a link-local address.
docker run -d --name socks-ci-meta --network "$LINKLOCAL_NET" --ip "$METADATA_IP" busybox:1.37 sh -c "$HTTPD" >/dev/null
TARGET_IP="$(docker inspect -f '{{.NetworkSettings.Networks.bridge.IPAddress}}' socks-ci-target)"
[[ -n "$TARGET_IP" ]] || fail "could not determine private target IP"

# Hardened defaults, short handshake deadline.
start_proxy socks-ci-test 28443 28453 -e HANDSHAKE_TIMEOUT_SECONDS=3
# Positive control: private blocking off.
start_proxy socks-ci-open 28444 28454 -e BLOCK_PRIVATE_DESTINATIONS=false -e HANDSHAKE_TIMEOUT_SECONDS=3
# Same as the control plus an explicit blocklist and a tiny connection cap.
start_proxy socks-ci-limits 28445 28455 -e BLOCK_PRIVATE_DESTINATIONS=false \
  -e BLOCKED_DESTINATIONS="198.51.100.0/24,${TARGET_IP}" -e MAX_CONNECTIONS=2
# HTTP proxy only: the SOCKS5 port must not answer.
start_proxy socks-ci-httponly 28446 28456 -e SOCKS_ENABLED=false
for c in socks-ci-test socks-ci-open socks-ci-limits socks-ci-httponly; do wait_ready "$c"; done

echo "1. Valid credentials work over HTTPS"
curl -fsS --max-time 15 --retry 3 --retry-connrefused --socks5-hostname "${AUTH}@127.0.0.1:28443" https://example.com >/dev/null \
  || fail "valid credentials were rejected"
pass "valid credentials succeeded"

echo "2. Wrong password is rejected and logged"
if curl -fsS --max-time 10 --socks5-hostname "${USER_}:WrongPassword123@127.0.0.1:28443" https://example.com >/dev/null 2>&1; then
  fail "wrong password was accepted"
fi
docker logs socks-ci-test 2>&1 | grep -q "SOCKS5 authentication failed" || fail "failed login was not logged"
pass "wrong password rejected and logged"

echo "3. Unauthenticated SOCKS5 is rejected"
if curl -fsS --max-time 10 --socks5-hostname "127.0.0.1:28443" https://example.com >/dev/null 2>&1; then
  fail "unauthenticated SOCKS5 was accepted"
fi
pass "unauthenticated SOCKS5 rejected"

echo "4. SOCKS4 is rejected"
if curl -fsS --max-time 10 --socks4 "127.0.0.1:28443" https://example.com >/dev/null 2>&1; then
  fail "SOCKS4 was accepted"
fi
pass "SOCKS4 rejected"

echo "5. Private-network destinations are blocked"
get_via 28444 "http://${TARGET_IP}:8080/" || fail "control: private target ${TARGET_IP} unreachable even with blocking off"
if get_via 28443 "http://${TARGET_IP}:8080/"; then fail "private destination ${TARGET_IP} was allowed"; fi
pass "private destination blocked (control reached it)"

echo "6. Link-local (cloud metadata) destinations are blocked"
get_via 28444 "http://${METADATA_IP}:8080/" || fail "control: link-local target unreachable even with blocking off"
if get_via 28443 "http://${METADATA_IP}:8080/"; then fail "link-local destination ${METADATA_IP} was allowed"; fi
pass "link-local destination blocked (control reached it)"

echo "7. BLOCKED_DESTINATIONS is enforced"
if get_via 28445 "http://${TARGET_IP}:8080/"; then fail "listed destination ${TARGET_IP} was allowed"; fi
docker logs socks-ci-limits 2>&1 | grep -q "Blocked outbound connection to listed destination ${TARGET_IP}" \
  || fail "blocked destination was not logged"
get_via 28445 "http://${METADATA_IP}:8080/" || fail "unlisted destination was blocked by BLOCKED_DESTINATIONS"
pass "listed destination blocked and logged; unlisted destination allowed"

echo "7b. Host header cannot redirect plain HTTP to a blocked destination"
"$PY" "$PROBE" host-header-blocked 28445 "$USER_" "$PASS_" "$METADATA_IP" 8080 "$TARGET_IP" 8080 \
  || fail "Host header bypassed BLOCKED_DESTINATIONS"
pass "Host header redirect blocked"

echo "8. Idle clients are disconnected at the handshake deadline"
"$PY" "$PROBE" idle-closed 28443 2 10 || fail "idle unauthenticated connection was not closed in time"
pass "idle connection closed"

echo "9. Authenticated tunnels outlive the handshake deadline"
"$PY" "$PROBE" auth-survives 28444 "$USER_" "$PASS_" "$TARGET_IP" 8080 5 \
  || fail "authenticated tunnel was cut by the handshake deadline"
pass "authenticated tunnel survived"

echo "10. MAX_CONNECTIONS is enforced"
"$PY" "$PROBE" cap 28445 "$USER_" "$PASS_" "$METADATA_IP" 8080 2 || fail "connection cap not enforced"
pass "connection cap enforced and released"

echo "11. HTTP proxy: valid login works for HTTPS (CONNECT) and plain HTTP"
curl -fsS --max-time 15 --retry 3 --retry-connrefused -x "http://${AUTH}@127.0.0.1:28453" https://example.com >/dev/null \
  || fail "HTTP proxy rejected valid credentials (CONNECT)"
http_get_via 28454 "http://${METADATA_IP}:8080/" || fail "HTTP proxy plain request failed on the control proxy"
pass "HTTP proxy works"

echo "12. HTTP proxy: missing or wrong login is rejected (407) and logged"
code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -x "http://127.0.0.1:28453" http://example.com/ || true)"
[[ "$code" == 407 ]] || fail "request without login got HTTP $code, expected 407"
if curl -fsS --max-time 10 -p -x "http://127.0.0.1:28453" https://example.com >/dev/null 2>&1; then
  fail "CONNECT without login was accepted"
fi
if curl -fsS --max-time 10 -x "http://${USER_}:WrongPassword123@127.0.0.1:28453" https://example.com >/dev/null 2>&1; then
  fail "HTTP proxy accepted a wrong password"
fi
docker logs socks-ci-test 2>&1 | grep -q "HTTP proxy authentication failed" || fail "failed HTTP proxy login was not logged"
pass "missing and wrong logins rejected and logged"

echo "13. HTTP proxy: private, link-local and listed destinations are blocked"
for target in "http://${TARGET_IP}:8080/" "http://${METADATA_IP}:8080/"; do
  http_get_via 28454 "$target" || fail "control: $target unreachable through HTTP proxy with blocking off"
  http_tunnel_via 28454 "$target" || fail "control: $target unreachable through CONNECT with blocking off"
  if http_get_via 28453 "$target"; then fail "HTTP proxy allowed private destination $target"; fi
  if http_tunnel_via 28453 "$target"; then fail "HTTP proxy CONNECT allowed private destination $target"; fi
done
if http_get_via 28455 "http://${TARGET_IP}:8080/"; then fail "HTTP proxy allowed listed destination"; fi
if http_tunnel_via 28455 "http://${TARGET_IP}:8080/"; then fail "HTTP proxy CONNECT allowed listed destination"; fi
http_get_via 28455 "http://${METADATA_IP}:8080/" || fail "HTTP proxy blocked an unlisted destination"
pass "HTTP proxy blocks private, link-local and listed destinations (controls reached them)"

echo "14. HTTP proxy: idle clients are disconnected at the handshake deadline"
"$PY" "$PROBE" idle-closed 28453 2 10 || fail "idle HTTP proxy connection was not closed in time"
pass "idle HTTP proxy connection closed"

echo "15. HTTP-only mode does not serve SOCKS5"
curl -fsS --max-time 15 --retry 3 --retry-connrefused -x "http://${AUTH}@127.0.0.1:28456" https://example.com >/dev/null \
  || fail "HTTP-only proxy does not work"
if curl -fsS --max-time 8 --socks5-hostname "${AUTH}@127.0.0.1:28446" https://example.com >/dev/null 2>&1; then
  fail "SOCKS5 answered although SOCKS_ENABLED=false"
fi
pass "HTTP-only mode serves HTTP and not SOCKS5"

echo "16. Invalid configuration fails closed"
expect_startup_failure "missing credentials" "PROXY_USER and PROXY_PASS must both be set"
expect_startup_failure "weak password" "must be at least 12 characters" \
  -e PROXY_USER=ciUser -e PROXY_PASS=short123
expect_startup_failure "invalid BLOCK_PRIVATE_DESTINATIONS" "Invalid BLOCK_PRIVATE_DESTINATIONS" \
  -e PROXY_USER=ciUser -e PROXY_PASS="$PASS_" -e BLOCK_PRIVATE_DESTINATIONS=maybe
expect_startup_failure "invalid BLOCKED_DESTINATIONS" "Invalid BLOCKED_DESTINATIONS entry" \
  -e PROXY_USER=ciUser -e PROXY_PASS="$PASS_" -e BLOCKED_DESTINATIONS=not-an-ip
expect_startup_failure "invalid MAX_CONNECTIONS" "Invalid MAX_CONNECTIONS" \
  -e PROXY_USER=ciUser -e PROXY_PASS="$PASS_" -e MAX_CONNECTIONS=0
expect_startup_failure "invalid HANDSHAKE_TIMEOUT_SECONDS" "Invalid HANDSHAKE_TIMEOUT_SECONDS" \
  -e PROXY_USER=ciUser -e PROXY_PASS="$PASS_" -e HANDSHAKE_TIMEOUT_SECONDS=abc
expect_startup_failure "invalid HTTP_ENABLED" "Invalid HTTP_ENABLED" \
  -e PROXY_USER=ciUser -e PROXY_PASS="$PASS_" -e HTTP_ENABLED=yes
expect_startup_failure "both proxies disabled" "nothing to serve" \
  -e PROXY_USER=ciUser -e PROXY_PASS="$PASS_" -e SOCKS_ENABLED=false
expect_startup_failure "same port for both proxies" "must differ" \
  -e PROXY_USER=ciUser -e PROXY_PASS="$PASS_" -e HTTP_ENABLED=true -e HTTP_LISTEN_PORT=61080

PASSED=1
echo "All end-to-end tests passed."
