#!/usr/bin/env python3
"""Exercise setup review in a real terminal without touching host services."""
import errno
import os
from pathlib import Path
import pty
import select
import subprocess
import tempfile
import time


ROOT = Path(__file__).resolve().parents[1]
COMMAND = '''
source "$1/lib/core.sh"
check_host() { printf 'HOST-CHECK:%s\\n' "$DOMAIN"; }
prepare_installation "$2"
printf 'ACCEPTED:%s:%s\\n' "$DOMAIN" "$SERVER_HOSTNAME"
'''


def interactive(settings, actions, term="xterm", command=COMMAND):
    master, slave = pty.openpty()
    process = subprocess.Popen(
        ["bash", "-c", command, "bash", str(ROOT), str(settings)],
        stdin=slave, stdout=slave, stderr=slave,
        env={**os.environ, "TERM": term},
    )
    os.close(slave)
    output = bytearray()
    pending = bytearray()
    deadline = time.monotonic() + 15
    try:
        while True:
            if time.monotonic() >= deadline:
                raise AssertionError(f"Setup review timed out: {output.decode()}")
            if not select.select([master], [], [], 0.1)[0]:
                continue
            try:
                data = os.read(master, 65536)
            except OSError as error:
                if error.errno != errno.EIO:
                    raise
                break
            if not data:
                break
            output.extend(data)
            pending.extend(data)
            while actions and actions[0][0].encode() in pending:
                prompt, answer, update = actions.pop(0)
                end = pending.index(prompt.encode()) + len(prompt.encode())
                del pending[:end]
                if update:
                    update()
                os.write(master, answer)
        assert not actions, f"Missing prompts: {actions}; output: {output.decode()}"
        return process.wait(timeout=5), output.decode()
    finally:
        os.close(master)
        if process.poll() is None:
            process.kill()
        process.wait()


