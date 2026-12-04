# Keep DEN Running

Open `https://home.YOUR-DOMAIN/` on your LAN or VPN for the start page,
headed **Welcome home to your DEN**, and links to your services.

Most maintenance is automatic. Connect over SSH when you need to check something:

```bash
sudo den status
sudo den check
sudo den logs nextcloud      # replace with the service you need
```

Interactive login shows the `den.service` unit state and Cockpit address.
The unit state alone does not establish container health; use `sudo den check`.
When DEN manages Cockpit, it masks Fedora's default Cockpit login notice;
customized notices are retained.
DEN checks health hourly. Problems appear in the system journal and may show
on SSH login; there are no email or phone alerts.
If another operation is running, wait for it to finish.
When `den.service` startup encounters the maintenance lock, systemd retries
every 30 seconds. Other startup failures are not automatically retried.

## Music

Jellyfin is the default music server. Add a **Music** library pointing to
`/media/music` in Jellyfin; the host directory is `/srv/den/media/music`.
Install [Finamp](https://github.com/finamp-app/finamp) on your phone and connect it to
`https://media.YOUR-DOMAIN/` with your Jellyfin account. Finamp is a client,
not a server container.

For genre-weighted random playlists, optionally install
[JellyMix](https://github.com/steveshannon/jellyfin-plugin-jellymix) from
Jellyfin's plugin catalog: add `https://jellymix.org/manifest.json` under
**Dashboard > Plugins > Repositories**, install JellyMix, and restart Jellyfin.
Open **Plugins > JellyMix**, select the music library and genres, adjust the
genre weights, and save the generated playlist. Music files need genre metadata.
JellyMix selects from the existing library; it does not supply a music catalog.

## Secondary cache storage

New installations use `SECONDARY_CACHE_ENABLED=yes` with `MEDIA_MOUNT` to
bind these directories to matching paths under `MEDIA_MOUNT/den`:

```text
/srv/den/cache/jellyfin
/srv/den/cache/immich
```

The paths seen by applications do not change. Core databases and Jellyfin
settings/metadata remain on the primary filesystem. These caches are excluded
from backups. Installed add-ons document any additional storage in their own
repository; see [add-on integration](addons.md).

Existing installations default to `SECONDARY_CACHE_ENABLED=no`. Changing the
setting alone does not migrate data or install mounts. Stop affected writers,
copy and verify their data and ownership/SELinux labels, then install matching
bind-mount units before enabling the setting. DEN refuses missing or incorrect
mounts rather than accepting primary-disk storage.

Mount lifetime dependencies belong to the services that use the storage.
Docker retains `RequiresMountsFor` to prevent its automatic container restarts
from writing to the primary disk before bind mounts are available. Setup
activates and verifies all mounts before attaching dependencies to services.
Do not attach inactive mounts to a running Docker daemon: this can stop the
independent DNS/edge and unrelated containers. Without the configured disk,
Docker and its independent DNS/edge cannot start.

Check actual placement and capacity:

```bash
findmnt /srv/den/cache/jellyfin
findmnt /srv/den/cache/immich
df -h /srv/den /srv/den/cache/jellyfin
sudo den check
```

## Forgejo Git access

DEN defaults to **HTTPS Git**, with Forgejo SSH disabled and no Git SSH port
published. Create the first account with `sudo den git-admin`, then copy the
HTTPS clone URL from the repository. For HTTPS pushes, use a Forgejo access
token through your Git credential manager; do not put tokens in clone URLs,
shell history or project files.

The host's port 22 is Fedora administration, not Forgejo. Adding a key under
Forgejo **Settings > SSH / GPG Keys** does not by itself enable Git SSH.
When SSH is enabled, DEN advertises `git.YOUR-DOMAIN`, not `localhost`; the
advertised hostname alone does not provide a network path into the container.

### Optional Git SSH through an existing administrative connection

An administrator can opt in without publishing another port. Merge this into
`/opt/den/private/compose-custom.yml` (create it root-owned, mode 0600 if absent;
preserve any existing settings):

```yaml
services:
  forgejo:
    environment:
      FORGEJO__server__DISABLE_SSH: 'false'
```

Validate the complete composition and recreate **only Forgejo** during a brief
maintenance window. Use the same Compose files as the deployment: base
`/opt/den/compose.yml`, the DNS/external-edge overlays if enabled, and all
existing private custom/add-on overlays. For an otherwise standard deployment:

```bash
sudo docker compose --project-name den --project-directory /opt/den \
  --env-file /opt/den/.env -f /opt/den/compose.yml \
  -f /opt/den/private/compose-custom.yml config --quiet
sudo docker compose --project-name den --project-directory /opt/den \
  --env-file /opt/den/.env -f /opt/den/compose.yml \
  -f /opt/den/private/compose-custom.yml up -d --no-deps forgejo
```

Do not edit generated `/opt/den/compose.yml` for persistent customization.
The private override is retained and validated during DEN updates, and included
in deployment backups. This opt-in does not require BASM, another VM, or a
shared public edge.

Register the workstation's **public** key in Forgejo. Never upload its private
key. An SSH-capable workstation can then use a private `~/.ssh/config` alias
like the following, replacing the uppercase placeholders locally:

```sshconfig
Host den-git
  HostName git.YOUR-DOMAIN
  User git
  IdentityFile ~/.ssh/id_ed25519
  IdentitiesOnly yes
  HostKeyAlias den-forgejo
  UserKnownHostsFile ~/.ssh/known_hosts_den_forgejo
  StrictHostKeyChecking yes
  ProxyCommand ssh -o BatchMode=yes -o StrictHostKeyChecking=yes ADMIN@DEN-HOST sudo -n docker compose --project-name den --project-directory /opt/den --env-file /opt/den/.env -f /opt/den/compose.yml exec -T forgejo nc 127.0.0.1 22
```

This uses two separate authentications: the outer connection is to DEN's
administrator account; the inner connection authenticates the workstation key
to Forgejo. It does not forward the SSH agent. It requires a working noninteractive
administrative SSH connection and permission to execute the shown Docker command.
Docker access is root-equivalent; do not grant it to ordinary Git users just
to enable this method. Other users should use HTTPS or a separately designed
restricted SSH transport.

After verifying DEN's host key through a trusted channel, obtain the container's
public SSH host key over that administrative connection:

```bash
sudo docker compose --project-name den --project-directory /opt/den \
  --env-file /opt/den/.env -f /opt/den/compose.yml \
  exec -T forgejo cat /data/ssh/ssh_host_ed25519_key.pub
```

On the workstation, put its algorithm and key after `den-forgejo` in
`~/.ssh/known_hosts_den_forgejo`, for example
`den-forgejo ssh-ed25519 VERIFIED-PUBLIC-HOST-KEY`, and make the file mode 0600.
Do not disable host-key checking or accept an unverified scan. Then verify:

```bash
ssh -T den-git
git ls-remote git@den-git:OWNER/REPOSITORY.git
```

Forgejo's greeting identifies the registered user/key and says shell access is
unavailable; Git operations should work. A copied web-interface SSH URL does
not include this local alias: use `git@den-git:OWNER/REPOSITORY.git` on this
workstation. Keep actual hostnames, addresses, usernames, keys and SSH aliases
in private operator configuration, never the public DEN repository.

## Cockpit administration

Open **Server administration - Cockpit** on the home page, or
`https://server.YOUR-DOMAIN/`. Use your Fedora login; administrative actions
retain Fedora's permission checks. Cockpit provides host storage, networking,
system services, logs and updates. DEN backups and coordinated service upgrades
remain `sudo den backup` and `sudo den auto-update`.

New installs and recovery enable integration by default. For an existing install,
update DEN, add the exact AdGuard/LAN DNS rewrite
`server.YOUR-DOMAIN → SERVER-LAN-IP`, then run:

```bash
sudo den cockpit-setup
```

DEN installs Cockpit and its Software Updates component, enables its socket,
configures the HTTPS origin and uses a verified private TLS backend. Standalone
and infrastructure proxies receive the backend CA; VPN DNS and DDNS are updated.
deSEC token permissions must include
`server` and `_acme-challenge.server`. The existing certificate challenge method
applies; HTTP validation uses the normal TCP 80 forwarding.

Use Software Updates to inspect or manually apply Fedora package updates.
Do not enable a separate automatic update schedule there while DEN's automatic
maintenance is enabled: it would bypass DEN's backup and health checks and
could reboot during a DEN operation.

To opt out, set `COCKPIT_ENABLED=no` in `/opt/den/.env` and run the same command.
DEN removes the route, link and VPN DNS record and restores the pre-integration
Cockpit configuration/socket listener. It keeps Cockpit installed. Remove the
LAN rewrite and the public `server` A record if no longer used. Existing custom
socket overrides or subsequent edits to DEN-managed Cockpit files require
explicit reconciliation before applying changes.

Backend certificate/key state is retained under `/opt/den/private/cockpit-state`;
DEN's recovery kit includes it. The certificate lasts ten years; setup reports
near-expiry rather than bypassing verification. Replace `backend.crt` and
`backend.key` there together (CN and DNS SAN `den-cockpit`), then rerun setup.

For passwords, use a single owner/admin vault and separate family/personal
vaults. See [KeePass sharing](keepass-sharing.md). Close a directly shared vault
before synchronization, upgrades or VPN profile creation.

## Hosting a BASM VM

A Fedora DEN host can also run a Debian BASM VM using KVM/libvirt and Cockpit
Machines. Keep distinct LAN addresses and deployment data. A wired bridge lets
the VM obtain its own LAN lease; reserve both addresses. Moving the host from
Wi-Fi to Ethernet may change its IP: review DEN's `LAN_IP`, generated private
DNS, firewall bindings and router reservations before restarting. Preserve
configuration backups; do not blindly replace addresses inside application data.

The production DEN runtime is Docker. The local Podman test stack is not a
production runtime.

If BASM owns public TCP 80/443, DEN Fluxer needs a coordinated ingress plan.
Keep each WireGuard instance's UDP forwarding separate. LiveKit voice uses
TCP 7881 and UDP 7882 on DEN.
Voice forwarding alone does not restore chat HTTPS. Review
[coexistence and public chat](networking.md#coexisting-with-another-web-server)
before enabling both publicly; shared ingress is not configured automatically.

Moving between
machines does not require replacing profiles or QR codes if the endpoint,
port, keys and peer addresses remain valid;
test each required device before retiring the old server. To enroll a new
device, use `sudo den vpn-add DEVICE-NAME` and follow the private profile/QR
instructions, rather than sharing one profile across devices.

DEN's backup does not automatically include a libvirt VM or BASM's guest
repository. BASM manages its own guest backups. Schedule Fedora host updates/reboots
around guest backups and availability requirements.

## Media codecs and Jellyfin GPUs

New installs/recovery use RPM Fusion Free's full host FFmpeg by default, not
Fedora's codec-limited `ffmpeg-free`. Existing deployments do not rerun package
installation on a DEN source update. To apply the same change explicitly:

```bash
sudo dnf install https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-$(rpm -E %fedora).noarch.rpm
# If ffmpeg-free is installed:
sudo dnf swap ffmpeg-free ffmpeg --allowerasing
# Otherwise:
sudo dnf install ffmpeg --allowerasing
rpm -q ffmpeg
ffmpeg -version
```

Jellyfin's bundled FFmpeg is independent of these host packages. Check the
actual container binary instead of assuming host codec availability:

```bash
sudo docker compose --env-file /opt/den/.env -f /opt/den/compose.yml exec -T jellyfin /usr/lib/jellyfin-ffmpeg/ffmpeg -version
sudo docker compose --env-file /opt/den/.env -f /opt/den/compose.yml exec -T jellyfin /usr/lib/jellyfin-ffmpeg/ffmpeg -hide_banner -decoders
nvidia-smi
```

Installation and `den check` warn if an NVIDIA display GPU has no working
`nvidia-smi`, and remind owners that driver availability is not container GPU
access. Check kernel-module/Secure Boot status and the supported legacy driver
branch before changing drivers. A GTX 970 cannot decode every modern codec in
hardware: keep unsupported formats on software decoding.

DEN-managed Compose commands automatically expose available `/dev/dri/renderD*`
devices and their numeric groups to Jellyfin. NVIDIA GPUs are also requested
when `nvidia-smi` works and NVIDIA Container Toolkit's `nvidia` runtime is
registered with Docker. DEN does not install GPU drivers or Container Toolkit.
Missing or failing NVIDIA prerequisites produce warnings.

The host-specific mappings are regenerated in
`/opt/den/private/compose.jellyfin-gpu.yml` on each DEN Compose operation,
including installation, recovery and release updates. Hosts without usable
GPU devices omit this overlay. Operator settings in
`/opt/den/private/compose-custom.yml` are applied afterward.

In Jellyfin Dashboard, select the matching hardware-acceleration backend and
device; enable only decoding formats supported by that GPU. GPU passthrough
does not imply support for HEVC, AV1 or every bit depth. Software transcoding
remains the default until hardware acceleration is configured in Jellyfin.
Do not disable SELinux, use privileged containers or replace the bundled FFmpeg
to bypass setup errors. Confirm an actual transcode and its Jellyfin FFmpeg log,
not only `nvidia-smi` output.

## Automatic Weekly Maintenance

On Tuesdays, between 04:00 and 04:30 server time, DEN updates
itself, enabled Fluxer and Fedora. It takes backups and may reboot.
Keep the storage disk connected. Missed maintenance runs when the timer resumes.
`UPDATE_REPOSITORY` in `/opt/den/.env` selects the release source. SSH sources
require noninteractive Git authentication and verified host keys for root,
the updater's service account.

Application versions and digests follow DEN releases. Shared-edge and DNS
images are [updated separately](infrastructure.md).

Installed add-ons can provide a validated `private/home-addon.json` feature
manifest. The homepage renders enabled feature links in a separate section;
disabled features appear only under the small expandable "Other features"
list. Core upgrades preserve this private manifest. No credentials are included.

Fedora package updates and **major upgrades roll forward automatically**.
Automatic maintenance selects only the next stable Fedora Server release, never
a beta or a skipped major, and keeps the backup and health gates before reboot.
`sudo den auto-update` runs the same workflow manually; it can reboot the server.

Before any major upgrade, verify an independent backup/recovery kit, console
access and a known-good kernel in the boot menu. Retain the supported NVIDIA
driver branch; do not erase packages or bypass Secure Boot/SELinux checks.
Checks before reboot cannot guarantee new-kernel behavior.

Five minutes after each boot, `den-boot-check.timer` verifies DEN health and
the private homepage over HTTPS with certificate validation. It waits for
Fedora's `akmods.service`, checks GPU readiness when a DEN+ power policy exists,
and retries DEN startup only if its unit failed. It makes at most three attempts
with 30-second pauses and never restarts healthy containers, rolls back
databases, or repeatedly reboots. Failure triggers the existing local alert.
A disabled/masked or manually stopped `den.service` is respected; the homepage
must return exactly HTTP 200. NAS availability belongs to the
optional DEN+ feature, not this core health requirement.

Inspect `journalctl -u den-boot-check.service -b` and
`/srv/den/cache/boot-verified` (boot ID and verification time). Run
`sudo systemctl start den-boot-check.service` for a manual check. If disabling
maintenance completely, stop this timer too. Reboot verification is recovery
assistance, not a substitute for testing a restore.

Check the schedule or recent results:

```bash
systemctl list-timers den-update.timer
journalctl -u den-update.service -n 50
```

To run it now:

```bash
sudo den auto-update
```

To disable automatic updates:

```bash
sudo systemctl mask --now den-update.timer
```

To enable them again:

```bash
sudo systemctl unmask den-update.timer
sudo systemctl enable --now den-update.timer
```

For a different schedule, use `sudo systemctl edit den-update.timer`:

```ini
[Timer]
OnCalendar=
OnCalendar=*-*-15 04:00:00
```

Then run `sudo systemctl daemon-reload` and
`sudo systemctl restart den-update.timer`.

Update failures stop the job. See [troubleshooting](troubleshooting.md);
do not remove an `update-in-progress` marker just to retry.

## Stop Without Losing Data

```bash
sudo systemctl stop den-update.timer den-backup.timer den-check.timer den.service
sudo den stop
```

WireGuard stays available. To resume:

```bash
sudo systemctl start den.service den-backup.timer den-check.timer den-update.timer
```

Do not delete data folders or Docker volumes to fix an error.
For disk space and saved snapshots, see [backup and recovery](backup.md).
Release maintainers: see [update contracts](architecture.md#release-updates).

## Separate add-ons

AI chat, narration and their GPU power policy are maintained separately in
DEN-plus, with a separate
`den-plus` command and settings. Core DEN neither provisions them nor accepts
their configuration keys. See [add-on integration](addons.md) for lifecycle
and backup contracts. Do not update an older enhanced server without following
DEN+'s migration guide first.
