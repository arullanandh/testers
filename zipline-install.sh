#!/bin/bash
# ============================================================
#  ZIPLINE + CLOUDFLARE R2 — One-Shot VPS Installer
#  Tested on Ubuntu 22.04 / Debian 12
#  Usage: curl -fsSL <url>/zipline-install.sh | bash
#        or: chmod +x zipline-install.sh && sudo ./zipline-install.sh
# ============================================================

set -e

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

ZIPLINE_DIR="/opt/zipline"

print_banner() {
  echo -e "${CYAN}"
  echo "  ██████╗ ██╗██████╗ ██╗     ██╗███╗   ██╗███████╗"
  echo "  ╚════██╗██║██╔══██╗██║     ██║████╗  ██║██╔════╝"
  echo "   █████╔╝██║██████╔╝██║     ██║██╔██╗ ██║█████╗  "
  echo "  ██╔═══╝ ██║██╔═══╝ ██║     ██║██║╚██╗██║██╔══╝  "
  echo "  ███████╗██║██║     ███████╗██║██║ ╚████║███████╗"
  echo "  ╚══════╝╚═╝╚═╝     ╚══════╝╚═╝╚═╝  ╚═══╝╚══════╝"
  echo -e "${NC}"
  echo -e "${BOLD}  Self-hosted file sharing + Cloudflare R2 installer${NC}"
  echo -e "  ─────────────────────────────────────────────────────"
  echo ""
}

info()    { echo -e "  ${GREEN}✓${NC}  $1"; }
warn()    { echo -e "  ${YELLOW}!${NC}  $1"; }
fatal()   { echo -e "  ${RED}✗${NC}  $1"; exit 1; }
section() { echo -e "\n  ${CYAN}${BOLD}▶ $1${NC}\n"; }

# ── Root check ────────────────────────────────────────────────
if [ "$EUID" -ne 0 ]; then
  fatal "Please run as root: sudo bash zipline-install.sh"
fi

print_banner

# ── Collect user inputs ───────────────────────────────────────
section "Configuration"

read -rp "  Domain (leave blank for IP-only, e.g. files.example.com): " DOMAIN
read -rp "  R2 Account ID (from Cloudflare dashboard):                 " R2_ACCOUNT_ID
read -rp "  R2 Bucket name:                                            " R2_BUCKET
read -rp "  R2 Access Key ID:                                          " R2_ACCESS_KEY
read -rsp "  R2 Secret Access Key:                                     " R2_SECRET_KEY
echo ""
read -rp "  Postgres password (press Enter to auto-generate):          " PG_PASS

# Auto-generate secrets if blank
if [ -z "$PG_PASS" ]; then
  PG_PASS=$(openssl rand -hex 16)
  info "Generated Postgres password: ${BOLD}$PG_PASS${NC}"
fi

CORE_SECRET=$(openssl rand -hex 32)
info "Generated app secret (saved to .env)"

# ── Install Docker ────────────────────────────────────────────
section "Installing Docker"

if command -v docker &>/dev/null; then
  info "Docker already installed ($(docker --version | cut -d' ' -f3 | tr -d ','))"
else
  apt-get update -qq
  apt-get install -y -qq ca-certificates curl gnupg lsb-release
  curl -fsSL https://get.docker.com | sh
  info "Docker installed"
fi

if ! command -v docker compose &>/dev/null; then
  apt-get install -y -qq docker-compose-plugin
fi
info "Docker Compose ready"

# ── Install Nginx + Certbot (if domain given) ─────────────────
if [ -n "$DOMAIN" ]; then
  section "Installing Nginx + Certbot"
  apt-get install -y -qq nginx certbot python3-certbot-nginx
  info "Nginx installed"
fi

# ── Clone / update Zipline ────────────────────────────────────
section "Setting up Zipline"

if [ -d "$ZIPLINE_DIR/.git" ]; then
  warn "Zipline already cloned — pulling latest..."
  git -C "$ZIPLINE_DIR" pull --quiet
else
  apt-get install -y -qq git
  git clone --quiet https://github.com/diced/zipline "$ZIPLINE_DIR"
  info "Zipline cloned to $ZIPLINE_DIR"
fi

cd "$ZIPLINE_DIR"

# ── Write .env ────────────────────────────────────────────────
section "Writing .env"

cat > "$ZIPLINE_DIR/.env" <<EOF
# ── Core ──────────────────────────────────────────────────────
CORE_RETURN_HTTPS=false
CORE_SECRET=${CORE_SECRET}
CORE_HOST=0.0.0.0
CORE_PORT=3000

# ── Database ──────────────────────────────────────────────────
POSTGRESQL_PASSWORD=${PG_PASS}
POSTGRESQL_USER=zipline
POSTGRESQL_DB=zipline

