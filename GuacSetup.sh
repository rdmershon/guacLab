#!/usr/bin/env bash
set -euo pipefail

AUTH_USER="${AUTH_USER:-username}"        # Basic auth username
AUTH_PASS="${AUTH_PASS:-passhere}"                # Optional; generated if empty
RDP_USER="${RDP_USER:-$USER}"             # Linux user for the RDP desktop login
HTTP_PORT="${HTTP_PORT:-8080}"            # Host port for the Guacamole web UI
STACK_DIR="${STACK_DIR:-/opt/guacamole}"

if [[ -z "$AUTH_PASS" ]]; then
  AUTH_PASS="$(openssl rand -base64 20)"
  GENERATED_PASS=1
else
  GENERATED_PASS=0
fi

sudo apt-get update
sudo apt-get install -y ca-certificates curl gnupg apache2-utils

# 1. Docker Engine + Compose plugin
if ! command -v docker >/dev/null 2>&1; then
  sudo install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg | sudo gpg --dearmor -o /etc/apt/keyrings/docker.gpg
  sudo chmod a+r /etc/apt/keyrings/docker.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
  sudo apt-get update
  sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi

# 2. XFCE desktop + xrdp + browser
DEBIAN_FRONTEND=noninteractive sudo apt-get install -y xfce4 xfce4-goodies xrdp dbus-x11
if apt-cache show chromium-browser >/dev/null 2>&1; then
  DEBIAN_FRONTEND=noninteractive sudo apt-get install -y chromium-browser
else
  DEBIAN_FRONTEND=noninteractive sudo apt-get install -y chromium
fi

echo "startxfce4" | sudo tee /etc/skel/.xsession >/dev/null
echo "startxfce4" | sudo tee "/home/${RDP_USER}/.xsession" >/dev/null
sudo chown "${RDP_USER}:${RDP_USER}" "/home/${RDP_USER}/.xsession"
sudo adduser xrdp ssl-cert || true
sudo systemctl enable --now xrdp

# 3. Guacamole + PostgreSQL + HTTP-only Caddy basic auth
sudo mkdir -p "$STACK_DIR/init"
cd "$STACK_DIR"

if [[ ! -f .env ]]; then
  PG_PASS="$(openssl rand -hex 24)"
  cat <<EOF | sudo tee .env >/dev/null
POSTGRES_DB=guacamole_db
POSTGRES_USER=guacamole_user
POSTGRES_PASSWORD=${PG_PASS}
EOF
  sudo chmod 600 .env
fi

if [[ ! -f init/01-initdb.sql ]]; then
  sudo docker run --rm guacamole/guacamole /opt/guacamole/bin/initdb.sh --postgres | sudo tee init/01-initdb.sql >/dev/null
fi

AUTH_HASH="$(htpasswd -nbBC 12 "$AUTH_USER" "$AUTH_PASS" | cut -d: -f2)"

cat <<'EOF' | sudo tee docker-compose.yml >/dev/null
services:
  postgres:
    image: postgres:16-alpine
    restart: unless-stopped
    env_file: .env
    volumes:
      - pgdata:/var/lib/postgresql/data
      - ./init:/docker-entrypoint-initdb.d:ro
    networks:
      - guacnet
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U $${POSTGRES_USER} -d $${POSTGRES_DB}"]
      interval: 5s
      timeout: 5s
      retries: 10

  guacd:
    image: guacamole/guacd
    restart: unless-stopped
    networks:
      - guacnet

  guacamole:
    image: guacamole/guacamole
    restart: unless-stopped
    depends_on:
      postgres:
        condition: service_healthy
      guacd:
        condition: service_started
    env_file: .env
    environment:
      GUACD_HOSTNAME: guacd
      POSTGRES_HOSTNAME: postgres
    networks:
      - guacnet

  caddy:
    image: caddy:2-alpine
    restart: unless-stopped
    depends_on:
      - guacamole
    ports:
      - "${HTTP_PORT}:80"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - caddy_data:/data
      - caddy_config:/config
    networks:
      - guacnet

networks:
  guacnet:

volumes:
  pgdata:
  caddy_data:
  caddy_config:
EOF

cat <<EOF | sudo tee Caddyfile >/dev/null
:80 {
    basic_auth {
        ${AUTH_USER} ${AUTH_HASH}
    }
    reverse_proxy guacamole:8080
}
EOF

if command -v ufw >/dev/null 2>&1 && sudo ufw status | grep -q "Status: active"; then
  sudo ufw allow "${HTTP_PORT}/tcp"
fi

HTTP_PORT="$HTTP_PORT" sudo docker compose up -d

GATEWAY_IP="$(sudo docker network inspect guacamole_guacnet --format '{{range .IPAM.Config}}{{.Gateway}}{{end}}' 2>/dev/null || true)"
PUBLIC_IP="$(curl -4fsS ifconfig.me 2>/dev/null || echo "<DROPLET_IP>")"

cat <<EOF

Ready:
  URL:        http://${PUBLIC_IP}:${HTTP_PORT}/guacamole
  Auth user:  ${AUTH_USER}
EOF
if [[ "$GENERATED_PASS" == "1" ]]; then
  echo "  Auth pass:  ${AUTH_PASS}"
fi
cat <<EOF
  Guacamole:  guacadmin / guacadmin (change immediately)
  RDP target: protocol=rdp, hostname=${GATEWAY_IP:-172.18.0.1}, port=3389, user=${RDP_USER}
EOF
