#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/lib/core.sh"
source "$ROOT/lib/hosts/fedora.sh"
TEMP="$(mktemp -d)"
trap 'rm -rf "$TEMP"' EXIT
DEPLOY_DIR="$ROOT"
DEN_PROFILE_DIR="$TEMP/profile.d"
DEN_MOTD_DIR="$TEMP/motd.d"
DEN_COCKPIT_MOTD_STATE="$TEMP/state/cockpit-motd-managed"
mkdir -p "$DEN_MOTD_DIR"
ln -s ../../run/cockpit/issue "$DEN_MOTD_DIR/cockpit"
DOMAIN=example.test COCKPIT_ENABLED=yes
install_login_banner
cmp "$ROOT/templates/profile.d/den.sh" "$DEN_PROFILE_DIR/den.sh"
[[ "$(stat -c '%a' "$DEN_PROFILE_DIR/den.sh")" == 644 ]]
grep -Fxq 'https://server.example.test' "$DEN_PROFILE_DIR/den-login-url"
[[ "$(readlink "$DEN_MOTD_DIR/cockpit")" == /dev/null && -f "$DEN_COCKPIT_MOTD_STATE" ]]
banner_output="$(DEN_LOGIN_URL_FILE="$DEN_PROFILE_DIR/den-login-url" bash --noprofile --norc -ic '
    systemctl() { printf "active\n"; }
    source "$1"
' bash "$DEN_PROFILE_DIR/den.sh" 2>/dev/null)"
grep -Fq 'DEN service unit: active' <<< "$banner_output"
grep -Fq 'Server administration: https://server.example.test' <<< "$banner_output"
[[ -z "$(bash --noprofile --norc -c 'source "$1"' bash "$DEN_PROFILE_DIR/den.sh")" ]]
COCKPIT_ENABLED=no install_login_banner
grep -Fxq 'disabled or not configured' "$DEN_PROFILE_DIR/den-login-url"
[[ "$(readlink "$DEN_MOTD_DIR/cockpit")" == ../../run/cockpit/issue && ! -e "$DEN_COCKPIT_MOTD_STATE" ]]
ln -sfn /custom/message "$DEN_MOTD_DIR/cockpit"
install_login_banner
[[ "$(readlink "$DEN_MOTD_DIR/cockpit")" == /custom/message && ! -e "$DEN_COCKPIT_MOTD_STATE" ]]
read_settings "$ROOT/config/example.env"
write_network_guard > "$TEMP/http.nft"
grep -Fq 'hook prerouting priority -110' "$TEMP/http.nft"
grep -Fq "ip saddr $LAN_CIDR return" "$TEMP/http.nft"
grep -Fq "ip daddr $LAN_IP tcp dport 80 return" "$TEMP/http.nft"
grep -Fq "fib daddr type local udp dport $WIREGUARD_PORT return" "$TEMP/http.nft"
grep -Fq 'iifname "wg0" goto vpn' "$TEMP/http.nft"
grep -Fq 'ip saddr != 10.44.0.0/24 counter drop' "$TEMP/http.nft"
if grep -Fq 'tcp dport { 443, 7881 }' "$TEMP/http.nft"; then fail 'Disabled Fluxer exposed public HTTPS/voice.'; fi
ACME_CHALLENGE=dns-desec
FLUXER_ENABLED=yes
write_network_guard > "$TEMP/dns.nft"
if grep -Fq 'tcp dport 80 return' "$TEMP/dns.nft"; then fail 'DNS certificates exposed public HTTP.'; fi
grep -Fq '22, 53, 80, 443, 9090, 7881' "$TEMP/dns.nft"
grep -Fq 'udp dport { 53, 7882 }' "$TEMP/dns.nft"
grep -Fq "ip daddr $LAN_IP tcp dport { 443, 7881 } return" "$TEMP/dns.nft"
grep -Fq "ip daddr $LAN_IP udp dport 7882 return" "$TEMP/dns.nft"
DEPLOY_DIR="$TEMP/external"
mkdir -p "$DEPLOY_DIR/private"
touch "$DEPLOY_DIR/private/external-edge"
FLUXER_ENABLED=no
write_network_guard > "$TEMP/external.nft"
grep -Fq "ip daddr $LAN_IP tcp dport 80 return" "$TEMP/external.nft"
grep -Fq "ip daddr $LAN_IP tcp dport 443 return" "$TEMP/external.nft"
if grep -Fq '7881' "$TEMP/external.nft"; then fail 'Shared edge exposed disabled Fluxer voice.'; fi
printf '%s 25\n%s 465\n%s 993\n' "$LAN_IP" "$LAN_IP" "$LAN_IP" > "$DEPLOY_DIR/private/ingress-addon.conf"
write_network_guard > "$TEMP/mail.nft"
[[ "$(grep -Fc "fib daddr type local ip daddr $LAN_IP tcp dport 25 return" "$TEMP/mail.nft")" == 2 ]]
grep -Fq "fib daddr type local ip daddr $LAN_IP tcp dport 465 return" "$TEMP/mail.nft"
grep -Fq "fib daddr type local ip daddr $LAN_IP tcp dport 993 return" "$TEMP/mail.nft"
printf '%s\n' '192.168.50.58 25;flush table inet den_guard' > "$DEPLOY_DIR/private/ingress-addon.conf"
if (write_network_guard) >"$TEMP/error" 2>&1; then fail 'Accepted invalid add-on firewall rule.'; fi
grep -Fq 'Invalid add-on ingress setting' "$TEMP/error"
chmod 666 "$DEPLOY_DIR/private/ingress-addon.conf"
if (write_network_guard) >"$TEMP/error" 2>&1; then fail 'Accepted writable add-on firewall settings.'; fi
grep -Fq 'cannot be writable' "$TEMP/error"
rm "$DEPLOY_DIR/private/ingress-addon.conf"
grep -Fxq 'Before=docker.service' "$ROOT/templates/systemd/den-firewall.service"
if grep -q '^ExecStop=' "$ROOT/templates/systemd/den-firewall.service"; then fail 'Stopping the guard removes protection.'; fi
nft() { return 1; }
install() { fail 'Invalid firewall reached installation.'; }
if configure_network_guard 2>/dev/null; then fail 'Invalid firewall returned success.'; fi
printf 'Network guard generation, VPN scope, certificate modes and failure gates passed.\n'
