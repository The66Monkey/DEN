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
mkdir -p "$DATA_DIR/media/music" "$DEPLOY_DIR/templates" "$DEPLOY_DIR/docs/images"
cp "$ROOT/templates/home.html" "$DEPLOY_DIR/templates/"
cp "$ROOT/docs/images/mascot.png" "$DEPLOY_DIR/docs/images/"
(
    env() { printf '%s\n' "$*" > "$CALLS"; }
    NAVIDROME_ENABLED=yes QBITTORRENT_ENABLED=no compose config --services
    grep -Fq -- '--profile music config --services' "$CALLS"
    ! grep -Fq -- '--profile torrents' "$CALLS"
    NAVIDROME_ENABLED=yes QBITTORRENT_ENABLED=yes compose config --services
    grep -Fq -- '--profile torrents --profile music config --services' "$CALLS"
    NAVIDROME_ENABLED=no QBITTORRENT_ENABLED=no compose config --services
    ! grep -Fq -- '--profile music' "$CALLS"
)
ensure_media_storage() { printf 'storage\n' >> "$CALLS"; }
install() {
    if [[ "$1" == -d && "$2" == -o ]]; then
        mkdir -p "${@: -1}"
    else
        command install "$@"
    fi
}
ln -s "$TEMP/outside" "$DATA_DIR/navidrome"
if (prepare_navidrome_storage) 2>/dev/null; then fail 'Accepted symlinked Navidrome storage.'; fi
rm "$DATA_DIR/navidrome"
FAIL_START=no
FAIL_DNS=no
compose() {
    printf 'compose %s\n' "$*" >> "$CALLS"
    [[ "$FAIL_START" == no ]]
}
systemctl() {
    printf 'systemctl %s\n' "$*" >> "$CALLS"
    [[ "$FAIL_DNS" == no ]]
}
NAVIDROME_ENABLED=yes
: > "$CALLS"
music_setup
grep -Fxq 'compose up -d --no-deps --wait --wait-timeout 180 navidrome' "$CALLS"
grep -Fxq 'systemctl restart den-dns' "$CALLS"
grep -Fxq 'systemctl start den-ddns.service' "$CALLS"
grep -Fxq 'host-record=music.home.example.net,192.168.1.10' "$DEPLOY_DIR/private/dnsmasq.conf"
grep -Fxq 'NAVIDROME_ENABLED=yes' "$DEPLOY_DIR/private/ddns.env"
grep -Fxq 'DESEC_TOKEN=abcdefghijklmnopqrstuvwxyz12' "$DEPLOY_DIR/private/ddns.env"
jq -e '.http.routers.music.middlewares == ["private", "headers"]' "$DEPLOY_DIR/routes.json" >/dev/null
grep -Fq 'Navidrome - Music' "$DEPLOY_DIR/home/index.html"
music_setup >/dev/null
[[ "$(grep -c '^NAVIDROME_ENABLED=' "$DEPLOY_DIR/private/ddns.env")" == 1 ]]
printf 'retained\n' > "$DATA_DIR/navidrome/fixture"
NAVIDROME_ENABLED=no
: > "$CALLS"
music_setup
grep -Fxq 'compose stop --timeout 120 navidrome' "$CALLS"
! grep -q '^compose up ' "$CALLS"
[[ "$(cat "$DATA_DIR/navidrome/fixture")" == retained ]]
jq -e '.http.routers.music == null' "$DEPLOY_DIR/routes.json" >/dev/null
! grep -Fq 'Navidrome - Music' "$DEPLOY_DIR/home/index.html"
! grep -Fq 'host-record=music.' "$DEPLOY_DIR/private/dnsmasq.conf"
grep -Fxq 'NAVIDROME_ENABLED=no' "$DEPLOY_DIR/private/ddns.env"
NAVIDROME_ENABLED=yes
FAIL_START=yes
: > "$CALLS"
if (music_setup) >/dev/null 2>&1; then fail 'Failed music startup returned success.'; fi
! grep -q '^systemctl ' "$CALLS"
FAIL_START=no
FAIL_DNS=yes
if (music_setup) >/dev/null 2>&1; then fail 'Failed music DNS refresh returned success.'; fi
printf 'Optional music profiles, targeted setup, private routing, DNS, errors and retained data passed.\n'
