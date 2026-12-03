#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[[ "$(readlink /proc/self/ns/net)" != "$(readlink /proc/1/ns/net)" ]] || {
    printf 'Run firewall tests in an isolated network namespace, never on the host.\n' >&2
    exit 1
}
[[ "$(readlink /proc/self/ns/mnt)" != "$(readlink /proc/1/ns/mnt)" ]] || exit 1
source "$ROOT/lib/core.sh"
source "$ROOT/lib/hosts/fedora.sh"
mount --make-rprivate /
TEMP="$(mktemp -d)"
trap 'rm -rf "$TEMP"' EXIT
read_settings "$ROOT/config/example.env"
LAN_IP=192.168.50.58
LAN_CIDR=192.168.50.0/24
ACME_CHALLENGE=dns-desec
FLUXER_ENABLED=yes
write_network_guard > "$TEMP/dns.nft"
ACME_CHALLENGE=http
write_network_guard > "$TEMP/http.nft"
FLUXER_ENABLED=no
ACME_CHALLENGE=dns-desec
write_network_guard > "$TEMP/private.nft"
DEPLOY_DIR="$TEMP/deployment"
mkdir -p "$DEPLOY_DIR/private/infrastructure"
touch "$DEPLOY_DIR/private/external-edge" "$DEPLOY_DIR/private/infrastructure/compose.yml"
TV_CIDR=192.168.60.0/24
FLUXER_ENABLED=yes
write_network_guard > "$TEMP/tv.nft"
printf '%s 25\n%s 465\n%s 993\n' "$LAN_IP" "$LAN_IP" "$LAN_IP" > "$DEPLOY_DIR/private/ingress-addon.conf"
write_network_guard > "$TEMP/mail.nft"
mount -t tmpfs tmpfs /run
mkdir -p /run/netns
python3 "$ROOT/tests/firewall-network.py" "$TEMP/dns.nft" "$TEMP/http.nft" "$TEMP/private.nft" "$TEMP/tv.nft" "$TEMP/mail.nft"