with tempfile.TemporaryDirectory() as temporary:
    settings = Path(temporary, "den.env")
    original = (ROOT / "config/example.env").read_text()
    settings.write_text(original)
    hostname_prompt = "Server hostname (one label)"
    confirm_prompt = "Accept and install (A), restart review (R), or cancel (C):"

    def update_settings():
        settings.write_text(original.replace("home.example.net", "revised.example.net"))

    status, output = interactive(settings, [
        (hostname_prompt, b"FirstHost\n", None),
        (confirm_prompt, b"\n", None),
        (confirm_prompt, b"invalid\n", None),
        (confirm_prompt, b"R\n", None),
        ("Press Enter to reload the settings and repeat host checks:", b"\n", update_settings),
        (hostname_prompt, b"FinalHost\n", None),
        (confirm_prompt, b"A\n", None),
    ])
    assert status == 0, output
    assert "ACCEPTED:revised.example.net:FinalHost" in output
    assert output.count("Review DEN setup") == 2
    assert output.count("Enter A to accept") == 2
    assert "HOST-CHECK:home.example.net" in output
    assert "HOST-CHECK:revised.example.net" in output
    assert "\033[H\033[2J" in output

    for answer, expected in [(b"C\n", 0), (b"\x04", 1)]:
        status, output = interactive(settings, [
            (hostname_prompt, b"\n", None),
            (confirm_prompt, answer, None),
        ], term="dumb")
        assert status == expected, output
        assert "ACCEPTED:" not in output
        assert "\033" not in output

    # Restart must revalidate changed settings instead of accepting an invalid plan.
    status, output = interactive(settings, [
        (hostname_prompt, b"\n", None),
        (confirm_prompt, b"R\n", None),
        ("Press Enter to reload the settings and repeat host checks:", b"\n",
         lambda: settings.write_text("UNKNOWN=value\n")),
    ])
    assert status != 0 and "Unknown config key" in output
    assert "ACCEPTED:" not in output

    private_password = "0123456789abcdef" * 3
    settings.write_text(original + f"\nDB_PASSWORD={private_password}\n")
    result = subprocess.run(
        ["bash", "-c", COMMAND, "bash", str(ROOT), str(settings)],
        input="", capture_output=True, text=True, check=True,
    )
    assert "Non-interactive installation: continuing" in result.stdout
    assert "Review DEN setup" in result.stdout and "ACCEPTED:" in result.stdout
    assert private_password not in result.stdout + result.stderr
    assert "\033" not in result.stdout
    assert confirm_prompt not in result.stdout + result.stderr

    enabled = original.replace("MEDIA_MOUNT=/mnt/den-storage", "MEDIA_MOUNT=/mnt/den-backup")
    for key in ("ALLOW_SHARED_MEDIA_BACKUP", "KEEPASS_ENABLED", "FLUXER_ENABLED",
                "QBITTORRENT_ENABLED"):
        enabled = enabled.replace(f"{key}=no", f"{key}=yes")
    for protected in ("no", "yes"):
        settings.write_text(enabled.replace(
            "QBITTORRENT_VPN_ENABLED=no", f"QBITTORRENT_VPN_ENABLED={protected}",
        ))
        result = subprocess.run(
            ["bash", "-c", COMMAND, "bash", str(ROOT), str(settings)],
            input="", capture_output=True, text=True, check=True,
        )
        assert "Shared media/backup storage: allowed." in result.stdout
        assert "WARNING: shared media/backup storage" not in result.stdout
        assert "PUBLIC chat/calls" in result.stdout
        expected = ("downloads stay blocked" if protected == "yes"
                    else "trackers and peers see your normal public IP")
        assert expected in result.stdout

    guided_command = '''
ROOT="$1"
source "$ROOT/lib/core.sh"
source "$ROOT/lib/setup.sh"
check_host() {
    printf 'HOST-CHECK:%s:%s\\n' "$DOMAIN" "$BACKUP_MOUNT"
    [[ "$BACKUP_MOUNT" != /mnt/bad ]] || fail 'Mount your separate backup disk first.'
    [[ "${1:-}" == prepare-backup ]] || fail 'Backup preparation was not requested.'
    prepare_backup_mount
}
prepare_backup_mount() { printf 'BACKUP-PREPARE\\n'; }
ensure_backup_mount() { printf 'BACKUP-CHECK\\n'; }
mountpoint() { return 1; }
backup_filesystem_candidates() { :; }
ip() { printf '2: eth0 inet 192.168.1.10/24 scope global eth0\\n'; }
getent() { return 1; }
guided_installation
printf 'ACCEPTED:%s:%s:%s:%s:%s:%s:%s\\n' "$DNS_PROVIDER" "$DOMAIN" "$BACKUP_MOUNT" "$MEDIA_MOUNT" "$ALLOW_SHARED_MEDIA_BACKUP" "$FLUXER_ENABLED" "$SERVER_HOSTNAME"
'''
    def fields(provider=b"desec\n", include_provider=True, domain=b"example.net\n",
               backup=b"\n", system_backup=b"\n", media=b"\n", advanced=b"\n", hostname=b"\n"):
        result = []
        if include_provider:
            result.append(("DNS provider (1=desec, 2=dynu, or name)", provider, None))
        result += [
            ("Public DNS zone (e.g. example.net or yourname.dynu.com)", domain, None),
            ("Certificate email", b"admin@example.net\n", None),
            ("Server LAN IPv4 address", b"192.168.1.10\n", None),
            ("Trusted LAN subnet", b"192.168.1.0/24\n", None),
            ("Backup directory", backup, None),
            ("Store backups on the system disk", system_backup, None),
            ("Mounted media disk path", media, None),
            ("Server hostname (one label)", hostname, None),
            ("Configure optional services and advanced settings", advanced, None),
        ]
        return result

    status, output = interactive(settings, fields(backup=b"/mnt/bad\n") + [
        ("Review settings and retry", b"yes\n", None),
    ] + fields(include_provider=False, domain=b"\n", backup=b"/mnt/den-backup\n") + [
        ("Accept and install (A), edit settings (E), or cancel (C):", b"E\n", None),
    ] + fields(include_provider=False, domain=b"changed.example.net\n") + [
        ("Accept and install (A), edit settings (E), or cancel (C):", b"A\n", None),
    ], command=guided_command)
    assert status == 0, output
    assert "Mount your separate backup disk first" in output
    assert "HOST-CHECK:changed.example.net:/mnt/den-backup" in output
    assert "Detected one private IPv4 address and subnet" in output
    assert "Don't Panic! You can review and change your choices before installation." in output
    assert "(Enter to accept)" in output
    assert "No available separate backup filesystem was detected." in output
    assert "BACKUP-CHECK" in output
    assert "BACKUP-PREPARE" in output
    assert "ACCEPTED:desec:changed.example.net:/mnt/den-backup::no:no:FedoraDEN" in output
    assert "did not resolve" in output and "have not been tested" in output

    status, output = interactive(settings, fields(domain=b"INVALID\n") + fields(
        include_provider=False,
        domain=b"valid.example.net\n", hostname=b"bad hostname\n",
    ) + fields(include_provider=False, domain=b"\n", hostname=b"den-server\n") + [
        ("Accept and install (A), edit settings (E), or cancel (C):", b"A\n", None),
    ], command=guided_command)
    assert status == 0, output
    assert "Use a public DNS domain" in output
    assert "Invalid hostname" in output
    assert "ACCEPTED:desec:valid.example.net:/mnt/den-backup::no:no:den-server" in output
    assert output.count("HOST-CHECK:") == 1

    shared = fields(media=b"/mnt/den-backup\n", advanced=b"yes\n")
    shared[8:8] = [
        ("Place Jellyfin and Immich caches", b"yes\n", None),
        ("Allow media and backups on the same filesystem", b"yes\n", None),
    ]
    shared += [
        ("Enable KeePass vault", b"\n", None),
        ("Enable public Fluxer", b"yes\n", None),
        ("Enable qBittorrent", b"\n", None),
        ("Enable DEN Cockpit integration", b"\n", None),
        ("Certificate challenge", b"\n", None),
        ("Automatic update Git repository", b"\n", None),
        ("Isolated TV subnet", b"\n", None),
        ("Accept and install (A), edit settings (E), or cancel (C):", b"A\n", None),
    ]
    status, output = interactive(settings, shared, command=guided_command)
    assert status == 0, output
    assert "ACCEPTED:desec:example.net:/mnt/den-backup:/mnt/den-backup:yes:yes:FedoraDEN" in output
    assert "PUBLIC chat/calls" in output and "Public Fluxer also requires" in output

    status, output = interactive(settings, fields(system_backup=b"yes\n") + [
        ("Accept and install (A), edit settings (E), or cancel (C):", b"A\n", None),
    ], command=guided_command)
    assert status == 0, output
    assert "Backups are on the system filesystem and will not survive its failure." in output
    available_command = guided_command.replace(
        "backup_filesystem_candidates() { :; }",
        "backup_filesystem_candidates() { printf '/dev/vdb1 ext4 test-uuid\\\\n'; }",
    )
    status, output = interactive(settings, fields() + [
        ("Accept and install (A), edit settings (E), or cancel (C):", b"A\n", None),
    ], command=available_command)
    assert status == 0, output
    assert "No available separate backup filesystem was detected." not in output

    dynu = fields(provider=b"dynu\n", domain=b"myname.dynu.com\n")
    status, output = interactive(settings, dynu + [
        ("Accept and install (A), edit settings (E), or cancel (C):", b"A\n", None),
    ], command=guided_command)
    assert status == 0, output
    assert "ACCEPTED:dynu:myname.dynu.com:/mnt/den-backup::no:no:FedoraDEN" in output
    for selection, provider in [(b"1\n", "desec"), (b"2\n", "dynu")]:
        status, output = interactive(settings, fields(provider=selection) + [
            ("Accept and install (A), edit settings (E), or cancel (C):", b"A\n", None),
        ], command=guided_command)
        assert status == 0, output
        assert f"ACCEPTED:{provider}:example.net:" in output

    torrent = fields(advanced=b"yes\n") + [
        ("Enable KeePass vault", b"\n", None),
        ("Enable public Fluxer", b"\n", None),
        ("Enable qBittorrent", b"yes\n", None),
        ("Require a torrent-only VPN profile", b"yes\n", None),
        ("Enable DEN Cockpit integration", b"\n", None),
        ("Certificate challenge", b"\n", None),
        ("Automatic update Git repository", b"\n", None),
        ("Isolated TV subnet", b"\n", None),
        ("Accept and install (A), edit settings (E), or cancel (C):", b"A\n", None),
    ]
    status, output = interactive(settings, torrent, command=guided_command)
    assert status == 0, output
    assert "downloads stay blocked until a provider profile is imported" in output

    status, output = interactive(settings, fields() + [
        ("Accept and install (A), edit settings (E), or cancel (C):", b"C\n", None),
    ], command=guided_command)
    assert status == 0 and "ACCEPTED:" not in output

    status, output = interactive(settings, [
        ("DNS provider (1=desec, 2=dynu, or name)", b"desec\n", None),
        ("Public DNS zone (e.g. example.net or yourname.dynu.com)", b"\x04", None),
    ], command=guided_command)
    assert status != 0 and "ACCEPTED:" not in output

    result = subprocess.run(
        ["bash", "-c", guided_command, "bash", str(ROOT)],
        input="", capture_output=True, text=True,
    )
    assert result.returncode != 0 and "requires an interactive terminal" in result.stderr

    network_command = '''
source "$1/lib/core.sh"
source "$1/lib/setup.sh"
address_output="$2"
ip() { printf '%s\\n' "$address_output"; }
LAN_IP= LAN_CIDR=
setup_suggest_network
printf 'NETWORK:%s:%s\\n' "$LAN_IP" "$LAN_CIDR"
'''
    single = "2: eth0 inet 192.168.10.77/20 scope global eth0"
    result = subprocess.run(
        ["bash", "-c", network_command, "bash", str(ROOT), single],
        capture_output=True, text=True, check=True,
    )
    assert "NETWORK:192.168.10.77:192.168.0.0/20" in result.stdout
    result = subprocess.run(
        ["bash", "-c", network_command, "bash", str(ROOT),
         single + "\n3: eth1 inet 10.1.2.3/24 scope global eth1"],
        capture_output=True, text=True, check=True,
    )
    assert "NETWORK::" in result.stdout
    assert "unambiguous private LAN" in result.stdout

print("DEN terminal review, restart validation, cancel, EOF and unattended checks passed.")
