#!/usr/bin/env bash
# =============================================================================
# Single-shot install: Mahadata WhatsApp webhook on Ubuntu 22.04 (GCE)
#
# What it does:
#   1. Installs Docker, Docker Compose plugin, Nginx, Certbot
#   2. Deploys this repo under /opt/webhookdep (or keeps current tree)
#   3. Creates .env with a strong VERIFY_TOKEN (hub.verify_token; or reuses existing)
#   4. Builds & starts the container (restart: unless-stopped)
#   5. Configures Nginx reverse proxy for your domain
#   6. Obtains Let's Encrypt TLS and forces HTTPS
#
# Prerequisites (before running):
#   - Ubuntu 22.04 VM on GCE
#   - DNS A record -> VM public IP
#   - GCE firewall allows tcp:80 and tcp:443 (and network tags if used)
#   - This script run from the project root (folder that contains Dockerfile)
#   - sudo privileges
#
# Usage:
#   chmod +x scripts/install-gce-ubuntu.sh
#   ./scripts/install-gce-ubuntu.sh \
#     --domain webhookdeptest.cloud-ioh.com \
#     --email you@example.com
#
# Optional flags:
#   --domain NAME       Public hostname (default: webhookdeptest.cloud-ioh.com)
#   --email ADDR        Email for Let's Encrypt (required for certbot)
#   --install-dir PATH  Deploy path (default: /opt/webhookdep)
#   --port PORT         Host/container app port (default: 8080)
#   --skip-certbot      Configure Nginx HTTP only (no TLS)
#   --force-token       Rotate VERIFY_TOKEN even if .env already exists
#   --help              Show help
# =============================================================================

set -euo pipefail

# --------------- defaults ---------------
DOMAIN="webhookdeptest.cloud-ioh.com"
EMAIL=""
INSTALL_DIR="/opt/webhookdep"
APP_PORT="8080"
SKIP_CERTBOT=0
FORCE_TOKEN=0

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

log()  { echo -e "${GREEN}[+]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
err()  { echo -e "${RED}[x]${NC} $*" >&2; }
die()  { err "$*"; exit 1; }

usage() {
  sed -n '2,40p' "$0" | sed 's/^# \?//'
  exit 0
}

# --------------- args ---------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --domain)       DOMAIN="${2:-}"; shift 2 ;;
    --email)        EMAIL="${2:-}"; shift 2 ;;
    --install-dir)  INSTALL_DIR="${2:-}"; shift 2 ;;
    --port)         APP_PORT="${2:-}"; shift 2 ;;
    --skip-certbot) SKIP_CERTBOT=1; shift ;;
    --force-token)  FORCE_TOKEN=1; shift ;;
    -h|--help)      usage ;;
    *) die "Unknown option: $1 (use --help)" ;;
  esac
done

[[ -n "$DOMAIN" ]] || die "--domain is required"
if [[ "$SKIP_CERTBOT" -eq 0 && -z "$EMAIL" ]]; then
  die "--email is required for Let's Encrypt (or pass --skip-certbot)"
fi

# --------------- preflight ---------------
[[ "$(id -u)" -eq 0 ]] || die "Run as root: sudo $0 ..."
command -v apt-get >/dev/null || die "apt-get not found (Ubuntu/Debian only)"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

[[ -f "${PROJECT_ROOT}/Dockerfile" ]] || die "Dockerfile not found in ${PROJECT_ROOT}. Run from the repo (scripts/install-gce-ubuntu.sh)."
[[ -f "${PROJECT_ROOT}/docker-compose.yml" ]] || die "docker-compose.yml not found in ${PROJECT_ROOT}"
[[ -f "${PROJECT_ROOT}/requirements.txt" ]] || die "requirements.txt not found in ${PROJECT_ROOT}"
[[ -d "${PROJECT_ROOT}/app" ]] || die "app/ directory not found in ${PROJECT_ROOT}"

export DEBIAN_FRONTEND=noninteractive

