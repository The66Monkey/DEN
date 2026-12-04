#!/usr/bin/env bash

setup_input() {
    local key="$1" label="$2" default="$3" input_value
    while true; do
        if [[ -n "$default" ]]; then
            read -r -p "$label [$default] (Enter to accept): " input_value || fail 'Could not read setup input; installation stopped.'
        else
            read -r -p "$label: " input_value || fail 'Could not read setup input; installation stopped.'
        fi
        input_value="${input_value:-$default}"
        if [[ -n "$input_value" && "$input_value" != *$'\r'* ]]; then
            printf -v "$key" '%s' "$input_value"
            return 0
        fi
        log 'Enter a value.'
    done
}

setup_yes_no() {
    local key="$1" label="$2" default="$3" choice
    while true; do
        setup_input choice "$label (yes/no)" "$default"
        case "${choice,,}" in
            yes|no) printf -v "$key" '%s' "${choice,,}"; return 0 ;;
            *) log 'Enter yes or no.' ;;
        esac
    done
}

setup_dns_check() {
    local result
    printf '\nDNS and router checks\n'
    if result="$(getent ahostsv4 "home.$DOMAIN")" && [[ -n "$result" ]]; then
        printf "  home.%s resolves using this server's DNS. This does not verify public DNS or the address.\n" "$DOMAIN"
    else
        printf "  home.%s did not resolve using this server's DNS. Check the DNS records in docs/installation.md.\n" "$DOMAIN"
    fi
    printf '  Verify %s DNS records and credentials, LAN IP reservation and UDP %s forwarding in your router.\n' \
        "${DNS_PROVIDER:-deSEC}" "$WIREGUARD_PORT"
    printf '  Router forwarding and external VPN reachability have not been tested.\n'
    if [[ "$FLUXER_ENABLED" == yes ]]; then
        printf '  Public Fluxer also requires TCP 443/7881 and UDP 7882 forwarding.\n'
    fi
    if [[ "$ACME_CHALLENGE" == http ]]; then
        printf '  HTTP certificate validation also requires public TCP 80 forwarding.\n'
    fi
}

