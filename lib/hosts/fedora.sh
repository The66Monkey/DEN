#!/usr/bin/env bash

source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/cockpit.sh"

install_media_codecs() {
    local fedora_version
    fedora_version="$(rpm -E %fedora)" || return 1
    [[ "$fedora_version" =~ ^[0-9]+$ ]] || fail 'Cannot determine Fedora version for RPM Fusion.'
    dnf install -y "https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-${fedora_version}.noarch.rpm" || return 1
    if rpm -q ffmpeg-free >/dev/null 2>&1; then
        dnf swap -y ffmpeg-free ffmpeg --allowerasing || return 1
    else
        dnf install -y ffmpeg --allowerasing || return 1
    fi
    rpm -q ffmpeg >/dev/null || return 1
    ffmpeg -version >/dev/null || return 1
}

check_nvidia_driver() {
    local devices
    if ! command -v lspci >/dev/null 2>&1; then
        log 'WARNING: NVIDIA detection unavailable; install pciutils and check GPU/driver compatibility before enabling hardware transcoding.'
        return 0
    fi
    devices="$(lspci -Dn)" || return 1
    if grep -Eq ' (0300|0302|0380): 10de:' <<< "$devices"; then
        if ! command -v nvidia-smi >/dev/null 2>&1 || ! nvidia-smi >/dev/null 2>&1; then
            log 'WARNING: NVIDIA GPU detected but nvidia-smi failed or is missing. Check the matching driver branch, kernel module and Secure Boot before enabling NVIDIA transcoding.'
        else
            log 'NVIDIA driver responds. Jellyfin still requires NVIDIA container-toolkit/device access and hardware-acceleration configuration; host driver detection alone does not enable GPU transcoding.'
        fi
        log 'WARNING: NVIDIA codec support depends on the GPU generation. Do not select unsupported codecs or replace a working legacy driver branch automatically.'
    fi
}

install_packages() {
    install -d -m 755 /etc/yum.repos.d
    dnf install -y curl ca-certificates
    curl -fsSL https://download.docker.com/linux/fedora/docker-ce.repo \
        -o /etc/yum.repos.d/docker-ce.repo
    dnf install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin \
        docker-compose-plugin container-selinux firewalld restic wireguard-tools qrencode \
        dnsmasq iptables-nft nftables jq openssl curl ca-certificates \
        policycoreutils-python-utils git dnf5-plugins pciutils
    install_media_codecs || return 1
    check_nvidia_driver || return 1
    if [[ "$KEEPASS_ENABLED" == yes ]]; then
        dnf install -y python3-pykeepass
    fi
    systemctl enable --now firewalld
    systemctl enable --now docker
    docker compose version >/dev/null
}