echo -e "${CYAN}========================================${NC}"
echo -e "${CYAN} Mahadata Webhook – GCE install${NC}"
echo -e "${CYAN} Domain:  ${DOMAIN}${NC}"
echo -e "${CYAN} Target:  ${INSTALL_DIR}${NC}"
echo -e "${CYAN} Port:    ${APP_PORT}${NC}"
echo -e "${CYAN}========================================${NC}"
echo

# --------------- packages ---------------
log "Updating apt and installing base packages..."
apt-get update -y
apt-get install -y \
  ca-certificates \
  curl \
  gnupg \
  lsb-release \
  git \
  nginx \
  certbot \
  python3-certbot-nginx \
  openssl \
  rsync \
  ufw

# --------------- Docker ---------------
if ! command -v docker >/dev/null 2>&1; then
  log "Installing Docker Engine..."
  curl -fsSL https://get.docker.com | sh
else
  log "Docker already installed: $(docker --version)"
fi

systemctl enable --now docker

if ! docker compose version >/dev/null 2>&1; then
  log "Installing Docker Compose plugin..."
  apt-get install -y docker-compose-plugin || true
fi

docker compose version >/dev/null 2>&1 || die "docker compose not available after install"

# --------------- deploy files ---------------
log "Deploying project files to ${INSTALL_DIR}..."
mkdir -p "${INSTALL_DIR}"
# Copy only what the container needs (do not clobber existing .env later)
rsync -a --delete \
  --exclude '.git' \
  --exclude '.venv' \
  --exclude 'venv' \
  --exclude '__pycache__' \
  --exclude 'logs' \
  --exclude '.env' \
  --exclude '*.pyc' \
  "${PROJECT_ROOT}/" "${INSTALL_DIR}/"

mkdir -p "${INSTALL_DIR}/logs"
# Container runs as uid/gid 1000 (user "app"); host bind-mount must be writable
chown -R 1000:1000 "${INSTALL_DIR}/logs"
chmod 775 "${INSTALL_DIR}/logs"

# --------------- .env / hub.verify_token ---------------
ENV_FILE="${INSTALL_DIR}/.env"
VERIFY_TOKEN=""

if [[ -f "$ENV_FILE" && "$FORCE_TOKEN" -eq 0 ]]; then
  log "Reusing existing .env (pass --force-token to rotate VERIFY_TOKEN)"
  # shellcheck disable=SC1090
  set -a
  # shellcheck source=/dev/null
  source "$ENV_FILE"
  set +a
  # Prefer VERIFY_TOKEN; migrate from old BEARER_TOKEN if present
  VERIFY_TOKEN="${VERIFY_TOKEN:-${BEARER_TOKEN:-}}"
  if [[ -z "$VERIFY_TOKEN" ]]; then
    die ".env exists but VERIFY_TOKEN is empty (set VERIFY_TOKEN or pass --force-token)"
  fi
  # Ensure VERIFY_TOKEN key exists for docker-compose
  if ! grep -q '^VERIFY_TOKEN=' "$ENV_FILE"; then
    echo "VERIFY_TOKEN=${VERIFY_TOKEN}" >> "$ENV_FILE"
  fi
else
  log "Generating new VERIFY_TOKEN (hub.verify_token) and writing .env..."
  VERIFY_TOKEN="$(openssl rand -hex 32)"
  cat > "$ENV_FILE" <<EOF
# Generated by install-gce-ubuntu.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ)
# Meta-style hub.verify_token / Mahadata "Token Verifikasi"
VERIFY_TOKEN=${VERIFY_TOKEN}
HOST=0.0.0.0
PORT=${APP_PORT}
LOG_LEVEL=INFO
WEBHOOK_LOG_DIR=/app/logs
WEBHOOK_LOG_FILE=webhook_payloads.jsonl
APP_LOG_FILE=app.log
EOF
fi

chmod 600 "$ENV_FILE"

# Ensure PORT matches docker-compose host mapping if user overrode
if grep -q '^PORT=' "$ENV_FILE"; then
  sed -i "s/^PORT=.*/PORT=${APP_PORT}/" "$ENV_FILE"
else
  echo "PORT=${APP_PORT}" >> "$ENV_FILE"
fi

