#!/usr/bin/env bash
set -euo pipefail
umask 077

STATE_FILE="${1:?Usage: ddns-update.sh <state-file>}"
: "${DOMAIN:?DOMAIN is required}"
: "${DNS_PROVIDER:=desec}"
: "${FLUXER_ENABLED:=no}"
: "${QBITTORRENT_ENABLED:=no}"
: "${COCKPIT_ENABLED:=yes}"

if [[ "$DNS_PROVIDER" == desec ]]; then
    : "${DESEC_TOKEN:?DESEC_TOKEN is required}"
elif [[ "$DNS_PROVIDER" == dynu ]]; then
    if [[ -n "${DYNU_DDNS_CREDENTIALS_FILE:-}" && ( -z "${DYNU_USERNAME:-}" || -z "${DYNU_PASSWORD:-}" ) ]]; then
        [[ -f "$DYNU_DDNS_CREDENTIALS_FILE" && ! -L "$DYNU_DDNS_CREDENTIALS_FILE" ]] || {
            printf 'DEN DDNS: Dynu credentials file is missing or invalid.\n' >&2
            exit 1
        }
        local_credentials=()
        mapfile -t local_credentials < "$DYNU_DDNS_CREDENTIALS_FILE"
        [[ ${#local_credentials[@]} == 2 ]] || {
            printf 'DEN DDNS: Dynu credentials file must contain a username and update password.\n' >&2
            exit 1
        }
        DYNU_USERNAME="${local_credentials[0]}"
        DYNU_PASSWORD="${local_credentials[1]}"
    fi
    : "${DYNU_USERNAME:?DYNU_USERNAME is required}"
    : "${DYNU_PASSWORD:?DYNU_PASSWORD is required}"
else
    printf 'DEN DDNS: unsupported DNS provider: %s\n' "$DNS_PROVIDER" >&2
    exit 1
fi

curl_config_escape() {
    local value="${1//\\/\\\\}"
    value="${value//\"/\\\"}"
    printf '%s' "$value"
}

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

if [[ "$DNS_PROVIDER" == desec ]]; then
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
else
    printf 'DEN DDNS: updating Dynu hostname %s to %s.\n' "$DOMAIN" "$current_ip"
    response="$(
        printf 'user = "%s"\nbasic = true\nurl = "https://api.dynu.com/nic/update?hostname=%s&myip=%s"\n' \
            "$(curl_config_escape "$DYNU_USERNAME:$DYNU_PASSWORD")" "$DOMAIN" "$current_ip" |
            curl -fsS --max-time 30 --config -
    )" || {
        printf 'DEN DDNS: Dynu update request failed; the timer will retry.\n' >&2
        exit 1
    }
    case "$response" in
        good*|nochg*) ;;
        *)
            printf 'DEN DDNS: Dynu rejected the update (%s); check the hostname and IP update credentials.\n' "$response" >&2
            exit 1
            ;;
    esac
fi

printf '%s\n%s\n' "$current_ip" "$hostnames" > "$STATE_FILE.tmp"
mv -f "$STATE_FILE.tmp" "$STATE_FILE"
printf 'DEN DDNS: %s DNS records updated.\n' "$DNS_PROVIDER"
