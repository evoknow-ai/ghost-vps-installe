#!/usr/bin/env bash
#===============================================================================
# self-install-ghost.sh — one-command Ghost CMS install for a fresh Linux VPS
#
#   VERSION: 1.0.0
#
#   Detects the distro, installs whatever is missing (nginx, MySQL 8, Node at
#   the exact version Ghost requires), then provisions the site: database,
#   user, systemd unit, nginx vhost and TLS.
#
#   USAGE
#     Review first (strongly recommended):
#       curl -fsSL https://raw.githubusercontent.com/USER/REPO/main/self-install-ghost.sh -o install.sh
#       less install.sh
#       sudo bash install.sh --domain blog.example.com
#
#     One-liner (prints a plan, then asks for confirmation on /dev/tty):
#       curl -fsSL https://raw.githubusercontent.com/USER/REPO/main/self-install-ghost.sh | sudo bash -s -- --domain blog.example.com
#
#     Unattended:
#       ... | sudo bash -s -- --domain blog.example.com --cert selfsigned --yes
#
#   OPTIONS
#     --domain <fqdn>      Site to install (required)
#     --db local|remote    Local MySQL (installed here) or existing remote server
#     --db-host <host>     Remote DB host (implies --db remote)
#     --db-login-path <n>  mysql config-editor login-path for a remote DB
#     --cert <mode>        cloudflare | letsencrypt | selfsigned | existing
#     --email <addr>       Required for --cert letsencrypt
#     --plan               Print the plan and exit, change nothing
#     --yes                Skip the confirmation prompt
#     --skip-deps          Assume dependencies are already present
#     --version | --help
#
#   SUPPORTED
#     Ubuntu 22.04/24.04+, Debian 12+, RHEL/Rocky/Alma/CentOS Stream 9+, Fedora
#
#   SECURITY NOTE
#     Piping a remote script into a root shell means trusting whatever that URL
#     serves at that moment. Prefer downloading, reading, and verifying:
#       sha256sum install.sh   # compare against the published checksum
#===============================================================================

set -Eeuo pipefail

INSTALLER_VERSION="1.0.0"
# GITHUB_USER/GITHUB_REPO are rewritten by release.sh at tag time.
# REPO_REF is pinned to the release tag so a tagged installer always fetches the
# provisioner it was tested against — never whatever main happens to hold today.
GITHUB_USER="${GHOST_INSTALLER_USER:-USER}"
GITHUB_REPO="${GHOST_INSTALLER_REPO_NAME:-REPO}"
REPO_REF="${GHOST_INSTALLER_REF:-main}"
REPO_RAW="${GHOST_INSTALLER_REPO:-https://raw.githubusercontent.com/${GITHUB_USER}/${GITHUB_REPO}/${REPO_REF}}"
PROVISIONER_URL="${REPO_RAW}/ghost-provision.sh"
PROVISIONER_SHA256="${GHOST_PROVISIONER_SHA256:-}"   # set to pin, empty to skip

#------------------------------------------------------------------------------
# Defaults
#------------------------------------------------------------------------------
DOMAIN=""
DB_MODE="local"
DB_HOST="localhost"
DB_LOGIN_PATH=""
CERT_MODE=""
LE_EMAIL=""
ASSUME_YES=0
PLAN_ONLY=0
SKIP_DEPS=0

BASE_ROOT="/var/www/production/ghosts"
WORKDIR="$(mktemp -d /tmp/ghost-install.XXXXXX)"
trap 'rm -rf "$WORKDIR"' EXIT

if [[ -t 1 ]]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YLW=$'\033[33m'
  C_BLU=$'\033[34m'; C_CYN=$'\033[36m'
else
  C_RESET=""; C_BOLD=""; C_RED=""; C_GRN=""; C_YLW=""; C_BLU=""; C_CYN=""
fi

