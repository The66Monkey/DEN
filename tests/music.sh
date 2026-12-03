#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/lib/core.sh"
source "$ROOT/lib/deploy.sh"
TEMP="$(mktemp -d)"
trap 'rm -rf "$TEMP"' EXIT
DEPLOY_DIR="$TEMP/deployment"
DATA_DIR="$TEMP/data"
CALLS="$TEMP/calls"
read_settings "$ROOT/config/example.env"
DESEC_TOKEN=abcdefghijklmnopqrstuvwxyz12
write_environment "$DEPLOY_DIR"
mkdir -p "$DATA_DIR/navidrome" "$DATA_DIR/media/music" "$DEPLOY_DIR/templates" "$DEPLOY_DIR/docs/images"
cp "$ROOT/templates/home.html" "$DEPLOY_DIR/templates/"
cp "$ROOT/docs/images/mascot.png" "$DEPLOY_DIR/docs/images/"
printf 'retained\n' > "$DATA_DIR/navidrome/fixture"
printf 'music\n' > "$DATA_DIR/media/music/fixture"
printf 'NAVIDROME_ENABLED=yes\n' >> "$DEPLOY_DIR/.env"
printf 'NAVIDROME_ENABLED=yes\n' >> "$DEPLOY_DIR/private/ddns.env"
docker() {
    printf 'docker %s\n' "$*" >> "$CALLS"
    case "$1" in
        ps) printf 'old-container\n' ;;
        stop) [[ "${FAIL_STOP:-no}" == no ]] ;;
    esac
}
systemctl() { printf 'systemctl %s\n' "$*" >> "$CALLS"; }
FAIL_STOP=yes
if retire_navidrome; then fail 'Failed container stop returned success.'; fi
grep -Fxq 'NAVIDROME_ENABLED=yes' "$DEPLOY_DIR/.env"
! grep -q '^docker rm ' "$CALLS"
FAIL_STOP=no
: > "$CALLS"
retire_navidrome
grep -Fxq 'docker ps -aq --filter label=com.docker.compose.project=den --filter label=com.docker.compose.service=navidrome' "$CALLS"
grep -Fxq 'docker stop --time 120 old-container' "$CALLS"
grep -Fxq 'docker rm old-container' "$CALLS"
grep -Fxq 'systemctl restart den-dns' "$CALLS"
! grep -q '^NAVIDROME_ENABLED=' "$DEPLOY_DIR/.env"
! grep -q '^NAVIDROME_ENABLED=' "$DEPLOY_DIR/private/ddns.env"
grep -Fxq 'DESEC_TOKEN=abcdefghijklmnopqrstuvwxyz12' "$DEPLOY_DIR/private/ddns.env"
! grep -q '^host-record=music\.' "$DEPLOY_DIR/private/dnsmasq.conf"
jq -e '.http.routers.music == null and .http.services.music == null' "$DEPLOY_DIR/routes.json" >/dev/null
! grep -Fq 'Navidrome - Music' "$DEPLOY_DIR/home/index.html"
[[ "$(cat "$DATA_DIR/navidrome/fixture")" == retained ]]
[[ "$(cat "$DATA_DIR/media/music/fixture")" == music ]]
: > "$CALLS"
retire_navidrome
[[ ! -s "$CALLS" ]]
(
    unset -f uses_dns_challenge
    env() { printf '%s\n' "$*" > "$CALLS"; }
    ACME_CHALLENGE=dns-desec compose config --services
    grep -Fq -- '-f '"$DEPLOY_DIR"'/templates/compose.dns.yml' "$CALLS"
)
printf 'Navidrome retirement, preserved data and retry checks passed.\n'
