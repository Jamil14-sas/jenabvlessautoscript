#!/bin/bash
set -euo pipefail

CONF="/etc/xray/menu.conf"
APP="/usr/local/bin/vless-web-panel.py"
ENV_FILE="/etc/xray/web-panel.env"
SERVICE="/etc/systemd/system/vless-web-panel.service"
DEFAULT_PORT="18080"
DEFAULT_PATH="/panel/"

[[ -f "$CONF" ]] || { echo "Missing $CONF. Run the VLESS installer first." >&2; exit 1; }
# shellcheck disable=SC1091
# shellcheck source=/etc/xray/menu.conf
source "$CONF"

mkdir -p /etc/xray

if [[ ! -f "$ENV_FILE" ]]; then
    panel_pass=$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 18 || true)
    [[ -n "$panel_pass" ]] || panel_pass=$(tr -d '-' < /proc/sys/kernel/random/uuid)
    cat > "$ENV_FILE" <<EOF
WEB_PANEL_USER="admin"
WEB_PANEL_PASSWORD="$panel_pass"
WEB_PANEL_PORT="$DEFAULT_PORT"
WEB_PANEL_PATH="$DEFAULT_PATH"
EOF
    chmod 600 "$ENV_FILE"
else
    grep -q '^WEB_PANEL_USER=' "$ENV_FILE" || echo 'WEB_PANEL_USER="admin"' >> "$ENV_FILE"
    grep -q '^WEB_PANEL_PASSWORD=' "$ENV_FILE" || echo "WEB_PANEL_PASSWORD=\"$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 18)\"" >> "$ENV_FILE"
    grep -q '^WEB_PANEL_PORT=' "$ENV_FILE" || echo "WEB_PANEL_PORT=\"$DEFAULT_PORT\"" >> "$ENV_FILE"
    grep -q '^WEB_PANEL_PATH=' "$ENV_FILE" || echo "WEB_PANEL_PATH=\"$DEFAULT_PATH\"" >> "$ENV_FILE"
    chmod 600 "$ENV_FILE"
fi

# shellcheck disable=SC1091
# shellcheck source=/etc/xray/web-panel.env
source "$ENV_FILE"
WEB_PANEL_PORT="${WEB_PANEL_PORT:-$DEFAULT_PORT}"
WEB_PANEL_PATH="${WEB_PANEL_PATH:-$DEFAULT_PATH}"
[[ "$WEB_PANEL_PATH" == /* ]] || WEB_PANEL_PATH="/$WEB_PANEL_PATH"
[[ "$WEB_PANEL_PATH" == */ ]] || WEB_PANEL_PATH="$WEB_PANEL_PATH/"
[[ "$WEB_PANEL_PATH" != "/" ]] || { echo "WEB_PANEL_PATH cannot be /." >&2; exit 1; }

if ! command -v qrencode >/dev/null 2>&1; then
    apt-get update -y
    apt-get install -y qrencode
fi

cat > "$APP" <<'PYEOF'
#!/usr/bin/env python3
import base64
import datetime as dt
import grp
import hmac
import html
import json
import os
import re
import shutil
import socket
import subprocess
import tempfile
import urllib.parse
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CONF = "/etc/xray/menu.conf"
USERDB = "/etc/xray/vless-users.db"
XRAY_CONFIG = "/usr/local/etc/xray/config.json"
BACKUP_DIR = "/etc/xray/backups"
ACCESS_LOG = "/var/log/xray/access.log"
ONLINE_WINDOW_SECONDS = 60

USER = os.environ.get("WEB_PANEL_USER", "admin")
PASSWORD = os.environ.get("WEB_PANEL_PASSWORD", "")
PORT = int(os.environ.get("WEB_PANEL_PORT", "18080"))
PREFIX = os.environ.get("WEB_PANEL_PATH", "/panel/").strip() or "/panel/"
if not PREFIX.startswith("/"):
    PREFIX = "/" + PREFIX
