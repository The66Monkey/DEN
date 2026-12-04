#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/lib/core.sh"
source "$ROOT/lib/hosts/fedora.sh"
source "$ROOT/lib/deploy.sh"
TEMP="$(mktemp -d)"
trap 'rm -rf "$TEMP"' EXIT
CALLS="$TEMP/calls"
FREE_INSTALLED=no
FAIL_DNF=no
rpm() {
    case "$*" in
        '-E %fedora') printf '44\n' ;;
        '-q ffmpeg-free') [[ "$FREE_INSTALLED" == yes ]] ;;
        '-q ffmpeg') return 0 ;;
        *) return 1 ;;
    esac
}
dnf() { printf '%s\n' "$*" >> "$CALLS"; [[ "$FAIL_DNF" == no ]]; }
ffmpeg() { [[ "$*" == -version ]]; }
install_media_codecs
grep -Fxq 'install -y https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-44.noarch.rpm' "$CALLS"
grep -Fxq 'install -y ffmpeg --allowerasing' "$CALLS"
FREE_INSTALLED=yes
: > "$CALLS"
install_media_codecs
grep -Fxq 'swap -y ffmpeg-free ffmpeg --allowerasing' "$CALLS"
FAIL_DNF=yes
if install_media_codecs; then fail 'Failed codec installation returned success.'; fi
GPU_VENDOR=10de
DRIVER_OK=yes
lspci() { printf '0000:01:00.0 0300: %s:13c2 (rev a1)\n' "$GPU_VENDOR"; }
nvidia-smi() { [[ "$DRIVER_OK" == yes ]]; }
check_nvidia_driver > "$TEMP/driver"
grep -Fq 'NVIDIA driver responds' "$TEMP/driver"
grep -Fq 'NVIDIA Container Toolkit runtime' "$TEMP/driver"
DRIVER_OK=no
check_nvidia_driver > "$TEMP/driver"
grep -Fq 'nvidia-smi failed or is missing' "$TEMP/driver"
GPU_VENDOR=8086
check_nvidia_driver > "$TEMP/driver"
[[ ! -s "$TEMP/driver" ]]

DEPLOY_DIR="$TEMP/deploy"
DRI="$TEMP/dri"
OVERLAY="$DEPLOY_DIR/private/compose.jellyfin-gpu.yml"
mkdir -p "$DEPLOY_DIR/private" "$DRI"
NVIDIA_INSTALLED=no
GPU_READY=no
RUNTIMES='{}'
FAIL_INFO=no
FAIL_STAT=no
command() {
    if [[ "$*" == '-v nvidia-smi' && "$NVIDIA_INSTALLED" == no ]]; then return 1; fi
    builtin command "$@"
}
nvidia-smi() { [[ "$GPU_READY" == yes ]]; }
docker() {
    [[ "$*" == 'info --format {{json .Runtimes}}' ]] || return 1
    [[ "$FAIL_INFO" == no ]] || return 1
    printf '%s\n' "$RUNTIMES"
}
stat() {
    [[ "$FAIL_STAT" == no ]] || return 1
    case "${*: -1}" in
        */renderD128|*/renderD130) printf '105\n' ;;
        */renderD129) printf '109\n' ;;
        *) command stat "$@" ;;
    esac
}
printf 'stale GPU mapping\n' > "$OVERLAY"
write_jellyfin_gpu_config "$DRI"
[[ ! -e "$OVERLAY" ]]
write_jellyfin_gpu_config "$TEMP/missing-dri"
[[ ! -e "$OVERLAY" ]]

ln -s /dev/null "$DRI/renderD128"
ln -s /dev/zero "$DRI/renderD129"
ln -s /dev/null "$DRI/renderD130"
ln -s /dev/null "$DRI/card1"
touch "$DRI/renderD131"
write_jellyfin_gpu_config "$DRI"
jq -e --arg dri "$DRI" '
    .services.jellyfin as $j |
    ($j.devices == [
        {source: ($dri + "/renderD128"), target: ($dri + "/renderD128"), permissions: "rwm"},
        {source: ($dri + "/renderD129"), target: ($dri + "/renderD129"), permissions: "rwm"},
        {source: ($dri + "/renderD130"), target: ($dri + "/renderD130"), permissions: "rwm"}
    ]) and ($j.group_add == ["105", "109"]) and
    ($j.deploy == null) and ($j.privileged == null) and ($j.security_opt == null)
' "$OVERLAY" >/dev/null
[[ "$(command stat -c %a "$OVERLAY")" == 600 ]]
cp "$OVERLAY" "$TEMP/drm-only.json"
FAIL_STAT=yes
if write_jellyfin_gpu_config "$DRI"; then fail 'Failed render-device inspection returned success.'; fi
cmp "$OVERLAY" "$TEMP/drm-only.json"
FAIL_STAT=no

NVIDIA_INSTALLED=yes
GPU_READY=yes
RUNTIMES='{"nvidia":{"path":"nvidia-container-runtime"},"runc":{"path":"runc"}}'
write_jellyfin_gpu_config "$DRI"
jq -e '
    (.services.jellyfin.devices | length == 3) and
    (.services.jellyfin.deploy.resources.reservations.devices == [
        {driver: "nvidia", count: "all", capabilities: ["gpu"]}
    ]) and (.services.jellyfin.environment.NVIDIA_DRIVER_CAPABILITIES == "compute,video,utility")
' "$OVERLAY" >/dev/null
write_jellyfin_gpu_config "$TEMP/missing-dri"
jq -e '
    (.services.jellyfin.devices == null) and
    (.services.jellyfin.deploy.resources.reservations.devices[0].driver == "nvidia")
' "$OVERLAY" >/dev/null
cp "$OVERLAY" "$TEMP/nvidia-only.json"
FAIL_INFO=yes
if write_jellyfin_gpu_config "$DRI"; then fail 'Failed Docker runtime inspection returned success.'; fi
cmp "$OVERLAY" "$TEMP/nvidia-only.json"
FAIL_INFO=no
RUNTIMES='[]'
if write_jellyfin_gpu_config "$DRI" 2>"$TEMP/gpu-error"; then fail 'Invalid Docker runtime data accepted.'; fi
cmp "$OVERLAY" "$TEMP/nvidia-only.json"
RUNTIMES='{}'
write_jellyfin_gpu_config "$DRI" 2>"$TEMP/gpu-warning"
grep -Fq 'Docker has no NVIDIA runtime' "$TEMP/gpu-warning"
cmp "$OVERLAY" "$TEMP/drm-only.json"
GPU_READY=no
write_jellyfin_gpu_config "$DRI" 2>"$TEMP/gpu-warning"
grep -Fq 'nvidia-smi failed' "$TEMP/gpu-warning"
cmp "$OVERLAY" "$TEMP/drm-only.json"
NVIDIA_INSTALLED=no
rm "$DRI/renderD128" "$DRI/renderD129" "$DRI/renderD130"
write_jellyfin_gpu_config "$DRI"
[[ ! -e "$OVERLAY" ]]
[[ -z "$(find "$DEPLOY_DIR/private" -name 'compose.jellyfin-gpu.*' -print -quit)" ]]
printf 'Media codecs, driver warnings and automatic Jellyfin DRM/NVIDIA GPU access passed.\n'
