#!/usr/bin/env bash

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/torrent-vpn.sh"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/cockpit.sh"

addon_hook() {
    local hook="$DEPLOY_DIR/private/addon-hook"
    [[ -e "$hook" || -L "$hook" ]] || return 0
    [[ -f "$hook" && ! -L "$hook" && "$(stat -c %u "$hook")" == "$EUID" ]] ||
        fail 'Add-on hook must be a regular file owned by the DEN administrator.'
    (( (8#$(stat -c %a "$hook") & 022) == 0 )) || fail 'Add-on hook cannot be writable by group or others.'
    bash "$hook" "$1"
}

write_jellyfin_gpu_config() {
    local dri="${1:-/dev/dri}" device group nvidia=false runtimes config candidate
    local overlay="$DEPLOY_DIR/private/compose.jellyfin-gpu.yml"
    local -a devices=() groups=()
    for device in "$dri"/renderD[0-9]*; do
        [[ -c "$device" ]] || continue
        group="$(stat -Lc %g "$device")" || return 1
        devices+=("$device")
        groups+=("$group")
    done
    if command -v nvidia-smi >/dev/null 2>&1; then
        if nvidia-smi >/dev/null 2>&1; then
            runtimes="$(docker info --format '{{json .Runtimes}}')" || return 1
            nvidia="$(jq -er 'if type == "object" then has("nvidia") | tostring else error("Invalid Docker runtimes") end' <<< "$runtimes")" || return 1
            if [[ "$nvidia" != true ]]; then
                log 'WARNING: NVIDIA driver works but Docker has no NVIDIA runtime. Register NVIDIA Container Toolkit with Docker to expose it to Jellyfin.' >&2
            fi
        else
            log 'WARNING: nvidia-smi failed; NVIDIA GPU access was not enabled for Jellyfin.' >&2
        fi
    fi
    if [[ ${#devices[@]} == 0 && "$nvidia" == false ]]; then
        rm -f "$overlay"
        return
    fi
    config="$(jq -cn --argjson nvidia "$nvidia" \
        --argjson groups "$(jq -cn --args '$ARGS.positional | unique' "${groups[@]}")" \
        --args '
        {services: {jellyfin:
            (if ($ARGS.positional | length) > 0 then {
                devices: ($ARGS.positional | map({source: ., target: ., permissions: "rwm"})),
                group_add: $groups
            } else {} end) +
            (if $nvidia then {
                environment: {NVIDIA_DRIVER_CAPABILITIES: "compute,video,utility"},
                deploy: {resources: {reservations: {devices: [
                    {driver: "nvidia", count: "all", capabilities: ["gpu"]}
                ]}}}
            } else {} end)
        }}
    ' "${devices[@]}")" || return 1
    install -d -m 700 "$DEPLOY_DIR/private" || return 1
    candidate="$(mktemp "$DEPLOY_DIR/private/compose.jellyfin-gpu.XXXXXX")" || return 1
    if ! printf '%s\n' "$config" > "$candidate" || ! mv -f "$candidate" "$overlay"; then
        rm -f "$candidate"
        return 1
    fi
}

compose() {
    local -a profiles=()
    local -a files=(-f "$DEPLOY_DIR/compose.yml")
    write_jellyfin_gpu_config || return 1
    if [[ -f "$DEPLOY_DIR/private/compose.jellyfin-gpu.yml" ]]; then
        files+=(-f "$DEPLOY_DIR/private/compose.jellyfin-gpu.yml")
    fi
    case "${1:-}" in up|start|run) ensure_media_storage ;; esac
    if [[ "${QBITTORRENT_ENABLED:-no}" == yes ]]; then
        profiles+=(--profile torrents)
        files+=(-f "$DEPLOY_DIR/templates/compose.torrents.yml")
        if [[ "${QBITTORRENT_VPN_ENABLED:-no}" == yes ]]; then
            files+=(-f "$DEPLOY_DIR/templates/compose.torrent-vpn.yml")
        fi
    fi
    if [[ "${ACME_CHALLENGE:-http}" == dns || "${ACME_CHALLENGE:-http}" == dns-desec ]]; then
        case "${DNS_PROVIDER:-desec}" in
            desec) files+=(-f "$DEPLOY_DIR/templates/compose.dns.yml") ;;
            dynu) files+=(-f "$DEPLOY_DIR/templates/compose.dns-dynu.yml") ;;
            *) fail 'DNS_PROVIDER must be desec or dynu.' ;;
        esac
    fi
    if [[ -f "$DEPLOY_DIR/private/external-edge" ]]; then
        files+=(-f "$DEPLOY_DIR/templates/compose.external-edge.yml")
    fi
    if [[ -f "$DEPLOY_DIR/private/compose-custom.yml" ]]; then
        files+=(-f "$DEPLOY_DIR/private/compose-custom.yml")
    fi
    if [[ -f "$DEPLOY_DIR/private/compose-addon.yml" ]]; then
        files+=(-f "$DEPLOY_DIR/private/compose-addon.yml")
    fi
    env -i PATH="$PATH" HOME="${HOME:-/root}" docker compose \
        --project-name den --project-directory "$DEPLOY_DIR" \
        --env-file "$DEPLOY_DIR/.env" "${files[@]}" "${profiles[@]}" "$@"
}

check_media_disk() {
    [[ -n "${MEDIA_MOUNT:-}" ]] || return 0
    [[ "$(realpath -e "$MEDIA_MOUNT")" == "$MEDIA_MOUNT" ]] || fail 'MEDIA_MOUNT cannot contain symlinks.'
    mountpoint -q "$MEDIA_MOUNT" || fail "Mount the secondary storage disk first: $MEDIA_MOUNT"
    [[ -w "$MEDIA_MOUNT" ]] || fail 'Secondary storage disk is not writable.'
    case "$(findmnt -n -o FSTYPE --mountpoint "$MEDIA_MOUNT")" in
        ext4|xfs|btrfs) ;;
        *) fail 'Secondary storage needs a local ext4, XFS, or Btrfs filesystem with Linux ownership and SELinux support.' ;;
    esac
    [[ "$(stat -c %d "$MEDIA_MOUNT")" != "$(stat -c %d /srv)" ]] || fail 'Secondary storage must be a different filesystem from the OS data root.'
    if [[ "$(stat -c %d "$MEDIA_MOUNT")" == "$(stat -c %d "$BACKUP_MOUNT")" ]]; then
        [[ "${ALLOW_SHARED_MEDIA_BACKUP:-no}" == yes ]] || fail 'Secondary storage and backups must be on different filesystems unless ALLOW_SHARED_MEDIA_BACKUP=yes.'
    fi
}

