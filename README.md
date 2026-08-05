# Ghost VPS Installer

One command to put a production [Ghost](https://ghost.org) blog on a fresh Linux
VPS: nginx reverse proxy, MySQL 8, systemd, TLS, and a least-privilege database
user. Works behind Cloudflare or standalone.

## Install

**Verify before running** (recommended):

```bash
curl -fsSL https://raw.githubusercontent.com/USER/REPO/main/self-install-ghost.sh -o install.sh
sha256sum install.sh          # compare against CHECKSUMS.txt in this repo
less install.sh
sudo bash install.sh --domain blog.example.com
```

**One-liner** — prints a plan and asks for confirmation before changing anything:

```bash
curl -fsSL https://raw.githubusercontent.com/USER/REPO/main/self-install-ghost.sh \
  | sudo bash -s -- --domain blog.example.com
```

**Preview only**, no changes:

```bash
curl -fsSL https://raw.githubusercontent.com/USER/REPO/main/self-install-ghost.sh \
  | sudo bash -s -- --domain blog.example.com --plan
```

> Piping a remote script into a root shell means trusting whatever that URL
> serves at that moment. Pin to a release tag rather than `main`, and check the
> published checksum.

## Requirements

- Ubuntu 22.04/24.04+, Debian 12+, RHEL/Rocky/Alma/CentOS Stream 9+, or Fedora
- x86_64 or arm64
- 1 GB RAM minimum, 2 GB comfortable
- Root access
- A domain with DNS pointing at the server

## Options

| Flag | Description |
|---|---|
| `--domain <fqdn>` | Site to install (required) |
| `--db local\|remote` | Install MySQL here, or use an existing server |
| `--db-host <host>` | Remote database host (implies `--db remote`) |
| `--db-login-path <name>` | `mysql_config_editor` login-path for a remote DB |
| `--cert <mode>` | `cloudflare`, `letsencrypt`, `selfsigned`, or `existing` |
| `--email <addr>` | Required with `--cert letsencrypt` |
| `--plan` | Print the plan and exit |
| `--yes` | Skip the confirmation prompt |
| `--skip-deps` | Assume dependencies are already installed |

### Examples

Cloudflare-proxied site, prompts for the Origin CA certificate:

```bash
sudo bash install.sh --domain blog.example.com --cert cloudflare
```

Let's Encrypt instead (pause the Cloudflare proxy during issuance):

```bash
sudo bash install.sh --domain blog.example.com --cert letsencrypt --email you@example.com
```

Existing MySQL on another host:

```bash
mysql_config_editor set --login-path=ghostadmin --host=db.internal --user=admin --password
sudo bash install.sh --domain blog.example.com --db-host db.internal --db-login-path ghostadmin
```

Fully unattended:

```bash
sudo bash install.sh --domain blog.example.com --cert selfsigned --yes
```

## Additional sites on the same server

The installer handles a fresh host. For further sites, call the provisioner
directly — it auto-selects a free port and namespaces the database, user, and
systemd unit:

```bash
sudo mkdir -p /var/www/production/ghosts/second-site.com/certs
# place origin.pem and origin.key there
sudo ./ghost-provision.sh --domain second-site.com --dryrun
sudo ./ghost-provision.sh --domain second-site.com --run
```

## After installing

1. Point DNS at the server (proxied is fine)
2. Open `https://yourdomain.com/ghost/` and create the owner account
3. If using Cloudflare, set **SSL/TLS → Overview** to **Full (strict)**
4. Optional: **Caching → Cache Rules**, cache everything, bypassing `/ghost*`,
   `/members*`, `/webmentions*` and the `ghost-members-ssr` cookie

Email is unconfigured by default (`transport: Direct`), which most providers
reject. For member signups or newsletters, add SMTP credentials to
`config.production.json`.

## Managing a site

```bash
sudo ./ghost-provision.sh --domain blog.example.com --status
sudo systemctl status ghost_blog-example-com
sudo journalctl -u ghost_blog-example-com -f
```

Credentials are written to `/root/.<domain>.credentials` (mode 600).

## What gets installed

| Component | Location |
|---|---|
| Ghost | `/var/www/production/ghosts/<domain>/ghost` |
| Certificates | `/var/www/production/ghosts/<domain>/certs` |
| nginx vhost | `/etc/nginx/sites/<domain>.conf` |
| systemd unit | `/etc/systemd/system/ghost_<domain>.service` |
| Service user home | `/var/lib/ghost-<domain>` |
| Credentials | `/root/.<domain>.credentials` |

Each site gets its own Linux user, database, database user, port, and systemd
unit. Nothing is shared between sites.

## Design notes

**Node comes from nodejs.org, not the distro repo.** Ghost pins a minimum patch
level (currently `^22.23.1`). Distro packages routinely lag behind it, and the
resulting failure surfaces only at install time. The installer reads
`engines.node` from the npm registry, fetches the matching release, and verifies
it against `SHASUMS256.txt`.

**MariaDB is rejected outright.** Ghost requires MySQL 8. On Debian,
`apt install mysql-server` gives you MariaDB, so Oracle's APT repository is
added and the result verified.

**SELinux booleans are set.** On RHEL-family systems nginx cannot reach a local
upstream without `httpd_can_network_connect`, producing a 502 with little in the
logs to explain it.

**The database user is least-privilege**, scoped to one schema and one source
host — including `CREATE VIEW`, which Ghost 6 migrations require and which
`CREATE` does not cover.

**Prompts read from `/dev/tty`.** Under `curl | bash`, stdin is the script
itself, so ordinary `read` would consume script text or hang.

## Troubleshooting

**502 Bad Gateway** — Ghost isn't answering.
`journalctl -u ghost_<domain> -n 100`. On SELinux systems verify
`getsebool httpd_can_network_connect`.

**Service restart-loops** — usually a database permission or connectivity
problem. The journal carries the SQL error. After fixing, run
`systemctl reset-failed ghost_<domain>` before starting again, or systemd's
start limiter will refuse.

**Cloudflare 526** — the origin certificate isn't valid for Full (strict).
Expected with `--cert selfsigned`; install a real Origin CA certificate.

**Cloudflare 521** — the origin refused the connection. Check nginx is running
and ports 80/443 are open.

**`mysql --version` reports MariaDB** — Ghost will not run. Install MySQL 8 or
point at a remote MySQL server.

## Uninstall

```bash
DOMAIN=blog.example.com
SLUG=${DOMAIN//./-}
sudo systemctl disable --now ghost_${SLUG}
sudo rm /etc/systemd/system/ghost_${SLUG}.service /etc/nginx/sites/${DOMAIN}.conf
sudo systemctl daemon-reload && sudo systemctl reload nginx
sudo rm -rf /var/www/production/ghosts/${DOMAIN} /var/lib/ghost-${SLUG}
sudo userdel ghost-${SLUG}
# Database, once you are certain you want to lose the content:
# mysql --login-path=... -e "DROP DATABASE ghost_...; DROP USER 'gh_...'@'...';"
```

## License

MIT — see [LICENSE](LICENSE).

Not affiliated with or endorsed by Ghost Foundation.
