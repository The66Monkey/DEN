#!/usr/bin/env bash

validate_system_backup_path() {
    local path="$BACKUP_MOUNT"
    [[ "$(realpath -m "$path")" == "$path" ]] || fail 'System backup path cannot contain symlinks.'
    if [[ ! -e "$path" ]]; then path="$(dirname "$path")"; fi
    [[ -d "$path" && "$(stat -c %d "$path")" == "$(stat -c %d /srv)" ]] ||
        fail 'System backups must be on the same filesystem as /srv.'
}

backup_filesystem_candidates() {
    local devices mounted path fstype uuid type
    devices="$(lsblk -rno PATH,FSTYPE,UUID,TYPE)" || { log 'Could not list backup filesystems.' >&2; return 1; }
    mounted="$(findmnt -rn -o UUID)" || { log 'Could not list mounted filesystems.' >&2; return 1; }
    while read -r path fstype uuid type; do
        [[ "$type" == part || "$type" == disk ]] || continue
        [[ "$fstype" =~ ^(ext4|xfs|btrfs)$ && -n "$uuid" ]] || continue
        if grep -Fxq -- "$uuid" <<< "$mounted"; then continue; fi
        printf '%s %s %s\n' "$path" "$fstype" "$uuid"
    done <<< "$devices"
}

