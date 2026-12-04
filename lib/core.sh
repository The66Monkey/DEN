#!/usr/bin/env bash
set -euo pipefail

fail() { printf 'DEN: %s\n' "$*" >&2; exit 1; }
log() { printf 'DEN: %s\n' "$*"; }

# Deliberately uncommon ports for everything DEN itself chooses. TCP 80/443 stay
# standard (HTTP-01 and default HTTPS URLs), and Fluxer's voice ports are upstream's.
WIREGUARD_PORT=41873
# These ports are consumed by other sourced libraries.
# shellcheck disable=SC2034
QBITTORRENT_WEBUI_PORT=18427
# shellcheck disable=SC2034
QBITTORRENT_PEER_PORT=36419
# shellcheck disable=SC2034
FLUXER_PROXY_PORT=29461

read_settings() {
    local file="$1" line key value
    local -A seen=()
    [[ -f "$file" ]] || fail "Config not found: $file"
    unset DOMAIN EMAIL LAN_IP LAN_CIDR DNS_PROVIDER MEDIA_MOUNT BACKUP_MOUNT BACKUP_UUID ALLOW_SYSTEM_DISK_BACKUP ALLOW_SHARED_MEDIA_BACKUP KEEPASS_ENABLED FLUXER_ENABLED QBITTORRENT_ENABLED QBITTORRENT_VPN_ENABLED NAVIDROME_ENABLED UPDATE_REPOSITORY ACME_CHALLENGE DB_PASSWORD NEXTCLOUD_ADMIN_PASSWORD RESTIC_PASSWORD
    MEDIA_MOUNT=
    DNS_PROVIDER=desec
    SECONDARY_CACHE_ENABLED=no
    TV_CIDR=
    COCKPIT_ENABLED=yes
    ALLOW_SHARED_MEDIA_BACKUP=no
    ALLOW_SYSTEM_DISK_BACKUP=no
    ACME_CHALLENGE=http
    KEEPASS_ENABLED=no
    FLUXER_ENABLED=no
    QBITTORRENT_ENABLED=no
    QBITTORRENT_VPN_ENABLED=no
    UPDATE_REPOSITORY=https://github.com/The66Monkey/DEN.git
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" || "$line" == \#* ]] && continue
        [[ "$line" == *=* ]] || fail 'Use unquoted KEY=value lines in config.'
        key="${line%%=*}"; value="${line#*=}"
        case "$key" in
            DOMAIN|EMAIL|LAN_IP|LAN_CIDR|DNS_PROVIDER|TV_CIDR|COCKPIT_ENABLED|MEDIA_MOUNT|SECONDARY_CACHE_ENABLED|BACKUP_MOUNT|BACKUP_UUID|ALLOW_SYSTEM_DISK_BACKUP|ALLOW_SHARED_MEDIA_BACKUP|KEEPASS_ENABLED|FLUXER_ENABLED|QBITTORRENT_ENABLED|QBITTORRENT_VPN_ENABLED|NAVIDROME_ENABLED|UPDATE_REPOSITORY|ACME_CHALLENGE|DB_PASSWORD|NEXTCLOUD_ADMIN_PASSWORD|RESTIC_PASSWORD) ;;
            AI_*|AUDIOBOOKS_*|NVIDIA_POWER_LIMIT_W|NVIDIA_GPU_ID) fail 'AI, audiobook and power settings moved to DEN-plus; follow its migration guide before updating core DEN.' ;;
            *) fail "Unknown config key: $key" ;;
        esac
        [[ ! -v "seen[$key]" ]] || fail "Duplicate config key: $key"
        seen[$key]=1
        printf -v "$key" '%s' "$value"
    done < "$file"
    validate_settings
}

