#!/usr/bin/env bash
set -euo pipefail

WARP_SOCKS_PORT="${WARP_SOCKS_PORT:-40000}"
PROXY_CURL_ARGS=()
PROXY_INITIALIZED_KEY=""

log_proxy() {
  echo "[network-proxy] $*" >&2
}

parse_url_host_port() {
  local target_url="$1"
  python3 - "$target_url" <<'PY'
import sys
from urllib.parse import urlsplit

u = urlsplit(sys.argv[1])
scheme = (u.scheme or "https").lower()
host = u.hostname or ""
port = u.port or (443 if scheme == "https" else 80)
print(f"{scheme}\t{host}\t{port}")
PY
}

resolve_public_aaaa() {
  local host="$1"
  python3 - "$host" <<'PY'
import ipaddress
import json
import socket
import sys
import urllib.parse
import urllib.request

host = sys.argv[1].strip("[]")
if not host:
    sys.exit(0)

try:
    addr = ipaddress.IPv6Address(host)
    if addr.is_global:
        print(str(addr))
        sys.exit(0)
except ValueError:
    pass

candidates = []

# 1. Query Cloudflare DoH for global AAAA records (works on IPv4-only runners)
for doh_base in ("https://cloudflare-dns.com/dns-query?", "https://1.1.1.1/dns-query?"):
    if candidates:
        break
    try:
        doh_url = doh_base + urllib.parse.urlencode({"name": host, "type": "AAAA"})
        req = urllib.request.Request(doh_url, headers={"Accept": "application/dns-json", "User-Agent": "OpenWrt-CI/1.0"})
        with urllib.request.urlopen(req, timeout=8) as resp:
            payload = json.loads(resp.read().decode("utf-8", "ignore"))
        for ans in payload.get("Answer") or []:
            if ans.get("type") == 28 and ans.get("data"):
                candidates.append(ans["data"].strip())
    except Exception:
        pass

# 2. Fallback to system DNS resolver without AI_ADDRCONFIG
if not candidates:
    try:
        for info in socket.getaddrinfo(host, None, socket.AF_INET6, socket.SOCK_STREAM):
            candidates.append(info[4][0])
    except Exception:
        pass

for item in candidates:
    try:
        addr = ipaddress.IPv6Address(item)
        if addr.is_global:
            print(str(addr))
            sys.exit(0)
    except ValueError:
        continue
PY
}

ensure_warp_socks_proxy() {
  if bash -c "exec 3<>/dev/tcp/127.0.0.1/${WARP_SOCKS_PORT}" 2>/dev/null; then
    return 0
  fi

  log_proxy "Installing and starting Cloudflare WARP in local SOCKS5 proxy mode (127.0.0.1:${WARP_SOCKS_PORT})..."
  {
    if ! command -v warp-cli >/dev/null 2>&1; then
      sudo mkdir -p /usr/share/keyrings
      curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg \
        | sudo gpg --yes --dearmor --output /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg
      local codename
      codename="$(lsb_release -cs 2>/dev/null || echo noble)"
      echo "deb [signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://pkg.cloudflareclient.com/ ${codename} main" \
        | sudo tee /etc/apt/sources.list.d/cloudflare-client.list >/dev/null
      if ! sudo apt-get -yqq update; then
        echo "deb [signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://pkg.cloudflareclient.com/ noble main" \
          | sudo tee /etc/apt/sources.list.d/cloudflare-client.list >/dev/null
        sudo apt-get -yqq update
      fi
      sudo DEBIAN_FRONTEND=noninteractive apt-get -yqq install cloudflare-warp
    fi

    sudo systemctl enable --now warp-svc || true

    local i=0
    while [ "$i" -lt 15 ]; do
      if warp-cli --accept-tos status >/dev/null 2>&1; then
        break
      fi
      sleep 1
      i=$((i + 1))
    done

    if warp-cli --help 2>&1 | grep -q "registration"; then
      warp-cli --accept-tos registration show >/dev/null 2>&1 || warp-cli --accept-tos registration new
      warp-cli --accept-tos mode proxy
      warp-cli --accept-tos proxy port "$WARP_SOCKS_PORT"
      warp-cli --accept-tos connect
    else
      warp-cli --accept-tos register || true
      warp-cli --accept-tos set-mode proxy
      warp-cli --accept-tos set-proxy-port "$WARP_SOCKS_PORT"
      warp-cli --accept-tos connect
    fi

    i=0
    while [ "$i" -lt 25 ]; do
      if warp-cli --accept-tos status 2>/dev/null | grep -qi "Connected" \
        && bash -c "exec 3<>/dev/tcp/127.0.0.1/${WARP_SOCKS_PORT}" 2>/dev/null; then
        log_proxy "Cloudflare WARP SOCKS5 proxy is connected on 127.0.0.1:${WARP_SOCKS_PORT}"
        return 0
      fi
      sleep 1
      i=$((i + 1))
    done

    warp-cli --accept-tos status || true
  } >&2

  log_proxy "Failed to establish Cloudflare WARP SOCKS5 proxy"
  return 1
}

prepare_proxy_for_url() {
  local probe_url="$1"
  local scheme host port key http_code ipv6_addr
  IFS=$'\t' read -r scheme host port < <(parse_url_host_port "$probe_url")
  [ -n "$host" ] || return 0

  key="${scheme}://${host}:${port}"
  if [ "$PROXY_INITIALIZED_KEY" = "$key" ]; then
    return 0
  fi

  PROXY_CURL_ARGS=()
  http_code="$(curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 6 --max-time 10 "$probe_url" 2>/dev/null || true)"
  if [ -n "$http_code" ] && [ "$http_code" != "000" ]; then
    PROXY_INITIALIZED_KEY="$key"
    return 0
  fi

  log_proxy "Direct connection unreachable (HTTP 000); enabling Cloudflare WARP local SOCKS5 proxy for IPv6 egress..."
  ensure_warp_socks_proxy

  ipv6_addr="$(resolve_public_aaaa "$host" || true)"
  if [ -n "$ipv6_addr" ] && [[ "$host" != *:* ]]; then
    log_proxy "Routing target host via global IPv6 AAAA record over local WARP SOCKS5 proxy"
    PROXY_CURL_ARGS=(--proxy "socks5://127.0.0.1:${WARP_SOCKS_PORT}" --resolve "${host}:${port}:[${ipv6_addr}]")
  else
    PROXY_CURL_ARGS=(--proxy "socks5h://127.0.0.1:${WARP_SOCKS_PORT}")
  fi
  PROXY_INITIALIZED_KEY="$key"
}

proxy_curl() {
  local target_url="" arg
  for arg in "$@"; do
    case "$arg" in
      http://*|https://*)
        target_url="$arg"
        ;;
    esac
  done

  if [ -n "$target_url" ]; then
    prepare_proxy_for_url "$target_url"
  fi

  curl "${PROXY_CURL_ARGS[@]}" "$@"
}
