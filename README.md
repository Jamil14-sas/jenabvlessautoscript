# Xray VLESS WebSocket Auto Script

Debian/Ubuntu installer for Xray-core VLESS over WebSocket behind nginx, with an interactive user menu and optional web panel.

## What It Installs

- Xray-core using the official XTLS installer if `xray` is not already present
- nginx reverse proxy for TLS and non-TLS WebSocket inbounds
- Let's Encrypt certificate with certbot webroot validation
- UFW rules for SSH, HTTP, and HTTPS
- fail2ban SSH protection
- `menu` command for adding, renewing, deleting, and viewing VLESS users

## Requirements

- Fresh Debian/Ubuntu VPS with root access
- Domain A/AAAA record already pointing to the VPS
- Ports 80 and 443 reachable from the internet before running the installer
- No existing nginx site you need to preserve without reviewing the script first

## Install

```bash
git clone https://github.com/YOUR_USER/xrayautoscript.git
cd xrayautoscript
sudo bash install.sh
```

After install:

```bash
sudo menu
```

## Optional Web Panel

```bash
sudo bash install-vless-web-panel.sh
```

The installer prints the panel URL, username, and generated password. The panel listens on localhost and is proxied by nginx.

## Notes

- Re-running `install.sh` rotates the generated WebSocket paths and can invalidate existing client URLs.
- Generated account exports are written under `xray-configs/`; this directory is ignored by git because it can contain live credentials.
- Review the scripts before running them on a production server. They modify nginx, Xray, firewall, fail2ban, sysctl, and systemd state.