# --------------- UFW (optional host firewall) ---------------
if command -v ufw >/dev/null 2>&1; then
  log "Configuring UFW (SSH/80/443)..."
  ufw allow OpenSSH >/dev/null 2>&1 || true
  ufw allow 80/tcp >/dev/null 2>&1 || true
  ufw allow 443/tcp >/dev/null 2>&1 || true
  # Do not force-enable if user has a custom policy; enable only if inactive
  if ufw status | grep -qi "Status: inactive"; then
    ufw --force enable >/dev/null 2>&1 || warn "Could not enable UFW (continuing)"
  fi
fi

# --------------- Docker Compose ---------------
log "Building and starting webhook container..."
cd "${INSTALL_DIR}"

# Ensure compose publishes the chosen port
export PORT="${APP_PORT}"

docker compose down --remove-orphans >/dev/null 2>&1 || true
docker compose up -d --build

log "Waiting for container health..."
READY=0
for i in $(seq 1 45); do
  if curl -sf "http://127.0.0.1:${APP_PORT}/health" >/dev/null 2>&1; then
    READY=1
    break
  fi
  sleep 2
done
if [[ "$READY" -ne 1 ]]; then
  err "App did not become healthy on 127.0.0.1:${APP_PORT}"
  err "Recent container logs:"
  docker compose -f "${INSTALL_DIR}/docker-compose.yml" logs --tail 80 || true
  err "Container status:"
  docker compose -f "${INSTALL_DIR}/docker-compose.yml" ps -a || true
  die "Fix the error above, then re-run this script (or: cd ${INSTALL_DIR} && docker compose up -d --build)"
fi

log "App health OK: $(curl -s "http://127.0.0.1:${APP_PORT}/health")"

# --------------- Nginx ---------------
NGINX_SITE="/etc/nginx/sites-available/webhookdep"
log "Writing Nginx site for ${DOMAIN}..."

cat > "$NGINX_SITE" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN};

    location / {
        proxy_pass http://127.0.0.1:${APP_PORT};
        proxy_http_version 1.1;

        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;

        # Forward Mahadata Static Bearer token
        proxy_set_header Authorization \$http_authorization;
        proxy_pass_header Authorization;

        client_max_body_size 10m;
        proxy_connect_timeout 60s;
        proxy_send_timeout 60s;
        proxy_read_timeout 60s;
    }
}
EOF

ln -sfn "$NGINX_SITE" /etc/nginx/sites-enabled/webhookdep
rm -f /etc/nginx/sites-enabled/default

nginx -t
systemctl enable --now nginx
systemctl reload nginx

# --------------- Certbot ---------------
if [[ "$SKIP_CERTBOT" -eq 0 ]]; then
  log "Obtaining Let's Encrypt certificate for ${DOMAIN}..."
  # Resolve check (warn only)
  if command -v dig >/dev/null 2>&1 || command -v getent >/dev/null 2>&1; then
    RESOLVED="$(getent ahostsv4 "$DOMAIN" 2>/dev/null | awk '{print $1; exit}' || true)"
    PUBLIC_IP="$(curl -4 -sf --max-time 5 https://ifconfig.me || curl -4 -sf --max-time 5 https://api.ipify.org || true)"
    if [[ -n "$RESOLVED" && -n "$PUBLIC_IP" && "$RESOLVED" != "$PUBLIC_IP" ]]; then
      warn "DNS ${DOMAIN} -> ${RESOLVED}, this VM public IP appears to be ${PUBLIC_IP}"
      warn "Certbot may fail until A record matches. Continuing anyway..."
    fi
  fi

  certbot --nginx \
    -d "$DOMAIN" \
    --non-interactive \
    --agree-tos \
    -m "$EMAIL" \
    --redirect \
    --keep-until-expiring

  systemctl enable certbot.timer >/dev/null 2>&1 || true
  systemctl start certbot.timer >/dev/null 2>&1 || true
else
  warn "Skipping Certbot (--skip-certbot). Site is HTTP only."
fi

# --------------- smoke test ---------------
SCHEME="https"
if [[ "$SKIP_CERTBOT" -eq 1 ]]; then
  SCHEME="http"