info() { printf '%s→%s %s\n' "$C_BLU" "$C_RESET" "$*"; }
ok()   { printf '%s✓%s %s\n' "$C_GRN" "$C_RESET" "$*"; }
warn() { printf '%s!%s %s\n' "$C_YLW" "$C_RESET" "$*"; }
die()  { printf '%s✗ FATAL:%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }
hdr()  { printf '\n%s%s══ %s%s\n' "$C_BOLD" "$C_CYN" "$*" "$C_RESET"; }

# When run via `curl | bash`, stdin is the script — prompts must use /dev/tty.
ask() {
  local prompt="$1" reply=""
  if [[ -r /dev/tty ]]; then
    printf '%s' "$prompt" > /dev/tty
    read -r reply < /dev/tty
  else
    die "Cannot prompt (no /dev/tty). Re-run with --yes and explicit flags."
  fi
  printf '%s' "$reply"
}

usage() { sed -n '3,45p' "$0" | sed 's/^#\s\?//'; }

#------------------------------------------------------------------------------
# Arguments
#------------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --domain)        DOMAIN="${2:-}"; shift 2 ;;
    --db)            DB_MODE="${2:-}"; shift 2 ;;
    --db-host)       DB_HOST="${2:-}"; DB_MODE="remote"; shift 2 ;;
    --db-login-path) DB_LOGIN_PATH="${2:-}"; shift 2 ;;
    --cert)          CERT_MODE="${2:-}"; shift 2 ;;
    --email)         LE_EMAIL="${2:-}"; shift 2 ;;
    --plan)          PLAN_ONLY=1; shift ;;
    --yes|-y)        ASSUME_YES=1; shift ;;
    --skip-deps)     SKIP_DEPS=1; shift ;;
    --version|-V)    printf 'self-install-ghost.sh v%s\n' "$INSTALLER_VERSION"; exit 0 ;;
    --help|-h)       usage; exit 0 ;;
    *) printf 'Unknown option: %s\n' "$1"; usage; exit 1 ;;
  esac
done

[[ $EUID -eq 0 ]] || die "Must run as root (use sudo)."
[[ -n "$DOMAIN" ]] || die "--domain is required. Example: --domain blog.example.com"
[[ "$DOMAIN" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?)+$ ]] \
  || die "Not a valid domain: ${DOMAIN}"
[[ "$DB_MODE" =~ ^(local|remote)$ ]] || die "--db must be 'local' or 'remote'."
[[ "$DB_MODE" == "remote" && -z "$DB_LOGIN_PATH" ]] \
  && die "--db remote requires --db-login-path (see: mysql_config_editor set --help)"

printf '%s%s Ghost VPS installer v%s%s\n' "$C_BOLD" "$C_CYN" "$INSTALLER_VERSION" "$C_RESET"

#==============================================================================
hdr "Detecting system"
#==============================================================================
[[ -r /etc/os-release ]] || die "Cannot read /etc/os-release — unsupported system."
# shellcheck disable=SC1091
. /etc/os-release
OS_ID="${ID:-unknown}"
OS_VER="${VERSION_ID:-0}"
OS_LIKE="${ID_LIKE:-}"

case "$OS_ID" in
  ubuntu|debian)                       PKG_FAMILY="debian" ;;
  rhel|centos|rocky|almalinux|fedora)  PKG_FAMILY="rhel" ;;
  *)
    case "$OS_LIKE" in
      *debian*) PKG_FAMILY="debian" ;;
      *rhel*|*fedora*) PKG_FAMILY="rhel" ;;
      *) die "Unsupported distro: ${OS_ID}. Supported: Ubuntu, Debian, RHEL/Rocky/Alma/CentOS, Fedora." ;;
    esac ;;
esac

ARCH="$(uname -m)"
case "$ARCH" in
  x86_64)  NODE_ARCH="x64" ;;
  aarch64) NODE_ARCH="arm64" ;;
  *) die "Unsupported architecture: ${ARCH}" ;;
