#!/usr/bin/env bash
#===============================================================================
# ghost-provision.sh — provision a Ghost CMS site behind nginx + Cloudflare
#
#   VERSION: 2.1.0   (2026-08-05)
#
#   Consolidated rewrite of eatsleepai.us.sh v1.5.4. Every failure hit during
#   that deployment is now caught in preflight or handled automatically:
#
#     * Node must satisfy Ghost's engines.node down to the PATCH level. Ghost
#       pins e.g. ^22.23.1; a major-only check lets a broken Node through.
#     * MySQL validate_password is exposed under two different variable naming
#       schemes (component uses dots, plugin uses underscores). Read both.
#     * Passwords must satisfy the live policy AND avoid characters that break
#       SQL quoting, JSON, or shell expansion.
#     * FLUSH PRIVILEGES needs RELOAD, which a scoped admin account should not
#       have — and it is redundant after CREATE USER / GRANT.
#     * Ghost 6 migrations create SQL views. Without CREATE VIEW the service
#       crash-loops until systemd's start limiter halts it.
#     * Ghost-CLI refuses to install into a non-empty directory, so content/
#       must be created AFTER install, and the service user's HOME must live
#       outside the install target or ghost-cli's own .ghost/ dirties it.
#     * A second real_ip_header in the same nginx context is a fatal error.
#     * mysql2 rejects timezone "UTC"; it wants "Z".
#
#   v2.1.0 adds --base-root, --db-host and --db-admin so the companion
#   installer (self-install-ghost.sh) can drive it on a fresh VPS where MySQL
#   root still authenticates over the unix socket.
#
#   Usage:
#     ./ghost-provision.sh --domain blog.example.com --dryrun
#     ./ghost-provision.sh --domain blog.example.com --run
#     ./ghost-provision.sh --domain blog.example.com --status
#     ./ghost-provision.sh --version | --help
#
#   Prerequisites:
#     * nginx installed and already including $NGINX_SITES_DIR/*.conf
#     * MySQL 8 reachable via `mysql --login-path=$MYSQL_LOGIN_PATH`
#     * Cloudflare Origin CA cert placed at:
#         $BASE_ROOT/<domain>/certs/origin.pem
#         $BASE_ROOT/<domain>/certs/origin.key
#     * Node matching current Ghost's engines.node (checked, not assumed)
#
#   Safe to re-run. Idempotent throughout.
#===============================================================================

set -Eeuo pipefail

SCRIPT_VERSION="2.1.0"
SCRIPT_DATE="2026-08-05"

#------------------------------------------------------------------------------
# SITE-INDEPENDENT CONFIGURATION — adjust once for your server
#------------------------------------------------------------------------------
BASE_ROOT="/var/www/production/ghosts"
NGINX_SITES_DIR="/etc/nginx/sites"
CF_REALIP_CONF="/etc/nginx/conf.d/cloudflare-realip.conf"

DB_HOST="evoknow-db"
DB_PORT="3306"
MYSQL_LOGIN_PATH="manager"

# How this script authenticates to MySQL as an administrator. Overridable with
# --db-admin. "socket" suits a freshly installed local MySQL where root has no
# password yet; "login-path:<name>" suits a remote server with stored creds.
DB_ADMIN="login-path:${MYSQL_LOGIN_PATH}"

# "yes" forces TLS to MySQL and uses caching_sha2_password.
# "no"  uses mysql_native_password, because caching_sha2 over a plaintext link
#       needs RSA public-key retrieval, which mysql2 handles unreliably.
# Note: the mysql client defaults to --ssl-mode=PREFERRED, so the link is often
# encrypted anyway; this setting controls what we *require*.
MYSQL_REQUIRE_TLS="no"

PORT_RANGE_START=2368
PORT_RANGE_END=2450

#------------------------------------------------------------------------------
# PLUMBING
#------------------------------------------------------------------------------
MODE=""
DOMAIN=""
STEP=0
declare -a WARNINGS=()

if [[ -t 1 ]]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YLW=$'\033[33m'
  C_BLU=$'\033[34m'; C_CYN=$'\033[36m'
else
  C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GRN=""; C_YLW=""; C_BLU=""; C_CYN=""
fi