setup_suggest_network() {
    local addresses family cidr address prefix number mask network count=0 candidate_ip='' candidate_cidr=''
    if ! addresses="$(ip -4 -o address show scope global)"; then
        log 'Could not detect LAN addresses; enter the network settings manually.'
        return
    fi
    while read -r _ _ family cidr _; do
        [[ "$family" == inet && "$cidr" == */* ]] || continue
        address="${cidr%/*}"
        prefix="${cidr##*/}"
        [[ "$prefix" =~ ^(8|9|[12][0-9]|30)$ ]] || continue
        number="$(ipv4_number "$address")" || continue
        mask=$(( (0xffffffff << (32 - prefix)) & 0xffffffff ))
        network=$(( number & mask ))
        if ! (( (network >> 24 == 10 && prefix >= 8) ||
                (network >> 20 == 2753 && prefix >= 12) ||
                (network >> 16 == 49320 && prefix >= 16) )); then
            continue
        fi
        count=$((count + 1))
        candidate_ip="$address"
        printf -v candidate_cidr '%d.%d.%d.%d/%s' "$((network >> 24))" "$(((network >> 16) & 255))" \
            "$(((network >> 8) & 255))" "$((network & 255))" "$prefix"
    done <<< "$addresses"
    if [[ "$count" == 1 ]]; then
        LAN_IP="$candidate_ip"
        LAN_CIDR="$candidate_cidr"
        printf 'Detected one private IPv4 address and subnet; confirm they are your trusted LAN.\n'
    else
        printf 'Could not identify one unambiguous private LAN; enter its address and subnet.\n'
    fi
}

setup_backup_hint() {
    local available
    if mountpoint -q "$BACKUP_MOUNT" ||
       awk -v m="$BACKUP_MOUNT" '$1 !~ /^#/ && $2 == m { found = 1 } END { exit !found }' /etc/fstab; then
        return 0
    fi
    if ! available="$(backup_filesystem_candidates)"; then
        log 'Could not check for a separate backup filesystem.'
        return
    fi
    if [[ -z "$available" ]]; then
        printf 'No available separate backup filesystem was detected. Choose yes below to use the system disk.\n'
    fi
}

guided_installation() {
    local answer media advanced=no
    [[ -t 0 && -t 1 ]] || fail 'Guided setup requires an interactive terminal; supply a settings file for unattended installation.'
    read_settings "$ROOT/config/example.env"
    DOMAIN='' EMAIL='' LAN_IP='' LAN_CIDR=''
    BACKUP_MOUNT=/mnt/den-backup
    MEDIA_MOUNT=
    SECONDARY_CACHE_ENABLED=no
    DNS_PROVIDER=desec
    ACME_CHALLENGE=dns
    SERVER_HOSTNAME=FedoraDEN
    setup_section 'DEN guided setup'
    printf "Don't Panic! You can review and change your choices before installation.\n"
    printf 'Prepare Fedora and your DNS provider and router; see docs/installation.md.\n'
    printf 'Press Enter to keep a shown value. No disks will be formatted.\n'
    while true; do
        setup_input DNS_PROVIDER 'DNS provider (1=desec, 2=dynu, or name)' "$DNS_PROVIDER"
        case "$DNS_PROVIDER" in
            1) DNS_PROVIDER=desec; break ;;
            2) DNS_PROVIDER=dynu; break ;;
            desec|dynu) break ;;
            *) log 'Choose 1 (desec) or 2 (dynu).';;
        esac
    done
    setup_suggest_network
    while true; do
        setup_input DOMAIN 'Public DNS zone (e.g. example.net or yourname.dynu.com)' "$DOMAIN"
        setup_input EMAIL 'Certificate email' "$EMAIL"
        setup_input LAN_IP 'Server LAN IPv4 address' "$LAN_IP"
        setup_input LAN_CIDR 'Trusted LAN subnet (e.g. 192.168.1.0/24)' "$LAN_CIDR"
        setup_input BACKUP_MOUNT 'Backup directory' "$BACKUP_MOUNT"
        setup_backup_hint
        setup_yes_no ALLOW_SYSTEM_DISK_BACKUP 'Store backups on the system disk' "$ALLOW_SYSTEM_DISK_BACKUP"
        setup_input media 'Mounted media disk path, or none for the system disk' "${MEDIA_MOUNT:-none}"
        if [[ "$media" == none ]]; then MEDIA_MOUNT=; else MEDIA_MOUNT="$media"; fi
        if [[ -n "$MEDIA_MOUNT" ]]; then
            setup_yes_no SECONDARY_CACHE_ENABLED 'Place Jellyfin and Immich caches on the media disk' "$SECONDARY_CACHE_ENABLED"
            setup_yes_no ALLOW_SHARED_MEDIA_BACKUP 'Allow media and backups on the same filesystem' "$ALLOW_SHARED_MEDIA_BACKUP"
        else
            SECONDARY_CACHE_ENABLED=no
            ALLOW_SHARED_MEDIA_BACKUP=no
        fi
        setup_input SERVER_HOSTNAME 'Server hostname (one label)' "$SERVER_HOSTNAME"
        setup_yes_no advanced 'Configure optional services and advanced settings' "$advanced"
        if [[ "$advanced" == no ]]; then
            printf 'Previously selected advanced settings, if any, are retained and shown in the review.\n'
        fi
        if [[ "$advanced" == yes ]]; then
            setup_yes_no KEEPASS_ENABLED 'Enable KeePass vault' "$KEEPASS_ENABLED"
            printf 'Fluxer chat and calls are PUBLIC when enabled.\n'
            setup_yes_no FLUXER_ENABLED 'Enable public Fluxer' "$FLUXER_ENABLED"
            setup_yes_no QBITTORRENT_ENABLED 'Enable qBittorrent' "$QBITTORRENT_ENABLED"
            if [[ "$QBITTORRENT_ENABLED" == yes ]]; then
                printf 'Without a torrent VPN, trackers and peers see your normal public IP.\n'
                setup_yes_no QBITTORRENT_VPN_ENABLED 'Require a torrent-only VPN profile' "$QBITTORRENT_VPN_ENABLED"
            else
                QBITTORRENT_VPN_ENABLED=no
            fi
            setup_yes_no COCKPIT_ENABLED 'Enable DEN Cockpit integration' "$COCKPIT_ENABLED"
            setup_input ACME_CHALLENGE 'Certificate challenge (dns or http)' "$ACME_CHALLENGE"
            setup_input UPDATE_REPOSITORY 'Automatic update Git repository' "$UPDATE_REPOSITORY"
            setup_input answer 'Isolated TV subnet, or none' "${TV_CIDR:-none}"
            if [[ "$answer" == none ]]; then TV_CIDR=; else TV_CIDR="$answer"; fi
        fi
        if ! (validate_settings); then
            log 'Settings are invalid. Review the error above and re-enter the settings.'
            continue
        fi
        if ! validate_hostname "$SERVER_HOSTNAME"; then
            log 'Invalid hostname. Use 1-63 letters, digits or hyphens, without a leading or trailing hyphen.'
            continue
        fi
        if ! (require_tv_infrastructure && check_host prepare-backup && ensure_backup_mount); then
            printf 'Host check failed. Correct the problem before continuing; see docs/installation.md.\n'
            setup_yes_no answer 'Review settings and retry' yes
            [[ "$answer" == yes ]] || { log 'Installation cancelled before installing packages or services.'; exit 0; }
            continue
        fi
        review_installation
        setup_dns_check
        while true; do
            read -r -p 'Accept and install (A), edit settings (E), or cancel (C): ' answer ||
                fail 'Could not read setup confirmation; installation stopped.'
            case "${answer,,}" in
                a|accept) return 0 ;;
                e|edit) break ;;
                c|cancel) log 'Installation cancelled before installing packages or services.'; exit 0 ;;
                *) log 'Enter A to accept, E to edit, or C to cancel.' ;;
            esac
        done
    done
}