write_network_guard() {
    local addon="${DEPLOY_DIR:-}/private/ingress-addon.conf" address='' port='' extra=''
    local -a addon_rules=()
    require_tv_infrastructure
    if [[ -n "${DEPLOY_DIR:-}" && ( -e "$addon" || -L "$addon" ) ]]; then
        [[ -f "$addon" && ! -L "$addon" && "$(stat -c %u "$addon")" == "$EUID" ]] ||
            fail 'Add-on ingress settings must be a regular file owned by the DEN administrator.'
        (( (8#$(stat -c %a "$addon") & 022) == 0 )) ||
            fail 'Add-on ingress settings cannot be writable by group or others.'
        while read -r address port extra || [[ -n "$address" ]]; do
            [[ -z "$extra" ]] && ipv4_number "$address" >/dev/null &&
                [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$port <= 65535 )) ||
                fail 'Invalid add-on ingress setting.'
            addon_rules+=("fib daddr type local ip daddr $address tcp dport $port return")
        done < "$addon"
    fi
    cat <<EOF
add table inet den_guard
flush table inet den_guard
table inet den_guard {
    chain ingress {
        type filter hook prerouting priority -110; policy accept;
        iifname "lo" return
EOF
    if [[ "${COCKPIT_ENABLED:-yes}" == yes ]]; then
        cat <<'EOF'
        ip daddr 172.30.44.1 tcp dport 9090 ip saddr != 172.30.44.2 counter drop
EOF
    fi
    cat <<EOF
        iifname "docker0" return
        iifname "br-*" return
        ct state invalid counter drop
        iifname "wg0" goto vpn
EOF
    if [[ -n "${TV_CIDR:-}" ]]; then
        printf '        ip saddr %s goto tv\n' "$TV_CIDR"
    fi
    cat <<EOF
        ct state established,related return
        ip saddr $LAN_CIDR return
        udp sport 67 udp dport 68 return
        ip6 saddr fe80::/10 udp sport 547 udp dport 546 return
        icmpv6 type { destination-unreachable, packet-too-big, time-exceeded, parameter-problem } return
        ip6 hoplimit 255 icmpv6 type { nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert } return
        fib daddr type local udp dport $WIREGUARD_PORT return
EOF
    if [[ "${ACME_CHALLENGE:-http}" == http || ( -n "${DEPLOY_DIR:-}" && -f "$DEPLOY_DIR/private/external-edge" ) ]]; then
        printf '        ip daddr %s tcp dport 80 return\n' "$LAN_IP"
    fi
    if [[ -n "${DEPLOY_DIR:-}" && -f "$DEPLOY_DIR/private/external-edge" && "${FLUXER_ENABLED:-no}" != yes ]]; then
        printf '        ip daddr %s tcp dport 443 return\n' "$LAN_IP"
    fi
    if [[ "${FLUXER_ENABLED:-no}" == yes ]]; then
        printf '        ip daddr %s tcp dport { 443, 7881 } return\n' "$LAN_IP"
        printf '        ip daddr %s udp dport 7882 return\n' "$LAN_IP"
    fi
    if (( ${#addon_rules[@]} )); then printf '        %s\n' "${addon_rules[@]}"; fi
    cat <<EOF
        counter drop
    }
    chain vpn {
        meta nfproto ipv6 counter drop
        ip saddr != 10.44.0.0/24 counter drop
        ct state established,related return
EOF
    if (( ${#addon_rules[@]} )); then printf '        %s\n' "${addon_rules[@]}"; fi
    cat <<EOF
        fib daddr type local tcp dport { 22, 53, 80, 443, 9090$(if [[ "${FLUXER_ENABLED:-no}" == yes ]]; then printf ', 7881'; fi) } return
        fib daddr type local udp dport { 53$(if [[ "${FLUXER_ENABLED:-no}" == yes ]]; then printf ', 7882'; fi) } return
        fib daddr type local ip protocol icmp return
        fib daddr type local counter drop
        ip daddr $LAN_CIDR return
        counter drop
    }
EOF
    if [[ -n "${TV_CIDR:-}" ]]; then
        cat <<EOF
    chain tv {
        ip daddr $LAN_IP tcp dport { 53, 443 } return
        ip daddr $LAN_IP udp dport 53 return
        counter drop
    }
EOF
    fi
    cat <<EOF
}
EOF
}

configure_tv_zone() {
    local zones sources source
    zones="$(firewall-cmd --permanent --get-zones)" || return 1
    if ! grep -Fwq den-tv <<< "$zones"; then
        [[ -n "${TV_CIDR:-}" ]] || return 0
        firewall-cmd --permanent --new-zone=den-tv || return 1
    fi
    firewall-cmd --permanent --zone=den-tv --set-target=DROP || return 1
    firewall-cmd --permanent --zone=den-tv --add-service=dns || return 1
    firewall-cmd --permanent --zone=den-tv --add-service=https || return 1
    sources="$(firewall-cmd --permanent --zone=den-tv --list-sources)" || return 1
    for source in $sources; do
        [[ "$source" == "${TV_CIDR:-}" ]] ||
            firewall-cmd --permanent --zone=den-tv --remove-source="$source" || return 1
    done
    if [[ -n "${TV_CIDR:-}" ]]; then
        firewall-cmd --permanent --zone=den-tv --add-source="$TV_CIDR" || return 1
    fi
}

tv_setup() {
    require_tv_infrastructure
    configure_network_guard || fail 'Could not apply TV network guard.'
    configure_tv_zone || fail 'Could not apply TV firewall zone.'
    firewall-cmd --reload || fail 'Could not reload TV firewall policy.'
    write_routes || fail 'Could not apply Jellyfin TV route.'
    if [[ -n "${TV_CIDR:-}" ]]; then
        log "TV network $TV_CIDR can reach DNS and Jellyfin HTTPS. Complete router isolation and AdGuard client setup in docs/networking.md."
    else
        log 'TV subnet access disabled; trusted LAN/VPN access is unchanged.'
    fi
}

configure_network_guard() (
    set -euo pipefail
    local candidate
    candidate="$(mktemp)" || exit 1
    trap 'rm -f "$candidate"' EXIT
    write_network_guard > "$candidate" || exit 1
    nft --check --file "$candidate" || exit 1
    install -d -m 755 /etc/den /etc/systemd/system/docker.service.d || exit 1
    install -m 600 "$candidate" /etc/den/network.nft || exit 1
    install -m 644 "$DEPLOY_DIR/templates/systemd/den-firewall.service" /etc/systemd/system/ || exit 1
    cat > /etc/systemd/system/docker.service.d/den-firewall.conf <<'EOF' || exit 1
[Unit]
Requires=den-firewall.service
After=den-firewall.service
EOF
    systemctl daemon-reload || exit 1
    systemctl enable den-firewall.service || exit 1
    systemctl reload-or-restart den-firewall.service || exit 1
)

install_login_banner() {
    local profile_dir="${DEN_PROFILE_DIR:-/etc/profile.d}"
    local cockpit_motd="${DEN_MOTD_DIR:-/etc/motd.d}/cockpit"
    local motd_state="${DEN_COCKPIT_MOTD_STATE:-/var/lib/den/cockpit-motd-managed}"
    install -d -m 755 "$profile_dir" || return 1
    install -m 644 "$DEPLOY_DIR/templates/profile.d/den.sh" "$profile_dir/den.sh" || return 1
    if [[ "${COCKPIT_ENABLED:-yes}" == yes && -n "${DOMAIN:-}" ]]; then
        printf 'https://server.%s\n' "$DOMAIN" > "$profile_dir/den-login-url" || return 1
    else
        printf '%s\n' 'disabled or not configured' > "$profile_dir/den-login-url" || return 1
    fi
    chmod 644 "$profile_dir/den-login-url" || return 1
    if [[ "${COCKPIT_ENABLED:-yes}" == yes ]]; then
        if [[ -L "$cockpit_motd" && "$(readlink "$cockpit_motd")" == ../../run/cockpit/issue ]]; then
            install -D -m 600 /dev/null "$motd_state" || return 1
            ln -sfn /dev/null "$cockpit_motd" || return 1
        fi
    elif [[ -f "$motd_state" ]]; then
        if [[ -L "$cockpit_motd" && "$(readlink "$cockpit_motd")" == /dev/null ]]; then
            ln -sfn ../../run/cockpit/issue "$cockpit_motd" || return 1
        elif [[ ! -L "$cockpit_motd" || "$(readlink "$cockpit_motd")" != ../../run/cockpit/issue ]]; then
            printf 'DEN: preserving customized Cockpit MOTD entry: %s\n' "$cockpit_motd" >&2
        fi
        rm -f "$motd_state" || return 1
    fi
}

configure_fedora_host() {
    local port
    for port in 80/tcp 443/tcp "$WIREGUARD_PORT/udp"; do
        firewall-cmd --permanent --add-port="$port" || return 1
    done
    if [[ -f "$DEPLOY_DIR/private/external-edge" ]]; then
        firewall-cmd --permanent --add-rich-rule="rule family=ipv4 source address=$LAN_CIDR service name=dns accept" || return 1
    fi
    if [[ "${FLUXER_ENABLED:-no}" == yes ]]; then
        firewall-cmd --permanent --add-port=7881/tcp || return 1
        firewall-cmd --permanent --add-port=7882/udp || return 1
    fi
    firewall-cmd --permanent --add-service=cockpit || return 1
    if ! firewall-cmd --permanent --get-zones | tr ' ' '\n' | grep -Fxq den-vpn; then
        firewall-cmd --permanent --new-zone=den-vpn || return 1
    fi
    firewall-cmd --permanent --zone=den-vpn --set-target=ACCEPT || return 1
    firewall-cmd --permanent --zone=den-vpn --change-interface=wg0 || return 1
    configure_network_guard || return 1
    configure_tv_zone || return 1
    cockpit_configure || return 1
    firewall-cmd --reload || return 1

    if semanage fcontext -l -C | grep -Fq '/opt/den/private/dnsmasq\.conf'; then
        semanage fcontext -m -t dnsmasq_etc_t '/opt/den/private/dnsmasq\.conf' || return 1
    else
        semanage fcontext -a -t dnsmasq_etc_t '/opt/den/private/dnsmasq\.conf' || return 1
    fi
    restorecon /opt/den/private/dnsmasq.conf
}