info()  { printf '%s→%s %s\n' "$C_BLU" "$C_RESET" "$*"; }
ok()    { printf '%s✓%s %s\n' "$C_GRN" "$C_RESET" "$*"; }
warn()  { printf '%s!%s %s\n' "$C_YLW" "$C_RESET" "$*"; WARNINGS+=("$*"); }
die()   { printf '%s✗ FATAL:%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }
step()  { STEP=$((STEP+1)); printf '\n%s%s══ STEP %d — %s%s\n' "$C_BOLD" "$C_CYN" "$STEP" "$*" "$C_RESET"; }

is_dry() { [[ "$MODE" == "dryrun" ]]; }

# Ghost-CLI echoes its full argv (including --dbpass) on error. Scrub on exit.
redact_log() {
  [[ -n "${DB_PASS:-}" && -n "${LOG_FILE:-}" && -f "${LOG_FILE:-}" ]] || return 0
  local esc="${DB_PASS//\\/\\\\}"; esc="${esc//|/\\|}"
  sed -i "s|${esc}|<REDACTED>|g" "$LOG_FILE" 2>/dev/null || true
}
trap redact_log EXIT

run() {
  local desc="$1"; shift
  if is_dry; then
    printf '  %s[dry]%s %s\n' "$C_DIM" "$C_RESET" "$desc"
    printf '        %s$ %s%s\n' "$C_DIM" "$*" "$C_RESET"
  else
    printf '  %s[run]%s %s\n' "$C_GRN" "$C_RESET" "$desc"
    "$@" >>"$LOG_FILE" 2>&1 || die "Command failed (see $LOG_FILE): $*"
  fi
}

write_file() {
  local path="$1" mode="$2" owner="$3"
  local content; content="$(cat)"
  if is_dry; then
    printf '  %s[dry]%s write %s (mode %s, owner %s, %d lines)\n' \
      "$C_DIM" "$C_RESET" "$path" "$mode" "$owner" "$(printf '%s\n' "$content" | wc -l)"
  else
    printf '  %s[run]%s write %s\n' "$C_GRN" "$C_RESET" "$path"
    install -d -m 755 "$(dirname "$path")"
    printf '%s\n' "$content" > "$path"
    chmod "$mode" "$path"; chown "$owner" "$path"
  fi
}

#------------------------------------------------------------------------------
# PASSWORD GENERATION
# Excluded on purpose: ' " \ ` $ / ; and space — these break SQL single-quoting,
# JSON strings, heredoc expansion, or my.cnf parsing. Everything below survives
# SQL '...', JSON "...", and shell '...' with no escaping.
#------------------------------------------------------------------------------
PW_UPPER='ABCDEFGHJKLMNPQRSTUVWXYZ'
PW_LOWER='abcdefghijkmnpqrstuvwxyz'
PW_DIGIT='23456789'
PW_SPECIAL='-_.!@#%^*+=:?~'

rand_from() {
  local set="$1" n="$2" out="" i idx
  for ((i=0; i<n; i++)); do idx=$(( RANDOM % ${#set} )); out+="${set:idx:1}"; done
  printf '%s' "$out"
}

gen_password() {
  local len="$1" mixed="$2" nums="$3" specials="$4" pw=""
  pw+="$(rand_from "$PW_UPPER" "$mixed")"
  pw+="$(rand_from "$PW_LOWER" "$mixed")"
  pw+="$(rand_from "$PW_DIGIT" "$nums")"
  pw+="$(rand_from "$PW_SPECIAL" "$specials")"
  local remaining=$(( len - ${#pw} ))
  (( remaining > 0 )) && pw+="$(rand_from "${PW_UPPER}${PW_LOWER}${PW_DIGIT}${PW_SPECIAL}" "$remaining")"
  printf '%s' "$pw" | fold -w1 | shuf | tr -d '\n'
}

password_meets_policy() {
  local pw="$1" len="$2" mixed="$3" nums="$4" specials="$5"
  (( ${#pw} >= len )) || return 1
  (( $(grep -o '[A-Z]' <<<"$pw" | wc -l) >= mixed ))            || return 1
  (( $(grep -o '[a-z]' <<<"$pw" | wc -l) >= mixed ))            || return 1
  (( $(grep -o '[0-9]' <<<"$pw" | wc -l) >= nums ))             || return 1
  (( $(grep -o '[^A-Za-z0-9]' <<<"$pw" | wc -l) >= specials ))  || return 1
  return 0
}

usage() {
  cat <<EOF
${C_BOLD}ghost-provision.sh v${SCRIPT_VERSION}${C_RESET} (${SCRIPT_DATE})

  --domain <fqdn>   Site to provision (required for --dryrun/--run/--status)
  --base-root <dir> Install root (default: ${BASE_ROOT})
  --db-host <host>  MySQL host (default: ${DB_HOST})
  --db-admin <spec> How to reach MySQL as an admin:
                      socket                  local root via unix socket
                      login-path:<name>       mysql config-editor login-path
  --dryrun          Show every action without changing anything
  --run             Execute the provisioning
  --status          Report on an existing deployment
  --version         Print version
  --help            This message

Before running, place the Cloudflare Origin CA cert at:
  ${BASE_ROOT}/<domain>/certs/origin.pem
  ${BASE_ROOT}/<domain>/certs/origin.key

Example:
  ./ghost-provision.sh --domain blog.example.com --dryrun
  ./ghost-provision.sh --domain blog.example.com --run
EOF
}

#------------------------------------------------------------------------------
# ARGUMENTS
#------------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --domain)    DOMAIN="${2:-}"; shift 2 ;;
    --base-root) BASE_ROOT="${2:-}"; shift 2 ;;
    --db-host)   DB_HOST="${2:-}"; shift 2 ;;
    --db-admin)  DB_ADMIN="${2:-}"; shift 2 ;;
    --dryrun)  MODE="dryrun"; shift ;;
    --run)     MODE="run"; shift ;;
    --status)  MODE="status"; shift ;;
    --version|-V) printf 'ghost-provision.sh v%s (%s)\n' "$SCRIPT_VERSION" "$SCRIPT_DATE"; exit 0 ;;
    --help|-h) usage; exit 0 ;;
    *) printf 'Unknown option: %s\n\n' "$1"; usage; exit 1 ;;
  esac
done

[[ -n "$MODE"   ]] || { usage; exit 1; }
[[ -n "$DOMAIN" ]] || die "--domain is required."
[[ "$DOMAIN" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?)+$ ]] \
  || die "Not a valid domain: ${DOMAIN}"

#------------------------------------------------------------------------------
# DERIVED PER-SITE VALUES
#------------------------------------------------------------------------------
SLUG="${DOMAIN//./-}"                       # systemd / linux user form
SLUG_NG="${DOMAIN//./_}"; SLUG_NG="${SLUG_NG//-/_}"   # nginx identifiers
BASE_DIR="${BASE_ROOT}/${DOMAIN}"
GHOST_DIR="${BASE_DIR}/ghost"
CERT_DIR="${BASE_DIR}/certs"
CERT_PEM="${CERT_DIR}/origin.pem"
CERT_KEY="${CERT_DIR}/origin.key"
NGINX_CONF="${NGINX_SITES_DIR}/${DOMAIN}.conf"

# MySQL identifiers: db names cap at 64 chars, user names at 32.
DB_NAME="ghost_$(tr -c 'a-zA-Z0-9' '_' <<<"$DOMAIN" | cut -c1-50 | sed 's/_*$//')"
DB_USER="gh_$(tr -c 'a-zA-Z0-9' '_' <<<"$DOMAIN" | cut -c1-28 | sed 's/_*$//')"

