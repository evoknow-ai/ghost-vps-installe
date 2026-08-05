# Changelog

## v1.0.0

First public release.

**self-install-ghost.sh 1.0.0**
- Distro detection for Ubuntu, Debian, RHEL/Rocky/Alma/CentOS Stream, Fedora
- Installs Node from nodejs.org at the exact version Ghost's `engines.node`
  requires, verified against upstream `SHASUMS256.txt`
- Installs nginx and MySQL 8, rejecting MariaDB
- Sets the SELinux `httpd_can_network_connect` boolean and opens the firewall
- TLS via Cloudflare Origin CA, Let's Encrypt, or a self-signed placeholder
- Prints a plan and confirms before making changes; prompts read from `/dev/tty`
  so it behaves correctly under `curl | bash`

**ghost-provision.sh 2.1.0**
- Per-site Linux user, database, database user, port, and systemd unit
- Automatic free-port selection across existing Ghost instances
- Generates a password satisfying the live `validate_password` policy, using
  only characters safe in SQL, JSON, and shell quoting
- Reads `validate_password` under both component (dot) and plugin (underscore)
  variable naming
- Grants include `CREATE VIEW` / `SHOW VIEW`, required by Ghost 6 migrations
- Detects an existing `real_ip_header` and reuses it rather than duplicating
- Startup verification polls for a real HTTP response and dumps the journal on
  failure
- Redacts the database password from its own log on exit
- `--dryrun`, `--status`, and idempotent re-runs