esac

[[ "$PKG_FAMILY" == "debian" ]] && PKG_INSTALL="apt-get install -y -q" || PKG_INSTALL="dnf install -y -q"

MEM_MB=$(( $(awk '/MemTotal/ {print $2}' /proc/meminfo) / 1024 ))
DISK_GB=$(( $(df -Pk / | awk 'NR==2 {print $4}') / 1024 / 1024 ))

ok "${PRETTY_NAME:-$OS_ID $OS_VER} (${PKG_FAMILY} family, ${ARCH})"
ok "${MEM_MB} MB RAM, ${DISK_GB} GB free on /"
(( MEM_MB < 900 )) && warn "Ghost recommends 1 GB RAM minimum. Consider adding swap."
(( DISK_GB < 5 ))  && warn "Less than 5 GB free — Ghost plus MySQL will be tight."

#------------------------------------------------------------------------------
# What is already present?
#------------------------------------------------------------------------------
have() { command -v "$1" >/dev/null 2>&1; }

HAS_NGINX=0; have nginx && HAS_NGINX=1
HAS_MYSQL=0; have mysql && HAS_MYSQL=1
HAS_NODE=0;  have node  && HAS_NODE=1

# Ghost pins a minimum PATCH level (e.g. ^22.23.1). Distro repos frequently lag
# behind it, so read the requirement from the registry and fetch that exact
# version from nodejs.org rather than trusting apt/dnf to be current.
GHOST_ENGINE=""
if have curl; then
  GHOST_ENGINE="$(curl -fsSL --max-time 15 https://registry.npmjs.org/ghost/latest 2>/dev/null \
    | grep -o '"node":"[^"]*"' | head -1 | cut -d'"' -f4 || true)"
fi
[[ -n "$GHOST_ENGINE" ]] || GHOST_ENGINE="^22.23.1"

if [[ "$GHOST_ENGINE" =~ ([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
  REQ_MAJ="${BASH_REMATCH[1]}"; REQ_MIN="${BASH_REMATCH[2]}"; REQ_PAT="${BASH_REMATCH[3]}"
else
  die "Could not parse Ghost's Node requirement: ${GHOST_ENGINE}"
fi

NODE_OK=0
NODE_CURRENT="none"
if (( HAS_NODE )); then
  NODE_CURRENT="$(node -p 'process.versions.node' 2>/dev/null || echo 0.0.0)"
  IFS=. read -r cma cmi cpa <<<"$NODE_CURRENT"
  (( cma == REQ_MAJ )) && (( cma*1000000 + cmi*1000 + cpa >= REQ_MAJ*1000000 + REQ_MIN*1000 + REQ_PAT )) && NODE_OK=1
fi

MYSQL_OK=0
MYSQL_CURRENT="none"
if (( HAS_MYSQL )) && [[ "$DB_MODE" == "local" ]]; then
  MYSQL_CURRENT="$(mysql --version 2>/dev/null | head -1)"
  grep -qi mariadb <<<"$MYSQL_CURRENT" || MYSQL_OK=1
fi

#------------------------------------------------------------------------------
# Certificate mode
#------------------------------------------------------------------------------
CERT_DIR="${BASE_ROOT}/${DOMAIN}/certs"
if [[ -z "$CERT_MODE" ]]; then
  if [[ -f "${CERT_DIR}/origin.pem" && -f "${CERT_DIR}/origin.key" ]]; then
    CERT_MODE="existing"
  elif (( ASSUME_YES )); then
    CERT_MODE="selfsigned"
  else
    CERT_MODE="prompt"
  fi
fi

#==============================================================================
hdr "Plan"
#==============================================================================
plan_line() { printf '  %-22s %s\n' "$1" "$2"; }

plan_line "Domain"        "https://${DOMAIN}"
plan_line "Install root"  "${BASE_ROOT}/${DOMAIN}"
plan_line "Ghost requires" "Node ${GHOST_ENGINE}"

if (( NODE_OK )); then
  plan_line "Node" "${C_GRN}already OK${C_RESET} (v${NODE_CURRENT})"
else
  plan_line "Node" "${C_YLW}install v${REQ_MAJ}.x from nodejs.org${C_RESET} (have: ${NODE_CURRENT})"
fi

if (( HAS_NGINX )); then
  plan_line "nginx" "${C_GRN}already installed${C_RESET}"
else
  plan_line "nginx" "${C_YLW}install via package manager${C_RESET}"
fi

if [[ "$DB_MODE" == "local" ]]; then
  if (( MYSQL_OK )); then
    plan_line "MySQL" "${C_GRN}already installed${C_RESET} (local)"
  elif (( HAS_MYSQL )); then
    plan_line "MySQL" "${C_RED}MariaDB found — Ghost needs MySQL 8${C_RESET}"
  else
    plan_line "MySQL" "${C_YLW}install MySQL 8 locally${C_RESET}"
  fi
else
  plan_line "MySQL" "remote at ${DB_HOST} (login-path: ${DB_LOGIN_PATH})"
fi

case "$CERT_MODE" in
  existing)    plan_line "TLS" "use existing cert in ${CERT_DIR}" ;;
  cloudflare)  plan_line "TLS" "paste a Cloudflare Origin CA cert" ;;
  letsencrypt) plan_line "TLS" "issue via Let's Encrypt (certbot)" ;;
  selfsigned)  plan_line "TLS" "self-signed placeholder (replace later)" ;;
  prompt)      plan_line "TLS" "will ask" ;;