secondary_storage_directories() {
    printf '%s\n' media downloads
    if [[ "${SECONDARY_CACHE_ENABLED:-no}" == yes ]]; then
        printf '%s\n' cache/jellyfin cache/immich ai/ollama/models ai/webui/cache ai/rag/embedding
    fi
}

ensure_media_storage() {
    [[ -n "${MEDIA_MOUNT:-}" ]] || return 0
    check_media_disk
    local directory
    while IFS= read -r directory; do
        mountpoint -q "$DATA_DIR/$directory" || fail "Secondary storage bind mount is missing: $DATA_DIR/$directory"
        [[ "$(realpath -e "$MEDIA_MOUNT/den/$directory")" == "$MEDIA_MOUNT/den/$directory" ]] || fail 'Secondary storage folders cannot contain symlinks.'
        [[ "$DATA_DIR/$directory" -ef "$MEDIA_MOUNT/den/$directory" ]] || fail "Wrong secondary storage bind mount: $DATA_DIR/$directory"
    done < <(secondary_storage_directories)
}

media_mount_unit() {
    local directory="$1" disk_unit
    disk_unit="$(systemd-escape --path --suffix=mount "$MEDIA_MOUNT")"
    cat <<EOF
[Unit]
Description=DEN secondary $directory storage
RequiresMountsFor=$MEDIA_MOUNT/den/$directory
BindsTo=$disk_unit
After=$disk_unit

[Mount]
What=$MEDIA_MOUNT/den/$directory
Where=$DATA_DIR/$directory
Type=none
Options=bind

[Install]
WantedBy=multi-user.target
EOF
}