fi

PUBLIC_URL="${SCHEME}://${DOMAIN}"
log "Public smoke test: ${PUBLIC_URL}/health"
if curl -sf "${PUBLIC_URL}/health" >/dev/null 2>&1; then
  log "Public health OK"
else
  warn "Public health check failed. Verify GCE firewall (tcp:80,443) and DNS A record."
fi

# Meta hub.verify_token handshake test
CHALLENGE="install-test-challenge"
VERIFY_BODY="$(curl -s -o /tmp/webhook_verify_test.txt -w '%{http_code}' \
  "http://127.0.0.1:${APP_PORT}/webhook?hub.mode=subscribe&hub.verify_token=${VERIFY_TOKEN}&hub.challenge=${CHALLENGE}")" || true
VERIFY_RESP="$(cat /tmp/webhook_verify_test.txt 2>/dev/null || true)"
if [[ "$VERIFY_BODY" == "200" && "$VERIFY_RESP" == "$CHALLENGE" ]]; then
  log "Local hub.verify_token handshake OK (HTTP 200, challenge echoed)"
else
  warn "Local verify handshake failed (HTTP ${VERIFY_BODY:-none}, body=${VERIFY_RESP})"
fi

# POST event (no Bearer)
HTTP_CODE="$(curl -s -o /tmp/webhook_install_test.json -w '%{http_code}' \
  -X POST "http://127.0.0.1:${APP_PORT}/webhook" \
  -H "Content-Type: application/json" \
  -d '{"event":"message.inbound","source":"install-script","test":true}')" || true

if [[ "$HTTP_CODE" == "200" ]]; then
  log "Local POST webhook test OK (HTTP 200)"
else
  warn "Local POST webhook test returned HTTP ${HTTP_CODE:-none}"
fi

# --------------- summary ---------------
TOKEN_FILE="${INSTALL_DIR}/.verify_token_once.txt"
cat > "$TOKEN_FILE" <<EOF
# Generated $(date -u +%Y-%m-%dT%H:%M:%SZ) — delete after saving elsewhere
VERIFY_TOKEN=${VERIFY_TOKEN}
EOF
chmod 600 "$TOKEN_FILE"

echo
echo -e "${GREEN}========================================${NC}"
echo -e "${GREEN} INSTALL COMPLETE${NC}"
echo -e "${GREEN}========================================${NC}"
echo
echo "  Health:     ${PUBLIC_URL}/health"
echo "  Webhook:    ${PUBLIC_URL}/webhook"
echo "  Install:    ${INSTALL_DIR}"
echo "  App logs:   ${INSTALL_DIR}/logs/app.log"
echo "  Payloads:   ${INSTALL_DIR}/logs/webhook_payloads.jsonl"
echo "  Env file:   ${ENV_FILE}"
echo
echo -e "${YELLOW}  VERIFY_TOKEN / hub.verify_token (also in ${TOKEN_FILE}):${NC}"
echo "  ${VERIFY_TOKEN}"
echo
echo "  Mahadata portal:"
echo "    URL Endpoint:     ${PUBLIC_URL}/webhook"
echo "    Authentication:   HMAC Signature (default) / Meta-style"
echo "    Token Verifikasi: (value above — hub.verify_token)"
echo
echo "  Useful commands:"
echo "    cd ${INSTALL_DIR} && docker compose ps"
echo "    cd ${INSTALL_DIR} && docker compose logs -f"
echo "    tail -f ${INSTALL_DIR}/logs/app.log"
echo "    tail -f ${INSTALL_DIR}/logs/webhook_payloads.jsonl"
echo
echo -e "${YELLOW}  GCP checklist:${NC}"
echo "    - Firewall allow tcp:80 and tcp:443 from 0.0.0.0/0"
echo "    - VM network tags match firewall target tags (e.g. http-server, https-server)"
echo "    - DNS A record ${DOMAIN} -> this VM public IP"
echo
echo -e "${YELLOW}  Save VERIFY_TOKEN, then remove:${NC}"
echo "    rm -f ${TOKEN_FILE}"
echo