esac

printf '\n%sChanges to this system:%s\n' "$C_BOLD" "$C_RESET"
(( NODE_OK ))   || printf '  • Install Node %s into /usr/local\n' "${REQ_MAJ}.x"
(( HAS_NGINX )) || printf '  • Install and enable nginx\n'
[[ "$DB_MODE" == "local" ]] && (( ! MYSQL_OK )) && printf '  • Install MySQL 8 and run mysql_secure_installation equivalents\n'
printf '  • Create system user ghost-%s and directories under %s\n' "${DOMAIN//./-}" "$BASE_ROOT"
printf '  • Create MySQL database and a least-privilege user\n'
printf '  • Write an nginx vhost and a systemd unit\n'
printf '  • Open ports 80/443 in the firewall if one is active\n'
printf '\n'

if (( PLAN_ONLY )); then
  info "Plan only — nothing changed."
  exit 0
fi

if (( ! ASSUME_YES )); then
  REPLY_YN="$(ask "${C_BOLD}Proceed? [y/N] ${C_RESET}")"
  [[ "$REPLY_YN" =~ ^[Yy]$ ]] || { info "Aborted."; exit 0; }
fi

if [[ "$CERT_MODE" == "prompt" ]]; then
  printf '\nTLS options:\n'
  printf '  1) Cloudflare Origin CA  (paste cert — best if using the Cloudflare proxy)\n'
  printf '  2) Let'"'"'s Encrypt        (needs DNS pointing here and port 80 reachable)\n'
  printf '  3) Self-signed           (placeholder, replace later)\n'
  case "$(ask 'Choose [1-3]: ')" in
    1) CERT_MODE="cloudflare" ;;
    2) CERT_MODE="letsencrypt"
       [[ -n "$LE_EMAIL" ]] || LE_EMAIL="$(ask 'Email for Let'"'"'s Encrypt: ')" ;;
    *) CERT_MODE="selfsigned" ;;
  esac
fi

#==============================================================================
hdr "Installing dependencies"
#==============================================================================
if (( SKIP_DEPS )); then
  info "Skipping dependency installation (--skip-deps)"
