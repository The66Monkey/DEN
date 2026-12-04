# DNS Providers

The guided installer lets you choose **deSEC** or **Dynu**. Both keep DEN's
public IPv4 records current. DNS names do not bypass CGNAT or router
port-forwarding requirements; see [networking](networking.md#port-forwarding).

## Free hostname options

| Provider | Free name | DEN support | Notes |
| --- | --- | --- | --- |
| [deSEC](https://desec.io) | New `*.dedyn.io` registrations are suspended | Yes | deSEC still hosts DNS for domains registered elsewhere. |
| [Dynu](https://www.dynu.com/en-US/DynamicDNS) | `yourname.dynu.com` | Yes | Free account supports up to four hostnames and four subdomains. Use its wildcard alias for DEN's service names. |
| [DuckDNS](https://www.duckdns.org/) | `yourname.duckdns.org` | No | Free dynamic DNS with an update API. |
| [FreeDNS](https://freedns.afraid.org/) | A shared-pool subdomain | No | Availability depends on a domain owner sharing the suffix. |
| [No-IP](https://www.noip.com/) | Provider-owned hostname | No | Free hostnames require confirmation every 30 days. |

Only deSEC and Dynu are currently selectable in the DEN installer. deSEC's DNS
hosting is free for a domain you already own; registering a custom domain is
separate and usually has a renewal fee.

## Dynu setup

1. Create a Dynu account and add a free third-level hostname, for example
   `myname.dynu.com`.
2. In its DNS settings, enable **Wildcard Alias** for the hostname. DEN updates
   the main hostname's IPv4 address; the wildcard makes `vpn`, `home`, `media`
   and DEN's other service names resolve to that address without using a
   separate Dynu subdomain for each one.
3. Use your account password or create a separate IP update password in Dynu's
   **Manage Credentials** settings. The installer asks for your Dynu username
   and the chosen password.
4. If using DNS certificate validation, create an API key in Dynu's **API
   Credentials** settings. Traefik uses it to create temporary ACME TXT records.
   The installer asks for the key after the setup review. DEN requests one
   wildcard certificate for its service names.
5. Run `sudo bash install.sh`, select `dynu` at the first prompt, and enter
   `myname.dynu.com` as the public DNS zone. The guided certificate setting
   defaults to `dns`.

The Dynu API key is needed only for `ACME_CHALLENGE=dns`. With `http`
validation, forward public TCP 80 to DEN; with `dns`, TCP 80 is not needed for
certificate validation. DEN still needs UDP 41873 for WireGuard. Public Fluxer
also needs TCP 443/7881 and UDP 7882.

### Settings-file installation

Set these in the settings file:

```ini
DNS_PROVIDER=dynu
DOMAIN=myname.dynu.com
ACME_CHALLENGE=dns
```

For unattended setup, store the Dynu username and IP update password on
separate lines in a root-owned mode-`0600` file. Store the API key in its own
root-owned mode-`0600` file. Then run:

```bash
sudo env \
  DYNU_DDNS_CREDENTIALS_FILE=/root/dynu-ddns-credentials \
  DYNU_API_KEY_FILE=/root/dynu-api-key \
  bash install.sh /path/to/den.env
```

`DYNU_API_KEY_FILE` can be omitted when `ACME_CHALLENGE=http`. The installed
credentials are stored under `/opt/den/private` with mode `0600`.
