#!/usr/bin/env bash
# CI: talk to the container like a remote hy2tui would (API over the network,
# then Hysteria on the key's own port, which only works through the nftables redirect).
set -euo pipefail
C=${1:-deb}   # docker container name, or "local" (HY2_IP=server address)
if [[ $C == local ]]; then
  IP=${HY2_IP:-127.0.0.1}
  KEY=$(python3 -c 'import json; print(json.load(open("/etc/hy2api/config.json"))["api_key"])')
else
  IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$C")
  KEY=$(docker exec "$C" python3 -c 'import json; print(json.load(open("/etc/hy2api/config.json"))["api_key"])')
fi
TURL=${HY2_TEST_URL:-https://www.cloudflare.com/cdn-cgi/trace}
HOSTHDR="Host: vpn.hy2test.dev"
api() { curl -fsS -m 15 --noproxy '*' -H "$HOSTHDR" -H "X-API-Key: $KEY" -H 'Content-Type: application/json' -d "$2" "http://$IP/api/$1"; }
jget() { python3 -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1"; }

ID=$(cat /proc/sys/kernel/random/uuid)
echo "== create-client $ID"
R=$(api create-client "{\"email\":\"$ID\",\"days\":0}")
URL1=$(printf '%s' "$R" | jget hysteria2_url)
echo "$URL1" | sed 's/obfs-password=[^&]*/obfs-password=…/'
echo "== create again → client exists"
api create-client "{\"email\":\"$ID\",\"days\":0}" && { echo "expected a refusal"; exit 1; } || true
echo "== wrong key → refused"
curl -s -m 10 --noproxy '*' -H "$HOSTHDR" -H "X-API-Key: nope" -d "{\"email\":\"$ID\"}" "http://$IP/api/create-client" | grep -q unauthorized

HY=${HY2_BIN:-./hysteria}
if [[ ! -x $HY ]]; then
  curl -fsSL -o hysteria https://github.com/apernet/hysteria/releases/latest/download/hysteria-linux-amd64
  chmod +x hysteria
fi
tunnel() { # tunnel URL → 0 when HTTPS goes through
  local u=${1/@vpn.hy2test.dev:/@$IP:}
  printf 'server: "%s"\nsocks5:\n  listen: 127.0.0.1:21080\n' "$u" > c.yaml
  "$HY" client -c c.yaml --disable-update-check > client.log 2>&1 &
  local p=$! ok=1
  for i in $(seq 1 40); do grep -q "SOCKS5 server listening\|FATAL" client.log && break; sleep 0.25; done
  curl -fsS -m 15 --noproxy '' --socks5-hostname 127.0.0.1:21080 "$TURL" | grep '^ip=' && ok=0
  kill $p 2>/dev/null || true; wait $p 2>/dev/null || true
  return $ok
}
echo "== tunnel with key 1 (port $(printf '%s' "$R" | jget port), via nftables → 443)"
tunnel "$URL1"

echo "== recreate-client"
sleep 11   # server keeps re-creates of one id 10 s apart
URL2=$(api recreate-client "{\"email\":\"$ID\"}" | jget hysteria2_url)
[ "$URL1" != "$URL2" ]
echo "== new key works"
tunnel "$URL2"
echo "== old key is refused"
if tunnel "$URL1"; then echo "old key still works"; exit 1; fi
echo "== port hopping URL (client changes port every 30 s)"
sleep 11
URLH=$(api recreate-client "{\"email\":\"$ID\"}" | jget hysteria2_url_hop)
echo "$URLH" | sed 's/obfs-password=[^&]*/obfs-password=…/'
tunnel "$URLH"
echo "ALL OUTSIDE CHECKS PASSED"