else
  if [[ "$PKG_FAMILY" == "debian" ]]; then
    export DEBIAN_FRONTEND=noninteractive
    info "apt-get update"
    apt-get update -q >/dev/null
    $PKG_INSTALL curl ca-certificates xz-utils rsync openssl >/dev/null
  else
    $PKG_INSTALL curl ca-certificates xz rsync openssl >/dev/null
  fi
  ok "Base utilities present"

  # --- nginx ----------------------------------------------------------------
  if (( ! HAS_NGINX )); then
    info "Installing nginx"
    $PKG_INSTALL nginx >/dev/null
    systemctl enable --now nginx >/dev/null 2>&1 || true
    ok "nginx installed"
  else
    ok "nginx already present"
  fi

  # --- Node -----------------------------------------------------------------
  if (( ! NODE_OK )); then
    info "Resolving latest Node ${REQ_MAJ}.x from nodejs.org"
    NODE_VER="$(curl -fsSL --max-time 20 https://nodejs.org/dist/index.json \
      | grep -o "\"version\":\"v${REQ_MAJ}\.[0-9]*\.[0-9]*\"" | head -1 | cut -d'"' -f4)"
    [[ -n "$NODE_VER" ]] || die "Could not determine latest Node ${REQ_MAJ}.x"

    info "Downloading Node ${NODE_VER} (${NODE_ARCH})"
    ( cd "$WORKDIR"
      curl -fsSLO "https://nodejs.org/dist/${NODE_VER}/node-${NODE_VER}-linux-${NODE_ARCH}.tar.xz"
      curl -fsSLO "https://nodejs.org/dist/${NODE_VER}/SHASUMS256.txt"
      grep " node-${NODE_VER}-linux-${NODE_ARCH}.tar.xz\$" SHASUMS256.txt | sha256sum -c - >/dev/null \
        || exit 1
      tar -xf "node-${NODE_VER}-linux-${NODE_ARCH}.tar.xz"
    ) || die "Node download failed or checksum mismatch."
    ok "Checksum verified"

    # Snapshot any existing binary so a rollback is one copy away, and rsync
    # WITHOUT --delete so globally installed npm packages survive.
    if have node; then
      cp -a "$(command -v node)" "/usr/local/bin/node-${NODE_CURRENT}.bak" 2>/dev/null || true
      warn "Existing Node v${NODE_CURRENT} backed up. Other Node services will use the new binary on their next restart."
    fi
    rsync -a "${WORKDIR}/node-${NODE_VER}-linux-${NODE_ARCH}/" /usr/local/
    hash -r
    ok "Node $(node -v) installed"
  else
    ok "Node v${NODE_CURRENT} already satisfies ${GHOST_ENGINE}"
  fi

  # --- MySQL ----------------------------------------------------------------
  if [[ "$DB_MODE" == "local" ]] && (( ! MYSQL_OK )); then
    if (( HAS_MYSQL )); then
      die "MariaDB is installed and Ghost cannot use it. Remove it and re-run, or
     point at a real MySQL 8 with: --db-host <host> --db-login-path <name>"
    fi
    info "Installing MySQL 8"
    if [[ "$PKG_FAMILY" == "debian" ]]; then
      if [[ "$OS_ID" == "debian" ]]; then
        # Debian ships MariaDB as 'mysql-server'; pull Oracle's APT repo instead.
        MYSQL_APT="mysql-apt-config_0.8.34-1_all.deb"
        ( cd "$WORKDIR"
          curl -fsSLO "https://dev.mysql.com/get/${MYSQL_APT}"
          DEBIAN_FRONTEND=noninteractive dpkg -i "$MYSQL_APT" >/dev/null 2>&1 || true )
        apt-get update -q >/dev/null
      fi
      $PKG_INSTALL mysql-server >/dev/null
    else
      $PKG_INSTALL mysql-server >/dev/null
    fi
    systemctl enable --now mysqld >/dev/null 2>&1 || systemctl enable --now mysql >/dev/null 2>&1 || true
    sleep 5
    mysql --version | grep -qi mariadb \
      && die "Package manager installed MariaDB, not MySQL. Ghost requires MySQL 8."
    ok "MySQL installed: $(mysql --version | head -1)"
  fi
