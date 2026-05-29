#!/bin/bash

set -euo pipefail

# =============================================
# VLESS WebSocket Auto-Install Script
# =============================================

RED='\e[31m'
GREEN='\e[32m'
YELLOW='\e[33m'
BLUE='\e[34m'
CYAN='\e[36m'
NC='\e[0m'

die() {
    echo -e "${RED}$1${NC}"
    exit 1
}

validate_domain() {
    local domain=$1

    [[ -n "$domain" ]] || return 1
    [[ "$domain" != *" "* ]] || return 1
    [[ "$domain" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]
}

# ─── Root Check ──────────────────────────────
if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}Run as root.${NC}"; exit 1
fi

clear
echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "${CYAN}     VLESS WebSocket Auto-Install${NC}"
echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""

# ─── Get Domain ──────────────────────────────
read -r -p "  Enter your VPS domain : " VPS_DOMAIN
if ! validate_domain "$VPS_DOMAIN"; then
    die "  Enter a valid domain name, for example: vpn.example.com"
fi

echo ""
echo -e "${YELLOW}  Installing for domain: ${VPS_DOMAIN}${NC}"
echo ""

# Generate random WS paths
TLS_PATH="/$(tr -d '-' < /proc/sys/kernel/random/uuid | head -c 12)"
NTLS_PATH="/$(tr -d '-' < /proc/sys/kernel/random/uuid | head -c 12)"

# Xray internal ports
XRAY_TLS_PORT=10000
XRAY_NTLS_PORT=10001
XRAY_API_PORT=10085

# ─── System Update & Dependencies ────────────
echo -e "${CYAN}  [1/8] Updating system and installing dependencies...${NC}"
apt-get update -y
apt-get install -y nginx certbot python3-certbot-nginx ufw fail2ban curl python3 qrencode

# ─── Install Xray ────────────────────────────
echo -e "${CYAN}  [2/8] Installing Xray-core...${NC}"
if command -v xray >/dev/null 2>&1; then
    echo -e "${YELLOW}  Xray is already installed. Reusing existing binary.${NC}"
else
    bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install
fi
command -v xray >/dev/null 2>&1 || die "  Xray installation failed. Check network access to github.com and rerun the installer."

# ─── Configure Xray ──────────────────────────
echo -e "${CYAN}  [3/8] Configuring Xray...${NC}"
mkdir -p /usr/local/etc/xray /var/log/xray

