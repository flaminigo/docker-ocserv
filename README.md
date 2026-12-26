# docker-ocserv

An [OpenConnect VPN server](https://ocserv.openconnect-vpn.net/) in a small Docker image. It works with
Cisco AnyConnect / Secure Client and OpenConnect, on ARM and Intel servers.

- **Certificate login only.** There are no passwords to guess and no test user.
- **One command to manage users:** add, pause, resume, revoke, renew.
- **Your keys are safe.** A CA is created only when no key exists. Existing keys are never replaced.
- ocserv 1.6.1 on Alpine, built from source after checking its signature.

## Quick start

You need Docker with Compose, and a server name (or IP address) that points to your server.

```bash
git clone https://github.com/flaminigo/docker-ocserv.git
cd docker-ocserv
echo "SRV_CN=vpn.example.com" > .env      # your server's name
docker compose up -d --build
./vpn-user add alice                      # asks for a password for alice's key file
docker cp ocserv:/etc/ocserv/certs/user-alice/user-alice.p12 .
```

Open TCP and UDP port 443 in your firewall. To use another port, add `VPN_PORT=995` to `.env`.
If `docker` needs `sudo`, run `DOCKER="sudo docker" ./vpn-user ...`.

Set `SRV_CN` before the first start: it is written into the server certificate.

## Connect

Send the `.p12` file and its password to the user **separately**, then delete your copy.

**Cisco AnyConnect / Secure Client**
1. Import the `.p12` file. Windows and macOS: open it. iPhone and Android: import it in the app, under certificates.
2. Add a connection to `vpn.example.com`, or `vpn.example.com:995` for another port.
3. On a phone, choose the imported certificate for that connection. Then connect.

**OpenConnect:** `sudo openconnect -c alice.p12 https://vpn.example.com`

With the certificate made on first start, apps warn that the server is untrusted. To avoid that,
use a certificate from Let's Encrypt (below).

## Manage users

| Command | What it does |
|---|---|
| `./vpn-user add NAME` | Create a user and their `.p12` file |
| `./vpn-user list` | Show users, status and expiry date |
| `./vpn-user pause NAME` | Block a user and end their session. Their key is kept |
| `./vpn-user resume NAME` | Let a paused user back in with the same key |
| `./vpn-user revoke NAME` | Block a user's certificates for good, for example after losing a device |
| `./vpn-user renew NAME` | Issue a new certificate. The old one works until you retire it |
| `./vpn-user retire NAME` | Block the certificates that `renew` replaced |
| `./vpn-user export NAME` | Make the `.p12` file again, for a new device |

`renew` also gives a revoked user access again, with a new key.

## Settings

Everything is in the `ocserv-config` volume, mounted at `/etc/ocserv`:

| Path | Content |
|---|---|
| `ocserv.conf` | Server settings. Restart the container after a change |
| `certs/` | CA, server and user certificates and keys |
| `blocklist/`, `crl.pem` | Paused and revoked certificates |

First-start options: `SRV_CN`, `CA_CN`, `CA_ORG`, `SRV_ORG`, `CA_DAYS`, `SRV_DAYS`.
For routes that bypass the VPN, see [examples/routes](examples/routes).

### Use a Let's Encrypt certificate

Mount `/etc/letsencrypt:/etc/letsencrypt:ro` and set in `ocserv.conf`:

```
server-cert = /etc/letsencrypt/live/vpn.example.com/fullchain.pem
server-key = /etc/letsencrypt/live/vpn.example.com/privkey.pem
```

Do not change `ca-cert`: it is what your users' keys are checked against. Restart the container
after each renewal.

## Back up

**`certs/ca-key.pem` cannot be replaced.** If you lose it you cannot add or block users. Anyone who
copies it can create users. Keep an encrypted copy off the server.

```bash
docker run --rm --volumes-from ocserv alpine tar -czf - -C /etc/ocserv . > ocserv-backup.tar.gz
chmod 600 ocserv-backup.tar.gz
```

## Upgrade from an older version

Existing CA, server and user keys keep working. Users change nothing.

1. Back up your volume, as above.
2. Point your existing volume and ports at the new image, and start it.
3. Turn on blocking, which older versions did not have, then restart:
   ```bash
   ./vpn-user enable-blocklist
   docker restart ocserv
   ```

If your `ocserv.conf` uses password login (`auth = "plain[...]"`), change it to
`auth = "certificate"` once every user has a certificate.

`add_cert.sh` and `revoke_cert.sh` are replaced by `vpn-user`, which recognizes the users they made.

## Two servers with the same users

Manage users on one server only. Copy `peers.conf.example` to `peers.conf` and list the others.
After each pause, resume, revoke or retire, the block list is copied to them. If one cannot be
reached you get a warning, because blocked users can still connect there. Retry automatically with cron:

```
*/5 * * * * root QUIET=1 /path/to/docker-ocserv/vpn-user sync
```

New and renewed users need no copying when both servers use the same `ca.pem`. The other servers
do not need `ca-key.pem`.

## When it does not start

`docker logs ocserv` says what is wrong.

| Message | Fix |
|---|---|
| `missing certificate files` | Restore the named files, or correct the path in `ocserv.conf`. Nothing was changed |
| `cannot set firewall rules` | Add `cap_add: [NET_ADMIN]` |
| `IP forwarding is off` | Add `sysctls: [net.ipv4.ip_forward=1]` |
| `no /dev/net/tun` | Add `devices: [/dev/net/tun]` |

## Development

`tests/run.sh` builds throwaway keys and tests logins, user management and upgrades with real
connections. GitHub runs it for every change, on ARM and Intel.

## Credits

Based on [TommyLau/docker-ocserv](https://github.com/TommyLau/docker-ocserv).