fi

#==============================================================================
hdr "Configuring system for Ghost"
#==============================================================================
# SELinux: nginx cannot proxy to a local upstream unless this boolean is set.
# This is the single most common cause of a 502 on RHEL-family systems.
if have getenforce && [[ "$(getenforce)" != "Disabled" ]]; then
  if have setsebool; then
    setsebool -P httpd_can_network_connect 1 2>/dev/null \
      && ok "SELinux: httpd_can_network_connect enabled" \
      || warn "Could not set SELinux boolean — nginx may fail to reach Ghost."
  fi
fi

# Firewall
if have firewall-cmd && systemctl is-active --quiet firewalld; then
  firewall-cmd --permanent --add-service=http  >/dev/null 2>&1 || true
  firewall-cmd --permanent --add-service=https >/dev/null 2>&1 || true
  firewall-cmd --reload >/dev/null 2>&1 || true
  ok "firewalld: opened 80/443"
elif have ufw && ufw status 2>/dev/null | grep -q "Status: active"; then
  ufw allow 'Nginx Full' >/dev/null 2>&1 || { ufw allow 80/tcp >/dev/null; ufw allow 443/tcp >/dev/null; }
  ok "ufw: opened 80/443"
else
  info "No active firewall detected — nothing to open"
fi

# Ghost-CLI
if ! have ghost; then
  info "Installing Ghost-CLI"
  npm install -g ghost-cli@latest >/dev/null 2>&1 || die "Ghost-CLI install failed."
fi
ok "Ghost-CLI ready"

#==============================================================================
hdr "TLS certificate"
#==============================================================================
install -d -m 750 "$CERT_DIR"

case "$CERT_MODE" in
  existing)
    ok "Using existing certificate in ${CERT_DIR}"
    ;;

  cloudflare)
    cat <<EOF

In the Cloudflare dashboard: ${C_BOLD}SSL/TLS → Origin Server → Create Certificate${C_RESET}
  • Let Cloudflare generate the private key and CSR
  • Hostnames: ${DOMAIN} and *.${DOMAIN}
  • Validity: 15 years

${C_YLW}The private key is shown only once — copy it before closing the page.${C_RESET}

EOF
    info "Paste the ORIGIN CERTIFICATE, then a line containing only: END"
    : > "${CERT_DIR}/origin.pem"
    while IFS= read -r line < /dev/tty; do
      [[ "$line" == "END" ]] && break
      printf '%s\n' "$line" >> "${CERT_DIR}/origin.pem"
    done
    info "Paste the PRIVATE KEY, then a line containing only: END"
    : > "${CERT_DIR}/origin.key"
    while IFS= read -r line < /dev/tty; do
      [[ "$line" == "END" ]] && break
      printf '%s\n' "$line" >> "${CERT_DIR}/origin.key"
    done

    CM="$(openssl x509 -in "${CERT_DIR}/origin.pem" -noout -modulus 2>/dev/null | openssl md5)"
    KM="$(openssl rsa  -in "${CERT_DIR}/origin.key" -noout -modulus 2>/dev/null | openssl md5)"
    [[ -n "$CM" && "$CM" == "$KM" ]] || die "Certificate and key do not match — re-run and paste again."
    ok "Certificate and key verified"
    ;;

  letsencrypt)
    [[ -n "$LE_EMAIL" ]] || die "--email is required for Let's Encrypt."
    info "Installing certbot"
    if [[ "$PKG_FAMILY" == "debian" ]]; then $PKG_INSTALL certbot >/dev/null
    else $PKG_INSTALL certbot >/dev/null; fi

    warn "Let's Encrypt validates over HTTP. If ${DOMAIN} is proxied through"
    warn "Cloudflare (orange cloud), pause the proxy until issuance completes."
    certbot certonly --standalone --non-interactive --agree-tos \
      --email "$LE_EMAIL" -d "$DOMAIN" \
      || die "Certificate issuance failed. Check that DNS points here and port 80 is reachable."

    ln -sf "/etc/letsencrypt/live/${DOMAIN}/fullchain.pem" "${CERT_DIR}/origin.pem"
    ln -sf "/etc/letsencrypt/live/${DOMAIN}/privkey.pem"   "${CERT_DIR}/origin.key"
    ok "Let's Encrypt certificate issued and linked"
    ;;

  selfsigned)
    openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
      -keyout "${CERT_DIR}/origin.key" -out "${CERT_DIR}/origin.pem" \
      -subj "/CN=${DOMAIN}" -addext "subjectAltName=DNS:${DOMAIN},DNS:www.${DOMAIN}" \
      >/dev/null 2>&1 || die "Self-signed certificate generation failed."
    ok "Self-signed certificate created"
    warn "Placeholder only. Browsers will warn, and Cloudflare Full (strict) will reject it."
    warn "Replace it before going live, then: systemctl reload nginx"
    ;;