# Mounts the existing backup filesystem, adding an fstab entry when needed.
# Never formats: only an existing ext4/xfs/btrfs filesystem is used.
prepare_backup_mount() {
    local path fstype uuid answer line available
    local -a candidates=()
    if [[ "${ALLOW_SYSTEM_DISK_BACKUP:-no}" == yes ]]; then
        validate_system_backup_path
        [[ -d "$BACKUP_MOUNT" ]] || mkdir -m 700 "$BACKUP_MOUNT"
        validate_system_backup_path
        return
    fi
    mountpoint -q "$BACKUP_MOUNT" && return 0
    mkdir -p "$BACKUP_MOUNT"
    if awk -v m="$BACKUP_MOUNT" '$1 !~ /^#/ && $2 == m { found = 1 } END { exit !found }' /etc/fstab; then
        mount "$BACKUP_MOUNT" || { log "Could not mount $BACKUP_MOUNT from /etc/fstab."; return 1; }
        return 0
    fi
    available="$(backup_filesystem_candidates)" || return 1
    while read -r path fstype uuid; do
        [[ -n "$path" ]] || continue
        if [[ -n "${BACKUP_UUID:-}" ]]; then
            [[ "$uuid" == "$BACKUP_UUID" ]] || continue
        fi
        candidates+=("$path $fstype $uuid")
    done <<< "$available"
    if (( ${#candidates[@]} != 1 )); then
        for line in "${candidates[@]}"; do printf '  %s\n' "$line" >&2; done
        log "Found ${#candidates[@]} unmounted candidate filesystems for $BACKUP_MOUNT. Set BACKUP_UUID to the backup filesystem UUID (lsblk -o NAME,SIZE,FSTYPE,UUID,MODEL)."
        return 1
    fi
    read -r path fstype uuid <<< "${candidates[0]}"
    if [[ -z "${BACKUP_UUID:-}" ]]; then
        if [[ -t 0 && -t 1 ]]; then
            read -r -p "Mount existing $fstype filesystem $path (UUID $uuid) at $BACKUP_MOUNT and add it to /etc/fstab? [y/N] " answer
            [[ "$answer" =~ ^[Yy] ]] || { log 'Backup disk was not mounted.'; return 1; }
        else
            log "Unattended install: set BACKUP_UUID=$uuid to mount $path at $BACKUP_MOUNT."
            return 1
        fi
    fi
    printf 'UUID=%s %s %s defaults,nofail 0 2\n' "$uuid" "$BACKUP_MOUNT" "$fstype" >> /etc/fstab
    systemctl daemon-reload
    mount "$BACKUP_MOUNT" || { log "Could not mount $BACKUP_MOUNT."; return 1; }
}

ensure_backup_mount() {
    local data_filesystem="$DATA_DIR"
    [[ -d "$data_filesystem" ]] || data_filesystem="$(dirname "$DATA_DIR")"
    if [[ "${ALLOW_SYSTEM_DISK_BACKUP:-no}" == yes ]]; then
        [[ -d "$BACKUP_MOUNT" ]] || fail "System backup directory is missing: $BACKUP_MOUNT"
        validate_system_backup_path
    else
        mountpoint -q "$BACKUP_MOUNT" || fail "Backup disk is not mounted: $BACKUP_MOUNT"
        [[ "$(stat -c %d "$BACKUP_MOUNT")" != "$(stat -c %d "$data_filesystem")" ]] || fail 'Backups must be on a separate filesystem.'
    fi
    [[ -w "$BACKUP_MOUNT" ]] || fail 'Backup disk is not writable.'
    if [[ -n "${MEDIA_MOUNT:-}" ]]; then
        check_media_disk
    fi
}

restic_cmd() {
    RESTIC_REPOSITORY="$BACKUP_MOUNT/den-restic" RESTIC_PASSWORD="$RESTIC_PASSWORD" \
        RESTIC_CACHE_DIR="$DATA_DIR/cache/restic" restic "$@"
}

initialize_backup() {
    ensure_backup_mount
    if [[ -d "$BACKUP_MOUNT/den-restic" ]]; then
        restic_cmd snapshots >/dev/null
    else
        restic_cmd init
    fi
}

backup_stack() (
    set -euo pipefail
    ensure_backup_mount || exit 1
    if [[ -n "${MEDIA_MOUNT:-}" ]]; then
        ensure_media_storage || exit 1
    fi
    fluxer_backup || exit 1
    restic_cmd snapshots >/dev/null || exit 1
    local -a running=() other_services=() excludes=()
    local result=0 stopped=false running_services active addon_paused=false
    running_services="$(compose ps --status running --services)" || exit 1
    if [[ -n "$running_services" ]]; then
        mapfile -t running <<< "$running_services"
    fi
    cleanup_backup() {
        result=$?
        trap - EXIT INT TERM
        if [[ "$stopped" == true && ${#running[@]} -gt 0 ]]; then
            if [[ "${QBITTORRENT_VPN_ENABLED:-no}" == yes ]] &&
                [[ " ${running[*]} " == *" qbittorrent "* ]]; then
                local service
                for service in "${running[@]}"; do
                    case "$service" in qbittorrent|torrent-vpn) ;; *) other_services+=("$service") ;; esac
                done
                if [[ ${#other_services[@]} -gt 0 ]]; then
                    compose start --wait --wait-timeout 900 "${other_services[@]}" || result=1
                fi
                compose up -d --force-recreate --wait --wait-timeout 900 torrent-vpn qbittorrent || result=1
            else
                compose start --wait --wait-timeout 900 "${running[@]}" || result=1
            fi
        fi
        if [[ "$addon_paused" == true ]]; then addon_hook after-backup || result=1; fi
        exit "$result"
    }
    trap cleanup_backup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    addon_paused=true
    addon_hook before-backup || exit 1
    if [[ -f "$DEPLOY_DIR/private/backup-excludes" ]]; then
        excludes=(--exclude-file "$DEPLOY_DIR/private/backup-excludes")
    fi
    mkdir -p "$DATA_DIR/system/deployment" || exit 1
    cp -a "$DEPLOY_DIR/." "$DATA_DIR/system/deployment/" || exit 1
    stopped=true
    compose stop --timeout 120 || exit 1
    active="$(compose ps --status running -q)" || exit 1
    [[ -z "$active" ]] || fail 'Containers are still running; no snapshot was taken.'
    restic_cmd backup --host den --tag den-v1 --exclude "$DATA_DIR/cache" "${excludes[@]}" \
        --exclude "$DATA_DIR/infrastructure/adguard/work" "$DATA_DIR"
)

snapshot_details() {
    local snapshot="$1"
    [[ "$snapshot" =~ ^[a-f0-9]{8,64}$ ]] || fail 'Use an explicit hexadecimal snapshot ID, not latest.'
    restic_cmd snapshots --json "$snapshot" | jq -e --arg path "$DATA_DIR" '
        if length == 1 and .[0].hostname == "den" and .[0].paths == [$path] and
            (.[0].tags | index("den-v1")) != null
        then .[0] else error("Not a unique DEN snapshot") end'
}

restore_snapshot() {
    local snapshot="$1" target="$2"
    ensure_backup_mount
    snapshot_details "$snapshot" >/dev/null
    [[ "$target" == /* ]] || fail 'Restore target must be absolute.'
    target="$(realpath -m "$target")"
    [[ "$target" != / ]] || fail 'Never restore over the filesystem root.'
    case "$target/" in
        /|"$DATA_DIR/"*|"$DEPLOY_DIR/"*|"$BACKUP_MOUNT/"*) fail 'Restore into a new staging directory, away from live data and backups.' ;;
    esac
    if [[ -n "${MEDIA_MOUNT:-}" ]]; then
        case "$target/" in
            "$MEDIA_MOUNT/den/"*) fail 'Restore staging cannot be inside live secondary storage.' ;;
        esac
    fi
    [[ ! -e "$target" ]] || fail 'Restore target already exists; DEN never overwrites it.'
    mkdir -p "$target"
    chmod 700 "$target"
    restic_cmd restore "$snapshot" --target "$target" --include "$DATA_DIR/**" --verify
    [[ -f "$target$DATA_DIR/system/deployment/.env" ]] || fail 'Restored deployment configuration is missing.'
    log "Verified restore is staged at $target$DATA_DIR; live services were not changed."
}

promote_restored_data() {
    local restored="$1" directory
    [[ -d "$restored" && ! -L "$restored" ]] || fail 'Verified restore directory is missing or a symlink.'
    if [[ -n "${MEDIA_MOUNT:-}" ]]; then
        check_media_disk
        mkdir -p "$MEDIA_MOUNT/den"
        while IFS= read -r directory; do
            [[ "$(realpath -m "$restored/$directory")" == "$restored/$directory" &&
               "$(realpath -m "$MEDIA_MOUNT/den/$directory")" == "$MEDIA_MOUNT/den/$directory" ]] || fail 'Recovered storage paths cannot contain symlinks.'
            [[ ! -L "$restored/$directory" && ! -L "$MEDIA_MOUNT/den/$directory" ]] || fail 'Recovered storage folders cannot be symlinks.'
            if [[ -d "$restored/$directory" ]]; then
                [[ ! -e "$MEDIA_MOUNT/den/$directory" ]] || rmdir "$MEDIA_MOUNT/den/$directory"
                mkdir -p "$(dirname "$MEDIA_MOUNT/den/$directory")"
                mv "$restored/$directory" "$MEDIA_MOUNT/den/$directory"
            fi
        done < <(secondary_storage_directories)
    fi
    [[ ! -e "$DATA_DIR" ]] || rmdir "$DATA_DIR"
    mv "$restored" "$DATA_DIR"
    configure_media_storage
}

recovery_kit() {
    local destination="$1"
    [[ "$destination" == /* && -d "$destination" ]] || fail 'Choose an existing absolute directory on another device.'
    destination="$(realpath "$destination")"
    [[ "$(stat -c %d "$destination")" != "$(stat -c %d "$DATA_DIR")" ]] || fail 'Save the recovery kit on a separate filesystem.'
    [[ ! -e "$destination/den-recovery-kit" ]] || fail 'Recovery kit already exists; choose another directory.'
    install -d -m 700 "$destination/den-recovery-kit"
    cp -a "$DEPLOY_DIR/." "$destination/den-recovery-kit/"
    chmod 700 "$destination/den-recovery-kit"
    log 'Recovery kit saved. It contains passwords and VPN keys.'
}