configure_media_storage() {
    [[ -n "${MEDIA_MOUNT:-}" ]] || return 0
    check_media_disk
    local directory unit units='' paths=''
    while IFS= read -r directory; do
        [[ ! -L "$DATA_DIR" && ! -L "$DATA_DIR/$directory" ]] || fail 'DEN storage paths cannot be symlinks.'
        [[ "$(realpath -m "$DATA_DIR/$directory")" == "$DATA_DIR/$directory" &&
           "$(realpath -m "$MEDIA_MOUNT/den/$directory")" == "$MEDIA_MOUNT/den/$directory" ]] || fail 'Storage folders cannot contain symlinks.'
        mkdir -p "$MEDIA_MOUNT/den/$directory" "$DATA_DIR/$directory"
        [[ "$(realpath -e "$MEDIA_MOUNT/den/$directory")" == "$MEDIA_MOUNT/den/$directory" ]] || fail 'Secondary storage folders cannot contain symlinks.'
        [[ -z "$(find "$DATA_DIR/$directory" -mindepth 1 -print -quit)" ]] || fail "Existing $directory requires an explicit migration; DEN will not hide it with a mount."
        unit="$(systemd-escape --path --suffix=mount "$DATA_DIR/$directory")"
        [[ ! -e "/etc/systemd/system/$unit" ]] || fail "Storage mount unit already exists: $unit"
        units+=" $unit"
        paths+=" $DATA_DIR/$directory"
    done < <(secondary_storage_directories)
    while IFS= read -r directory; do
        unit="$(systemd-escape --path --suffix=mount "$DATA_DIR/$directory")"
        media_mount_unit "$directory" > "/etc/systemd/system/$unit"
        chmod 644 "/etc/systemd/system/$unit"
    done < <(secondary_storage_directories)
    # Attach shared-daemon dependencies only after their mounts are active.
    systemctl daemon-reload
    while IFS= read -r directory; do
        unit="$(systemd-escape --path --suffix=mount "$DATA_DIR/$directory")"
        systemctl enable --now "$unit"
    done < <(secondary_storage_directories)
    ensure_media_storage
    install -d -m 755 /etc/systemd/system/den.service.d
    cat > /etc/systemd/system/den.service.d/den-storage.conf <<EOF
[Unit]
RequiresMountsFor=${paths# }
BindsTo=$units
After=$units
EOF
    chmod 644 /etc/systemd/system/den.service.d/den-storage.conf
    if [[ "${SECONDARY_CACHE_ENABLED:-no}" == yes ]]; then
        install -d -m 755 /etc/systemd/system/den-ai-ollama.service.d
        unit="$(systemd-escape --path --suffix=mount "$DATA_DIR/ai/ollama/models")"
        cat > /etc/systemd/system/den-ai-ollama.service.d/den-storage.conf <<EOF
[Unit]
RequiresMountsFor=$DATA_DIR/ai/ollama/models
BindsTo=$unit
After=$unit
EOF
        chmod 644 /etc/systemd/system/den-ai-ollama.service.d/den-storage.conf
    fi
    install -d -m 755 /etc/systemd/system/docker.service.d
    cat > /etc/systemd/system/docker.service.d/den-storage.conf <<EOF
[Unit]
RequiresMountsFor=${paths# }
EOF
    chmod 644 /etc/systemd/system/docker.service.d/den-storage.conf
    systemctl daemon-reload
}

write_homepage() {
    local dns_admin=no addon='{}'
    if [[ -f "$DEPLOY_DIR/private/home-addon.json" ]]; then
        addon="$(jq -ce '
            . as $manifest |
            type == "object" and (.title | type == "string") and
            (.features | type == "array") and all(.features[];
                (.label | type == "string") and (.description | type == "string") and
                (.enabled | type == "boolean") and (.url | type == "string") and
                (.url | test("^https://[^[:space:]<>]+$")))
            | if . then $manifest else error("Invalid homepage add-on manifest") end
        ' "$DEPLOY_DIR/private/home-addon.json")" || return 1
    fi
    if [[ -f "$DEPLOY_DIR/private/external-edge" && -f "$DEPLOY_DIR/private/infrastructure/compose.yml" ]]; then dns_admin=yes; fi
    install -d -m 755 "$DEPLOY_DIR/home" || return 1
    install -m 644 "$DEPLOY_DIR/docs/images/mascot.png" "$DEPLOY_DIR/home/mascot.png" || return 1
    jq -nr --arg domain "$DOMAIN" --arg ip "$LAN_IP" \
        --arg fluxer "${FLUXER_ENABLED:-no}" --arg torrents "${QBITTORRENT_ENABLED:-no}" --arg dns_admin "$dns_admin" --arg cockpit "${COCKPIT_ENABLED:-yes}" \
        --argjson addon "$addon" \
        --rawfile template "$DEPLOY_DIR/templates/home.html" '
        ([
            {name: "media", label: "Jellyfin - Media", mark: "jellyfin", symbol: "J"},
            {name: "photos", label: "Immich - Photos", mark: "immich", symbol: "I"},
            {name: "files", label: "Nextcloud - Files", mark: "nextcloud", symbol: "N"},
            {name: "git", label: "Forgejo - Git", mark: "forgejo", symbol: "F"}
        ] + (if $fluxer == "yes" then [
            {name: "chat", label: "Fluxer - Chat (public, invite-only)", mark: "fluxer", symbol: "F"},
            {name: "chat", path: "/admin", label: "Fluxer - Administration", mark: "fluxer", symbol: "F"}
        ] else [] end)
          + (if $torrents == "yes" then [{name: "downloads", label: "qBittorrent - Downloads", mark: "qbittorrent", symbol: "q"}] else [] end)
          + (if $dns_admin == "yes" then [{name: "dns", label: "AdGuard Home - DNS", mark: "adguard", symbol: "A"}] else [] end)
          + (if $cockpit == "yes" then [{name: "server", label: "Cockpit - Server administration", mark: "cockpit", symbol: "C"}] else [] end)
        | map("<li><a class=\"service-card\" href=\"https://" + (.name + "." + $domain | @html) + ((.path // "/") | @html) + "\"><span class=\"service-mark mark-" + (.mark | @html) + "\" aria-hidden=\"true\">" + (.symbol | @html) + "</span><span class=\"service-name\">" + (.label | @html) + "</span><span class=\"service-arrow\" aria-hidden=\"true\">Open</span></a></li>")
        | join("\n")) as $services |
        (if $addon == {} then "" else
            "<section class=\"addon-section\" aria-labelledby=\"addon-heading\"><h2 id=\"addon-heading\">" +
            ($addon.title | @html) + "</h2><nav aria-label=\"Add-on services\"><ul>" +
            ($addon.features | map(select(.enabled) |
                "<li><a class=\"service-card\" href=\"" + (.url | @html) + "\"><span class=\"service-mark mark-addon\" aria-hidden=\"true\">+</span><span class=\"service-copy\"><span class=\"service-name\">" + (.label | @html) +
                "</span><small>" + (.description | @html) + "</small></span><span class=\"service-arrow\" aria-hidden=\"true\">Open</span></a></li>") | join("\n")) +
            "</ul></nav>" +
            (if any($addon.features[]; .enabled | not) then
                "<details><summary><small>Other features (not enabled)</small></summary><ul>" +
                ($addon.features | map(select(.enabled | not) |
                    "<li>" + (.label | @html) + " - " + (.description | @html) + "</li>") | join("\n")) +
                "</ul></details>" else "" end) + "</section>"
         end) as $addon_section |
        reduce [
            ["{{DOMAIN}}", ($domain | @html)],
            ["{{LAN_IP}}", ($ip | @html)],
            ["{{SERVICES}}", $services],
            ["{{ADDON_SECTION}}", $addon_section]
        ][] as $replacement ($template; split($replacement[0]) | join($replacement[1]))
    ' > "$DEPLOY_DIR/home/index.html" || return 1
    chmod 644 "$DEPLOY_DIR/home/index.html"
}

write_routes() {
    local torrent_host=qbittorrent candidate merged custom dns_admin=no
    require_tv_infrastructure
    candidate="$(mktemp)" || return 1
    merged="$(mktemp)" || { rm -f "$candidate"; return 1; }
    if [[ "${QBITTORRENT_VPN_ENABLED:-no}" == yes ]]; then torrent_host=torrent-vpn; fi
    if [[ -f "$DEPLOY_DIR/private/external-edge" && -f "$DEPLOY_DIR/private/infrastructure/compose.yml" ]]; then dns_admin=yes; fi
    jq -n --arg domain "$DOMAIN" --arg ip "$LAN_IP" --arg lan "$LAN_CIDR" --arg tv "${TV_CIDR:-}" --arg cockpit "${COCKPIT_ENABLED:-yes}" --arg fluxer "${FLUXER_ENABLED:-no}" --arg torrents "${QBITTORRENT_ENABLED:-no}" --arg dns_admin "$dns_admin" --arg provider "${DNS_PROVIDER:-desec}" --arg challenge "${ACME_CHALLENGE:-http}" --arg qbit "http://$torrent_host:$QBITTORRENT_WEBUI_PORT" --arg chat "http://172.30.44.1:$FLUXER_PROXY_PORT" '
        {http: {
            middlewares: ({
                private: {ipAllowList: {sourceRange: [$lan, "10.44.0.0/24"]}},
                headers: {headers: {contentTypeNosniff: true, referrerPolicy: "same-origin"}},
                dav: {redirectRegex: {
                    regex: "https://(.*)/.well-known/(?:card|cal)dav",
                    replacement: "https://${1}/remote.php/dav/", permanent: true}}
            } + (if $tv != "" then {
                "media-private": {ipAllowList: {sourceRange: [$lan, "10.44.0.0/24", $tv]}}
            } else {} end)),
            serversTransports: (if $cockpit == "yes" then {
                cockpit: {rootCAs: ["/etc/traefik/cockpit/ca.crt"], serverName: "den-cockpit"}
            } else {} end),
            routers: (reduce (["home", "media", "photos", "files", "git"] + (if $fluxer == "yes" then ["chat"] else [] end) + (if $torrents == "yes" then ["downloads"] else [] end) + (if $dns_admin == "yes" then ["dns"] else [] end) + (if $cockpit == "yes" then ["server"] else [] end))[] as $name ({};
                .[$name] = {rule: ("Host(`" + (if $name == "chat" then "chat." else $name + "." end) + $domain + "`)") ,
                    entryPoints: ["websecure"], service: $name,
                    middlewares: ((if $name == "chat" then ["headers"] elif $name == "media" and $tv != "" then ["media-private", "headers"] else ["private", "headers"] end) + (if $name == "files" then ["dav"] else [] end)),
                    tls: ({certResolver: "home"} + (if $provider == "dynu" and ($challenge == "dns" or $challenge == "dns-desec") then
                        {domains: [{main: ("*." + $domain)}]} else {} end))}) + {
                "home-lan-ip": {
                    rule: ("Host(`" + $ip + "`)"), entryPoints: ["websecure"],
                    service: "home", middlewares: ["private", "headers"], tls: {}
                }}),
            services: ({
                home: {loadBalancer: {servers: [{url: "http://homepage:80"}]}},
                media: {loadBalancer: {servers: [{url: "http://jellyfin:8096"}]}},
                photos: {loadBalancer: {servers: [{url: "http://immich-server:2283"}]}},
                files: {loadBalancer: {servers: [{url: "http://nextcloud:80"}]}},
                git: {loadBalancer: {servers: [{url: "http://forgejo:3000"}]}}
            } + (if $fluxer == "yes" then {chat: {loadBalancer: {servers: [{url: $chat}]}}} else {} end)
              + (if $torrents == "yes" then {downloads: {loadBalancer: {servers: [{url: $qbit}]}}} else {} end)
              + (if $dns_admin == "yes" then {dns: {loadBalancer: {servers: [{url: "http://dns:3000"}]}}} else {} end)
              + (if $cockpit == "yes" then {server: {loadBalancer: {servers: [{url: "https://172.30.44.1:9090"}], serversTransport: "cockpit"}}} else {} end))
        }}' > "$candidate" || { rm -f "$candidate" "$merged"; return 1; }
    for custom in "$DEPLOY_DIR/private/routes-custom.json" "$DEPLOY_DIR/private/routes-addon.json"; do
        [[ -f "$custom" ]] || continue
        if ! jq -s -e -f "$DEPLOY_DIR/templates/merge-routes.jq" \
            "$candidate" "$custom" > "$merged"; then
            rm -f "$candidate" "$merged"
            return 1
        fi
        cp "$merged" "$candidate" || { rm -f "$candidate" "$merged"; return 1; }
    done
    cat "$candidate" > "$DEPLOY_DIR/routes.json" || { rm -f "$candidate" "$merged"; return 1; }
    rm -f "$candidate" "$merged"
}

infrastructure_compose() {
    env -i PATH="$PATH" HOME="${HOME:-/root}" docker compose \
        --project-name den-infrastructure \
        --project-directory "$DEPLOY_DIR/private/infrastructure" \
        --env-file "$DEPLOY_DIR/private/infrastructure/.env" \
        -f "${DEN_INFRASTRUCTURE_COMPOSE_FILE:-$DEPLOY_DIR/private/infrastructure/compose.yml}" "$@"
}

prepare_storage() {
    local directory
    ensure_media_storage
    [[ ! -L "$DATA_DIR" && ! -L "$DEPLOY_DIR" ]] || fail 'DEN roots cannot be symlinks.'
    mkdir -p "$DATA_DIR"
    chmod 755 "$DATA_DIR"
    for directory in traefik jellyfin media/movies media/tv media/music cache/jellyfin cache/immich immich/library immich/database nextcloud/html nextcloud/database forgejo system; do
        mkdir -p "$DATA_DIR/$directory"
    done
    chmod 700 "$DATA_DIR/system" "$DATA_DIR/traefik"
    chown 1000:1000 "$DATA_DIR/jellyfin" "$DATA_DIR/cache/jellyfin" "$DATA_DIR/media" \
        "$DATA_DIR/media/movies" "$DATA_DIR/media/tv" "$DATA_DIR/media/music" "$DATA_DIR/forgejo"
    if [[ "${QBITTORRENT_ENABLED:-no}" == yes ]]; then
        mkdir -p "$DATA_DIR/qbittorrent" "$DATA_DIR/downloads/incomplete" "$DATA_DIR/downloads/complete"
        prepare_qbittorrent_config "$DATA_DIR/qbittorrent" "downloads.$DOMAIN"
        chown 1000:1000 "$DATA_DIR/qbittorrent" "$DATA_DIR/qbittorrent/qBittorrent" \
            "$DATA_DIR/qbittorrent/qBittorrent/qBittorrent.conf" \
            "$DATA_DIR/downloads" "$DATA_DIR/downloads/incomplete" "$DATA_DIR/downloads/complete"
    fi
    [[ -f "$DATA_DIR/traefik/acme.json" ]] || install -m 600 /dev/null "$DATA_DIR/traefik/acme.json"
}

prepare_qbittorrent_config() {
    local directory="$1" domains="$2"
    [[ ! -L "$directory" ]] || fail 'qBittorrent configuration directory cannot be a symlink.'
    mkdir -p "$directory/qBittorrent"
    [[ ! -L "$directory/qBittorrent" && ! -L "$directory/qBittorrent/qBittorrent.conf" ]] || fail 'qBittorrent configuration cannot be a symlink.'
    [[ ! -e "$directory/qBittorrent/qBittorrent.conf" ]] || return 0
    (
        umask 077
        cat > "$directory/qBittorrent/qBittorrent.conf" <<EOF
[LegalNotice]
Accepted=true

[BitTorrent]
Session\\DefaultSavePath=/downloads/complete/
Session\\TempPath=/downloads/incomplete/
Session\\TempPathEnabled=true
Session\\Port=$QBITTORRENT_PEER_PORT
Session\\UseUPnP=false

[Preferences]
Connection\\UPnP=false
Downloads\\SavePath=/downloads/complete/
Downloads\\TempPath=/downloads/incomplete/
Downloads\\TempPathEnabled=true
WebUI\\Address=*
WebUI\\Port=$QBITTORRENT_WEBUI_PORT
WebUI\\ServerDomains=$domains
WebUI\\HostHeaderValidation=true
WebUI\\CSRFProtection=true
WebUI\\LocalHostAuth=true
WebUI\\AuthSubnetWhitelistEnabled=false
EOF
    )
}

check_host() {
    [[ "$EUID" == 0 ]] || fail 'Run installation with sudo.'
    local ID flag memory
    source /etc/os-release
    [[ "$ID" == fedora ]] || fail 'DEN currently targets Fedora Server only.'
    [[ "$(uname -m)" == x86_64 ]] || fail 'DEN currently tests x86_64 PCs only.'
    for flag in cx16 lahf_lm popcnt sse4_1 sse4_2 ssse3; do
        grep -qm1 -w "$flag" /proc/cpuinfo || fail "CPU lacks $flag; Immich needs x86-64-v2 (usually 2012 or newer)."
    done
    memory="$(awk '/MemTotal/ {print $2}' /proc/meminfo)"
    (( memory >= 3500000 )) || fail 'At least 4 GB RAM is required for a minimal install; 8 GB for all optional services.'
    if (( memory < 7500000 )); then
        log 'Under 8 GB RAM: keep optional services disabled and expect Immich machine learning to run slowly.'
    fi
    if [[ "$FLUXER_ENABLED" == yes && "$memory" -lt 15000000 ]]; then
        log 'Fluxer is enabled on a host with under 16 GB RAM; expect resource pressure with Immich.'
    fi
    ip -4 -o address show | grep -Fq " $LAN_IP/" || fail 'LAN_IP is not assigned to this server.'
    [[ ! -e /etc/wireguard/wg0.conf && ! -e /etc/systemd/system/den.service ]] || fail 'Existing wg0 or DEN installation found.'
    if ss -H -ltn '( sport = :80 or sport = :443 )' | grep -q .; then fail 'TCP 80/443 is already in use.'; fi
    if ss -H -lun "( sport = :$WIREGUARD_PORT )" | grep -q .; then fail "UDP $WIREGUARD_PORT is already in use."; fi
    if [[ "$FLUXER_ENABLED" == yes ]]; then
        if ss -H -ltn '( sport = :7881 )' | grep -q .; then fail 'Fluxer TCP 7881 is already in use.'; fi
        if ss -H -lun '( sport = :7882 )' | grep -q .; then fail 'Fluxer UDP 7882 is already in use.'; fi
    fi
    [[ ! -e "$DEPLOY_DIR/.env" ]] || fail 'DEN is already configured.'
    [[ ! -d "$DATA_DIR" || -z "$(find "$DATA_DIR" -mindepth 1 -print -quit)" ]] || fail '/srv/den is not empty; use recovery instead.'
    if [[ "${1:-}" == prepare-backup ]]; then
        prepare_backup_mount || fail 'Backup storage is not available.'
    fi
    if [[ "${ALLOW_SYSTEM_DISK_BACKUP:-no}" == yes ]]; then
        validate_system_backup_path
    else
        mountpoint -q "$BACKUP_MOUNT" || fail 'Mount your separate backup disk first.'
        [[ "$(stat -c %d "$BACKUP_MOUNT")" != "$(stat -c %d /srv)" ]] || fail 'Backup disk must be a different filesystem from /srv.'
    fi
    check_media_disk
    if [[ -n "${MEDIA_MOUNT:-}" ]]; then
        while IFS= read -r flag; do
            [[ "$(realpath -m "$MEDIA_MOUNT/den/$flag")" == "$MEDIA_MOUNT/den/$flag" ]] || fail 'Secondary storage folders cannot contain symlinks.'
            [[ ! -L "$MEDIA_MOUNT/den" && ! -L "$MEDIA_MOUNT/den/$flag" ]] || fail 'Secondary storage folders cannot be symlinks.'
            [[ ! -d "$MEDIA_MOUNT/den/$flag" || -z "$(find "$MEDIA_MOUNT/den/$flag" -mindepth 1 -print -quit)" ]] || fail "Secondary DEN $flag is not empty; use an explicit recovery or migration."
        done < <(secondary_storage_directories)
    fi
}

write_vpn() {
    local server_key client_key public_key client_public
    umask 077
    server_key="$(wg genkey)"; client_key="$(wg genkey)"
    public_key="$(printf '%s' "$server_key" | wg pubkey)"
    client_public="$(printf '%s' "$client_key" | wg pubkey)"
    mkdir -p "$DEPLOY_DIR/private"
    cat > "$DEPLOY_DIR/private/wg0.conf" <<EOF
[Interface]
Address = 10.44.0.1/24
ListenPort = $WIREGUARD_PORT
PrivateKey = $server_key
PostUp = iptables -I FORWARD 1 -i %i -d $LAN_CIDR -j ACCEPT; iptables -I FORWARD 1 -o %i -s $LAN_CIDR -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT; iptables -t nat -A POSTROUTING -s 10.44.0.0/24 -d $LAN_CIDR -j MASQUERADE
PostDown = iptables -D FORWARD -i %i -d $LAN_CIDR -j ACCEPT; iptables -D FORWARD -o %i -s $LAN_CIDR -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT; iptables -t nat -D POSTROUTING -s 10.44.0.0/24 -d $LAN_CIDR -j MASQUERADE

[Peer]
PublicKey = $client_public
AllowedIPs = 10.44.0.2/32
EOF
    cat > "$DEPLOY_DIR/private/home.conf" <<EOF
[Interface]
PrivateKey = $client_key
Address = 10.44.0.2/32
DNS = 10.44.0.1

[Peer]
PublicKey = $public_key
Endpoint = vpn.$DOMAIN:$WIREGUARD_PORT
AllowedIPs = 10.44.0.0/24, $LAN_CIDR
PersistentKeepalive = 25
EOF
    write_vpn_dns > "$DEPLOY_DIR/private/dnsmasq.conf"
    chmod 700 "$DEPLOY_DIR/private"
    chmod 600 "$DEPLOY_DIR/private/"*.conf
}

write_vpn_dns() {
    local name
    cat <<EOF
port=53
listen-address=10.44.0.1
bind-interfaces
no-resolv
server=1.1.1.1
server=1.0.0.1
EOF
    for name in home media photos files git; do
        printf 'host-record=%s.%s,%s\n' "$name" "$DOMAIN" "$LAN_IP"
    done
    if [[ "${FLUXER_ENABLED:-no}" == yes ]]; then
        printf 'host-record=chat.%s,%s\n' "$DOMAIN" "$LAN_IP"
    fi
    if [[ "${QBITTORRENT_ENABLED:-no}" == yes ]]; then
        printf 'host-record=downloads.%s,%s\n' "$DOMAIN" "$LAN_IP"
    fi
    if [[ -f "$DEPLOY_DIR/private/external-edge" && -f "$DEPLOY_DIR/private/infrastructure/compose.yml" ]]; then
        printf 'host-record=dns.%s,%s\n' "$DOMAIN" "$LAN_IP"
    fi
    if [[ "${COCKPIT_ENABLED:-yes}" == yes ]]; then
        printf 'host-record=server.%s,%s\n' "$DOMAIN" "$LAN_IP"
    fi
    if [[ -f "$DEPLOY_DIR/private/dns-custom.conf" ]]; then
        cat "$DEPLOY_DIR/private/dns-custom.conf" || return 1
    fi
    if [[ -f "$DEPLOY_DIR/private/dns-addon.conf" ]]; then
        cat "$DEPLOY_DIR/private/dns-addon.conf" || return 1
    fi
}

install_systemd_units() {
    local source="$1" destination="$2" unit
    for unit in "$source"/*; do
        if [[ "${unit##*/}" == den-update.timer && -L "$destination/den-update.timer" &&
              "$(readlink "$destination/den-update.timer")" == /dev/null ]]; then
            continue
        fi
        install -m 644 "$unit" "$destination/" || return 1
    done
}

install_host_config() {
    install -d -m 700 /etc/wireguard
    install -m 600 "$DEPLOY_DIR/private/wg0.conf" /etc/wireguard/wg0.conf
    install_login_banner || fail 'Could not install the DEN login banner.'
    printf 'net.ipv4.ip_forward=1\n' > /etc/sysctl.d/90-den.conf
    sysctl -p /etc/sysctl.d/90-den.conf
    configure_fedora_host
    install_systemd_units "$DEPLOY_DIR/templates/systemd" /etc/systemd/system || return 1
    systemctl daemon-reload
    systemctl enable --now wg-quick@wg0 den-dns
    systemctl enable den.service
    systemctl enable --now den-boot-check.timer
    systemctl enable --now den-ddns.timer
}

retire_navidrome() (
    local ids candidate env_candidate='' id status
    if grep -q '^NAVIDROME_ENABLED=' "$DEPLOY_DIR/.env"; then
        :
    else
        status=$?
        [[ "$status" == 1 ]] && return 0
        return "$status"
    fi
    ids="$(docker ps -aq --filter label=com.docker.compose.project=den \
        --filter label=com.docker.compose.service=navidrome)" || return 1
    for id in $ids; do
        docker stop --time 120 "$id" || return 1
        docker rm "$id" || return 1
    done
    write_routes || return 1
    write_homepage || return 1
    candidate="$(mktemp "$DEPLOY_DIR/private/.music-retirement.XXXXXX")" || return 1
    trap 'rm -f "$candidate" "${env_candidate:-$candidate}"' EXIT
    write_vpn_dns > "$candidate" || return 1
    cat "$candidate" > "$DEPLOY_DIR/private/dnsmasq.conf" || return 1
    systemctl restart den-dns || return 1
    if [[ -f "$DEPLOY_DIR/private/ddns.env" ]]; then
        sed '/^NAVIDROME_ENABLED=/d' "$DEPLOY_DIR/private/ddns.env" > "$candidate" || return 1
        chmod --reference="$DEPLOY_DIR/private/ddns.env" "$candidate" || return 1
        mv -f "$candidate" "$DEPLOY_DIR/private/ddns.env" || return 1
    fi
    env_candidate="$(mktemp "$DEPLOY_DIR/.env.XXXXXX")" || return 1
    sed '/^NAVIDROME_ENABLED=/d' "$DEPLOY_DIR/.env" > "$env_candidate" || return 1
    chmod --reference="$DEPLOY_DIR/.env" "$env_candidate" || return 1
    mv -f "$env_candidate" "$DEPLOY_DIR/.env" || return 1
    log 'Removed Navidrome; its data and music files were retained.'
)

start_stack() {
    local -a services=()
    retire_navidrome || fail 'Could not retire Navidrome; retry DEN startup after resolving the error.'
    addon_hook prepare || return 1
    if [[ "${QBITTORRENT_VPN_ENABLED:-no}" == yes ]] && ! torrent_vpn_profile_ready; then
        log 'Torrent VPN profile is missing: qBittorrent remains stopped. Import it with den torrent-vpn /absolute/path.conf.'
        compose stop --timeout 120 qbittorrent torrent-vpn || return 1
        mapfile -t services < <(compose config --services | grep -Ev '^(qbittorrent|torrent-vpn)$')
        [[ ${#services[@]} -gt 0 ]] || fail 'Could not identify services to start without the torrent VPN.'
    fi
    compose up -d --wait --wait-timeout 900 "${services[@]}" || return 1
    compose exec -T -u www-data nextcloud php occ background:cron || return 1
    addon_hook start
}

show_summary() {
    setup_section 'DEN setup complete - next steps'
    printf '\nHome: https://home.%s\nMedia: https://media.%s\nPhotos: https://photos.%s\nFiles: https://files.%s\nGit: https://git.%s\n' "$DOMAIN" "$DOMAIN" "$DOMAIN" "$DOMAIN" "$DOMAIN"
    if [[ "${COCKPIT_ENABLED:-yes}" == yes ]]; then
        printf 'Server administration: https://server.%s (Fedora login; trusted LAN/VPN).\n' "$DOMAIN"
    fi
    if [[ -f "$DEPLOY_DIR/private/external-edge" && -f "$DEPLOY_DIR/private/infrastructure/compose.yml" ]]; then
        printf 'DNS administration: https://dns.%s (trusted LAN/VPN).\n' "$DOMAIN"
    fi
    if [[ -n "${TV_CIDR:-}" ]]; then
        printf 'TV network: %s (DNS and Jellyfin HTTPS; router isolation required).\n' "$TV_CIDR"
    fi
    printf '\nNextcloud user: admin. Password: sudo grep NEXTCLOUD_ADMIN_PASSWORD /opt/den/.env\n'
    printf 'VPN profile: /opt/den/private/home.conf (private; use on ONE device).\n'
    printf "Show its private QR code over SSH: sudo sh -c 'qrencode -t ansiutf8 < /opt/den/private/home.conf'\n"
    printf 'Finish Jellyfin and Immich account setup in your browser. Create Git admin with: sudo den git-admin\n'
    printf 'Save the recovery kit away from this server: sudo den recovery-kit /path/on/another/device\n'
    if [[ -n "${MEDIA_MOUNT:-}" ]]; then
        printf 'HDD media/downloads: %s/den (mounted at /srv/den/media and /srv/den/downloads).\n' "$MEDIA_MOUNT"
    fi
    if [[ "${KEEPASS_ENABLED:-no}" == yes ]]; then
        printf 'KeePass vault: /opt/den/vaults/admin/credentials.kdbx; retrieve its password separately with: sudo den keepass-password\n'
    fi
    if [[ "${FLUXER_ENABLED:-no}" == yes ]]; then
        printf 'Fluxer: https://chat.%s (PUBLIC chat/calls; registration by invite).\n' "$DOMAIN"
        printf 'Forward TCP 443/7881 and UDP 7882 to DEN, plus TCP 80 for HTTP certificates. Voice uses automatic public-IP discovery.\n'
    fi
    if [[ "${QBITTORRENT_ENABLED:-no}" == yes ]]; then
        printf 'Downloads: https://downloads.%s (qBittorrent admin; temporary password in sudo den logs qbittorrent).\n' "$DOMAIN"
        if [[ "${QBITTORRENT_VPN_ENABLED:-no}" == yes ]]; then
            printf 'Torrent-only WireGuard required (kill switch; no direct fallback). Profile: /opt/den/private/torrent-vpn/wg0.conf.\n'
            if ! torrent_vpn_profile_ready; then
                printf 'BLOCKED pending profile: sudo den torrent-vpn /absolute/path/to/provider.conf\n'
            fi
        else
            printf 'Direct mode: trackers/peers see your normal public IP. Optional protection: sudo den torrent-vpn /path/to/provider.conf\n'
        fi
        printf 'Set a permanent Web UI password. Do not forward torrent ports or enable UPnP.\n'
    fi
}

validate_peer_name() {
    [[ "$1" =~ ^[a-z][a-z0-9-]{0,29}$ && "$1" != wg0 && "$1" != dnsmasq ]] || fail 'Use a short lowercase device name (not wg0 or dnsmasq).'
}

vpn_add() {
    local name="$1" address key public server_public profile
    validate_peer_name "$name"
    profile="$DEPLOY_DIR/private/$name.conf"
    [[ ! -e "$profile" ]] || fail 'Device name already exists.'
    address="$(awk '$1 == "AllowedIPs" {split($3, parts, /[.\/]/); if (parts[4] > highest) highest=parts[4]} END {print highest+1}' "$DEPLOY_DIR/private/wg0.conf")"
    (( address >= 2 && address <= 254 )) || fail 'VPN address pool is full.'
    key="$(wg genkey)"; public="$(printf '%s' "$key" | wg pubkey)"
    server_public="$(wg show wg0 public-key)"
    umask 077
    cat > "$profile" <<EOF
[Interface]
PrivateKey = $key
Address = 10.44.0.$address/32
DNS = 10.44.0.1

[Peer]
PublicKey = $server_public
Endpoint = vpn.$DOMAIN:$WIREGUARD_PORT
AllowedIPs = 10.44.0.0/24, $LAN_CIDR
PersistentKeepalive = 25
EOF
    if ! wg set wg0 peer "$public" allowed-ips "10.44.0.$address/32"; then
        rm -f "$profile"
        return 1
    fi
    printf '\n[Peer]\nPublicKey = %s\nAllowedIPs = 10.44.0.%s/32\n' "$public" "$address" >> "$DEPLOY_DIR/private/wg0.conf"
    install -m 600 "$DEPLOY_DIR/private/wg0.conf" /etc/wireguard/wg0.conf
    log "Private profile created: $profile. Import it on ONE device, then run den backup."
}

vpn_remove() {
    local name="$1" profile public temporary
    validate_peer_name "$name"
    profile="$DEPLOY_DIR/private/$name.conf"
    [[ -f "$profile" ]] || fail 'Device profile not found.'
    public="$(awk '$1 == "PrivateKey" {print $3}' "$profile" | wg pubkey)"
    temporary="$(mktemp "$DEPLOY_DIR/private/wg0.XXXXXX")"
    awk -v public="$public" 'BEGIN {RS=""; ORS="\n\n"} !index($0, "PublicKey = " public) {print}' \
        "$DEPLOY_DIR/private/wg0.conf" > "$temporary"
    wg set wg0 peer "$public" remove
    mv "$temporary" "$DEPLOY_DIR/private/wg0.conf"
    install -m 600 "$DEPLOY_DIR/private/wg0.conf" /etc/wireguard/wg0.conf
    rm -f "$profile"
    log 'VPN device revoked. Remove any copies of its profile and take a new backup.'
}