cat > /usr/local/etc/xray/config.json <<EOF
{
  "log": {
    "loglevel": "warning",
    "access": "/var/log/xray/access.log",
    "error": "/var/log/xray/error.log"
  },
  "api": {
    "tag": "api",
    "listen": "127.0.0.1:${XRAY_API_PORT}",
    "services": ["HandlerService", "StatsService"]
  },
  "stats": {},
  "policy": {
    "levels": {
      "0": {
        "statsUserUplink": true,
        "statsUserDownlink": true,
        "statsUserOnline": true
      }
    },
    "system": {
      "statsInboundUplink": true,
      "statsInboundDownlink": true
    }
  },
  "inbounds": [
    {
      "port": ${XRAY_TLS_PORT},
      "listen": "127.0.0.1",
      "protocol": "vless",
      "settings": {
        "clients": [],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "ws",
        "wsSettings": {
          "path": "${TLS_PATH}"
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls"]
      },
      "tag": "vless-tls-in"
    },
    {
      "port": ${XRAY_NTLS_PORT},
      "listen": "127.0.0.1",
      "protocol": "vless",
      "settings": {
        "clients": [],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "ws",
        "wsSettings": {
          "path": "${NTLS_PATH}"
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls"]
      },
      "tag": "vless-ntls-in"
    }
  ],
  "outbounds": [
    {
      "protocol": "freedom",
      "tag": "direct"
    },
    {
      "protocol": "blackhole",
      "tag": "blocked"
    }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      {
        "type": "field",
        "ip": ["geoip:private"],
        "outboundTag": "blocked"
      }
    ]
  }
}
EOF

# ─── SSL Certificate ─────────────────────────
echo -e "${CYAN}  [4/8] Obtaining SSL certificate for ${VPS_DOMAIN}...${NC}"

mkdir -p /var/www/html

# Temp nginx for webroot challenge
cat > /etc/nginx/sites-available/default <<EOF
server {
    listen 80 default_server;
    server_name _;
    root /var/www/html;
    location /.well-known/acme-challenge/ {}
    location / { return 301 https://${VPS_DOMAIN}\$request_uri; }
}
EOF
ln -sf /etc/nginx/sites-available/default /etc/nginx/sites-enabled/default
systemctl restart nginx

if certbot certonly --webroot -w /var/www/html \
    --non-interactive --agree-tos \
    --register-unsafely-without-email \
    -d "$VPS_DOMAIN"; then
    SSL_OK=1
    SSL_CERT="/etc/letsencrypt/live/${VPS_DOMAIN}/fullchain.pem"
    SSL_KEY="/etc/letsencrypt/live/${VPS_DOMAIN}/privkey.pem"
    echo -e "${GREEN}  SSL cert obtained!${NC}"
else
    die "  SSL cert failed. Ensure ${VPS_DOMAIN} has an A/AAAA record pointing to this server, then rerun the installer."
fi

# ─── Configure Nginx ─────────────────────────
echo -e "${CYAN}  [5/8] Configuring Nginx...${NC}"

cat > /etc/nginx/sites-available/vless <<EOF
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name ${VPS_DOMAIN};
    root /var/www/html;

    location /.well-known/acme-challenge/ {}

    location ${NTLS_PATH} {
        if (\$http_upgrade != "websocket") { return 404; }
        proxy_pass         http://127.0.0.1:${XRAY_NTLS_PORT};
        proxy_redirect     off;
        proxy_http_version 1.1;
        proxy_set_header   Upgrade \$http_upgrade;
        proxy_set_header   Connection "upgrade";
        proxy_set_header   Host \$host;
        proxy_set_header   X-Real-IP \$remote_addr;
        proxy_set_header   X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 5d;
        proxy_send_timeout 5d;
    }

    location / { return 301 https://${VPS_DOMAIN}\$request_uri; }
}

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    http2 on;
    server_name ${VPS_DOMAIN};
    root /var/www/html;

    ssl_certificate     ${SSL_CERT};
    ssl_certificate_key ${SSL_KEY};
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_ciphers         ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305;
    ssl_prefer_server_ciphers on;
    ssl_session_cache   shared:SSL:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;
    add_header Strict-Transport-Security "max-age=63072000" always;

    location ${TLS_PATH} {
        if (\$http_upgrade != "websocket") { return 404; }
        proxy_pass         http://127.0.0.1:${XRAY_TLS_PORT};
        proxy_redirect     off;
        proxy_http_version 1.1;
        proxy_set_header   Upgrade \$http_upgrade;
        proxy_set_header   Connection "upgrade";
        proxy_set_header   Host \$host;
        proxy_set_header   X-Real-IP \$remote_addr;
        proxy_set_header   X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 5d;
        proxy_send_timeout 5d;
    }

    location / { try_files \$uri \$uri/ =404; }
}
EOF

rm -f /etc/nginx/sites-enabled/default
ln -sf /etc/nginx/sites-available/vless /etc/nginx/sites-enabled/vless

# ─── Firewall ────────────────────────────────
echo -e "${CYAN}  [6/8] Configuring firewall and fail2ban...${NC}"

# Detect SSH port(s) from sshd's effective config; fall back to sshd_config grep, then 22.
SSH_PORTS=$(sshd -T 2>/dev/null | awk '$1 == "port" { print $2 }')
[[ -z "$SSH_PORTS" ]] && SSH_PORTS=$(awk '/^[[:space:]]*Port[[:space:]]+[0-9]+/ { print $2 }' /etc/ssh/sshd_config 2>/dev/null)
[[ -z "$SSH_PORTS" ]] && SSH_PORTS=22
echo -e "${CYAN}    SSH ports detected: $(echo "$SSH_PORTS" | tr '\n' ' ')${NC}"

ufw default deny incoming
ufw default allow outgoing
for port in $SSH_PORTS; do
    ufw allow "${port}/tcp"
done
ufw allow 80/tcp
ufw allow 443/tcp
ufw --force enable

# Comma-joined for fail2ban's port directive
SSH_PORTS_CSV=$(echo "$SSH_PORTS" | tr ' \n' ',,' | sed 's/,$//')

cat > /etc/fail2ban/jail.local <<EOF
[DEFAULT]
bantime  = 1h
findtime = 10m
maxretry = 5
ignoreip = 127.0.0.1/8

[sshd]
enabled  = true
port     = ${SSH_PORTS_CSV}
logpath  = %(sshd_log)s
backend  = %(sshd_backend)s
maxretry = 3
bantime  = 24h
EOF

systemctl enable fail2ban
systemctl restart fail2ban

# ─── Kernel Tuning ───────────────────────────
echo -e "${CYAN}  [7/8] Applying kernel tuning (BBR + sysctl)...${NC}"

modprobe tcp_bbr 2>/dev/null
echo "tcp_bbr" > /etc/modules-load.d/tcp-bbr.conf

cat > /etc/sysctl.d/99-xray-proxy.conf <<EOF
# Congestion control
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# Connection backlogs
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 16384
net.ipv4.tcp_max_syn_backlog = 8192

# TCP performance for proxy workloads
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_slow_start_after_idle = 0

# File descriptors
fs.file-max = 1048576
EOF

sysctl --system >/dev/null 2>&1

CC=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
if [[ "$CC" == "bbr" ]]; then
    echo -e "${GREEN}    BBR enabled${NC}"
else
    echo -e "${YELLOW}    BBR not active (current: ${CC:-unknown}) — kernel may be too old${NC}"
fi

# ─── Install Menu ────────────────────────────
echo -e "${CYAN}  [8/8] Installing menu...${NC}"

mkdir -p /etc/xray
touch /etc/xray/vless-users.db

cat > /etc/xray/menu.conf <<EOF
VPS_DOMAIN="${VPS_DOMAIN}"
TLS_PATH="${TLS_PATH}"
NTLS_PATH="${NTLS_PATH}"
XRAY_TLS_PORT="${XRAY_TLS_PORT}"
XRAY_NTLS_PORT="${XRAY_NTLS_PORT}"
XRAY_API_PORT="${XRAY_API_PORT}"
EOF

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cp "${SCRIPT_DIR}/xray-config-generator.sh" /usr/local/bin/menu
chmod +x /usr/local/bin/menu

# ─── Start Services ──────────────────────────
systemctl enable xray nginx
systemctl restart xray nginx

# ─── Done ────────────────────────────────────
clear
echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "${GREEN}        ✓ Installation Complete!${NC}"
echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "  Domain     : ${GREEN}${VPS_DOMAIN}${NC}"
echo -e "  TLS Path   : ${GREEN}${TLS_PATH}${NC}"
echo -e "  NTLS Path  : ${GREEN}${NTLS_PATH}${NC}"
echo -e "  TLS Port   : ${GREEN}443${NC}"
echo -e "  Non-TLS    : ${GREEN}80${NC}"
echo -e "  SSL Cert   : $([ $SSL_OK -eq 1 ] && echo -e "${GREEN}OK${NC}" || echo -e "${RED}Failed — run certbot manually${NC}")"
echo -e "  Xray       : ${GREEN}$(systemctl is-active xray)${NC}"
echo -e "  Nginx      : ${GREEN}$(systemctl is-active nginx)${NC}"
echo -e "  Fail2ban   : ${GREEN}$(systemctl is-active fail2ban)${NC}"
echo -e "  Firewall   : ${GREEN}active (${SSH_PORTS_CSV}, 80, 443 open)${NC}"
echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""
echo -e "  Type ${CYAN}menu${NC} to manage VLESS users."
echo ""
