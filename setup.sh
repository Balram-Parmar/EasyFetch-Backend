#!/usr/bin/env bash
# One-shot VPS setup for EasyFetch Backend.
# Run as the app user (e.g. ubuntu), NOT root:  bash setup.sh
# Re-running is safe: existing .env / certs / cookie.txt are never overwritten.
set -euo pipefail

if [[ $EUID -eq 0 ]]; then
    echo "Run this as the normal app user (ubuntu), not root. The script uses sudo itself." >&2
    exit 1
fi

APP_USER="$(id -un)"
APP_GROUP="$(id -gn)"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOMAIN="${DOMAIN:-backend.transends.space}"
ENV_FILE="$REPO_DIR/.env"
CERT_DIR="$REPO_DIR/certs"

cd "$REPO_DIR"
log() { printf '\n==> %s\n' "$*"; }

# 1. System packages --------------------------------------------------------
log "Installing system packages (ffmpeg, curl, ca-certificates)..."
sudo apt-get update -y
sudo apt-get install -y ffmpeg curl ca-certificates

# 2. Node.js ----------------------------------------------------------------
log "Checking Node.js..."
if ! command -v node >/dev/null 2>&1; then
    echo "Node.js 22+ is required but not installed. Install it, then re-run this script." >&2
    exit 1
fi
NODE_BIN="$(readlink -f "$(command -v node)")"
NODE_MAJOR="$(node -p 'process.versions.node.split(".")[0]')"
if (( NODE_MAJOR < 22 )); then
    echo "Node.js 22+ is required (found $(node -v)). Upgrade it, then re-run this script." >&2
    exit 1
fi
echo "Node: $NODE_BIN ($(node -v))"

# 3. npm dependencies -------------------------------------------------------
log "Installing npm dependencies..."
npm install --omit=dev

# 4. .env -------------------------------------------------------------------
log "Configuring .env..."
touch "$ENV_FILE"
chmod 600 "$ENV_FILE"

ensure_env() {
    local key="$1" value="$2"
    if ! grep -q "^${key}=" "$ENV_FILE"; then
        printf '%s=%s\n' "$key" "$value" >> "$ENV_FILE"
    fi
}

ensure_env YTDL_EXECUTABLE ./yt-dlp
ensure_env YTDL_JS_RUNTIME node
ensure_env HOST 0.0.0.0
ensure_env HTTP_PORT 80
ensure_env HTTPS_PORT 443
ensure_env TLS_KEY ./certs/privkey.pem
ensure_env TLS_CERT ./certs/fullchain.pem
ensure_env PUBLIC_HOST "$DOMAIN"

# 5. TLS certificates -------------------------------------------------------
log "Preparing TLS certificates..."
sudo install -d -m 700 -o "$APP_USER" -g "$APP_GROUP" "$CERT_DIR"

if [[ ! -s "$CERT_DIR/fullchain.pem" || ! -s "$CERT_DIR/privkey.pem" ]]; then
    LE_DIR="/etc/letsencrypt/live/$DOMAIN"
    if [[ -f "$LE_DIR/fullchain.pem" && -f "$LE_DIR/privkey.pem" ]]; then
        sudo install -m 644 -o "$APP_USER" -g "$APP_GROUP" "$LE_DIR/fullchain.pem" "$CERT_DIR/fullchain.pem"
        sudo install -m 600 -o "$APP_USER" -g "$APP_GROUP" "$LE_DIR/privkey.pem" "$CERT_DIR/privkey.pem"
    elif [[ "${OBTAIN_CERT:-0}" == "1" ]]; then
        log "Obtaining a Let's Encrypt certificate for $DOMAIN..."
        sudo apt-get install -y certbot
        sudo systemctl stop nginx 2>/dev/null || true
        sudo systemctl stop apache2 2>/dev/null || true
        sudo certbot certonly --standalone --non-interactive --agree-tos \
            -m "admin@$DOMAIN" -d "$DOMAIN"
        sudo install -m 644 -o "$APP_USER" -g "$APP_GROUP" "$LE_DIR/fullchain.pem" "$CERT_DIR/fullchain.pem"
        sudo install -m 600 -o "$APP_USER" -g "$APP_GROUP" "$LE_DIR/privkey.pem" "$CERT_DIR/privkey.pem"
    else
        echo "No certificates found. Copy fullchain.pem and privkey.pem into $CERT_DIR," >&2
        echo "or set OBTAIN_CERT=1 (requires DNS for $DOMAIN to point at this VPS)." >&2
        exit 1
    fi