PREFIX = PREFIX.rstrip("/")

USERNAME_RE = re.compile(r"^[A-Za-z0-9_-]+$")


def load_menu_conf():
    values = {}
    try:
        with open(CONF) as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                key, value = line.split("=", 1)
                values[key.strip()] = value.strip().strip('"')
    except FileNotFoundError:
        pass
    return values


def days_remaining(expiry):
    try:
        target = dt.datetime.strptime(expiry, "%Y-%m-%d").date()
    except ValueError:
        return 0
    return (target - dt.date.today()).days


def expiry_from_days(days):
    return (dt.date.today() + dt.timedelta(days=int(days))).strftime("%Y-%m-%d")


def read_users():
    users = []
    try:
        with open(USERDB) as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                parts = line.split(":", 2)
                if len(parts) != 3:
                    continue
                name, uid, expiry = parts
                users.append({"name": name, "uuid": uid, "expiry": expiry, "remaining": days_remaining(expiry)})
    except FileNotFoundError:
        pass
    return users


def write_users(users):
    os.makedirs(os.path.dirname(USERDB), exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix="vless-users.", dir=os.path.dirname(USERDB), text=True)
    try:
        with os.fdopen(fd, "w") as f:
            for user in users:
                f.write(f"{user['name']}:{user['uuid']}:{user['expiry']}\n")
        os.chmod(tmp, 0o600)
        os.replace(tmp, USERDB)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def set_xray_config_perms(path=XRAY_CONFIG):
    try:
        gid = grp.getgrnam("nogroup").gr_gid
        os.chown(path, 0, gid)
    except Exception:
        pass
    os.chmod(path, 0o640)


def run_cmd(cmd, timeout=10):
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)


def require_cmd(cmd, label, timeout=10):
    proc = run_cmd(cmd, timeout=timeout)
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout or "").strip()
        raise RuntimeError(f"{label} failed{': ' + detail if detail else ''}")
    return proc


def backup_state(label):
    os.makedirs(BACKUP_DIR, exist_ok=True)
    os.chmod(BACKUP_DIR, 0o700)
    stamp = dt.datetime.utcnow().strftime("%Y%m%d-%H%M%S")
    safe_label = re.sub(r"[^A-Za-z0-9_-]+", "-", label).strip("-") or "change"
    backups = {}
    for path in (USERDB, XRAY_CONFIG):
        if not os.path.exists(path):
            continue
        dest = os.path.join(BACKUP_DIR, f"{os.path.basename(path)}.{stamp}.{safe_label}.bak")
        shutil.copy2(path, dest)
        os.chmod(dest, 0o600)
        backups[path] = dest
    return backups


def restore_state(backups):
    for path, backup in backups.items():
        if os.path.exists(backup):
            shutil.copy2(backup, path)
    if os.path.exists(XRAY_CONFIG):
        set_xray_config_perms()
    if os.path.exists(USERDB):
        os.chmod(USERDB, 0o600)


def restart_xray():
    require_cmd(["systemctl", "restart", "xray"], "Xray restart", timeout=15)
    proc = require_cmd(["systemctl", "is-active", "xray"], "Xray active check", timeout=5)
    if proc.stdout.strip() != "active":
        raise RuntimeError(f"Xray is {proc.stdout.strip() or 'not active'}")


def sync_xray():
    clients = [{"id": user["uuid"], "email": user["name"]} for user in read_users()]
    with open(XRAY_CONFIG) as f:
        cfg = json.load(f)
    for inbound in cfg.get("inbounds", []):
        if inbound.get("protocol") == "vless":
            inbound.setdefault("settings", {})["clients"] = clients
    fd, tmp = tempfile.mkstemp(prefix="config.", suffix=".json", dir=os.path.dirname(XRAY_CONFIG), text=True)
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(cfg, f, indent=2)
        os.chmod(tmp, 0o640)
        os.replace(tmp, XRAY_CONFIG)
        set_xray_config_perms()
        require_cmd(["xray", "run", "-test", "-config", XRAY_CONFIG], "Xray config test", timeout=15)
        restart_xray()
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def apply_users(users, label, sync=True):
    backups = backup_state(label)
    try:
        write_users(users)
        if sync:
            sync_xray()
    except Exception as exc:
        restore_state(backups)
        if sync:
            try:
                restart_xray()
            except Exception:
                pass
        raise RuntimeError(f"{label} failed; restored previous files. {exc}") from exc
    return backups


