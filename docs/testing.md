# Testing (Contributors)

For everyday checks, use `sudo den check`. This page is for changes to DEN,
not a setup checklist for household users.

## Automated Checks

Dependencies: Bash, jq, OpenSSL, ShellCheck, Restic, Python 3 with pykeepass,
and Docker Compose v2.

```bash
bash tests/run.sh
```

No root or Docker daemon is needed. `COMPOSE_BIN` and `RESTIC_BIN` can select
standalone validators. Fixtures use temporary directories.

The suite covers setup, configuration, routes, storage, backup, VPN, firewall
and updates. It prints a skip when isolated mount or network tests are unavailable.
When Cockpit is installed, run the isolated runtime test with:

```bash
sudo unshare --mount --net env DEN_ISOLATED_COCKPIT_TEST=yes python3 tests/cockpit-runtime.py
```

To run network checks as root, isolate them:

```bash
sudo unshare --mount --net bash tests/firewall-network.sh
```

Never run network-test setup directly in the host namespace.
CI/script tests do not prove app runtime, boot ordering or SELinux behavior.

### Torrent VPN

Unit checks cover the optional protected/direct modes, shared namespace,
private profile validation, missing-profile startup and failure gates, proxy
routing, explicit direct opt-out, and backup namespace recreation.

On a Docker host with the two pinned images already pulled, run:

```bash
sudo bash tests/torrent-vpn-container.sh
```

This creates and removes only its own temporary network/containers and synthetic
keys, never a provider profile or real torrents. It requires a working direct
HTTP control, then verifies blocked IPv4 egress before a VPN connection and
after sidecar stop/restart, IPv6 disablement and loopback DNS configuration.
It does **not** prove a working provider tunnel. Before relying on protection,
import a real profile, verify provider egress/peer IP, private Web UI access,
DNS through the tunnel, fail-closed behavior on tunnel loss, backup/restart and
host reboot. Do not publish profiles or raw provider logs.

## One-Command Local Test Stack

On a Podman-capable Fedora machine:

```bash
bin/den-local up [--with-qbittorrent]
bin/den-local test
bin/den-local creds
bin/den-local down
```

This is HTTP-only test data, without certificates, VPN or scheduled backups.
`down` preserves data. `reset --yes` deletes the local test's data and settings.
Override detected IP/storage with `DEN_LOCAL_IP` and `DEN_LOCAL_STORAGE`.