read_private_file() {
    local path="$1" label="$2" max_size="$3"
    [[ -f "$path" && ! -L "$path" ]] || fail "$label must be a regular file, not a symlink."
    [[ "$(stat -c %u "$path")" == "$EUID" ]] || fail "$label must be owned by the installer user."
    (( (8#$(stat -c %a "$path") & 077) == 0 )) || fail "$label must not be accessible to group or other users; use chmod 600."
    (( $(stat -c %s "$path") <= max_size )) || fail "$label is too large."
    cat -- "$path" || fail "Could not read $label."
}

request_dns_credentials() {
    local token username password api_key _ credentials
    case "${DNS_PROVIDER:-desec}" in
        desec)
            if [[ -n "${DESEC_TOKEN_FILE:-}" ]]; then
                token="$(read_private_file "$DESEC_TOKEN_FILE" DESEC_TOKEN_FILE 129)"
                validate_desec_token "$token" || fail 'DESEC_TOKEN_FILE does not contain a valid deSEC API token.'
                DESEC_TOKEN="$token"
                return 0
            fi
            [[ -t 0 ]] || fail 'A deSEC API token is required; run the installer in an interactive terminal.'
            for _ in 1 2 3; do
                read -r -s -p 'deSEC API token (DNS update access for this domain): ' token
                printf '\n' >&2
                if validate_desec_token "$token"; then
                    DESEC_TOKEN="$token"
                    return 0
                fi
                printf 'DEN: Enter a valid deSEC token (16-128 letters, digits, or ._~+/=- characters).\n' >&2
            done
            fail 'A valid deSEC API token is required for dynamic DNS updates.'
            ;;
        dynu)
            if [[ -n "${DYNU_DDNS_CREDENTIALS_FILE:-}" ]]; then
                credentials="$(read_private_file "$DYNU_DDNS_CREDENTIALS_FILE" DYNU_DDNS_CREDENTIALS_FILE 2048)"
                mapfile -t credentials <<< "$credentials"
                [[ ${#credentials[@]} == 2 ]] || fail 'DYNU_DDNS_CREDENTIALS_FILE must contain exactly a username and update password on separate lines.'
                username="${credentials[0]}"
                password="${credentials[1]}"
            else
                [[ -t 0 ]] || fail 'Dynu username and IP update password are required; set DYNU_DDNS_CREDENTIALS_FILE for non-interactive installation.'
                read -r -p 'Dynu username: ' username || fail 'Could not read the Dynu username.'
                read -r -s -p 'Dynu password (account password or separate IP update password): ' password || fail 'Could not read the Dynu IP update password.'
                printf '\n' >&2
            fi
            validate_dynu_credential "$username" || fail 'Enter a valid Dynu username.'
            [[ "$username" != *:* ]] || fail 'Dynu username cannot contain a colon.'
            validate_dynu_credential "$password" || fail 'Enter a valid Dynu IP update password.'
            DYNU_USERNAME="$username"
            DYNU_PASSWORD="$password"
            if uses_dns_challenge; then
                if [[ -n "${DYNU_API_KEY_FILE:-}" ]]; then
                    api_key="$(read_private_file "$DYNU_API_KEY_FILE" DYNU_API_KEY_FILE 4096)"
                elif [[ -t 0 ]]; then
                    read -r -s -p 'Dynu API key (for DNS certificate validation): ' api_key ||
                        fail 'Could not read the Dynu API key.'
                    printf '\n' >&2
                else
                    fail 'A Dynu API key is required for DNS certificate validation; set DYNU_API_KEY_FILE for non-interactive installation.'
                fi
                validate_dynu_api_key "$api_key" || fail 'Enter a valid Dynu API key.'
                DYNU_API_KEY="$api_key"
            fi
            ;;
        *) fail 'DNS_PROVIDER must be desec or dynu.' ;;
    esac
}

request_ddns_token() {
    request_dns_credentials
}

validate_desec_token() {
    [[ "${1:-}" =~ ^[A-Za-z0-9._~+/=-]{16,128}$ ]]
}

validate_dynu_credential() {
    [[ -n "${1:-}" && ${#1} -le 2048 && "$1" != *$'\n'* && "$1" != *$'\r'* ]]
}

validate_dynu_api_key() {
    [[ -n "${1:-}" && ${#1} -le 4096 && "$1" != *[[:space:]]* ]]
}

uses_dns_challenge() {
    [[ "${ACME_CHALLENGE:-http}" == dns || "${ACME_CHALLENGE:-http}" == dns-desec ]]
}

validate_hostname() {
    [[ "${1:-}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]
}

setup_section() {
    printf '\n============================================================\n%s\n============================================================\n' "$1"
}

review_installation() {
    if [[ -t 0 && -t 1 && -n "${TERM:-}" && "$TERM" != dumb ]]; then
        printf '\033[H\033[2J'
    fi
    setup_section 'Review DEN setup'
    printf 'Server hostname: %s\nDomain: %s\nAdministrator email: %s\n' "$SERVER_HOSTNAME" "$DOMAIN" "$EMAIL"
    printf '\nNetwork\n  DNS provider: %s\n  Server LAN address: %s\n  Trusted LAN subnet: %s\n  Certificates: %s\n' \
        "${DNS_PROVIDER:-desec}" "$LAN_IP" "$LAN_CIDR" "$ACME_CHALLENGE"
    printf '  Home: https://home.%s\n  Web: TCP 80/443\n  Home VPN: UDP %s\n' "$DOMAIN" "$WIREGUARD_PORT"
    printf '\nStorage\n  Application data: /srv/den\n  Media disk: %s\n  Backup location: %s\n' "${MEDIA_MOUNT:-none (media stays on the system disk)}" "$BACKUP_MOUNT"
    if [[ "${ALLOW_SYSTEM_DISK_BACKUP:-no}" == yes ]]; then
        printf '  Backups are on the system filesystem and will not survive its failure.\n'
    fi
    if [[ -n "${MEDIA_MOUNT:-}" && "${SECONDARY_CACHE_ENABLED:-no}" == yes ]]; then
        printf '  Secondary disk: Jellyfin/Immich caches and DEN+ AI models/caches.\n'
    fi
    if [[ "$ALLOW_SHARED_MEDIA_BACKUP" == yes ]]; then
        printf '  Shared media/backup storage: allowed.\n'
    fi
    printf '\nOptional services\n  KeePass: %s\n  Fluxer: %s\n  qBittorrent: %s\n' "$KEEPASS_ENABLED" "$FLUXER_ENABLED" "$QBITTORRENT_ENABLED"
    printf '  Cockpit integration: %s\n' "$COCKPIT_ENABLED"
    if [[ -n "${TV_CIDR:-}" ]]; then
        printf '  Isolated TV network: %s (DNS and Jellyfin only; router isolation required).\n' "$TV_CIDR"
    fi
    if [[ "$FLUXER_ENABLED" == yes ]]; then
        printf '  PUBLIC chat/calls: https://chat.%s (TCP 7881 and UDP 7882).\n' "$DOMAIN"
    fi
    if [[ "$QBITTORRENT_ENABLED" == yes ]]; then
        if [[ "$QBITTORRENT_VPN_ENABLED" == yes ]]; then
            printf '  Torrent VPN: required; downloads stay blocked until a provider profile is imported.\n'
        else
            printf '  Torrent VPN: off; trackers and peers see your normal public IP.\n'
        fi
    fi
    printf '\nAll web apps stay LAN/VPN-only except enabled Fluxer.\n'
    if [[ -L /etc/systemd/system/den-update.timer && "$(readlink /etc/systemd/system/den-update.timer)" == /dev/null ]]; then
        printf 'Weekly automatic updates: masked.\n'
    else
        printf 'Weekly automatic updates: Fedora, DEN and enabled Fluxer; a reboot may occur.\n'
    fi
    printf 'Update source: %s\n' "$UPDATE_REPOSITORY"
}

prepare_installation() {
    local settings_file="$1" answer
    while true; do
        setup_section 'DEN setup - settings and host checks'
        read_settings "$settings_file"
        require_tv_infrastructure
        check_host prepare-backup
        request_server_hostname
        review_installation
        if [[ ! -t 0 ]]; then
            log 'Non-interactive installation: continuing with the validated settings.'
            return 0
        fi
        printf '\nSettings file: %s\nReview these choices before installing packages and services.\n' "$settings_file"
        while true; do
            read -r -p 'Accept and install (A), restart review (R), or cancel (C): ' answer ||
                fail 'Could not read setup confirmation; installation stopped.'
            case "${answer,,}" in
                a|accept) return 0 ;;
                r|restart)
                    printf 'Edit the settings file in another terminal, save it, then return here.\n'
                    read -r -p 'Press Enter to reload the settings and repeat host checks: ' answer ||
                        fail 'Could not read restart confirmation; installation stopped.'
                    break
                    ;;
                c|cancel) log 'Installation cancelled before installing packages or services.'; exit 0 ;;
                *) log 'Enter A to accept, R to restart, or C to cancel.' ;;
            esac
        done
    done
}

request_server_hostname() {
    local requested
    SERVER_HOSTNAME=FedoraDEN
    if [[ ! -t 0 ]]; then
        SERVER_HOSTNAME="$(hostname -s)" || fail 'Could not read the current server hostname.'
        return 0
    fi
    while true; do
        read -r -p "Server hostname (one label) [$SERVER_HOSTNAME]: " requested ||
            fail 'Could not read the server hostname.'
        requested="${requested:-$SERVER_HOSTNAME}"
        if validate_hostname "$requested"; then
            SERVER_HOSTNAME="$requested"
            return 0
        fi
        printf 'DEN: Use 1-63 letters, digits, or hyphens; do not start or end with a hyphen.\n' >&2
    done
}

validate_tv_subnet() {
    [[ -n "${TV_CIDR:-}" ]] || return 0
    local prefix network mask last other other_prefix other_mask other_last
    [[ "$TV_CIDR" == */* ]] || fail 'TV_CIDR must be empty or an IPv4 subnet.'
    prefix="${TV_CIDR##*/}"
    [[ "$prefix" =~ ^(8|9|[12][0-9]|30)$ ]] || fail 'TV_CIDR must use a prefix from 8 to 30.'
    network="$(ipv4_number "${TV_CIDR%/*}")" || fail 'Invalid TV_CIDR.'
    mask=$(( (0xffffffff << (32 - prefix)) & 0xffffffff ))
    (( (network & mask) == network )) || fail 'TV_CIDR must be canonical (use the network address).'
    if ! (( ((network >> 24) == 10 && prefix >= 8) ||
            ((network >> 20) == 2753 && prefix >= 12) ||
            ((network >> 16) == 49320 && prefix >= 16) )); then
        fail 'TV_CIDR must be an RFC1918 private subnet.'
    fi
    last=$(( network | (0xffffffff ^ mask) ))
    for other in "$LAN_CIDR" 10.44.0.0/24 172.30.44.0/24 172.30.45.0/24; do
        other_prefix="${other##*/}"
        other_mask=$(( (0xffffffff << (32 - other_prefix)) & 0xffffffff ))
        other="$(ipv4_number "${other%/*}")" || return 1
        other_last=$(( other | (0xffffffff ^ other_mask) ))
        (( last < other || network > other_last )) || fail 'TV_CIDR overlaps the trusted LAN or a DEN VPN/container subnet.'
    done
}

require_tv_infrastructure() {
    [[ -n "${TV_CIDR:-}" ]] || return 0
    [[ -f "$DEPLOY_DIR/private/external-edge" && -f "$DEPLOY_DIR/private/infrastructure/compose.yml" ]] ||
        fail 'TV_CIDR requires independent AdGuard infrastructure; see docs/networking.md.'
}

ipv4_number() {
    local address="$1" octet result=0
    local -a octets
    [[ "$address" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    IFS=. read -r -a octets <<< "$address"
    for octet in "${octets[@]}"; do
        [[ ${#octet} -le 3 && "$octet" == "$((10#$octet))" ]] || return 1
        (( 10#$octet <= 255 )) || return 1
        result=$(( (result << 8) + 10#$octet ))
    done
    printf '%s\n' "$result"
}

validate_settings() {
    local key label address network prefix mask private=false
    for key in DOMAIN EMAIL LAN_IP LAN_CIDR BACKUP_MOUNT; do
        [[ -n "${!key:-}" ]] || fail "Missing config key: $key"
    done
    [[ "${DNS_PROVIDER:-desec}" == desec || "${DNS_PROVIDER:-desec}" == dynu ]] ||
        fail 'DNS_PROVIDER must be desec or dynu.'
    [[ "$KEEPASS_ENABLED" == yes || "$KEEPASS_ENABLED" == no ]] || fail 'KEEPASS_ENABLED must be yes or no.'
    [[ "${COCKPIT_ENABLED:-yes}" == yes || "${COCKPIT_ENABLED:-yes}" == no ]] || fail 'COCKPIT_ENABLED must be yes or no.'
    [[ "$FLUXER_ENABLED" == yes || "$FLUXER_ENABLED" == no ]] || fail 'FLUXER_ENABLED must be yes or no.'
    [[ "$QBITTORRENT_ENABLED" == yes || "$QBITTORRENT_ENABLED" == no ]] || fail 'QBITTORRENT_ENABLED must be yes or no.'
    [[ "${NAVIDROME_ENABLED:-no}" == yes || "${NAVIDROME_ENABLED:-no}" == no ]] || fail 'NAVIDROME_ENABLED must be yes or no.'
    [[ "${QBITTORRENT_VPN_ENABLED:-no}" == yes || "${QBITTORRENT_VPN_ENABLED:-no}" == no ]] || fail 'QBITTORRENT_VPN_ENABLED must be yes or no.'
    [[ "${QBITTORRENT_VPN_ENABLED:-no}" != yes || "$QBITTORRENT_ENABLED" == yes ]] || fail 'Enable qBittorrent before its outbound VPN.'
    [[ "${ALLOW_SHARED_MEDIA_BACKUP:-no}" == yes || "${ALLOW_SHARED_MEDIA_BACKUP:-no}" == no ]] || fail 'ALLOW_SHARED_MEDIA_BACKUP must be yes or no.'
    [[ "${ALLOW_SYSTEM_DISK_BACKUP:-no}" == yes || "${ALLOW_SYSTEM_DISK_BACKUP:-no}" == no ]] || fail 'ALLOW_SYSTEM_DISK_BACKUP must be yes or no.'
    [[ "${ALLOW_SYSTEM_DISK_BACKUP:-no}" != yes || -z "${BACKUP_UUID:-}" ]] || fail 'BACKUP_UUID cannot be used with system-disk backups.'
    [[ "${SECONDARY_CACHE_ENABLED:-no}" == yes || "${SECONDARY_CACHE_ENABLED:-no}" == no ]] || fail 'SECONDARY_CACHE_ENABLED must be yes or no.'
    [[ "${ACME_CHALLENGE:-http}" == http || "${ACME_CHALLENGE:-http}" == dns ||
       "${ACME_CHALLENGE:-http}" == dns-desec ]] || fail 'ACME_CHALLENGE must be http or dns.'
    [[ "$UPDATE_REPOSITORY" =~ ^https://[a-zA-Z0-9.-]+/[a-zA-Z0-9._/-]+\.git$ || "$UPDATE_REPOSITORY" =~ ^git@[a-zA-Z0-9.-]+:[a-zA-Z0-9._/-]+\.git$ ]] || fail 'UPDATE_REPOSITORY must be an HTTPS or SSH Git repository URL without embedded credentials.'
    [[ ${#DOMAIN} -le 253 && "$DOMAIN" == *.* && "$DOMAIN" != *.local && "$DOMAIN" != *.localhost ]] || fail 'Use a public DNS domain.'
    local -a labels
    IFS=. read -r -a labels <<< "$DOMAIN"
    for label in "${labels[@]}"; do
        [[ ${#label} -le 63 && "$label" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || fail 'Domain must contain lowercase DNS labels.'
    done
    [[ "$DOMAIN" != *. && "$EMAIL" =~ ^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]] || fail 'Invalid domain or email.'
    address="$(ipv4_number "$LAN_IP")" || fail 'Invalid LAN_IP.'
    [[ "$LAN_CIDR" == */* ]] || fail 'LAN_CIDR must include a prefix.'
    prefix="${LAN_CIDR##*/}"
    [[ "$prefix" =~ ^(8|9|[12][0-9]|30)$ ]] || fail 'LAN_CIDR must use a prefix from 8 to 30.'
    network="$(ipv4_number "${LAN_CIDR%/*}")" || fail 'Invalid LAN_CIDR.'
    mask=$(( (0xffffffff << (32 - prefix)) & 0xffffffff ))
    (( (network & mask) == network && (address & mask) == network )) || fail 'LAN_IP must belong to a canonical LAN_CIDR.'
    (( address != network && address != (network | (0xffffffff ^ mask)) )) || fail 'LAN_IP cannot be a network or broadcast address.'
    if (( (network >> 24) == 10 && prefix >= 8 )); then private=true; fi
    if (( (network >> 20) == 2753 && prefix >= 12 )); then private=true; fi
    if (( (network >> 16) == 49320 && prefix >= 16 )); then private=true; fi
    [[ "$private" == true ]] || fail 'LAN_CIDR must be an RFC1918 private subnet.'
    (( (network & mask) != (170655744 & mask) )) || fail 'LAN overlaps the DEN VPN subnet (10.44.0.0/24).'
    (( (network & mask) != (((172 << 24) | (30 << 16) | (44 << 8)) & mask) )) || fail 'LAN overlaps the DEN container subnet (172.30.44.0/24).'
    validate_tv_subnet
    [[ "$BACKUP_MOUNT" =~ ^/mnt/[a-zA-Z0-9_-]+$ || "$BACKUP_MOUNT" =~ ^/media/[a-zA-Z0-9_-]+$ ]] || fail 'BACKUP_MOUNT must be a simple absolute path under /mnt or /media.'
    [[ -z "${BACKUP_UUID:-}" || "$BACKUP_UUID" =~ ^[A-Za-z0-9-]{8,40}$ ]] || fail 'BACKUP_UUID must be a filesystem UUID.'
    if [[ -n "${MEDIA_MOUNT:-}" ]]; then
        [[ "$MEDIA_MOUNT" =~ ^/mnt/[a-zA-Z0-9_-]+$ ]] || fail 'MEDIA_MOUNT must be a simple absolute path under /mnt, or empty for single-disk storage.'
        [[ "$MEDIA_MOUNT" != "$BACKUP_MOUNT" || "${ALLOW_SHARED_MEDIA_BACKUP:-no}" == yes ]] || fail 'Media and backup disks must be separate unless ALLOW_SHARED_MEDIA_BACKUP=yes.'
    fi
    for key in DB_PASSWORD NEXTCLOUD_ADMIN_PASSWORD RESTIC_PASSWORD; do
        [[ ! -v "$key" || "${!key}" =~ ^[a-f0-9]{48}$ ]] || fail "Invalid generated secret: $key"
    done
}

write_environment() {
    local destination="$1" key provider="${DNS_PROVIDER:-desec}"
    case "$provider" in
        desec) validate_desec_token "${DESEC_TOKEN:-}" || fail 'A valid deSEC API token is required.' ;;
        dynu)
            validate_dynu_credential "${DYNU_USERNAME:-}" || fail 'A valid Dynu username is required.'
            validate_dynu_credential "${DYNU_PASSWORD:-}" || fail 'A valid Dynu IP update password is required.'
            if uses_dns_challenge; then
                validate_dynu_api_key "${DYNU_API_KEY:-}" || fail 'A valid Dynu API key is required for DNS certificate validation.'
            fi
            ;;
        *) fail 'DNS_PROVIDER must be desec or dynu.' ;;
    esac
    mkdir -p "$destination" "$destination/private"
    chmod 700 "$destination"
    if [[ -f "$destination/.env" ]]; then
        fail 'An environment already exists; use den start, not a second install.'
    fi
    umask 077
    DB_PASSWORD="$(openssl rand -hex 24)"
    NEXTCLOUD_ADMIN_PASSWORD="$(openssl rand -hex 24)"
    RESTIC_PASSWORD="$(openssl rand -hex 24)"
    ALLOW_SHARED_MEDIA_BACKUP="${ALLOW_SHARED_MEDIA_BACKUP:-no}"
    ALLOW_SYSTEM_DISK_BACKUP="${ALLOW_SYSTEM_DISK_BACKUP:-no}"
    TV_CIDR="${TV_CIDR:-}"
    COCKPIT_ENABLED="${COCKPIT_ENABLED:-yes}"
    SECONDARY_CACHE_ENABLED="${SECONDARY_CACHE_ENABLED:-no}"
    for key in DOMAIN EMAIL LAN_IP LAN_CIDR DNS_PROVIDER TV_CIDR COCKPIT_ENABLED MEDIA_MOUNT SECONDARY_CACHE_ENABLED BACKUP_MOUNT ALLOW_SYSTEM_DISK_BACKUP ALLOW_SHARED_MEDIA_BACKUP KEEPASS_ENABLED FLUXER_ENABLED QBITTORRENT_ENABLED QBITTORRENT_VPN_ENABLED UPDATE_REPOSITORY ACME_CHALLENGE; do
        printf '%s=%s\n' "$key" "${!key}"
    done > "$destination/.env"
    printf 'DB_PASSWORD=%s\nNEXTCLOUD_ADMIN_PASSWORD=%s\nRESTIC_PASSWORD=%s\n' \
        "$DB_PASSWORD" "$NEXTCLOUD_ADMIN_PASSWORD" "$RESTIC_PASSWORD" >> "$destination/.env"
    chmod 600 "$destination/.env"
    if [[ "$provider" == desec ]]; then
        printf 'DOMAIN=%s\nDNS_PROVIDER=desec\nFLUXER_ENABLED=%s\nQBITTORRENT_ENABLED=%s\nCOCKPIT_ENABLED=%s\nDESEC_TOKEN=%s\n' \
            "$DOMAIN" "$FLUXER_ENABLED" "$QBITTORRENT_ENABLED" "$COCKPIT_ENABLED" "$DESEC_TOKEN" > "$destination/private/ddns.env"
    else
        printf '%s\n%s\n' "$DYNU_USERNAME" "$DYNU_PASSWORD" > "$destination/private/dynu-ddns-credentials"
        chmod 600 "$destination/private/dynu-ddns-credentials"
        printf 'DOMAIN=%s\nDNS_PROVIDER=dynu\nDYNU_DDNS_CREDENTIALS_FILE=%s/private/dynu-ddns-credentials\nFLUXER_ENABLED=%s\nQBITTORRENT_ENABLED=%s\nCOCKPIT_ENABLED=%s\n' \
            "$DOMAIN" "$destination" "$FLUXER_ENABLED" "$QBITTORRENT_ENABLED" "$COCKPIT_ENABLED" > "$destination/private/ddns.env"
        if uses_dns_challenge; then
            printf '%s\n' "$DYNU_API_KEY" > "$destination/private/dynu-api-key"
            chmod 600 "$destination/private/dynu-api-key"
        fi
    fi
    chmod 600 "$destination/private/ddns.env"
    if [[ "$provider" == desec ]] && uses_dns_challenge; then
        printf '%s\n' "$DESEC_TOKEN" > "$destination/private/desec-token"
        chmod 600 "$destination/private/desec-token"
    fi
}