LINUX_USER="ghost-${SLUG}"
LINUX_HOME="/var/lib/ghost-${SLUG}"         # deliberately OUTSIDE GHOST_DIR
SYSTEMD_UNIT="ghost_${SLUG}.service"
SYSTEMD_PATH="/etc/systemd/system/${SYSTEMD_UNIT}"
CRED_FILE="/root/.${DOMAIN}.credentials"
LOG_FILE="/var/log/ghost-provision-${DOMAIN}.log"

#==============================================================================
# STATUS MODE — report and exit
#==============================================================================
if [[ "$MODE" == "status" ]]; then
  printf '%s%s Status: %s%s\n\n' "$C_BOLD" "$C_CYN" "$DOMAIN" "$C_RESET"
  if [[ -f "$CRED_FILE" ]]; then
    GHOST_PORT="$(grep -E '^GHOST_PORT=' "$CRED_FILE" | cut -d= -f2-)"
    ok "Credentials present (port ${GHOST_PORT})"
  else
    warn "No credentials file at ${CRED_FILE} — not provisioned?"; GHOST_PORT=""
  fi
  [[ -d "${GHOST_DIR}/current" ]] \
    && ok "Ghost installed: $(basename "$(readlink -f "${GHOST_DIR}/current")")" \
    || warn "No Ghost install at ${GHOST_DIR}/current"
  if systemctl list-unit-files "$SYSTEMD_UNIT" >/dev/null 2>&1; then
    printf '  service   : %s (enabled: %s)\n' \
      "$(systemctl is-active "$SYSTEMD_UNIT" 2>/dev/null)" \
      "$(systemctl is-enabled "$SYSTEMD_UNIT" 2>/dev/null)"
  else
    warn "systemd unit ${SYSTEMD_UNIT} not found"
  fi
  [[ -f "$NGINX_CONF" ]] && ok "nginx vhost present" || warn "No nginx vhost at ${NGINX_CONF}"
  if [[ -n "$GHOST_PORT" ]]; then
    printf '  upstream  : HTTP %s\n' \
      "$(curl -s -o /dev/null -w '%{http_code}' -m 10 "http://127.0.0.1:${GHOST_PORT}/" || echo 000)"
  fi
  printf '  public    : HTTP %s\n' \
    "$(curl -s -o /dev/null -w '%{http_code}' -m 15 "https://${DOMAIN}/" || echo 000)"
  exit 0
fi

#==============================================================================
printf '%s%s Ghost provisioner v%s for %s — mode: %s%s\n' \
  "$C_BOLD" "$C_CYN" "$SCRIPT_VERSION" "$DOMAIN" "$MODE" "$C_RESET"

if is_dry; then
  printf '%sNo changes will be made.%s\n' "$C_YLW" "$C_RESET"
else
  : > "$LOG_FILE"; chmod 600 "$LOG_FILE"
  printf '%sLog: %s%s\n' "$C_DIM" "$LOG_FILE" "$C_RESET"
fi

#==============================================================================
step "Preflight checks"
#==============================================================================
[[ $EUID -eq 0 ]] || die "Must run as root."

# Resolve the admin connection method into a command array used throughout.
case "$DB_ADMIN" in
  socket)       MYSQL_ADMIN=(mysql); ADMIN_DESC="local root via unix socket" ;;
  login-path:*) MYSQL_ADMIN=(mysql "--login-path=${DB_ADMIN#login-path:}")
                ADMIN_DESC="login-path ${DB_ADMIN#login-path:}" ;;
  *) die "Unrecognised --db-admin: ${DB_ADMIN} (use 'socket' or 'login-path:<name>')" ;;
esac
ok "MySQL admin access: ${ADMIN_DESC}"

# --- Node, checked against what Ghost actually declares -----------------------
command -v node >/dev/null || die "node not found."
NODE_BIN="$(command -v node)"
NODE_VER_FULL="$(node -p 'process.versions.node')"
GHOST_ENGINE="$(npm view ghost engines.node 2>/dev/null | tr -d '"' | head -1 || true)"