def vless_uri(user, kind):
    conf = load_menu_conf()
    domain = conf.get("VPS_DOMAIN", "example.com")
    if kind == "tls":
        path = urllib.parse.quote(conf.get("TLS_PATH", "/vlesstls"))
        return f"vless://{user['uuid']}@{domain}:443?security=tls&type=ws&path={path}&host={domain}#{user['name']}-TLS-{user['remaining']}d"
    path = urllib.parse.quote(conf.get("NTLS_PATH", "/vlessntls"))
    return f"vless://{user['uuid']}@{domain}:80?security=none&type=ws&path={path}&host={domain}#{user['name']}-NTLS-{user['remaining']}d"


def xray_api_addr():
    conf = load_menu_conf()
    return f"127.0.0.1:{conf.get('XRAY_API_PORT', os.environ.get('XRAY_API_PORT', '10085'))}"


def stats_online_users():
    try:
        proc = run_cmd(["xray", "api", "statsquery", "-s", xray_api_addr(), "-pattern", "user>>>.*>>>online"], timeout=4)
    except Exception:
        return set()
    if proc.returncode != 0 or not proc.stdout.strip():
        return set()
    try:
        data = json.loads(proc.stdout)
    except json.JSONDecodeError:
        return set()
    online = set()
    for item in data.get("stat", []):
        name = item.get("name", "")
        parts = name.split(">>>")
        if len(parts) != 3 or parts[0] != "user" or parts[2] != "online":
            continue
        try:
            value = int(item.get("value") or 0)
        except (TypeError, ValueError):
            value = 0
        if value > 0:
            online.add(parts[1])
    return online


def recent_access_users(seconds=ONLINE_WINDOW_SECONDS):
    if not os.access(ACCESS_LOG, os.R_OK):
        return {}
    cutoff = dt.datetime.now() - dt.timedelta(seconds=seconds)
    line_re = re.compile(r"^(\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2})\.\d+ .* email: (\S+)")
    try:
        with open(ACCESS_LOG, "rb") as fh:
            fh.seek(0, 2)
            pos = fh.tell()
            chunks = []
            while pos > 0 and len(chunks) < 64:
                size = min(4096, pos)
                pos -= size
                fh.seek(pos)
                chunks.append(fh.read(size))
        data = b"".join(reversed(chunks)).decode("utf-8", "replace")
    except OSError:
        return {}
    seen = {}
    for line in data.splitlines():
        match = line_re.match(line)
        if not match:
            continue
        try:
            when = dt.datetime.strptime(match.group(1), "%Y/%m/%d %H:%M:%S")
        except ValueError:
            continue
        if when >= cutoff:
            user = match.group(2)
            if user not in seen or when > seen[user]:
                seen[user] = when
    return seen


def online_activity(users):
    stats_online = stats_online_users()
    recent_seen = recent_access_users()
    activity = {}
    for user in users:
        name = user["name"]
        activity[name] = {
            "online": name in stats_online or name in recent_seen,
            "last_seen": recent_seen.get(name),
            "source": "stats" if name in stats_online else ("access-log" if name in recent_seen else ""),
        }
    return activity


def last_seen_label(item):
    when = item.get("last_seen")
    if when:
        seconds = max(0, int((dt.datetime.now() - when).total_seconds()))
        if seconds < 60:
            return f"{seconds}s ago"
        return f"{seconds // 60}m ago"
    if item.get("online"):
        return "active"
    return f"not seen in {ONLINE_WINDOW_SECONDS}s"


