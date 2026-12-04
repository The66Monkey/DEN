# Backup and Recovery

## Everyday Backups

DEN saves encrypted snapshots every Tuesday around 03:00 server time. Apps
briefly stop during the backup and restart afterwards; VPN stays up. A failure
between snapshots can lose up to a week of changes. DEN also takes backups
before its application and Fedora major-version upgrades. Health checks report
a backup that is at least eight days old.
Snapshots include app data/settings, media, downloads, passwords and VPN profiles,
but not regenerable caches.
Secondary bind mounts keep their `/srv/den` paths in snapshots. With
`SECONDARY_CACHE_ENABLED=yes`, recovery recreates the excluded Jellyfin/Immich
cache directories on the secondary disk.

With the optional [independent infrastructure](infrastructure.md), DNS and the
shared edge remain running. Their private configuration and certificates are
included; AdGuard query logs, statistics and filter cache are not.

```bash
sudo den snapshots          # list saved snapshots
sudo den backup             # optional backup now
```

Snapshots are stored at `BACKUP_MOUNT/den-restic`. The separate backup disk
must be mounted. With `ALLOW_SYSTEM_DISK_BACKUP=yes`, the directory is on the
system filesystem; these snapshots do not survive failure of that disk. A
separate backup disk can [share the media HDD](qbittorrent.md#sharing-the-media-and-backup-hdd).

When space runs low:

```bash
sudo den prune
```

This permanently removes older history, keeping 7 daily, 4 weekly and 6 monthly
snapshot buckets. Unchanged data is shared between snapshots.
Use `sudo den verify-backup` if you suspect repository damage.

## Save the Recovery Kit

With a USB mounted at your chosen path:

```bash
sudo den recovery-kit /media/recovery-usb
```

Keep the resulting `den-recovery-kit` folder private. It contains settings,
VPN keys and the password needed to decrypt snapshots, **not your files**.
Refresh it after changing VPN profiles or the installed release.

## Restore Files Without Replacing Live Data

Choose a snapshot ID from `sudo den snapshots` and a new, empty staging path:

```bash
sudo den restore SNAPSHOT_ID /srv/den-restore-check
```

The destination must not already exist. Verified files appear under
`/srv/den-restore-check/srv/den`. Live apps are unchanged.
Choose a staging location with enough space; never use live data or backup
repository folders. Remove the staging copy when finished.

## Recover a Failed Server

1. Install fresh Fedora Server with the original LAN IP. Mount the backup HDD
   at its original path. If `MEDIA_MOUNT` is set, also mount that disk with
   empty `den/media` and `den/downloads` folders.
   If `SECONDARY_CACHE_ENABLED=yes`, also keep `den/cache/jellyfin` and
   `den/cache/immich` absent or empty. For installed add-ons, check their recovery
   documentation for additional storage paths.
2. Attach the recovery USB. **Do not run the normal installer.**
3. Use a snapshot ID from the backup:

   ```bash
   cd /media/recovery-usb/den-recovery-kit
   sudo bash recover.sh /media/recovery-usb/den-recovery-kit/.env SNAPSHOT_ID
   ```

4. Check `sudo den check`, open the apps and test VPN access.

Recovery needs internet access and restores the saved app versions, settings
and keys. A private update repository needs root Git access configured again.
Revoke any lost VPN devices again if the snapshot predates their removal.
Keep the original domain and paths; changing them is a separate migration.

## Recover After a Bad Update

Do not install older images over updated databases. Preserve the failed data
until recovery is verified.

1. Stop timers, DEN, Fluxer, VPN DNS and WireGuard.
2. Stop writers before unmounting secondary storage. Preserve its mount units
   and the storage drop-ins under `den.service.d` and `docker.service.d`.
   Preserve installed add-ons' native-service drop-ins and additional mounts.
   Include cache mounts if enabled. Move each
   secondary directory to an unused holding name. Stopping Docker also stops
   independent DNS/edge and unrelated containers.
3. Preserve `/srv/den`, `/opt/den`, `/etc/wireguard/wg0.conf` and the installed
   DEN service under unused holding names. Never move folders with active mounts.
4. Reload systemd, then follow failed-server recovery with a **pre-update**
   snapshot. Allow space for both retained and restored data.

This is an administrator repair, not a routine owner task. Ask for help if
unsure; do not delete data to make a retry work.

## Separately installed add-ons

Data under `/srv/den` is included in snapshots unless excluded. A separately
installed add-on must quiesce its native processes through the
[add-on backup hook](addons.md) and restore their previous state, including
after snapshot failure. Its deployment/settings must also live under `/srv/den`
or be copied there before backup. Core DEN does not download add-on runtimes
itself. Follow the add-on's recovery guide; do not assume files alone restore
native services.