# ── Cloudflare R2 Storage ─────────────────────────────────────
DATASOURCE_TYPE=s3
DATASOURCE_S3_ACCESS_KEY_ID=${R2_ACCESS_KEY}
DATASOURCE_S3_SECRET_ACCESS_KEY=${R2_SECRET_KEY}
DATASOURCE_S3_BUCKET=${R2_BUCKET}
DATASOURCE_S3_ENDPOINT=https://${R2_ACCOUNT_ID}.r2.cloudflarestorage.com
DATASOURCE_S3_REGION=auto
DATASOURCE_S3_FORCE_PATH_STYLE=true
EOF

info ".env written"

# ── Write docker-compose.yml ──────────────────────────────────
section "Writing docker-compose.yml"

cat > "$ZIPLINE_DIR/docker-compose.yml" <<'EOF'
services:
  postgres:
    image: postgres:16-alpine
    restart: unless-stopped
    env_file: .env
    environment:
      POSTGRES_PASSWORD: ${POSTGRESQL_PASSWORD}
      POSTGRES_USER: ${POSTGRESQL_USER}
      POSTGRES_DB: ${POSTGRESQL_DB}
    volumes:
      - postgres_data:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U zipline"]
      interval: 10s
      timeout: 5s
      retries: 5

  zipline:
    image: ghcr.io/diced/zipline:latest
    restart: unless-stopped
    env_file: .env
    environment:
      DATABASE_URL: postgresql://${POSTGRESQL_USER}:${POSTGRESQL_PASSWORD}@postgres/${POSTGRESQL_DB}
    ports:
      - "3000:3000"
    depends_on:
      postgres:
        condition: service_healthy

volumes:
  postgres_data:
EOF

info "docker-compose.yml written"

# ── Start containers ──────────────────────────────────────────
section "Starting Zipline"

docker compose -f "$ZIPLINE_DIR/docker-compose.yml" pull --quiet
docker compose -f "$ZIPLINE_DIR/docker-compose.yml" up -d

info "Containers started"

# ── Nginx reverse proxy + SSL ─────────────────────────────────
if [ -n "$DOMAIN" ]; then
  section "Configuring Nginx for $DOMAIN"

  cat > "/etc/nginx/sites-available/zipline" <<NGINX
server {
    listen 80;
    server_name ${DOMAIN};

    client_max_body_size 0;

    location / {
        proxy_pass         http://127.0.0.1:3000;
        proxy_http_version 1.1;
        proxy_set_header   Upgrade \$http_upgrade;
        proxy_set_header   Connection 'upgrade';
        proxy_set_header   Host \$host;
        proxy_set_header   X-Real-IP \$remote_addr;
        proxy_set_header   X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header   X-Forwarded-Proto \$scheme;
        proxy_cache_bypass \$http_upgrade;
    }
}
NGINX

  ln -sf /etc/nginx/sites-available/zipline /etc/nginx/sites-enabled/zipline
  rm -f /etc/nginx/sites-enabled/default
  nginx -t && systemctl reload nginx
  info "Nginx configured"

  warn "Getting SSL certificate for $DOMAIN..."
  certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos --register-unsafely-without-email
  info "SSL certificate installed"
fi

# ── UFW firewall ──────────────────────────────────────────────
section "Configuring firewall"

if command -v ufw &>/dev/null; then
  ufw allow 22/tcp   &>/dev/null
  ufw allow 80/tcp   &>/dev/null
  ufw allow 443/tcp  &>/dev/null
  if [ -z "$DOMAIN" ]; then
    ufw allow 3000/tcp &>/dev/null
  fi
  ufw --force enable &>/dev/null
  info "UFW firewall configured"
else
  warn "UFW not found — skipping firewall setup"
fi

# ── Done ──────────────────────────────────────────────────────
echo ""
echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════${NC}"
echo -e "  ${GREEN}${BOLD}  ✓ Zipline is live!${NC}"
echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════${NC}"
echo ""

if [ -n "$DOMAIN" ]; then
  echo -e "  ${BOLD}URL:${NC}       https://${DOMAIN}"
else
  echo -e "  ${BOLD}URL:${NC}       http://$(curl -s ifconfig.me):3000"
fi

echo -e "  ${BOLD}Username:${NC}  administrator"
echo -e "  ${BOLD}Password:${NC}  password  ${RED}← change this immediately!${NC}"
echo -e "  ${BOLD}Config:${NC}    ${ZIPLINE_DIR}/.env"
echo ""
echo -e "  ${BOLD}Useful commands:${NC}"
echo -e "    Update:   cd ${ZIPLINE_DIR} && docker compose pull && docker compose up -d"
echo -e "    Logs:     cd ${ZIPLINE_DIR} && docker compose logs -f zipline"
echo -e "    Stop:     cd ${ZIPLINE_DIR} && docker compose down"
echo ""
echo -e "  ${CYAN}After login → Settings → ShareX config → import into ShareX${NC}"
echo ""
