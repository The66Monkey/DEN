# DEN Setup Checklist

Work from top to bottom. Commands run on the server unless marked otherwise.
DEN installs Docker and Docker Compose. It defaults to a backup filesystem
separate from the primary drive. An explicit single-disk option stores backups
on the system filesystem.

| Your details | Fill in |
| --- | --- |
| Fedora login | ________________________ |
| Server LAN IP, e.g. `192.168.1.10` | ________________________ |
| Home subnet, e.g. `192.168.1.0/24` | ________________________ |
| Domain, e.g. `example.net` | ________________________ |
| Certificate contact email | ________________________ |

## 1. Prepare the Server

- [ ] Use a PC with an x86-64-v2 CPU. RAM: 4 GB minimum with optional services
  off; 8 GB for all optional services (Fluxer, qBittorrent). Use Ethernet if possible.
- [ ] Provide at least 40 GB on the primary drive for Fedora and the initial DEN
  installation. This size has been tested, not established as the smallest
  possible; allow more space for updates, app data and system-disk backups.
- [ ] In BIOS/UEFI, set **Restore on AC Power Loss** (or equivalent) to
  **Power On**, so the server starts automatically when power returns.
- [ ] Install [Fedora Server](https://fedoraproject.org/server/download/) on the **primary drive**. Enable SSH and create your login.
  Select **Cockpit** if offered; DEN installs it if missing. Integration is
  enabled by default; set `COCKPIT_ENABLED=no` in your settings to opt out.
- [ ] Reserve the server's LAN IP in your router so it does not change.
  For example, the router might be `192.168.1.1` and the server `192.168.1.10`,
  on subnet `192.168.1.0/24`. Use your own network's values, not the router's
  address for the server.
- [ ] On your computer, connect with your Fedora login and the server IP:

  ```bash
  ssh YOUR-FEDORA-USER@SERVER-LAN-IP
  ```

Installation enables [RPM Fusion Free](https://rpmfusion.org/) and installs its
full `ffmpeg` package, replacing Fedora's `ffmpeg-free` if present.
GPU drivers and hardware acceleration are not installed automatically; see
[media diagnostics](operations.md#media-codecs-and-nvidia).

## 2. Connect the Backup Drive

- [ ] Connect the backup drive with an **existing ext4, XFS or Btrfs filesystem**.
  DEN never formats disks. The installer mounts it at `BACKUP_MOUNT`
  (default `/mnt/den-backup`) and adds the `/etc/fstab` entry with `nofail`.
  If more than one unmounted filesystem exists, set `BACKUP_UUID`
  (`lsblk -o NAME,SIZE,FSTYPE,UUID,MODEL`). An existing `/etc/fstab` entry for
  the mountpoint is used as is.
- [ ] Alternatively, select system-disk backups during setup. These backups
  do not survive failure of the system disk.

## 3. Set Up DNS and the Router

- [ ] Choose a supported DNS provider and prepare its account credentials.
  Follow [DNS provider setup](dns-providers.md). deSEC supports a domain
  registered elsewhere; Dynu provides free `*.dynu.com` hostnames and requires
  its Wildcard Alias for DEN service names.
- [ ] Forward **UDP 41873** to the server's LAN IP. Choose UDP, not TCP.
  With DNS certificates (`ACME_CHALLENGE=dns`) and Fluxer disabled, no web
  forwards are needed.
- [ ] **If enabling Fluxer:** also forward **TCP 443, TCP 7881 and UDP 7882**
  directly to DEN. Chat and calls are public; other apps stay private.
  TCP 443 cannot simultaneously point to another server on the same public IP.
  If it already serves BASM, postpone public Fluxer until you plan the cutover;
  this setup does not configure a shared external proxy.
- [ ] Confirm your ISP gives you a reachable public IPv4. If the router is
  behind CGNAT, ask your ISP before continuing.

Public DNS records point to the public IP. For LAN access without VPN, point
enabled app names, including `home.DOMAIN`, to DEN's LAN IP in local DNS.
Keep `vpn.DOMAIN` pointed at the public IP in both public and local DNS.

## 4. Install DEN

- [ ] Update Fedora, install Git and get the DEN checkout onto the server:

  ```bash
  sudo dnf update -y
  sudo dnf install -y git
  git clone https://github.com/The66Monkey/DEN.git
  cd DEN
  ```

  If the update installed a new kernel, run `sudo reboot` and reconnect first.

  If you already have the checkout, just enter its directory.

- [ ] Run the installer; guided setup is the default:

  ```bash
  sudo bash install.sh
  ```

  The installer asks you to choose deSEC or Dynu first, then asks for:

  - public DNS zone, certificate email, LAN address and subnet (detected values are offered);
  - backup disk path (mounted for you; confirm the detected drive);
  - whether to store backups on the system disk instead of a separate disk;
  - media path, or `none` to keep media on the primary disk. Entering the backup
    path here shares that disk and requires explicit confirmation;
  - optional services under advanced settings (DNS certificate validation is
    the guided default);
  - provider credentials after you review the settings. Dynu asks for its
    username, account or separate IP update password, and an API key when DNS
    certificate validation is selected.

  Editing retains previous answers; enter `none` to clear a media path or TV subnet.
  The DNS check does not verify public DNS or router forwarding.

  Downloads and certificates can take several minutes. Leave SSH open.
  If installation fails, use [troubleshooting](troubleshooting.md).

### Alternative: settings file

Copy `config/example.env` to a private file and edit the unquoted `KEY=value`
settings. For shared media and backup storage, set both paths to the same mount
and set `ALLOW_SHARED_MEDIA_BACKUP=yes`. For separate disks, use different paths
and leave it `no`. A private `UPDATE_REPOSITORY` requires root's noninteractive
Git access.

```bash
sudo bash install.sh /path/to/den.env
```

In the interactive review, choose `R` to edit the file and reload it. For
unattended installation, set `BACKUP_UUID` unless the drive is already in
`/etc/fstab` or `ALLOW_SYSTEM_DISK_BACKUP=yes`. For deSEC, set
`DESEC_TOKEN_FILE` to a root-owned regular file with mode `0600` containing
the token. For Dynu, see the credentials-file
format in [DNS provider setup](dns-providers.md#settings-file-installation).
The unattended path does not prompt for confirmation.

SSH logins show a short DEN banner with the hostname, LAN IPv4 address, and
service state. Run `sudo den status` for the detailed stack summary.

## 5. Connect with WireGuard

Each device needs a unique **lowercase** profile name. Keep profiles and QR codes private.
Skip `vpn-add` if that profile already exists.

### Connect Your Phone with WireGuard

- [ ] Install the [WireGuard app](https://www.wireguard.com/install/) on your phone.
- [ ] In your server SSH session, create and display its profile:

  ```bash
  sudo den vpn-add phone
  sudo sh -c 'qrencode -t ansiutf8 < /opt/den/private/phone.conf'
  ```

- [ ] In WireGuard, choose **Add tunnel / Scan from QR code** and scan the terminal.
  Activate the tunnel. Turn phone Wi-Fi off to test away-from-home access.

### Import WireGuard on Another Computer

- [ ] In your server SSH session:

  ```bash
  sudo den vpn-add laptop
  sudo install -o "$(id -un)" -m 600 /opt/den/private/laptop.conf "$HOME/laptop.conf"
  exit
  ```

- [ ] On your own computer, download the profile and remove the temporary copy:

  ```bash
  scp YOUR-FEDORA-USER@SERVER-LAN-IP:laptop.conf .
  ssh YOUR-FEDORA-USER@SERVER-LAN-IP 'rm -- "$HOME/laptop.conf"'
  ```

- [ ] Import `laptop.conf` into WireGuard, activate it, then delete the downloaded file.

## 6. Open Your Apps

Use your domain in place of `DOMAIN`. Open **names, not the server IP**.
Start at `https://home.DOMAIN` for links to enabled services, SSH instructions
and the DEN README. This page is LAN/VPN-only; use WireGuard or router NAT
loopback as described in [local DNS setup](networking.md#router-and-local-dns).
Complete only the services you enabled:

| Done | Service | Open | First action |
| --- | --- | --- | --- |
| [ ] | Jellyfin | `https://media.DOMAIN` | Create admin; add `/media/movies`, `/media/tv` or `/media/music`. |
| [ ] | Immich | `https://photos.DOMAIN` | Create admin; connect the mobile app for photo uploads. |
| [ ] | Nextcloud | `https://files.DOMAIN` | Sign in as `admin` with the password below. |
| [ ] | Forgejo | `https://git.DOMAIN` | Run `sudo den git-admin` over SSH, then use HTTPS Git. Optional private Git SSH is documented in [operations](operations.md#forgejo-git-access). |
| [ ] | qBittorrent | `https://downloads.DOMAIN` | Sign in as `admin`; get temporary password below and set a permanent one. For torrent-only protection, [upload a provider WireGuard profile](qbittorrent.md#optional-torrent-vpn). |
| [ ] | Fluxer | `https://chat.DOMAIN` | Public chat/calls. Use setup token below to create admin; registration is invite-only. |

Retrieve credentials privately over SSH; run optional commands only if enabled:

```bash
sudo grep '^NEXTCLOUD_ADMIN_PASSWORD=' /opt/den/.env
sudo den logs qbittorrent
sudo rexctl --dir /opt/den/fluxer setup token
```

If Fluxer's first-admin browser setup says registration is closed, use the
[terminal setup workaround](troubleshooting.md). After setup, use its one-time
sign-in link privately and save the generated recovery kit off-server in secure
storage. Treat both as credentials; never paste them into chat or public logs.

- [ ] For downloaded movies, add `/downloads/complete` as a Jellyfin Movies library
  and scan it. Metadata stays in Jellyfin's settings; seeding files remain unchanged.
- [ ] If KeePass is enabled, export to a mounted USB and open it in
  [KeePassXC](https://keepassxc.org/):

  ```bash
  sudo den keepass-export /media/usb/den-credentials.kdbx
  sudo den keepass-password
  ```

  Keep the vault password separate from the exported file; record app password
  changes in the vault yourself.
  For one canonical server vault and separate family/personal databases, see
  [password sharing](keepass-sharing.md). The optional private share is a manual
  integration, not enabled by the installer.

## 7. Finish

- [ ] Over SSH, run `sudo den check`; open your enabled apps and try a file or playback.
- [ ] If names fail with VPN on, check that browser/device Secure DNS is not
  bypassing the VPN's DNS.
- [ ] Save settings and recovery password to a mounted USB if wanted:
  `sudo den recovery-kit /media/usb`. Keep it private.

**Done.** Backups run Tuesdays around 03:00; updates run Tuesdays around 04:00
and may reboot the server.
Keep disks connected. When something fails, run `sudo den status` and
`sudo den check`. See [troubleshooting](troubleshooting.md) or
[recovery](backup.md) only when needed.
