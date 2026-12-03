#!/usr/bin/env bash
set -euo pipefail
umask 077

STATE_FILE="${1:?Usage: ddns-update.sh <state-file>}"
: "${DOMAIN:?DOMAIN is required}"
: "${DESEC_TOKEN:?DESEC_TOKEN is required}"
: "${FLUXER_ENABLED:=no}"
: "${QBITTORRENT_ENABLED:=no}"
: "${NAVIDROME_ENABLED:=no}"
: "${COCKPIT_ENABLED:=yes}"

valid_ipv4() {
    local octet
    local -a octets
    [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    IFS=. read -r -a octets <<< "$1"
    for octet in "${octets[@]}"; do
        (( 10#$octet <= 255 )) || return 1
    done
}

if ! current_ip="$(curl -4 -fsS --max-time 20 https://api.ipify.org)"; then
    printf 'DEN DDNS: could not determine the public IPv4 address.\n' >&2
    exit 1
fi
if ! valid_ipv4 "$current_ip"; then
    printf 'DEN DDNS: public IPv4 lookup returned an invalid address.\n' >&2
    exit 1
fi

hostnames="vpn.$DOMAIN,home.$DOMAIN,media.$DOMAIN,photos.$DOMAIN,files.$DOMAIN,git.$DOMAIN"
if [[ "$FLUXER_ENABLED" == yes ]]; then
    hostnames+=",chat.$DOMAIN"
fi
if [[ "$QBITTORRENT_ENABLED" == yes ]]; then
    hostnames+=",downloads.$DOMAIN"
fi
if [[ "$NAVIDROME_ENABLED" == yes ]]; then
    hostnames+=",music.$DOMAIN"
fi
if [[ "$COCKPIT_ENABLED" == yes ]]; then
    hostnames+=",server.$DOMAIN"
fi
last_ip=''
last_hostnames=''
if [[ -f "$STATE_FILE" ]]; then
    last_ip="$(sed -n '1p' "$STATE_FILE")"
    last_hostnames="$(sed -n '2p' "$STATE_FILE")"
fi
if [[ "$current_ip" == "$last_ip" && "$hostnames" == "$last_hostnames" ]]; then
    printf 'DEN DDNS: public IPv4 is unchanged (%s).\n' "$current_ip"
    exit 0
fi

# Create or replace the A records so a fresh domain needs no manual DNS entries.
payload='['
IFS=, read -r -a names <<< "$hostnames"
for name in "${names[@]}"; do
    payload+="{\"subname\":\"${name%".$DOMAIN"}\",\"type\":\"A\",\"ttl\":3600,\"records\":[\"$current_ip\"]},"
done
payload="${payload%,}]"
if ! printf 'header = "Authorization: Token %s"\nheader = "Content-Type: application/json"\nrequest = "PATCH"\ndata = "%s"\n' \
    "$DESEC_TOKEN" "${payload//\"/\\\"}" |
    curl -fsS --max-time 30 -K - -o /dev/null "https://desec.io/api/v1/domains/$DOMAIN/rrsets/"; then
    printf 'DEN DDNS: could not create A records through the deSEC API (domain missing at deSEC, or token lacks permission).\n' >&2
fi

printf 'DEN DDNS: updating %s to %s.\n' "$hostnames" "$current_ip"
if ! printf 'header = "Authorization: Token %s"\n' "$DESEC_TOKEN" |
    curl -4 -fsS --max-time 30 -K - -o /dev/null \
        "https://update.dedyn.io/?hostname=$hostnames&myipv4=$current_ip&myipv6=preserve"; then
    printf 'DEN DDNS: deSEC update failed; the timer will retry.\n' >&2
    exit 1
fi

printf '%s\n%s\n' "$current_ip" "$hostnames" > "$STATE_FILE.tmp"
mv -f "$STATE_FILE.tmp" "$STATE_FILE"
printf 'DEN DDNS: deSEC records updated.\n'
