#!/usr/bin/env bash
# shellcheck disable=SC2034,SC1090
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEMP="$(mktemp -d)"
trap 'rm -rf "$TEMP"' EXIT
CALLS="$TEMP/calls"
STATE=active
FAIL_CHECK=no
FAIL_START=no
FAIL_HTTPS=no
HTTPS_STATUS=200
DOMAIN=home.example.net
LAN_IP=192.168.1.10
systemctl() {
    printf 'systemctl %s\n' "$*" >> "$CALLS"
    if [[ "$1" == show ]]; then printf '%s\n' "$STATE"; fi
    if [[ "$1" == is-enabled ]]; then printf 'enabled\n'; fi
    if [[ "$1" == start ]]; then
        [[ "$FAIL_START" == no ]] || return 1
        STATE=active
    fi
    if [[ "$1" == is-active ]]; then [[ "$STATE" == active ]]; fi
}
nvidia-smi() { return 0; }
curl() { printf 'https %s\n' "$*" >> "$CALLS"; printf '%s' "$HTTPS_STATUS"; [[ "$FAIL_HTTPS" == no ]]; }
/usr/local/bin/den() { printf 'health\n' >> "$CALLS"; [[ "$FAIL_CHECK" == no ]]; }
sleep() { printf 'sleep %s\n' "$*" >> "$CALLS"; }
install() { :; }
cat() { printf 'fixture-boot\n'; }
date() { printf 'fixture-time\n'; }
# Exercise the function with an isolated success receipt, without live settings.
source <(sed -n '/^verify_boot()/,/^}$/p' "$ROOT/templates/post-boot-check.sh" |
    sed "s|/srv/den/cache/boot-verified|$TEMP/verified|")
verify_boot >/dev/null
[[ -f "$TEMP/verified" ]]
! grep -q 'systemctl start' "$CALLS"
grep -Fq -- '--resolve home.home.example.net:443:192.168.1.10' "$CALLS"
STATE=failed
: > "$CALLS"
verify_boot >/dev/null
grep -Fxq 'systemctl start den.service' "$CALLS"
STATE=failed
FAIL_START=yes
: > "$CALLS"
if verify_boot >/dev/null 2>&1; then exit 1; fi
[[ "$(grep -c '^systemctl start den.service$' "$CALLS")" == 3 ]]
! grep -q '^health$' "$CALLS"
FAIL_START=no
STATE=active
FAIL_CHECK=yes
: > "$CALLS"
if verify_boot >/dev/null 2>&1; then exit 1; fi
[[ "$(grep -c '^health$' "$CALLS")" == 3 ]]
[[ "$(grep -c '^sleep 30$' "$CALLS")" == 2 ]]
! grep -q 'systemctl start' "$CALLS"
FAIL_CHECK=no
FAIL_HTTPS=yes
: > "$CALLS"
if verify_boot >/dev/null 2>&1; then exit 1; fi
[[ "$(grep -c '^https ' "$CALLS")" == 3 ]]
FAIL_HTTPS=no
HTTPS_STATUS=302
if verify_boot >/dev/null 2>&1; then exit 1; fi
STATE=inactive
: > "$CALLS"
if verify_boot >/dev/null 2>&1; then exit 1; fi
! grep -q 'systemctl start' "$CALLS"

run_lock() (
    ACTION="$1"
    source "$ROOT/lib/core.sh"
    source <(sed -n '/^exec 9>/,/^read_settings/{ /^read_settings/d; p; }' "$ROOT/bin/den" |
        sed "s|/run/lock/den.lock|$TEMP/den.lock|")
)
exec 8>"$TEMP/den.lock"
flock -n 8
status=0
run_lock start >"$TEMP/lock-output" 2>&1 || status=$?
[[ "$status" == 75 ]]
grep -Fq 'service startup will retry after maintenance' "$TEMP/lock-output"
run_lock check >"$TEMP/lock-output"
grep -Fq 'Health check skipped' "$TEMP/lock-output"
status=0
run_lock stop >/dev/null 2>&1 || status=$?
[[ "$status" == 1 ]]
flock -u 8
exec 8>&-
run_lock start
(
    flock() { return 71; }
    for action in start check; do
        status=0
        run_lock "$action" >/dev/null 2>&1 || status=$?
        [[ "$status" == 1 ]]
    done
)
printf 'Post-boot recovery, strict HTTPS, bounded retries and non-restart checks passed.\n'