if [[ "$GHOST_ENGINE" =~ ([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
  REQ_MAJ="${BASH_REMATCH[1]}"; REQ_MIN="${BASH_REMATCH[2]}"; REQ_PAT="${BASH_REMATCH[3]}"
  IFS=. read -r CUR_MAJ CUR_MIN CUR_PAT <<<"$NODE_VER_FULL"
  cur=$(( CUR_MAJ*1000000 + CUR_MIN*1000 + CUR_PAT ))
  req=$(( REQ_MAJ*1000000 + REQ_MIN*1000 + REQ_PAT ))
  if (( CUR_MAJ != REQ_MAJ )) || (( cur < req )); then
    die "Node v${NODE_VER_FULL} does not satisfy Ghost's requirement (${GHOST_ENGINE}).

     Upgrade (preserves global npm packages — no --delete):
       NODE_VER=\$(curl -s https://nodejs.org/dist/index.json \\
         | grep -o '\"version\":\"v${REQ_MAJ}\.[0-9]*\.[0-9]*\"' | head -1 | cut -d'\"' -f4)
       cd /tmp && curl -fsSLO \"https://nodejs.org/dist/\${NODE_VER}/node-\${NODE_VER}-linux-x64.tar.xz\"
       tar -xf \"node-\${NODE_VER}-linux-x64.tar.xz\"
       cp -a ${NODE_BIN} ${NODE_BIN}-${NODE_VER_FULL}.bak
       rsync -a \"/tmp/node-\${NODE_VER}-linux-x64/\" /usr/local/ && hash -r

     Then restart existing sites so they pick up the new binary:
       for u in \$(systemctl list-units --type=service --state=running --no-legend \\
         | awk '{print \$1}' | grep '^ghost_'); do systemctl restart \"\$u\"; done"
  fi
  ok "Node v${NODE_VER_FULL} (Ghost requires ${GHOST_ENGINE})"
else
  warn "Could not read Ghost's engines.node from npm — skipping version gate."
fi

# --- Ghost-CLI ---------------------------------------------------------------
if command -v ghost >/dev/null; then
  GHOST_CLI="$(command -v ghost)"
  ok "Ghost-CLI present at ${GHOST_CLI}"
else
  warn "Ghost-CLI not installed — will install via npm."
  GHOST_CLI="$(npm config get prefix 2>/dev/null)/bin/ghost"
fi

# --- nginx -------------------------------------------------------------------
command -v nginx >/dev/null || die "nginx not found."
ok "nginx $(nginx -v 2>&1 | sed 's/.*\///')"
nginx -t >/dev/null 2>&1 || die "Existing nginx config is already invalid. Fix it first: nginx -t"

NGINX_DUMP="$(nginx -T 2>/dev/null || true)"
grep -qE "include\s+${NGINX_SITES_DIR}/" <<<"$NGINX_DUMP" \
  && ok "nginx includes ${NGINX_SITES_DIR}/" \
  || warn "Could not confirm nginx includes ${NGINX_SITES_DIR}/*.conf"

if grep -qE "server_name\s+[^;]*\b${DOMAIN//./\\.}\b" <<<"$NGINX_DUMP" && [[ ! -f "$NGINX_CONF" ]]; then
  die "A vhost for ${DOMAIN} already exists elsewhere in nginx."
fi

# --- Certificates ------------------------------------------------------------
[[ -f "$CERT_PEM" ]] || die "Missing certificate: $CERT_PEM"
[[ -f "$CERT_KEY" ]] || die "Missing private key: $CERT_KEY"
CERT_MOD="$(openssl x509 -in "$CERT_PEM" -noout -modulus 2>/dev/null | openssl md5)"
KEY_MOD="$(openssl rsa  -in "$CERT_KEY" -noout -modulus 2>/dev/null | openssl md5)"
[[ "$CERT_MOD" == "$KEY_MOD" ]] || die "Certificate and private key do not match."
ok "Cert/key pair matches — expires $(openssl x509 -in "$CERT_PEM" -noout -enddate | cut -d= -f2)"
openssl x509 -in "$CERT_PEM" -noout -issuer | grep -qi cloudflare \
  || warn "Issuer is not Cloudflare Origin CA."

# --- MySQL -------------------------------------------------------------------
command -v mysql >/dev/null || die "mysql client not found."
getent hosts "$DB_HOST" >/dev/null || die "Host '${DB_HOST}' not resolvable."
DB_IP="$(getent hosts "$DB_HOST" | awk '{print $1; exit}')"
"${MYSQL_ADMIN[@]}" -e "SELECT 1" >/dev/null 2>&1 \
  || die "Cannot connect to MySQL using ${ADMIN_DESC}."

MYSQL_VERSION="$("${MYSQL_ADMIN[@]}" -N -B -e "SELECT VERSION()" 2>/dev/null)"
grep -qi mariadb <<<"$MYSQL_VERSION" \
  && die "Server is MariaDB (${MYSQL_VERSION}). Ghost requires MySQL 8."
ok "MySQL ${MYSQL_VERSION} at ${DB_HOST} (${DB_IP})"

if [[ "$MYSQL_REQUIRE_TLS" == "yes" ]]; then
  MYSQL_SSL_JSON='"ssl": { "rejectUnauthorized": false },'
  MYSQL_AUTH_PLUGIN="caching_sha2_password"
  MYSQL_TLS_NOTE="TLS required"
else
  MYSQL_SSL_JSON=''
  MYSQL_AUTH_PLUGIN="mysql_native_password"
  MYSQL_TLS_NOTE="TLS not required (client still negotiates it when offered)"
  "${MYSQL_ADMIN[@]}" -N -B \
    -e "SELECT COUNT(*) FROM information_schema.PLUGINS
        WHERE PLUGIN_NAME='mysql_native_password' AND PLUGIN_STATUS='ACTIVE'" 2>/dev/null \
    | grep -q '^1$' \
    || die "mysql_native_password is not active. Enable it, or set MYSQL_REQUIRE_TLS=\"yes\"."
fi
ok "Auth plugin: ${MYSQL_AUTH_PLUGIN}"

# validate_password: component uses dots, plugin uses underscores. Match both.
VP_VARS="$("${MYSQL_ADMIN[@]}" -N -B \
  -e "SHOW GLOBAL VARIABLES LIKE 'validate%'" 2>/dev/null || true)"
vp_get() { awk -v a="validate_password.$1" -v b="validate_password_$1" \
             '$1==a || $1==b {print $2; exit}' <<<"$VP_VARS"; }

if VP_POLICY="$(vp_get 'policy')" && [[ -n "$VP_POLICY" ]]; then
  VP_LENGTH="$(vp_get 'length')"; VP_MIXED="$(vp_get 'mixed_case_count')"
  VP_NUMBER="$(vp_get 'number_count')"; VP_SPECIAL="$(vp_get 'special_char_count')"
  ok "validate_password: policy=${VP_POLICY} length=${VP_LENGTH} mixed=${VP_MIXED} number=${VP_NUMBER} special=${VP_SPECIAL}"
else
  VP_LENGTH=8; VP_MIXED=1; VP_NUMBER=1; VP_SPECIAL=1
  info "validate_password not detected — generating a strong password regardless"
fi
: "${VP_LENGTH:=8}"; : "${VP_MIXED:=1}"; : "${VP_NUMBER:=1}"; : "${VP_SPECIAL:=1}"
PW_LENGTH=$(( VP_LENGTH > 32 ? VP_LENGTH : 32 ))
PW_MIXED=$(( VP_MIXED   < 2 ? 2 : VP_MIXED ))
PW_NUMBER=$(( VP_NUMBER < 2 ? 2 : VP_NUMBER ))
PW_SPECIALS=$(( VP_SPECIAL < 2 ? 2 : VP_SPECIAL ))

WEB_SRC_IP="$(ip -4 route get "$DB_IP" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1); exit}')"
[[ -n "$WEB_SRC_IP" ]] || die "Could not determine local source IP toward ${DB_IP}"
ok "Grants scoped to '${DB_USER}'@'${WEB_SRC_IP}'"

# --- Port selection ----------------------------------------------------------
GHOST_PORT=""
if [[ -f "$CRED_FILE" ]]; then
  EXISTING_PORT="$(grep -E '^GHOST_PORT=' "$CRED_FILE" | cut -d= -f2-)"
  if [[ -n "$EXISTING_PORT" ]] && ! ss -tlnH "sport = :$EXISTING_PORT" 2>/dev/null | grep -qv "$SLUG"; then
    GHOST_PORT="$EXISTING_PORT"
    ok "Reusing previously assigned port ${GHOST_PORT}"
  fi
fi
if [[ -z "$GHOST_PORT" ]]; then
  for p in $(seq "$PORT_RANGE_START" "$PORT_RANGE_END"); do
    ss -tlnH "sport = :$p" 2>/dev/null | grep -q . && continue
    grep -rqs "\"port\":\s*$p\b" "${BASE_ROOT}"/*/ghost/config.production.json 2>/dev/null && continue
    grep -rqs "127.0.0.1:$p;" "$NGINX_SITES_DIR" /etc/nginx/conf.d 2>/dev/null && continue
    GHOST_PORT="$p"; break
  done
  [[ -n "$GHOST_PORT" ]] || die "No free port in ${PORT_RANGE_START}-${PORT_RANGE_END}"
  ok "Selected port ${GHOST_PORT}"
fi

#==============================================================================
step "Credentials"
#==============================================================================
DB_PASS=""
if [[ -f "$CRED_FILE" ]]; then
  DB_PASS="$(grep -E '^DB_PASS=' "$CRED_FILE" | cut -d= -f2-)"
  if [[ -n "$DB_PASS" ]] && password_meets_policy "$DB_PASS" "$PW_LENGTH" "$PW_MIXED" "$PW_NUMBER" "$PW_SPECIALS"; then
    ok "Reusing existing password"
  else
    [[ -n "$DB_PASS" ]] && warn "Stored password fails current policy — regenerating."
    DB_PASS=""
  fi
fi
if [[ -z "$DB_PASS" ]]; then
  DB_PASS="$(gen_password "$PW_LENGTH" "$PW_MIXED" "$PW_NUMBER" "$PW_SPECIALS")"
  password_meets_policy "$DB_PASS" "$PW_LENGTH" "$PW_MIXED" "$PW_NUMBER" "$PW_SPECIALS" \
    || die "Generated password failed its own policy check — bug."
  ok "Generated ${#DB_PASS}-char policy-compliant password"
fi

write_file "$CRED_FILE" 600 root:root <<EOF
# Ghost credentials for ${DOMAIN}
# Generated: $(date -Is) by ghost-provision.sh v${SCRIPT_VERSION}
DOMAIN=${DOMAIN}
DB_HOST=${DB_HOST}
DB_PORT=${DB_PORT}
DB_NAME=${DB_NAME}
DB_USER=${DB_USER}
DB_PASS=${DB_PASS}
GRANT_HOST=${WEB_SRC_IP}
GHOST_PORT=${GHOST_PORT}
LINUX_USER=${LINUX_USER}
LINUX_HOME=${LINUX_HOME}
GHOST_DIR=${GHOST_DIR}
SYSTEMD_UNIT=${SYSTEMD_UNIT}
EOF

#==============================================================================
step "Linux user and directories"
#==============================================================================
if id -u "$LINUX_USER" >/dev/null 2>&1; then
  CURRENT_HOME="$(getent passwd "$LINUX_USER" | cut -d: -f6)"
  if [[ "$CURRENT_HOME" != "$LINUX_HOME" ]]; then
    warn "Moving home from ${CURRENT_HOME} to ${LINUX_HOME} (ghost-cli needs the install dir empty)"
    run "usermod home" usermod --home "$LINUX_HOME" "$LINUX_USER"
  else
    ok "User ${LINUX_USER} exists with correct home"
  fi
else
  run "create user ${LINUX_USER}" useradd --system --shell /usr/sbin/nologin \
    --home-dir "$LINUX_HOME" --no-create-home "$LINUX_USER"
fi

run "create ${LINUX_HOME}" install -d -m 750 -o "$LINUX_USER" -g "$LINUX_USER" "$LINUX_HOME"
run "create ${GHOST_DIR}"  install -d -m 775 -o "$LINUX_USER" -g "$LINUX_USER" "$GHOST_DIR"
# content/ is created AFTER install — ghost-cli aborts on a non-empty target.
run "secure cert dir" chmod 750 "$CERT_DIR"
run "secure key"      chmod 600 "$CERT_KEY"
run "cert readable"   chmod 644 "$CERT_PEM"
run "own certs"       chown root:root "$CERT_PEM" "$CERT_KEY"

#==============================================================================
step "MySQL database, user and grants"
#==============================================================================
# CREATE VIEW / SHOW VIEW are mandatory: Ghost 6 migrations create SQL views
# and abort without them, leaving the service crash-looping.
SQL=$(cat <<EOF
CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\`
  CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;
CREATE USER IF NOT EXISTS '${DB_USER}'@'${WEB_SRC_IP}'
  IDENTIFIED WITH ${MYSQL_AUTH_PLUGIN} BY '${DB_PASS}';
ALTER USER '${DB_USER}'@'${WEB_SRC_IP}'
  IDENTIFIED WITH ${MYSQL_AUTH_PLUGIN} BY '${DB_PASS}';
GRANT SELECT, INSERT, UPDATE, DELETE, CREATE, DROP, INDEX, ALTER, REFERENCES,
      CREATE TEMPORARY TABLES, LOCK TABLES,
      CREATE VIEW, SHOW VIEW, TRIGGER, EXECUTE
  ON \`${DB_NAME}\`.* TO '${DB_USER}'@'${WEB_SRC_IP}';
$( [[ "$MYSQL_REQUIRE_TLS" == "yes" ]] && echo "ALTER USER '${DB_USER}'@'${WEB_SRC_IP}' REQUIRE SSL;" )
EOF
)
# No FLUSH PRIVILEGES: it needs RELOAD (which a scoped admin lacks) and is
# redundant — CREATE USER / ALTER USER / GRANT update the grant tables directly.

if is_dry; then
  printf '  %s[dry]%s execute via %s:\n' "$C_DIM" "$C_RESET" "$ADMIN_DESC"
  sed "s|${DB_PASS}|<GENERATED>|g; s/^/        │ /" <<<"$SQL"
else
  printf '  %s[run]%s creating database, user and grants\n' "$C_GRN" "$C_RESET"
  "${MYSQL_ADMIN[@]}" <<<"$SQL" || die "MySQL provisioning failed."

  SSL_ARG=""; [[ "$MYSQL_REQUIRE_TLS" == "yes" ]] && SSL_ARG="--ssl-mode=REQUIRED"
  CIPHER="$(mysql -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -p"$DB_PASS" -D "$DB_NAME" \
    $SSL_ARG -N -B -e "SHOW STATUS LIKE 'Ssl_cipher'" 2>/dev/null | awk '{print $2}')"
  if [[ -n "${CIPHER:-}" ]]; then
    ok "Verified login as ${DB_USER} over TLS (${CIPHER})"
  elif mysql -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -p"$DB_PASS" -D "$DB_NAME" \
       $SSL_ARG -e "SELECT 1" >/dev/null 2>&1; then
    ok "Verified login as ${DB_USER} (plaintext)"
  else
    die "Cannot log in as ${DB_USER}@${WEB_SRC_IP}. Check bind-address and firewall on ${DB_HOST}."
  fi
fi

#==============================================================================
step "Install Ghost"
#==============================================================================
if ! command -v ghost >/dev/null; then
  run "install ghost-cli" npm install -g ghost-cli@latest
fi

if [[ -d "${GHOST_DIR}/current" || -d "${GHOST_DIR}/versions" ]]; then
  ok "Ghost already installed — skipping download, config will be rewritten"
else
  LEFTOVERS="$(ls -A "$GHOST_DIR" 2>/dev/null || true)"
  if [[ -n "$LEFTOVERS" ]]; then
    CONTENT_FILES="$(find "${GHOST_DIR}/content" -type f 2>/dev/null | wc -l)"
    (( CONTENT_FILES > 0 )) && die "${GHOST_DIR} is not empty and content/ holds ${CONTENT_FILES} file(s).
     Refusing to delete possible user data — clear it manually if intended."
    warn "Clearing empty leftovers: $(tr '\n' ' ' <<<"$LEFTOVERS")"
    run "clear install dir" find "$GHOST_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
  fi

  GHOST_CMD="cd '${GHOST_DIR}' && '${GHOST_CLI}' install \
--no-prompt --no-stack --no-start \
--no-setup-linux-user --no-setup-nginx --no-setup-ssl \
--no-setup-mysql --no-setup-systemd \
--dir '${GHOST_DIR}' --url 'https://${DOMAIN}' --port '${GHOST_PORT}' \
--db mysql --dbhost '${DB_HOST}' --dbuser '${DB_USER}' \
--dbpass '${DB_PASS}' --dbname '${DB_NAME}' --process systemd"

  if is_dry; then
    printf '  %s[dry]%s run as %s (HOME=%s):\n' "$C_DIM" "$C_RESET" "$LINUX_USER" "$LINUX_HOME"
    sed "s|${DB_PASS}|<GENERATED>|g; s/^/        │ /" <<<"$GHOST_CMD"
  else
    printf '  %s[run]%s downloading and installing Ghost\n' "$C_GRN" "$C_RESET"
    # shellcheck disable=SC2024  # the redirect is performed by this shell,
    # which is already root; sudo only drops privilege for the child process.
    sudo -u "$LINUX_USER" HOME="$LINUX_HOME" bash -c "$GHOST_CMD" >>"$LOG_FILE" 2>&1 \
      || die "ghost install failed — see $LOG_FILE (password redacted)"
    ok "Ghost installed: $(basename "$(readlink -f "${GHOST_DIR}/current")")"
  fi
fi

#==============================================================================
step "Write config.production.json"
#==============================================================================
# timezone must be "Z" — mysql2 rejects the named form "UTC".
write_file "${GHOST_DIR}/config.production.json" 640 "${LINUX_USER}:${LINUX_USER}" <<EOF
{
  "url": "https://${DOMAIN}",
  "server": { "port": ${GHOST_PORT}, "host": "127.0.0.1" },
  "database": {
    "client": "mysql",
    "connection": {
      "host": "${DB_HOST}",
      "port": ${DB_PORT},
      "user": "${DB_USER}",
      "password": "${DB_PASS}",
      "database": "${DB_NAME}",
      "charset": "utf8mb4",
      ${MYSQL_SSL_JSON}
      "timezone": "Z"
    },
    "pool": { "min": 1, "max": 8 }
  },
  "mail": {
    "transport": "Direct",
    "from": "noreply@${DOMAIN}"
  },
  "logging": {
    "path": "${GHOST_DIR}/content/logs/",
    "level": "info",
    "rotation": { "enabled": true },
    "transports": ["file", "stdout"]
  },
  "process": "systemd",
  "paths": { "contentPath": "${GHOST_DIR}/content/" },
  "security": { "staffDeviceVerification": false }
}
EOF

run "create content dir" install -d -m 775 -o "$LINUX_USER" -g "$LINUX_USER" "${GHOST_DIR}/content"
run "create logs dir"    install -d -m 775 -o "$LINUX_USER" -g "$LINUX_USER" "${GHOST_DIR}/content/logs"
run "own ghost tree"     chown -R "${LINUX_USER}:${LINUX_USER}" "$GHOST_DIR"

#==============================================================================
step "systemd unit"
#==============================================================================
write_file "$SYSTEMD_PATH" 644 root:root <<EOF
[Unit]
Description=Ghost CMS — ${DOMAIN}
Documentation=https://ghost.org/docs/
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=300
StartLimitBurst=5

[Service]
Type=simple
WorkingDirectory=${GHOST_DIR}
User=${LINUX_USER}
Group=${LINUX_USER}
Environment=NODE_ENV=production
ExecStart=${NODE_BIN} ${GHOST_DIR}/current/index.js
Restart=always
RestartSec=5
StandardOutput=journal
StandardError=journal
SyslogIdentifier=ghost_${SLUG}

NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
ReadWritePaths=${GHOST_DIR}

[Install]
WantedBy=multi-user.target
EOF

run "daemon-reload" systemctl daemon-reload
run "enable unit"   systemctl enable "$SYSTEMD_UNIT"

#==============================================================================
step "Cloudflare real-IP restoration"
#==============================================================================
# A duplicate real_ip_header in the same context is a fatal nginx error, so
# find any existing definition and reuse it rather than adding a second.
REALIP_INCLUDE=""
EXISTING_REALIP_FILE="$(grep -rls 'real_ip_header' /etc/nginx --include='*.conf' 2>/dev/null | head -1 || true)"

if [[ -n "$EXISTING_REALIP_FILE" ]]; then
  ok "Existing real-IP config found: ${EXISTING_REALIP_FILE}"
  REALIP_INCLUDE="    include ${EXISTING_REALIP_FILE};"
  info "Will include it in this vhost; removed automatically if it conflicts."
else
  if is_dry; then
    printf '  %s[dry]%s fetch Cloudflare ranges → %s\n' "$C_DIM" "$C_RESET" "$CF_REALIP_CONF"
  else
    printf '  %s[run]%s fetching Cloudflare IP ranges\n' "$C_GRN" "$C_RESET"
    {
      echo "# Generated $(date -Is) — restores visitor IPs behind the Cloudflare proxy"
      for u in https://www.cloudflare.com/ips-v4 https://www.cloudflare.com/ips-v6; do
        curl -fsS --max-time 10 "$u" | sed 's/^/set_real_ip_from /; s/$/;/' || true
      done
      echo "real_ip_header CF-Connecting-IP;"
    } > "$CF_REALIP_CONF"
    if grep -q set_real_ip_from "$CF_REALIP_CONF"; then
      chmod 644 "$CF_REALIP_CONF"
      ok "Wrote $(grep -c set_real_ip_from "$CF_REALIP_CONF") Cloudflare ranges (http scope)"
    else
      rm -f "$CF_REALIP_CONF"
      warn "Could not fetch Cloudflare ranges — access logs will show edge IPs."
    fi
  fi
fi

#==============================================================================
step "nginx vhost"
#==============================================================================
write_file "$NGINX_CONF" 644 root:root <<EOF
# ${DOMAIN} — Ghost CMS behind Cloudflare (proxied / orange cloud)
# Generated by ghost-provision.sh v${SCRIPT_VERSION} on $(date -Is)
#
# Origin TLS uses a Cloudflare Origin CA certificate, which is trusted ONLY by
# Cloudflare's edge. Reaching this server directly by IP will show a browser
# certificate warning — that is by design, not a misconfiguration.

upstream ghost_${SLUG_NG} {
    server 127.0.0.1:${GHOST_PORT};
    keepalive 32;
}

server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN} www.${DOMAIN};
    return 301 https://${DOMAIN}\$request_uri;
}

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    http2 on;
    server_name www.${DOMAIN};
    ssl_certificate     ${CERT_PEM};
    ssl_certificate_key ${CERT_KEY};
    return 301 https://${DOMAIN}\$request_uri;
}

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    http2 on;
    server_name ${DOMAIN};

    ssl_certificate     ${CERT_PEM};
    ssl_certificate_key ${CERT_KEY};
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;
    ssl_session_cache   shared:SSL_${SLUG_NG}:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    # Enable after turning on Authenticated Origin Pulls in Cloudflare
    # (SSL/TLS -> Origin Server). Makes the origin reject non-Cloudflare traffic.
    # ssl_client_certificate ${CERT_DIR}/authenticated_origin_pull_ca.pem;
    # ssl_verify_client on;

${REALIP_INCLUDE}

    client_max_body_size 100m;
    access_log /var/log/nginx/${DOMAIN}.access.log;
    error_log  /var/log/nginx/${DOMAIN}.error.log;

    gzip on;
    gzip_vary on;
    gzip_min_length 1024;
    gzip_proxied any;
    gzip_types text/plain text/css text/xml application/json application/javascript
               application/rss+xml application/atom+xml image/svg+xml;

    location / {
        proxy_pass http://ghost_${SLUG_NG};
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host              \$host;
        proxy_set_header X-Real-IP         \$remote_addr;
        proxy_set_header X-Forwarded-For   \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-Host  \$host;
        proxy_connect_timeout 10s;
        proxy_read_timeout    120s;
        proxy_send_timeout    120s;
        proxy_buffering       on;
    }

    # Admin and member routes must never be edge-cached.
    # Mirror these paths in the Cloudflare "bypass cache" rule.
    location ~ ^/(ghost|members|webmentions)/ {
        proxy_pass http://ghost_${SLUG_NG};
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host              \$host;
        proxy_set_header X-Real-IP         \$remote_addr;
        proxy_set_header X-Forwarded-For   \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_read_timeout 300s;
        add_header Cache-Control "no-store, no-cache, must-revalidate" always;
    }

    location = /robots.txt { proxy_pass http://ghost_${SLUG_NG}; access_log off; }
    location = /favicon.ico { proxy_pass http://ghost_${SLUG_NG}; access_log off; log_not_found off; }
}
EOF

if ! is_dry; then
  printf '  %s[run]%s validating nginx config\n' "$C_GRN" "$C_RESET"
  if ! nginx -t >>"$LOG_FILE" 2>&1; then
    # Most likely cause: the included real-IP file is already active at http
    # scope, making ours a duplicate. Drop the include and retry once.
    if [[ -n "$REALIP_INCLUDE" ]]; then
      warn "nginx rejected the config — removing the real-IP include and retrying."
      sed -i "\|include ${EXISTING_REALIP_FILE};|d" "$NGINX_CONF"
      nginx -t >>"$LOG_FILE" 2>&1 \
        || { nginx -t; die "nginx config still invalid — see output above."; }
      warn "Real-IP include removed. Access logs may show Cloudflare edge IPs."
    else
      nginx -t; die "nginx config invalid — see output above."
    fi
  fi
  ok "nginx config valid"
fi

#==============================================================================
step "Start and verify"
#==============================================================================
run "clear any failed state" systemctl reset-failed "$SYSTEMD_UNIT"
run "start ${SYSTEMD_UNIT}"  systemctl restart "$SYSTEMD_UNIT"

if ! is_dry; then
  printf '  %s[run]%s waiting for Ghost to answer on 127.0.0.1:%s\n' "$C_GRN" "$C_RESET" "$GHOST_PORT"
  UPSTREAM_CODE="000"
  for i in $(seq 1 60); do
    UPSTREAM_CODE="$(curl -s -o /dev/null -w '%{http_code}' -m 5 "http://127.0.0.1:${GHOST_PORT}/" || echo 000)"
    [[ "$UPSTREAM_CODE" =~ ^(200|301|302)$ ]] && break
    if ! systemctl is-active --quiet "$SYSTEMD_UNIT"; then
      printf '\n'; journalctl -u "$SYSTEMD_UNIT" -n 30 --no-pager | tail -20
      die "Ghost exited during startup. Full log: journalctl -u ${SYSTEMD_UNIT} -n 100"
    fi
    sleep 2
  done
  [[ "$UPSTREAM_CODE" =~ ^(200|301|302)$ ]] \
    && ok "Upstream responded HTTP ${UPSTREAM_CODE}" \
    || die "Upstream never became healthy (last: ${UPSTREAM_CODE}). journalctl -u ${SYSTEMD_UNIT} -n 100"

  run "reload nginx" systemctl reload nginx

  TLS_CODE="$(curl -sk -o /dev/null -w '%{http_code}' -m 15 \
    --resolve "${DOMAIN}:443:127.0.0.1" "https://${DOMAIN}/" || echo 000)"
  [[ "$TLS_CODE" =~ ^(200|301|302)$ ]] \
    && ok "Origin TLS vhost responded HTTP ${TLS_CODE}" \
    || warn "Origin TLS returned HTTP ${TLS_CODE}"
fi

#==============================================================================
step "Summary"
#==============================================================================
cat <<EOF

  ${C_BOLD}Domain${C_RESET}        https://${DOMAIN}
  ${C_BOLD}Ghost dir${C_RESET}     ${GHOST_DIR}
  ${C_BOLD}Upstream${C_RESET}      127.0.0.1:${GHOST_PORT}
  ${C_BOLD}Linux user${C_RESET}    ${LINUX_USER} (home ${LINUX_HOME})
  ${C_BOLD}Database${C_RESET}      ${DB_NAME} @ ${DB_HOST} as ${DB_USER}@${WEB_SRC_IP}
  ${C_BOLD}DB link${C_RESET}       ${MYSQL_TLS_NOTE}
  ${C_BOLD}systemd${C_RESET}       ${SYSTEMD_UNIT}
  ${C_BOLD}nginx${C_RESET}         ${NGINX_CONF}
  ${C_BOLD}Credentials${C_RESET}   ${CRED_FILE}

EOF

if [[ ${#WARNINGS[@]} -gt 0 ]]; then
  printf '%sWarnings (%d):%s\n' "$C_YLW" "${#WARNINGS[@]}" "$C_RESET"
  for w in "${WARNINGS[@]}"; do printf '  %s!%s %s\n' "$C_YLW" "$C_RESET" "$w"; done
  echo
fi

if is_dry; then
  printf '%sDry run complete — nothing changed. Re-run with --run to apply.%s\n' "$C_YLW" "$C_RESET"
else
  cat <<EOF
${C_GRN}Provisioning complete.${C_RESET}

Cloudflare, in order:
  1. SSL/TLS -> Overview     : set encryption mode to ${C_BOLD}Full (strict)${C_RESET}
  2. DNS                     : CNAME www -> ${DOMAIN}, proxied
  3. https://${DOMAIN}/ghost/  : create the owner account
  4. Caching -> Cache Rules  : cache everything, bypassing /ghost*, /members*,
                               /webmentions* and the ghost-members-ssr cookie

Operations:
  ./ghost-provision.sh --domain ${DOMAIN} --status
  systemctl status ${SYSTEMD_UNIT}
  journalctl -u ${SYSTEMD_UNIT} -f
EOF
fi
