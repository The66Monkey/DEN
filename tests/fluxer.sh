#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/lib/core.sh"
source "$ROOT/lib/deploy.sh"
source "$ROOT/lib/fluxer.sh"
TEMP="$(mktemp -d)"
trap 'rm -rf "$TEMP"' EXIT
DEPLOY_DIR="$TEMP/deployment"
DATA_DIR="$TEMP/data"
mkdir -p "$DEPLOY_DIR" "$DATA_DIR"
DOMAIN=home.example.net
LAN_IP=192.168.1.10
LAN_CIDR=192.168.1.0/24
FLUXER_ENABLED=no
write_routes
jq -e '(.http.routers | keys | sort) == ["files", "git", "home", "home-lan-ip", "media", "photos", "server"]' "$DEPLOY_DIR/routes.json" >/dev/null
FLUXER_ENABLED=yes
write_routes
jq -e '
    .http.routers.chat.rule == "Host(`chat.home.example.net`)" and
    .http.routers.chat.middlewares == ["headers"] and
    (all(.http.routers | to_entries[] | select(.key != "chat"); .value.middlewares[0] == "private")) and
    .http.middlewares.private.ipAllowList.sourceRange == ["192.168.1.0/24", "10.44.0.0/24"] and
    .http.services.chat.loadBalancer.servers[0].url == "http://172.30.44.1:29461"
' "$DEPLOY_DIR/routes.json" >/dev/null

REXCTL_BIN="$TEMP/rexctl"
REXCTL_LOG="$TEMP/rexctl.log"
export REXCTL_LOG
cat > "$REXCTL_BIN" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$REXCTL_LOG"
if [[ "${REXCTL_FAIL_BOOT:-no}" == yes && "$*" == *'boot on --yes' ]]; then exit 1; fi
EOF
chmod 700 "$REXCTL_BIN"
LAN_IP=192.168.1.10
install_rexctl() { :; }
fluxer_install
grep -Fq -- "--dir $DEPLOY_DIR/fluxer install --domain chat.$DOMAIN" "$REXCTL_LOG"
grep -Fq -- '--setup browser' "$REXCTL_LOG"
if grep -Fq -- '--voice-ip' "$REXCTL_LOG"; then fail 'Voice public IP discovery overridden.'; fi
if grep -Eq -- '--name|--registration|--sign-in|--skip-email' "$REXCTL_LOG"; then
    fail 'Browser setup received terminal-only options.'
fi
grep -Fq -- "--dir $DEPLOY_DIR/fluxer registration set invite" "$REXCTL_LOG"
fluxer_backup
grep -Fq -- "--dir $DEPLOY_DIR/fluxer backup location $DATA_DIR/fluxer/backups" "$REXCTL_LOG"
grep -Fq -- "--dir $DEPLOY_DIR/fluxer backup" "$REXCTL_LOG"
mkdir -p "$DATA_DIR/fluxer/backups"
printf 'full archive\n' > "$DATA_DIR/fluxer/backups/old.tar.zst"
printf 'new full archive\n' > "$DATA_DIR/fluxer/backups/new.tar.zst"
touch -d '2 minutes ago' "$DATA_DIR/fluxer/backups/old.tar.zst"
fluxer_restore
grep -Fq -- "--dir $DEPLOY_DIR/fluxer config unset voice.public_ip --yes" "$REXCTL_LOG"
grep -Fq -- "--dir $DEPLOY_DIR/fluxer restore $DATA_DIR/fluxer/backups/new.tar.zst --confirm chat.$DOMAIN --yes" "$REXCTL_LOG"
(
    systemctl() {
        case "$*" in
            'show fluxer.service --property=LoadState --value') printf '%s\n' "$LOAD_STATE" ;;
            'show fluxer.service --property=UnitFileState --value') printf '%s\n' "$BOOT_STATE" ;;
            *) return 1 ;;
        esac
    }
    install_rexctl() { :; }
    install() { :; }
    backup_stack() { printf 'backup\n' >> "$REXCTL_LOG"; }
    LOAD_STATE=loaded BOOT_STATE=enabled
    : > "$REXCTL_LOG"
    fluxer_upgrade
    [[ "$(cat "$REXCTL_LOG")" == $'backup\n'"--dir $DEPLOY_DIR/fluxer upgrade --yes"$'\n'"--dir $DEPLOY_DIR/fluxer boot on --yes"$'\nbackup' ]]
    for BOOT_STATE in disabled enabled-runtime; do
        : > "$REXCTL_LOG"
        fluxer_upgrade
        if grep -Fq 'boot on' "$REXCTL_LOG"; then fail "Fluxer boot state $BOOT_STATE was changed."; fi
        [[ "$(grep -c '^backup$' "$REXCTL_LOG")" == 2 ]]
    done
    LOAD_STATE=not-found
    : > "$REXCTL_LOG"
    fluxer_upgrade
    if grep -Fq 'boot on' "$REXCTL_LOG"; then fail 'Absent Fluxer boot service was enabled.'; fi
    LOAD_STATE=masked
    : > "$REXCTL_LOG"
    fluxer_upgrade
    if grep -Fq 'boot on' "$REXCTL_LOG"; then fail 'Masked Fluxer boot service was enabled.'; fi
    LOAD_STATE=loaded BOOT_STATE=enabled
    export REXCTL_FAIL_BOOT=yes
    : > "$REXCTL_LOG"
    if fluxer_upgrade; then fail 'Fluxer boot refresh failure was hidden.'; fi
    [[ "$(tail -1 "$REXCTL_LOG")" == backup ]]
)
fluxer_command() { return 1; }
if fluxer_configure_public_voice; then fail 'Voice configuration failure was hidden.'; fi
FLUXER_ENABLED=no
fluxer_configure_public_voice
printf 'Fluxer optional route and backup hooks passed.\n'