def h(value):
    return html.escape(str(value), quote=True)


def service_state(service):
    proc = run_cmd(["systemctl", "is-active", service], timeout=5)
    state = proc.stdout.strip() or "unknown"
    return state, state == "active"


def port_open(port, host="127.0.0.1"):
    try:
        with socket.create_connection((host, int(port)), timeout=0.5):
            return True
    except OSError:
        return False


def config_perm_status():
    try:
        st = os.stat(XRAY_CONFIG)
        mode = st.st_mode & 0o777
        group = grp.getgrgid(st.st_gid).gr_name
        ok = st.st_uid == 0 and group == "nogroup" and mode == 0o640
        return f"{oct(mode)} root:{group}", ok
    except Exception as exc:
        return str(exc), False


def command_ok(cmd, label, timeout=8):
    try:
        proc = run_cmd(cmd, timeout=timeout)
        detail = (proc.stderr or proc.stdout or "").strip().splitlines()
        return {"name": label, "ok": proc.returncode == 0, "detail": detail[-1] if detail else "ok"}
    except Exception as exc:
        return {"name": label, "ok": False, "detail": str(exc)}


def backup_summary():
    try:
        items = sorted(os.listdir(BACKUP_DIR), reverse=True)
    except FileNotFoundError:
        return "0 backups", True
    count = len([name for name in items if name.endswith(".bak")])
    latest = next((name for name in items if name.endswith(".bak")), "none")
    return f"{count} backups; latest {latest}", True


def recent_xray_warnings():
    proc = run_cmd(["journalctl", "-u", "xray", "-p", "warning..alert", "-n", "5", "--no-pager"], timeout=6)
    if proc.returncode == 0 and proc.stdout.strip():
        return proc.stdout.strip().splitlines()[-5:]
    return ["No recent warning entries available."]


def health_rows():
    rows = []
    for service in ("xray", "nginx", "vless-web-panel"):
        state, ok = service_state(service)
        rows.append({"name": f"{service}.service", "ok": ok, "detail": state})
    for label, port in (("HTTP", 80), ("HTTPS", 443), ("Xray TLS", 10000), ("Xray NTLS", 10001), ("Xray API", 10085), ("Panel", PORT)):
        ok = port_open(port)
        rows.append({"name": f"{label} port", "ok": ok, "detail": f":{port} {'open' if ok else 'closed'}"})
    detail, ok = config_perm_status()
    rows.append({"name": "Xray config permissions", "ok": ok, "detail": detail})
    rows.append(command_ok(["xray", "run", "-test", "-config", XRAY_CONFIG], "Xray config"))
    rows.append(command_ok(["nginx", "-t"], "nginx config"))
    detail, ok = backup_summary()
    rows.append({"name": "Backups", "ok": ok, "detail": detail})
    return rows


