#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REAL_CURL="$(command -v curl)"
TEMP="$(mktemp -d)"
trap 'rm -rf "$TEMP"' EXIT
mkdir -p "$TEMP/bin" "$TEMP/state"
cat > "$TEMP/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$*" == *https://api.ipify.org* ]]; then
    printf '%s\n' "$DDNS_TEST_IP"
    exit 0
fi
printf '%s\n' "$*" >> "$DDNS_REQUEST_LOG"
cat > "$DDNS_CURL_CONFIG"
if grep -Fq 'https://api.dynu.com/nic/update?' "$DDNS_CURL_CONFIG"; then
    printf '%s\n' "${DDNS_DYNU_RESPONSE:-good $DDNS_TEST_IP}"
fi
EOF
chmod +x "$TEMP/bin/curl"
export PATH="$TEMP/bin:$PATH"
export DDNS_REQUEST_LOG="$TEMP/request"
export DDNS_CURL_CONFIG="$TEMP/curl-config"
export DDNS_TEST_IP=198.51.100.10
export DOMAIN=home.example.net
export DESEC_TOKEN=abcdefghijklmnopqrstuvwxyz12
export FLUXER_ENABLED=yes
export QBITTORRENT_ENABLED=yes
STATE_FILE="$TEMP/state/last-ip"

bash "$ROOT/templates/ddns-update.sh" "$STATE_FILE"
grep -Fq "hostname=vpn.$DOMAIN,home.$DOMAIN,media.$DOMAIN,photos.$DOMAIN,files.$DOMAIN,git.$DOMAIN,chat.$DOMAIN" "$DDNS_REQUEST_LOG"
grep -Fq ",downloads.$DOMAIN,server.$DOMAIN&myipv4=" "$DDNS_REQUEST_LOG"
! grep -Fq "hostname=$DOMAIN" "$DDNS_REQUEST_LOG"
! grep -Fq "dns.$DOMAIN" "$DDNS_REQUEST_LOG"
grep -Fq "desec.io/api/v1/domains/$DOMAIN/rrsets/" "$DDNS_REQUEST_LOG"
grep -Fxq 'header = "Authorization: Token abcdefghijklmnopqrstuvwxyz12"' "$DDNS_CURL_CONFIG"
[[ "$(head -1 "$STATE_FILE")" == "$DDNS_TEST_IP" ]]

rm -f "$DDNS_REQUEST_LOG"
bash "$ROOT/templates/ddns-update.sh" "$STATE_FILE" | grep -Fq 'unchanged'
[[ ! -e "$DDNS_REQUEST_LOG" ]]

printf '%s\n' "$DDNS_TEST_IP" > "$STATE_FILE"
bash "$ROOT/templates/ddns-update.sh" "$STATE_FILE"
grep -Fq 'hostname=vpn.' "$DDNS_REQUEST_LOG"

export FLUXER_ENABLED=no
export QBITTORRENT_ENABLED=no
: > "$DDNS_REQUEST_LOG"
bash "$ROOT/templates/ddns-update.sh" "$STATE_FILE"
! grep -Fq "chat.$DOMAIN" "$DDNS_REQUEST_LOG"
! grep -Fq "downloads.$DOMAIN" "$DDNS_REQUEST_LOG"
! grep -Fq "music.$DOMAIN" "$DDNS_REQUEST_LOG"
grep -Fq "myipv4=$DDNS_TEST_IP" "$DDNS_REQUEST_LOG"
[[ "$(head -1 "$STATE_FILE")" == "$DDNS_TEST_IP" ]]

export COCKPIT_ENABLED=no
: > "$DDNS_REQUEST_LOG"
bash "$ROOT/templates/ddns-update.sh" "$STATE_FILE"
! grep -Fq "server.$DOMAIN" "$DDNS_REQUEST_LOG"

export DNS_PROVIDER=dynu
export DOMAIN=myname.dynu.com
export DYNU_USERNAME=dynu-user
export DYNU_PASSWORD='update password'
export DDNS_TEST_IP=198.51.100.11
: > "$DDNS_REQUEST_LOG"
output="$(bash "$ROOT/templates/ddns-update.sh" "$STATE_FILE")"
grep -Fq 'https://api.dynu.com/nic/update?hostname=myname.dynu.com&myip=198.51.100.11' "$DDNS_CURL_CONFIG"
grep -Fxq 'user = "dynu-user:update password"' "$DDNS_CURL_CONFIG"
grep -Fq -- '--basic' "$DDNS_REQUEST_LOG"
"$REAL_CURL" --disable --config "$DDNS_CURL_CONFIG" --help >/dev/null
grep -Fxq 'DEN DDNS: dynu DNS records updated.' <<< "$output"
[[ "$(head -1 "$STATE_FILE")" == "$DDNS_TEST_IP" ]]

export DDNS_TEST_IP=198.51.100.12
export DDNS_DYNU_RESPONSE=badauth
if bash "$ROOT/templates/ddns-update.sh" "$STATE_FILE" 2>/dev/null; then
    printf 'Accepted a failed Dynu IP update.\n' >&2
    exit 1
fi
[[ "$(head -1 "$STATE_FILE")" == 198.51.100.11 ]]

unset DDNS_DYNU_RESPONSE
export DDNS_TEST_IP=999.51.100.10
if bash "$ROOT/templates/ddns-update.sh" "$STATE_FILE" 2>/dev/null; then
    printf 'Accepted an invalid public IPv4 address.\n' >&2
    exit 1
fi
printf 'DNS provider DDNS updater checks passed.\n'