esac

chmod 644 "${CERT_DIR}/origin.pem"
chmod 600 "${CERT_DIR}/origin.key"

#==============================================================================
hdr "Provisioning the site"
#==============================================================================
info "Fetching provisioner"
curl -fsSL --max-time 30 "$PROVISIONER_URL" -o "${WORKDIR}/ghost-provision.sh" \
  || die "Could not download ${PROVISIONER_URL}"

if [[ -n "$PROVISIONER_SHA256" ]]; then
  echo "${PROVISIONER_SHA256}  ${WORKDIR}/ghost-provision.sh" | sha256sum -c - >/dev/null \
    || die "Provisioner checksum mismatch — refusing to run."
  ok "Provisioner checksum verified"
else
  warn "No checksum pinned (set GHOST_PROVISIONER_SHA256 to enforce one)"
fi
chmod 700 "${WORKDIR}/ghost-provision.sh"

PROV_ARGS=(--domain "$DOMAIN" --base-root "$BASE_ROOT")
if [[ "$DB_MODE" == "local" ]]; then
  PROV_ARGS+=(--db-host localhost --db-admin socket)
else
  PROV_ARGS+=(--db-host "$DB_HOST" --db-admin "login-path:${DB_LOGIN_PATH}")
fi

info "Running: ghost-provision.sh ${PROV_ARGS[*]} --run"
"${WORKDIR}/ghost-provision.sh" "${PROV_ARGS[@]}" --run || die "Provisioning failed."

#==============================================================================
hdr "Done"
#==============================================================================
cat <<EOF

  ${C_BOLD}${DOMAIN}${C_RESET} is installed.

  Next:
    1. Point DNS for ${DOMAIN} at this server ($(curl -4 -s --max-time 5 https://ifconfig.me 2>/dev/null || echo 'this host'))
    2. Open https://${DOMAIN}/ghost/ and create the owner account
EOF

case "$CERT_MODE" in
  cloudflare)
    printf '    3. Cloudflare: set SSL/TLS mode to %sFull (strict)%s\n' "$C_BOLD" "$C_RESET" ;;
  selfsigned)
    printf '    3. %sReplace the self-signed certificate before going live%s\n' "$C_YLW" "$C_RESET" ;;
  letsencrypt)
    printf '    3. Renewal is handled by certbot'"'"'s timer; re-enable the Cloudflare proxy if you paused it\n' ;;
esac

cat <<EOF

  Manage:
    ghost-provision.sh --domain ${DOMAIN} --status
    systemctl status ghost_${DOMAIN//./-}
    journalctl -u ghost_${DOMAIN//./-} -f

EOF