fi

if [[ ! -s "$REPO_DIR/cookie.txt" ]]; then
    echo "WARNING: cookie.txt is missing or empty. YouTube downloads will fail until" >&2
    echo "         you place a freshly exported Netscape-format cookie file there." >&2
fi

# 6. Privileged ports -------------------------------------------------------
log "Granting access to ports 80 and 443..."
if sudo setcap 'cap_net_bind_service=+ep' "$NODE_BIN" 2>/dev/null \
    && getcap "$NODE_BIN" | grep -q 'cap_net_bind_service'; then
    EXEC_START="$NODE_BIN $REPO_DIR/routes.js"
else
    log "setcap unavailable; falling back to authbind..."
    sudo apt-get install -y authbind
    for port in 80 443; do
        sudo touch "/etc/authbind/byport/$port"
        sudo chown "$APP_USER:$APP_GROUP" "/etc/authbind/byport/$port"
        sudo chmod 500 "/etc/authbind/byport/$port"
    done
    EXEC_START="/usr/bin/authbind --deep $NODE_BIN $REPO_DIR/routes.js"
fi

log "Stopping any existing web server on 80/443..."
for service in nginx apache2; do
    if sudo systemctl is-active --quiet "$service"; then
        sudo systemctl stop "$service"
        sudo systemctl disable "$service"
    fi
done

if sudo ufw status 2>/dev/null | grep -q '^Status: active'; then
    log "Opening ports in ufw..."
    sudo ufw allow 80/tcp
    sudo ufw allow 443/tcp
fi

# 7. systemd service --------------------------------------------------------
if pgrep -f 'node .*routes.js' >/dev/null 2>&1; then
    echo "WARNING: a manually started 'npm start' appears to be running. Stop it" >&2
    echo "         (Ctrl+C) before the service starts, or ports 80/443 will be busy." >&2
fi

log "Installing the easyfetch systemd service..."
sudo tee /etc/systemd/system/easyfetch.service >/dev/null <<UNIT
[Unit]
Description=EasyFetch Backend
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$APP_USER
Group=$APP_GROUP
WorkingDirectory=$REPO_DIR
ExecStart=$EXEC_START
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=5
AmbientCapabilities=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
UNIT

sudo systemctl daemon-reload
sudo systemctl enable --now easyfetch

# 8. Certificate renewal ----------------------------------------------------
log "Installing the Certbot renewal hook..."
sudo mkdir -p /etc/letsencrypt/renewal-hooks/deploy
sudo tee /etc/letsencrypt/renewal-hooks/deploy/easyfetch.sh >/dev/null <<HOOK
#!/bin/sh
set -e
install -m 644 -o $APP_USER -g $APP_GROUP /etc/letsencrypt/live/$DOMAIN/fullchain.pem $CERT_DIR/fullchain.pem
install -m 600 -o $APP_USER -g $APP_GROUP /etc/letsencrypt/live/$DOMAIN/privkey.pem $CERT_DIR/privkey.pem
systemctl reload easyfetch
HOOK
sudo chmod +x /etc/letsencrypt/renewal-hooks/deploy/easyfetch.sh

# 9. Verify -----------------------------------------------------------------
log "Verifying..."
sleep 2
if ! sudo systemctl is-active --quiet easyfetch; then
    echo "Service failed to start. Last logs:" >&2
    sudo journalctl -u easyfetch -n 30 --no-pager >&2
    echo "If the error is EADDRINUSE, stop the manually started 'npm start' session first." >&2
    exit 1
fi

echo "service: active"
curl -ksS -o /dev/null -w 'https://127.0.0.1/ -> %{http_code}\n' https://127.0.0.1/
curl -sSI http://127.0.0.1/ | grep -i -E '^HTTP/|^Location:' || true

echo
echo "Setup complete."
echo "- Open TCP 80 and 443 in the EC2 security group (cannot be done from inside the VPS)."
echo "- Confirm DNS for $DOMAIN points to this VPS."
echo "- Logs: sudo journalctl -u easyfetch -f"
