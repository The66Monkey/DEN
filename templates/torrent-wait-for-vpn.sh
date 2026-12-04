#!/bin/sh
set -eu

printf '%s\n' 'DEN: waiting for the torrent VPN tunnel and health check.'
while ! ip -4 -o addr show dev tun0 2>/dev/null | grep -q ' inet ' ||
      ! curl --noproxy '*' -fsS --connect-timeout 2 --max-time 3 \
          http://127.0.0.1:9999/ >/dev/null 2>&1; do
    sleep 5
done
printf '%s\n' 'DEN: torrent VPN is ready; starting qBittorrent.'
exec /init "$@"