CSS = """
:root{--bg:#f5f7f8;--surface:#ffffff;--ink:#1d252c;--muted:#64717f;--line:#dce3ea;--teal:#0f766e;--blue:#3347b7;--red:#b42318;--amber:#b45309;--green-bg:#dff7ea;--green-ink:#17613a;--red-bg:#fde5e2;--amber-bg:#fff3cd;--offline-bg:#eef2f6}*{box-sizing:border-box}body{font-family:system-ui,-apple-system,Segoe UI,sans-serif;margin:0;background:var(--bg);color:var(--ink);font-size:15px;line-height:1.45}header{background:rgba(255,255,255,.96);border-bottom:1px solid var(--line);position:sticky;top:0;z-index:2}main{max-width:1180px;margin:0 auto;padding:24px}.top{max-width:1180px;margin:0 auto;padding:0 24px;min-height:68px;display:flex;justify-content:space-between;gap:18px;align-items:center;flex-wrap:wrap}.brand{display:flex;align-items:center;gap:12px}.brand-mark{width:34px;height:34px;border-radius:8px;background:var(--teal);box-shadow:inset 0 0 0 1px rgba(255,255,255,.28)}h1{font-size:20px;margin:0;letter-spacing:0}.subtle{color:var(--muted);font-size:13px}.nav{display:flex;gap:8px;flex-wrap:wrap}.nav a{color:var(--ink);border:1px solid var(--line);border-radius:999px;padding:8px 12px;text-decoration:none;background:#fff}.nav a:hover{border-color:#b8c3cf;background:#f9fbfc}.summary{display:grid;grid-template-columns:repeat(auto-fit,minmax(180px,1fr));gap:14px;margin-bottom:16px}.metric{background:var(--surface);border:1px solid var(--line);border-radius:8px;padding:14px 16px}.metric span{display:block;color:var(--muted);font-size:12px;text-transform:uppercase;letter-spacing:.04em}.metric strong{display:block;font-size:26px;margin-top:4px}.notice{padding:11px 13px;border-radius:8px;margin:0 0 14px;border:1px solid transparent}.ok{background:var(--green-bg);color:var(--green-ink);border-color:#bde8cd}.err{background:var(--red-bg);color:#7a1d15;border-color:#f5b7ae}.panel,.user{background:var(--surface);border:1px solid var(--line);border-radius:8px;padding:18px;margin-bottom:16px;box-shadow:0 1px 2px rgba(18,27,38,.04)}.panel h2,.user h2{font-size:17px;margin:0}.grid{display:grid;grid-template-columns:minmax(220px,1fr) 140px auto;gap:10px;align-items:end}input,button,textarea{font:inherit}input{height:40px;padding:8px 10px;border:1px solid #c9d3dd;border-radius:8px;background:#fff}input:focus,textarea:focus{outline:2px solid rgba(15,118,110,.22);border-color:var(--teal)}button,.actions a{background:var(--teal);color:white;border:0;border-radius:8px;padding:9px 13px;text-decoration:none;display:inline-block;cursor:pointer;font-weight:700}button:hover,.actions a:hover{filter:brightness(.95)}button.danger{background:var(--red)}label{display:block;font-weight:700;margin:14px 0 6px;color:#2e3944}textarea{width:100%;min-height:68px;border:1px solid #cbd5e1;border-radius:8px;padding:9px 10px;background:#fbfcfd;resize:vertical;font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;font-size:13px}.user-head{display:flex;justify-content:space-between;gap:12px;align-items:flex-start}.meta{color:var(--muted);margin-top:6px;word-break:break-all}.actions{margin-top:8px}.inline{display:inline-flex;gap:8px;margin:14px 8px 0 0;vertical-align:top}.inline input{width:96px}.badge,.pill{border-radius:999px;padding:4px 10px;text-align:center;font-weight:800;font-size:12px}.good{background:var(--green-bg);color:var(--green-ink)}.bad{background:var(--red-bg);color:#7a1d15}.warn{background:var(--amber-bg);color:var(--amber)}.idle{background:var(--offline-bg);color:var(--muted)}.user-status{display:flex;flex-direction:column;gap:6px;align-items:flex-end}.last-seen{font-size:12px;color:var(--muted);font-weight:700}.status{display:grid;grid-template-columns:230px 86px 1fr;gap:12px;align-items:center;border-top:1px solid #edf1f5;padding:12px 0}.status:first-child{border-top:0}pre{white-space:pre-wrap;background:#1f252c;color:#f8fafc;border-radius:8px;padding:14px;overflow:auto;font-size:13px}.empty{color:var(--muted);text-align:center;padding:28px}@media(max-width:760px){main{padding:16px}.summary{grid-template-columns:1fr}.grid,.status{grid-template-columns:1fr}.inline{display:flex}.top{padding:12px 16px;align-items:flex-start}.nav{width:100%}.nav a{flex:1;text-align:center}}
"""


def page(title, body):
    return f"""<!doctype html>
<html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>{h(title)}</title>
<style>{CSS}</style></head><body><header><div class="top"><div class="brand"><span class="brand-mark"></span><div><h1>VLESS Web Panel</h1><div class="subtle">{h(load_menu_conf().get('VPS_DOMAIN', ''))}</div></div></div><nav class="nav"><a href="{PREFIX}/">Users</a><a href="{PREFIX}/health">Health</a></nav></div></header><main>{body}</main></body></html>"""


class App(BaseHTTPRequestHandler):
    server_version = "VlessWebPanel/1.1"

    def log_message(self, fmt, *args):
        return

    def send_auth(self):
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="VLESS Web Panel"')
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.end_headers()
        self.wfile.write(b"Authentication required\n")

    def authenticated(self):
        auth = self.headers.get("Authorization", "")
        if not auth.startswith("Basic "):
            return False
        try:
            raw = base64.b64decode(auth.split(" ", 1)[1]).decode()
        except Exception:
            return False
        expected = f"{USER}:{PASSWORD}"
        return hmac.compare_digest(raw, expected)

    def route_path(self):
        path = urllib.parse.urlsplit(self.path).path
        if path == PREFIX:
            self.send_response(302)
            self.send_header("Location", PREFIX + "/")
            self.end_headers()
            return None
        if not path.startswith(PREFIX + "/"):
            return None
        return path[len(PREFIX):] or "/"

    def do_GET(self):
        if not self.authenticated():
            self.send_auth()
            return
        sub = self.route_path()
        if sub is None:
            self.send_error(404)
            return
        if sub == "/":
            self.render_index()
            return
        if sub == "/health":
            self.render_health()
            return
        if sub == "/qr":
            self.render_qr()
            return
        self.send_error(404)

    def do_POST(self):
        if not self.authenticated():
            self.send_auth()
            return
        sub = self.route_path()
        length = int(self.headers.get("Content-Length", "0") or 0)
        data = urllib.parse.parse_qs(self.rfile.read(length).decode())
        try:
            if sub == "/add":
                self.action_add(data)
            elif sub == "/renew":
                self.action_renew(data)
            elif sub == "/delete":
                self.action_delete(data)
            else:
                self.send_error(404)
                return
        except Exception as exc:
            self.redirect(f"error={urllib.parse.quote(str(exc))}")
            return
        self.redirect("ok=1")

    def redirect(self, query=""):
        location = PREFIX + "/"
        if query:
            location += "?" + query
        self.send_response(303)
        self.send_header("Location", location)
        self.end_headers()

    def action_add(self, data):
        name = data.get("username", [""])[0].strip()
        days = data.get("days", [""])[0].strip()
        if not USERNAME_RE.match(name):
            raise ValueError("Username must use A-Z a-z 0-9 _ - only")
        if not days.isdigit() or int(days) <= 0:
            raise ValueError("Days must be a positive number")
        users = read_users()
        if any(u["name"] == name for u in users):
            raise ValueError("Username already exists")
        users.append({"name": name, "uuid": str(uuid.uuid4()), "expiry": expiry_from_days(days), "remaining": int(days)})
        apply_users(users, f"add-{name}", sync=True)

    def action_renew(self, data):
        name = data.get("username", [""])[0]
        days = data.get("days", [""])[0].strip()
        if not days.isdigit() or int(days) <= 0:
            raise ValueError("Days must be a positive number")
        users = read_users()
        found = False
        for user in users:
            if user["name"] == name:
                user["expiry"] = expiry_from_days(days)
                user["remaining"] = int(days)
                found = True
        if not found:
            raise ValueError("User not found")
        apply_users(users, f"renew-{name}", sync=False)

    def action_delete(self, data):
        name = data.get("username", [""])[0]
        users = read_users()
        if not any(u["name"] == name for u in users):
            raise ValueError("User not found")
        apply_users([u for u in users if u["name"] != name], f"delete-{name}", sync=True)

    def render_qr(self):
        query = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
        name = query.get("user", [""])[0]
        kind = query.get("type", ["tls"])[0]
        user = next((u for u in read_users() if u["name"] == name), None)
        if user is None or kind not in ("tls", "ntls"):
            self.send_error(404)
            return
        uri = vless_uri(user, kind)
        try:
            proc = subprocess.run(["qrencode", "-t", "SVG", "-o", "-", uri], check=True, capture_output=True, text=True)
            body = proc.stdout.encode()
            self.send_response(200)
            self.send_header("Content-Type", "image/svg+xml")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        except Exception:
            self.send_error(500, "qrencode failed")

    def render_health(self):
        items = health_rows()
        ok_count = sum(1 for item in items if item["ok"])
        rows = []
        for item in items:
            rows.append(f"""<div class="status"><strong>{h(item['name'])}</strong><span class="pill {'good' if item['ok'] else 'bad'}">{'OK' if item['ok'] else 'FAIL'}</span><span>{h(item['detail'])}</span></div>""")
        warnings = "\n".join(recent_xray_warnings())
        body = f"""
<section class="summary">
  <div class="metric"><span>Checks</span><strong>{ok_count}/{len(items)}</strong></div>
  <div class="metric"><span>Xray</span><strong>{h(service_state('xray')[0])}</strong></div>
  <div class="metric"><span>Panel</span><strong>{h(service_state('vless-web-panel')[0])}</strong></div>
</section>
<section class="panel"><h2>System Health</h2>{''.join(rows)}</section>
<section class="panel"><h2>Recent Xray Warnings</h2><pre>{h(warnings)}</pre></section>"""
        self.send_html(page("VLESS Health", body))

    def render_index(self):
        users = read_users()
        query = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
        ok = "ok" in query
        error = query.get("error", [""])[0]
        total = len(users)
        activity = online_activity(users)
        online = sum(1 for item in activity.values() if item["online"])
        expiring = sum(1 for user in users if 0 <= user["remaining"] <= 3)
        expired = sum(1 for user in users if user["remaining"] < 0)
        rows = []
        for user in users:
            tls = vless_uri(user, "tls")
            ntls = vless_uri(user, "ntls")
            if user["remaining"] < 0:
                status = "expired"
                badge = "bad"
            elif user["remaining"] <= 3:
                status = f"{user['remaining']} days"
                badge = "warn"
            else:
                status = f"{user['remaining']} days"
                badge = "good"
            item = activity.get(user["name"], {"online": False, "last_seen": None})
            online_badge = "Online" if item["online"] else "Offline"
            online_class = "good" if item["online"] else "idle"
            rows.append(f"""
<section class="user">
  <div class="user-head"><div><h2>{h(user['name'])}</h2><div class="meta">UUID: <code>{h(user['uuid'])}</code> | Expiry: {h(user['expiry'])}</div></div><div class="user-status"><span class="badge {badge}">{h(status)}</span><span class="badge {online_class}">{h(online_badge)}</span><span class="last-seen">{h(last_seen_label(item))}</span></div></div>
  <label>TLS :443</label><textarea readonly>{h(tls)}</textarea>
  <div class="actions"><a href="{PREFIX}/qr?user={urllib.parse.quote(user['name'])}&type=tls" target="_blank">QR TLS</a></div>
  <label>Non-TLS :80</label><textarea readonly>{h(ntls)}</textarea>
  <div class="actions"><a href="{PREFIX}/qr?user={urllib.parse.quote(user['name'])}&type=ntls" target="_blank">QR Non-TLS</a></div>
  <form method="post" action="{PREFIX}/renew" class="inline"><input type="hidden" name="username" value="{h(user['name'])}"><input name="days" type="number" min="1" placeholder="days" required><button>Renew</button></form>
  <form method="post" action="{PREFIX}/delete" class="inline" onsubmit="return confirm('Delete {h(user['name'])}?')"><input type="hidden" name="username" value="{h(user['name'])}"><button class="danger">Delete</button></form>
</section>""")
        body = f"""
{('<div class="notice ok">Saved.</div>' if ok else '')}{(f'<div class="notice err">{h(error)}</div>' if error else '')}
<section class="summary">
  <div class="metric"><span>Users</span><strong>{total}</strong></div>
  <div class="metric"><span>Online</span><strong>{online}</strong></div>
  <div class="metric"><span>Expiring Soon</span><strong>{expiring}</strong></div>
  <div class="metric"><span>Expired</span><strong>{expired}</strong></div>
</section>
<section class="panel"><h2>Add User</h2><form method="post" action="{PREFIX}/add" class="grid"><input name="username" placeholder="username" required pattern="[A-Za-z0-9_-]+"><input name="days" type="number" min="1" placeholder="days" required><button>Add</button></form></section>
{''.join(rows) if rows else '<section class="panel empty">No users yet.</section>'}
"""
        self.send_html(page("VLESS Web Panel", body))

    def send_html(self, html_body):
        data = html_body.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


if __name__ == "__main__":
    if not PASSWORD:
        raise SystemExit("WEB_PANEL_PASSWORD is required")
    ThreadingHTTPServer(("127.0.0.1", PORT), App).serve_forever()

PYEOF
chmod 755 "$APP"

cat > "$SERVICE" <<EOF
[Unit]
Description=VLESS Web Panel
After=network.target

[Service]
Type=simple
EnvironmentFile=$ENV_FILE
ExecStart=/usr/bin/python3 $APP
Restart=on-failure
RestartSec=2
User=root

[Install]
WantedBy=multi-user.target
EOF

site=""
for link in /etc/nginx/sites-enabled/*; do
    [[ -e "$link" ]] || continue
    target=$(readlink -f "$link" || true)
    [[ -n "$target" && -f "$target" ]] || continue
    if grep -q "server_name ${VPS_DOMAIN}" "$target" 2>/dev/null; then
        site="$target"
        break
    fi
done
[[ -n "$site" ]] || site=$(readlink -f /etc/nginx/sites-enabled/* 2>/dev/null | head -n1 || true)
[[ -n "$site" && -f "$site" ]] || { echo "Could not find active nginx site." >&2; exit 1; }

python3 - "$site" "$WEB_PANEL_PORT" "$WEB_PANEL_PATH" <<'PYEOF'
import re
import sys
path, port, panel_path = sys.argv[1], sys.argv[2], sys.argv[3]
panel_path = "/" + panel_path.strip("/") + "/"
panel_exact = panel_path.rstrip("/")
with open(path) as f:
    text = f.read()
block = f'''    # VLESS_WEB_PANEL_START
    location = {panel_exact} {{ return 301 {panel_path}; }}
    location {panel_path} {{
        proxy_pass http://127.0.0.1:{port}{panel_path};
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }}
    # VLESS_WEB_PANEL_END
'''
pattern = re.compile(r'    # VLESS_WEB_PANEL_START\n.*?    # VLESS_WEB_PANEL_END\n', re.S)
if pattern.search(text):
    text = pattern.sub(block, text)
else:
    marker = '\n    location / {'
    idx = text.rfind(marker)
    if idx == -1:
        idx = text.rfind('\n}')
    if idx == -1:
        raise SystemExit('Could not locate insertion point in nginx site')
    text = text[:idx] + '\n' + block + text[idx:]
with open(path, 'w') as f:
    f.write(text)
PYEOF

systemctl daemon-reload
systemctl enable --now vless-web-panel
nginx -t
systemctl reload nginx

echo "Web panel installed"
echo "URL: https://${VPS_DOMAIN}${WEB_PANEL_PATH}"
echo "User: ${WEB_PANEL_USER}"
echo "Password: ${WEB_PANEL_PASSWORD}"
