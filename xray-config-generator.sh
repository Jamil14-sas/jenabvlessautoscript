#!/bin/bash

# =============================================
# VLESS WebSocket Manager — Interactive TUI
# =============================================

# ─── Colors / ANSI ───────────────────────────
RED='\e[31m'
GREEN='\e[32m'
YELLOW='\e[33m'
BLUE='\e[34m'
CYAN='\e[36m'
DIM='\e[2m'
INV='\e[7m'
BOLD='\e[1m'
NC='\e[0m'

CONF="/etc/xray/menu.conf"
USERDB="/etc/xray/vless-users.db"
XRAY_CONFIG="/usr/local/etc/xray/config.json"
TLS_PORT="443"
CONFIG_EXPORT_DIR="/home/admin/xray-configs"
NTLS_PORT="80"
BAR='━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'

require_valid_username() {
    [[ "$1" =~ ^[A-Za-z0-9_-]+$ ]]
}

# ─── Bootstrap ───────────────────────────────
load_config() {
    if [[ -f "$CONF" ]]; then
        # shellcheck disable=SC1091
        # shellcheck source=/etc/xray/menu.conf
        source "$CONF"
    else
        printf '\e[?25h'
        echo -e "${RED}  Error: Not installed. Run install.sh first.${NC}"
        exit 1
    fi
}

init_db() {
    mkdir -p /etc/xray
    [[ ! -f "$USERDB" ]] && touch "$USERDB"
}

# ─── Xray Config Sync ────────────────────────
# Rebuilds the clients array on every VLESS inbound from $USERDB and writes
# config.json atomically. Idempotent — safe to call after any DB mutation.
sync_config() {
    python3 - "$USERDB" "$XRAY_CONFIG" <<'PYEOF'
import json, os, sys
import grp
db_path, cfg_path = sys.argv[1], sys.argv[2]

clients = []
try:
    with open(db_path) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            parts = line.split(':', 2)
            if len(parts) != 3:
                continue
            user, uuid, _expiry = parts
            clients.append({"id": uuid, "email": user})
except FileNotFoundError:
    pass

with open(cfg_path) as f:
    cfg = json.load(f)

for ib in cfg.get('inbounds', []):
    if ib.get('protocol') == 'vless':
        ib.setdefault('settings', {})
        ib['settings']['clients'] = clients

tmp = cfg_path + '.tmp'
with open(tmp, 'w') as f:
    json.dump(cfg, f, indent=2)
os.replace(tmp, cfg_path)
try:
    os.chown(cfg_path, 0, grp.getgrnam('nogroup').gr_gid)
except Exception:
    pass
os.chmod(cfg_path, 0o640)
PYEOF
}

# Apply current config.json to running xray. Tries the gRPC API (rmi + adi)
# to swap VLESS inbounds without a full restart; falls back to systemctl
# restart if the API path fails (e.g. older install without API service).
xray_apply() {
    local api_addr="127.0.0.1:${XRAY_API_PORT:-10085}"
    local tmp
    tmp=$(mktemp --suffix=.json) || { systemctl restart xray 2>/dev/null; return; }

    python3 - "$XRAY_CONFIG" "$tmp" <<'PYEOF' 2>/dev/null
import json, sys
with open(sys.argv[1]) as f:
    cfg = json.load(f)
inbounds = [ib for ib in cfg.get('inbounds', []) if ib.get('protocol') == 'vless']
with open(sys.argv[2], 'w') as f:
    json.dump(inbounds, f)
PYEOF

    if [[ ! -s "$tmp" ]]; then
        rm -f "$tmp"
        systemctl restart xray 2>/dev/null
        return
    fi

    if xray api rmi -s "$api_addr" vless-tls-in vless-ntls-in >/dev/null 2>&1 \
       && xray api adi -s "$api_addr" "$tmp" >/dev/null 2>&1; then
        rm -f "$tmp"
        return
    fi

    rm -f "$tmp"
    systemctl restart xray 2>/dev/null
}

# ─── Auto Expire Cleanup ─────────────────────
auto_cleanup() {
    [[ ! -s "$USERDB" ]] && return
    local removed=0
    local tmp
    tmp=$(mktemp)
    while IFS=: read -r user uuid expiry; do
        if [[ $(days_remaining "$expiry") -lt 0 ]]; then
            (( removed++ ))
        else
            echo "${user}:${uuid}:${expiry}" >> "$tmp"
        fi
    done < "$USERDB"
    mv "$tmp" "$USERDB"
    if [[ "$removed" -gt 0 ]]; then
        sync_config
        xray_apply
        MSG="Auto-cleanup: removed ${removed} expired user(s)"
        MSG_COLOR="$YELLOW"
    fi
}

# ─── Helpers ─────────────────────────────────
gen_uuid()  { cat /proc/sys/kernel/random/uuid; }
get_ip()    { curl -4 -s --max-time 2 ifconfig.me 2>/dev/null || echo "N/A"; }
get_expiry(){ date -d "+$1 days" +%Y-%m-%d; }

days_remaining() {
    local ts
    ts=$(date -d "$1" +%s 2>/dev/null) || { echo 0; return; }
    echo $(( (ts - $(date +%s)) / 86400 ))
}

dot() {
    [[ "$1" == "active" ]] && printf '%b●%b' "$GREEN" "$NC" || printf '%b●%b' "$RED" "$NC"
}

# ─── URI Generator ───────────────────────────
gen_tls_uri() {
    # shellcheck disable=SC2153
    echo "vless://$1@${VPS_DOMAIN}:${TLS_PORT}?security=tls&type=ws&path=$(python3 -c "import urllib.parse; print(urllib.parse.quote('${TLS_PATH}'))")&host=${VPS_DOMAIN}#$2-TLS-${3}d"
}

gen_ntls_uri() {
    # shellcheck disable=SC2153
    echo "vless://$1@${VPS_DOMAIN}:${NTLS_PORT}?security=none&type=ws&path=$(python3 -c "import urllib.parse; print(urllib.parse.quote('${NTLS_PATH}'))")&host=${VPS_DOMAIN}#$2-NTLS-${3}d"
}

print_vless_uri_block() {
    local label=$1 uri=$2
    echo -e "  ${YELLOW}${label}${NC} ${DIM}(copy the next line)${NC}"
    echo "$uri"
    echo ""
}

print_vless_configs() {
    local tls=$1 ntls=$2
    echo -e "  ${BOLD}VLESS CONFIGS${NC}"
    echo ""
    print_vless_uri_block "TLS :443" "$tls"
    print_vless_uri_block "Non-TLS :80" "$ntls"
}

write_account_config_file() {
    local user=$1 uuid=$2 expiry=$3 rem=$4 tls=$5 ntls=$6
    local file
    mkdir -p "$CONFIG_EXPORT_DIR" || return 1
    file="$CONFIG_EXPORT_DIR/$user-vless.txt"
    {
        echo "Username : $user"
        echo "UUID     : $uuid"
        echo "Expiry   : $expiry"
        echo "Remaining: $rem days"
        echo ""
        echo "TLS :443"
        echo "$tls"
        echo ""
        echo "Non-TLS :80"
        echo "$ntls"
    } > "$file" || return 1
    echo "$file"
}

show_saved_config_file() {
    local file=$1
    clear_screen
    echo -e "${BLUE}${BAR}${NC}"
    echo -e " ${GREEN}${BOLD}CONFIG SAVED${NC}"
    echo -e "${BLUE}${BAR}${NC}"
    echo "  $file"
    echo ""
    cat "$file" 2>/dev/null
    echo -e "${BLUE}${BAR}${NC}"
    pause_any_key
}

show_qr_for_uri() {
    local title=$1 uri=$2
    if ! command -v qrencode >/dev/null 2>&1; then
        set_msg "qrencode not installed. Install it with: apt install qrencode" "$YELLOW"
        return
    fi
    clear_screen
    echo -e "${BLUE}${BAR}${NC}"
    echo -e " ${CYAN}${BOLD}QR CODE${NC} · $title"
    echo -e "${BLUE}${BAR}${NC}"
    echo ""
    qrencode -t ANSIUTF8 "$uri"
    echo ""
    echo "$uri"
    echo -e "${BLUE}${BAR}${NC}"
    pause_any_key
}

choose_vless_qr() {
    local tls=$1 ntls=$2
    clear_screen
    echo -e "${BLUE}${BAR}${NC}"
    echo -e " ${CYAN}${BOLD}SHOW QR${NC}"
    echo -e "${BLUE}${BAR}${NC}"
    echo ""
    echo -e "   ${YELLOW}[1]${NC} TLS :443"
    echo -e "   ${YELLOW}[2]${NC} Non-TLS :80"
    echo ""
    echo -e "${BLUE}${BAR}${NC}"
    echo -ne " Select config, or any other key to cancel: "
    read_key
    case "$KEY" in
        1) show_qr_for_uri "TLS :443" "$tls" ;;
        2) show_qr_for_uri "Non-TLS :80" "$ntls" ;;
        *) set_msg "QR cancelled" "$YELLOW" ;;
    esac
}

# ─── User CRUD (prompt-free cores) ───────────
# All UI lives in the TUI layer below. These do the work only.

user_add_core() {
    local username=$1 days=$2
    local uuid expiry
    require_valid_username "$username" || return 1
    uuid=$(gen_uuid)
    expiry=$(get_expiry "$days")
    echo "${username}:${uuid}:${expiry}" >> "$USERDB"
    sync_config
    xray_apply
    # Return uuid|expiry to caller
    echo "${uuid}|${expiry}"
}

user_del_core() {
    local username=$1
    require_valid_username "$username" || return 1
    awk -F: -v username="$username" '$1 != username' "$USERDB" > "${USERDB}.tmp"
    mv "${USERDB}.tmp" "$USERDB"
    sync_config
    xray_apply
}

user_renew_core() {
    local username=$1 days=$2
    local uuid new_expiry
    require_valid_username "$username" || return 1
    uuid=$(awk -F: -v username="$username" '$1 == username { print $2; exit }' "$USERDB")
    [[ -n "$uuid" ]] || return 1
    new_expiry=$(get_expiry "$days")
    awk -F: -v username="$username" -v uuid="$uuid" -v expiry="$new_expiry" '
        BEGIN { OFS=":" }
        $1 == username { print username, uuid, expiry; next }
        { print $0 }
    ' "$USERDB" > "${USERDB}.tmp"
    mv "${USERDB}.tmp" "$USERDB"
    # Renew touches DB only; Xray has no expiry concept so no sync/apply needed.
    echo "${uuid}|${new_expiry}"
}

# ─── TUI Infrastructure ──────────────────────
hide_cursor()  { printf '\e[?25l'; }
show_cursor()  { printf '\e[?25h'; }
clear_screen() { printf '\e[H\e[J'; }
reset_term()   { printf '\e[0m'; }
cleanup_term() { show_cursor; reset_term; }
trap cleanup_term EXIT

# Read one keypress into $KEY. Handles 3-byte ESC sequences (arrow keys, etc.)
# by reading up to 2 follow-up bytes within a 50ms window.
read_key() {
    local k rest
    IFS= read -rsn1 k
    if [[ $k == $'\e' ]]; then
        IFS= read -rsn2 -t 0.05 rest 2>/dev/null
        k="$k$rest"
    fi
    KEY=$k
}

pause_any_key() {
    echo ""
    echo -ne "${DIM}  Press any key to continue...${NC}"
    read_key
}

# ─── State ───────────────────────────────────
declare -a USR_NAMES USR_UUIDS USR_EXPIRY USR_REMAIN
SEL=0
FILTER=""
MODE="list"
MSG=""
MSG_COLOR=""

set_msg()   { MSG=$1; MSG_COLOR=${2:-$GREEN}; }
clear_msg() { MSG=""; }

load_users() {
    USR_NAMES=(); USR_UUIDS=(); USR_EXPIRY=(); USR_REMAIN=()
    [[ ! -s "$USERDB" ]] && return
    local u id ex
    while IFS=: read -r u id ex; do
        [[ -z "$u" ]] && continue
        USR_NAMES+=("$u")
        USR_UUIDS+=("$id")
        USR_EXPIRY+=("$ex")
        USR_REMAIN+=("$(days_remaining "$ex")")
    done < "$USERDB"
}

# Prefer Xray per-user online stats when available. Fall back to recent
# access-log activity because some builds expose inbound traffic stats only.
online_users_count() {
    local api_addr="127.0.0.1:${XRAY_API_PORT:-10085}"
    local log=/var/log/xray/access.log
    local raw count

    raw=$(xray api statsquery -s "$api_addr" -pattern 'user>>>.*>>>online' 2>/dev/null || true)
    if [[ -n "$raw" ]]; then
        count=$(XRAY_STATS_RAW="$raw" python3 - <<'PYEOF'
import json
import os

raw = os.environ.get("XRAY_STATS_RAW", "")
try:
    data = json.loads(raw)
except Exception:
    print(0)
    raise SystemExit(0)

count = 0
for item in data.get("stat", []):
    name = item.get("name", "")
    if not (name.startswith("user>>>") and name.endswith(">>>online")):
        continue
    try:
        value = int(item.get("value") or 0)
    except Exception:
        value = 0
    if value > 0:
        count += 1
print(count)
PYEOF
)
        if [[ "${count:-0}" -gt 0 ]]; then
            echo "$count"
            return
        fi
    fi

    [[ -r "$log" ]] || { echo 0; return; }
    count=$(python3 - "$log" <<'PYEOF'
import datetime as dt
import re
import sys

log_path = sys.argv[1]
cutoff = dt.datetime.now() - dt.timedelta(seconds=60)
seen = set()
line_re = re.compile(r'^(\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2})\.\d+ .* email: (\S+)')
try:
    with open(log_path, 'rb') as fh:
        fh.seek(0, 2)
        pos = fh.tell()
        chunks = []
        while pos > 0 and len(chunks) < 64:
            size = min(4096, pos)
            pos -= size
            fh.seek(pos)
            chunks.append(fh.read(size))
        data = b''.join(reversed(chunks)).decode('utf-8', 'replace')
except OSError:
    print(0)
    raise SystemExit(0)

for line in data.splitlines():
    match = line_re.match(line)
    if not match:
        continue
    try:
        when = dt.datetime.strptime(match.group(1), '%Y/%m/%d %H:%M:%S')
    except ValueError:
        continue
    if when >= cutoff:
        seen.add(match.group(2))
print(len(seen))
PYEOF
)
    echo "${count:-0}"
}

# Echo space-separated DB indices of users matching $FILTER (case-insensitive substring).
filtered_indices() {
    local i out=""
    for i in "${!USR_NAMES[@]}"; do
        if [[ -z "$FILTER" ]] || [[ "${USR_NAMES[$i],,}" == *"${FILTER,,}"* ]]; then
            out+=" $i"
        fi
    done
    echo "$out"
}

# ─── Renderers ───────────────────────────────
render_header() {
    local n=${#USR_NAMES[@]}
    local soon=0 r
    for r in "${USR_REMAIN[@]}"; do
        [[ "$r" -ge 0 && "$r" -le 3 ]] && (( soon++ ))
    done
    local xs ns
    xs=$(systemctl is-active xray 2>/dev/null)
    ns=$(systemctl is-active nginx 2>/dev/null)

    echo -e "${BLUE}${BAR}${NC}"
    echo -e " ${CYAN}${BOLD}VLESS${NC} · ${GREEN}${VPS_DOMAIN}${NC} · $(dot "$xs") xray  $(dot "$ns") nginx"
    echo -e "${BLUE}${BAR}${NC}"

    local soon_disp="${DIM}${soon} expiring soon${NC}"
    [[ "$soon" -gt 0 ]] && soon_disp="${YELLOW}${soon} expiring soon${NC}"

    local filter_disp="${DIM}—${NC}"
    [[ -n "$FILTER" ]] && filter_disp="${YELLOW}${FILTER}${NC}"
    [[ "$MODE" == "filter" ]] && filter_disp="${YELLOW}${FILTER}${INV} ${NC}"

    echo -e " ${n} users  ·  ${soon_disp}  ·  filter: ${filter_disp}"

    if [[ -n "$MSG" ]]; then
        echo -e " ${MSG_COLOR}${MSG}${NC}"
    fi
    echo ""
}

render_rows() {
    printf "   ${DIM}%-18s %-14s %s${NC}\n" "USERNAME" "EXPIRY" "REMAINING"

    local visible
    read -r -a visible <<< "$(filtered_indices)"
    local total=${#visible[@]}

    if [[ "$total" -eq 0 ]]; then
        if [[ -n "$FILTER" ]]; then
            echo -e "   ${DIM}(no users match filter)${NC}"
        else
            echo -e "   ${DIM}(no users yet — press 'a' to add)${NC}"
        fi
        SEL=0
        return
    fi

    [[ "$SEL" -ge "$total" ]] && SEL=$((total - 1))
    [[ "$SEL" -lt 0 ]] && SEL=0

    local pos i u ex rem color label
    for pos in "${!visible[@]}"; do
        i=${visible[$pos]}
        u=${USR_NAMES[$i]}
        ex=${USR_EXPIRY[$i]}
        rem=${USR_REMAIN[$i]}
        color=$GREEN
        label="${rem} days"
        if [[ "$rem" -lt 0 ]]; then
            color=$RED; label="expired"
        elif [[ "$rem" -le 3 ]]; then
            color=$YELLOW; label="⚠ ${rem} day(s)"
        fi
        if [[ "$pos" -eq "$SEL" && "$MODE" != "filter" ]]; then
            printf " ${YELLOW}▸${NC} ${INV}%-18s %-14s %-14s${NC}\n" "$u" "$ex" "$label"
        else
            printf "   %-18s %-14s ${color}%s${NC}\n" "$u" "$ex" "$label"
        fi
    done
}

render_footer() {
    echo ""
    echo -e "${BLUE}${BAR}${NC}"
    case "$MODE" in
        list)
            echo -e " ${DIM}↑↓${NC} nav  ${DIM}⏎${NC} view  ${DIM}a${NC} add  ${DIM}d${NC} del  ${DIM}r${NC} renew  ${DIM}/${NC} filter"
            echo -e " ${DIM}o${NC} online  ${DIM}t${NC} traffic  ${DIM}q${NC} back  ${DIM}?${NC} help"
            ;;
        filter)
            echo -e " ${CYAN}filter mode${NC}  ·  type to refine  ·  ${DIM}Esc${NC} clear  ·  ${DIM}⏎${NC} keep"
            ;;
    esac
}

render() {
    clear_screen
    render_header
    render_rows
    render_footer
}

# ─── Modal: Add User ─────────────────────────
modal_header() {
    clear_screen
    echo -e "${BLUE}${BAR}${NC}"
    echo -e " ${CYAN}${BOLD}$1${NC}"
    echo -e "${BLUE}${BAR}${NC}"
    echo ""
}

prompt_add() {
    show_cursor
    modal_header "ADD USER"
    local username days
    read -e -r -p "  Username : " username
    if [[ -z "$username" ]]; then set_msg "Add cancelled" "$YELLOW"; hide_cursor; return; fi
    if ! [[ "$username" =~ ^[A-Za-z0-9_-]+$ ]]; then
        set_msg "Username must be A-Z a-z 0-9 _ - only" "$RED"; hide_cursor; return
    fi
    if grep -q "^${username}:" "$USERDB" 2>/dev/null; then
        set_msg "Username '${username}' already exists" "$RED"; hide_cursor; return
    fi
    read -e -r -p "  Days     : " days
    if [[ -z "$days" ]] || ! [[ "$days" =~ ^[0-9]+$ ]]; then
        set_msg "Days must be a positive number" "$RED"; hide_cursor; return
    fi

    local result uuid expiry
    result=$(user_add_core "$username" "$days")
    uuid=${result%|*}
    expiry=${result#*|}
    show_account_result "ACCOUNT CREATED" "$username" "$uuid" "$expiry" "$days"
    load_users
    set_msg "Added '${username}' (expires ${expiry})" "$GREEN"
    hide_cursor
}

show_account_result() {
    local title=$1 user=$2 uuid=$3 expiry=$4 days=$5
    local tls ntls
    tls=$(gen_tls_uri "$uuid" "$user" "$days")
    ntls=$(gen_ntls_uri "$uuid" "$user" "$days")
    clear_screen
    echo -e "${BLUE}${BAR}${NC}"
    echo -e " ${GREEN}✓ ${title}${NC}"
    echo -e "${BLUE}${BAR}${NC}"
    echo -e "  Username : ${GREEN}${user}${NC}"
    echo -e "  UUID     : ${GREEN}${uuid}${NC}"
    echo -e "  Expiry   : ${GREEN}${expiry}${NC}"
    echo ""
    print_vless_configs "$tls" "$ntls"
    echo -e "${BLUE}${BAR}${NC}"
    pause_any_key
}

# ─── Modal: Renew ────────────────────────────
prompt_renew() {
    local visible
    read -r -a visible <<< "$(filtered_indices)"
    [[ ${#visible[@]} -eq 0 ]] && { set_msg "No user to renew" "$YELLOW"; return; }
    local i=${visible[$SEL]}
    local username=${USR_NAMES[$i]} uuid=${USR_UUIDS[$i]}

    show_cursor
    modal_header "RENEW · ${username}"
    local days
    read -e -r -p "  New days : " days
    if [[ -z "$days" ]]; then set_msg "Renew cancelled" "$YELLOW"; hide_cursor; return; fi
    if ! [[ "$days" =~ ^[0-9]+$ ]]; then set_msg "Days must be a number" "$RED"; hide_cursor; return; fi

    local result new_expiry
    result=$(user_renew_core "$username" "$days")
    new_expiry=${result#*|}
    show_account_result "ACCOUNT RENEWED" "$username" "$uuid" "$new_expiry" "$days"
    load_users
    set_msg "Renewed '${username}' → ${new_expiry}" "$GREEN"
    hide_cursor
}

# ─── Modal: Delete (single keypress y/N) ─────
confirm_delete() {
    local visible
    read -r -a visible <<< "$(filtered_indices)"
    [[ ${#visible[@]} -eq 0 ]] && { set_msg "No user to delete" "$YELLOW"; return; }
    local i=${visible[$SEL]}
    local username=${USR_NAMES[$i]}

    render
    echo ""
    echo -ne " ${RED}Delete '${username}'?${NC}  ${YELLOW}[y]${NC}es  ${YELLOW}[n]${NC}o : "
    read_key
    case "$KEY" in
        y|Y)
            user_del_core "$username"
            load_users
            set_msg "Deleted '${username}'" "$GREEN"
            ;;
        *)
            set_msg "Delete cancelled" "$YELLOW"
            ;;
    esac
}

# ─── Modal: Detail View ──────────────────────
view_detail() {
    local visible
    read -r -a visible <<< "$(filtered_indices)"
    [[ ${#visible[@]} -eq 0 ]] && return
    local i=${visible[$SEL]}
    local username=${USR_NAMES[$i]} uuid=${USR_UUIDS[$i]} expiry=${USR_EXPIRY[$i]} rem=${USR_REMAIN[$i]}
    local color=$GREEN
    [[ "$rem" -le 3 ]] && color=$YELLOW
    [[ "$rem" -lt 0 ]] && color=$RED
    local tls ntls
    tls=$(gen_tls_uri "$uuid" "$username" "$rem")
    ntls=$(gen_ntls_uri "$uuid" "$username" "$rem")

    clear_screen
    echo -e "${BLUE}${BAR}${NC}"
    echo -e " ${CYAN}${BOLD}USER${NC} · ${GREEN}${username}${NC}"
    echo -e "${BLUE}${BAR}${NC}"
    echo -e "  UUID      : ${GREEN}${uuid}${NC}"
    echo -e "  Expiry    : ${color}${expiry}${NC}"
    echo -e "  Remaining : ${color}${rem} days${NC}"
    echo ""
    print_vless_configs "$tls" "$ntls"
    echo -e "${BLUE}${BAR}${NC}"
    echo -e " ${DIM}c${NC} copy file  ${DIM}q${NC} QR  ${DIM}r${NC} renew  ${DIM}d${NC} delete  ${DIM}any${NC} back"
    read_key
    case "$KEY" in
        c|C)
            local file
            if file=$(write_account_config_file "$username" "$uuid" "$expiry" "$rem" "$tls" "$ntls"); then
                show_saved_config_file "$file"
            else
                set_msg "Failed to save config file" "$RED"
            fi
            ;;
        q|Q) choose_vless_qr "$tls" "$ntls" ;;
        r|R) prompt_renew ;;
        d|D) confirm_delete ;;
    esac
}


format_bytes() {
    local bytes=${1:-0}
    python3 - "$bytes" <<'PYEOF'
import sys
try:
    value = float(sys.argv[1] or 0)
except Exception:
    value = 0.0
units = ["B", "KB", "MB", "GB", "TB"]
idx = 0
while value >= 1024 and idx < len(units) - 1:
    value /= 1024
    idx += 1
if idx == 0:
    print(f"{int(value)} {units[idx]}")
else:
    print(f"{value:.2f} {units[idx]}")
PYEOF
}

show_recent_online() {
    local log=/var/log/xray/access.log
    clear_screen
    echo -e "${BLUE}${BAR}${NC}"
    echo -e " ${CYAN}${BOLD}RECENT ONLINE${NC} · ${GREEN}last 60 seconds${NC}"
    echo -e "${BLUE}${BAR}${NC}"

    if [[ ! -r "$log" ]]; then
        echo -e " ${YELLOW}Access log is not readable.${NC}"
        echo -e "${BLUE}${BAR}${NC}"
        pause_any_key
        return
    fi

    python3 - "$log" <<'PYEOF'
import datetime as dt
import re
import sys

log_path = sys.argv[1]
now = dt.datetime.now()
cutoff = now - dt.timedelta(seconds=60)
seen = {}
line_re = re.compile(r'^(\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2})\.\d+ .* email: (\S+)')
try:
    with open(log_path, 'rb') as fh:
        fh.seek(0, 2)
        pos = fh.tell()
        chunks = []
        while pos > 0 and len(chunks) < 64:
            size = min(4096, pos)
            pos -= size
            fh.seek(pos)
            chunks.append(fh.read(size))
        data = b''.join(reversed(chunks)).decode('utf-8', 'replace')
except OSError:
    print('   (unable to read access log)')
    raise SystemExit(0)

for line in data.splitlines():
    match = line_re.match(line)
    if not match:
        continue
    try:
        when = dt.datetime.strptime(match.group(1), '%Y/%m/%d %H:%M:%S')
    except ValueError:
        continue
    if when >= cutoff:
        user = match.group(2)
        if user not in seen or when > seen[user]:
            seen[user] = when

if not seen:
    print('   (no users active in the last 60 seconds)')
else:
    print('   USERNAME             LAST SEEN')
    for user, when in sorted(seen.items(), key=lambda item: item[1], reverse=True):
        ago = max(0, int((now - when).total_seconds()))
        print(f'   {user:<20} {ago:>3}s ago')
PYEOF
    echo -e "${BLUE}${BAR}${NC}"
    pause_any_key
}

show_traffic_usage() {
    local api_addr="127.0.0.1:${XRAY_API_PORT:-10085}"
    local raw
    clear_screen
    echo -e "${BLUE}${BAR}${NC}"
    echo -e " ${CYAN}${BOLD}TRAFFIC USAGE${NC} · ${GREEN}per user${NC}"
    echo -e "${BLUE}${BAR}${NC}"

    raw=$(xray api statsquery -s "$api_addr" -pattern 'user>>>.*>>>traffic' 2>/dev/null || true)
    if [[ -z "$raw" ]]; then
        echo -e " ${YELLOW}Xray stats API did not return user traffic data.${NC}"
        echo -e "${BLUE}${BAR}${NC}"
        pause_any_key
        return
    fi

    XRAY_STATS_RAW="$raw" python3 - <<'PYEOF'
import json
import os

raw = os.environ.get('XRAY_STATS_RAW', '')
try:
    data = json.loads(raw)
except Exception:
    print('   (unable to parse Xray stats output)')
    raise SystemExit(0)

usage = {}
for item in data.get('stat', []):
    name = item.get('name', '')
    parts = name.split('>>>')
    if len(parts) != 4 or parts[0] != 'user' or parts[2] != 'traffic':
        continue
    user = parts[1]
    direction = parts[3]
    try:
        value = int(item.get('value') or 0)
    except Exception:
        value = 0
    usage.setdefault(user, {'uplink': 0, 'downlink': 0})[direction] = value

def fmt(value):
    value = float(value or 0)
    units = ['B', 'KB', 'MB', 'GB', 'TB']
    idx = 0
    while value >= 1024 and idx < len(units) - 1:
        value /= 1024
        idx += 1
    return f'{int(value)} {units[idx]}' if idx == 0 else f'{value:.2f} {units[idx]}'

if not usage:
    print('   (no per-user traffic stats available yet)')
else:
    print('   USERNAME             UPLOAD       DOWNLOAD     TOTAL')
    for user, values in sorted(usage.items()):
        up = values.get('uplink', 0)
        down = values.get('downlink', 0)
        print(f'   {user:<20} {fmt(up):>10}  {fmt(down):>10}  {fmt(up + down):>10}')
PYEOF
    echo -e "${BLUE}${BAR}${NC}"
    echo -e " ${DIM}Stats reset when Xray restarts unless persistent stats are configured.${NC}"
    pause_any_key
}

# ─── Help Overlay ────────────────────────────
show_help() {
    clear_screen
    echo -e "${BLUE}${BAR}${NC}"
    echo -e " ${CYAN}${BOLD}KEYBINDINGS${NC}"
    echo -e "${BLUE}${BAR}${NC}"
    echo -e " ${YELLOW}Navigation${NC}"
    echo -e "   ↑↓ or k/j         move cursor"
    echo -e "   g / G             first / last"
    echo -e "   /                 start filter"
    echo -e "   Esc               clear filter"
    echo ""
    echo -e " ${YELLOW}User actions${NC} (operate on selected row)"
    echo -e "   ⏎                 view details + URIs"
    echo -e "   a                 add new user"
    echo -e "   d                 delete"
    echo -e "   r                 renew"
    echo -e "   c                 save selected config to file"
    echo -e "   q                 show QR for selected config"
    echo -e "   o                 recent online users"
    echo -e "   t                 traffic usage"
    echo ""
    echo -e " ${YELLOW}Other${NC}"
    echo -e "   q                 back to main menu"
    echo -e "   ?                 this help"
    echo -e "${BLUE}${BAR}${NC}"
    pause_any_key
}

# ─── System Flows ────────────────────────────
restart_xray_flow() {
    set_msg "Restarting xray..." "$CYAN"
    render
    if systemctl restart xray 2>/dev/null; then
        set_msg "✓ xray restarted" "$GREEN"
    else
        set_msg "✗ xray restart failed" "$RED"
    fi
}

service_status_line() {
    local service=$1 label=$2 state color
    state=$(systemctl is-active "$service" 2>/dev/null || true)
    case "$state" in
        active) color=$GREEN ;;
        failed|inactive) color=$RED ;;
        *) color=$YELLOW ;;
    esac
    printf "  %-12s : ${color}%s${NC}\n" "$label" "${state:-unknown}"
}

port_status_line() {
    local label=$1 port=$2 color=$RED state="closed"
    if command -v ss >/dev/null 2>&1 \
       && ss -ltn 2>/dev/null | awk -v p=":${port}" '$4 ~ p "$" { found=1 } END { exit !found }'; then
        color=$GREEN
        state="listening"
    fi
    printf "  %-12s : ${color}%s${NC} ${DIM}:%s${NC}\n" "$label" "$state" "$port"
}

cert_status_line() {
    local cert="/etc/letsencrypt/live/${VPS_DOMAIN}/fullchain.pem"
    local end end_ts now days color
    if [[ ! -r "$cert" ]]; then
        echo -e "  TLS cert     : ${RED}missing${NC}"
        return
    fi
    if ! command -v openssl >/dev/null 2>&1; then
        echo -e "  TLS cert     : ${YELLOW}installed, openssl missing${NC}"
        return
    fi
    end=$(openssl x509 -enddate -noout -in "$cert" 2>/dev/null | cut -d= -f2-)
    end_ts=$(date -d "$end" +%s 2>/dev/null) || { echo -e "  TLS cert     : ${YELLOW}unable to read expiry${NC}"; return; }
    now=$(date +%s)
    days=$(( (end_ts - now) / 86400 ))
    color=$GREEN
    [[ "$days" -lt 30 ]] && color=$YELLOW
    [[ "$days" -lt 7 ]] && color=$RED
    echo -e "  TLS cert     : ${color}${days} day(s) left${NC} ${DIM}${end}${NC}"
}

config_status_line() {
    local label=$1 ok_cmd=$2
    if eval "$ok_cmd" >/dev/null 2>&1; then
        printf "  %-12s : ${GREEN}ok${NC}\n" "$label"
    else
        printf "  %-12s : ${RED}check failed${NC}\n" "$label"
    fi
}

resource_status_lines() {
    local load disk mem
    load=$(awk '{print $1" "$2" "$3}' /proc/loadavg 2>/dev/null)
    disk=$(df -h / 2>/dev/null | awk 'NR==2 {print $3 "/" $2 " used (" $5 ")"}')
    mem=$(free -h 2>/dev/null | awk '/^Mem:/ {print $3 "/" $2 " used"}')
    echo -e "  Load        : ${CYAN}${load:-unknown}${NC}"
    echo -e "  Memory      : ${CYAN}${mem:-unknown}${NC}"
    echo -e "  Disk        : ${CYAN}${disk:-unknown}${NC}"
}

recent_error_lines() {
    local shown=0
    if command -v journalctl >/dev/null 2>&1; then
        journalctl -u xray -p warning..alert -n 3 --no-pager 2>/dev/null | sed 's/^/    /'
        shown=1
    elif [[ -r /var/log/xray/error.log ]]; then
        tail -n 3 /var/log/xray/error.log 2>/dev/null | sed 's/^/    /'
        shown=1
    fi
    [[ "$shown" -eq 0 ]] && echo -e "    ${DIM}(no readable error source)${NC}"
}

system_health_flow() {
    clear_screen
    echo -e "${BLUE}${BAR}${NC}"
    echo -e " ${CYAN}${BOLD}SYSTEM HEALTH${NC} · ${GREEN}${VPS_DOMAIN}${NC}"
    echo -e "${BLUE}${BAR}${NC}"
    echo ""

    echo -e " ${YELLOW}Services${NC}"
    service_status_line xray Xray
    service_status_line nginx Nginx
    service_status_line fail2ban Fail2ban
    if command -v ufw >/dev/null 2>&1; then
        local ufw_state
        ufw_state=$(ufw status 2>/dev/null | awk 'NR==1 {print $2}')
        echo -e "  UFW         : ${CYAN}${ufw_state:-unknown}${NC}"
    else
        echo -e "  UFW         : ${YELLOW}not installed${NC}"
    fi

    echo ""
    echo -e " ${YELLOW}Ports${NC}"
    port_status_line HTTP 80
    port_status_line HTTPS 443
    port_status_line Xray-TLS "${XRAY_TLS_PORT:-10000}"
    port_status_line Xray-NTLS "${XRAY_NTLS_PORT:-10001}"
    port_status_line Xray-API "${XRAY_API_PORT:-10085}"

    echo ""
    echo -e " ${YELLOW}Certificate${NC}"
    cert_status_line

    echo ""
    echo -e " ${YELLOW}Config${NC}"
    config_status_line "Xray JSON" "python3 -m json.tool \"$XRAY_CONFIG\""
    config_status_line "nginx" "nginx -t"

    echo ""
    echo -e " ${YELLOW}Resources${NC}"
    resource_status_lines

    echo ""
    echo -e " ${YELLOW}Recent Xray warnings${NC}"
    recent_error_lines
    echo -e "${BLUE}${BAR}${NC}"
    pause_any_key
}

# Render /etc/nginx/sites-available/vless for the given domain + paths.
# Keep in sync with the inline nginx template in install.sh.
render_nginx_vhost() {
    local domain=$1 tls_path=$2 ntls_path=$3
    local tls_port=${XRAY_TLS_PORT:-10000}
    local ntls_port=${XRAY_NTLS_PORT:-10001}
    local cert="/etc/letsencrypt/live/${domain}/fullchain.pem"
    local key="/etc/letsencrypt/live/${domain}/privkey.pem"
    cat > /etc/nginx/sites-available/vless <<EOF
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name ${domain};
    root /var/www/html;

    location /.well-known/acme-challenge/ {}

    location ${ntls_path} {
        if (\$http_upgrade != "websocket") { return 404; }
        proxy_pass         http://127.0.0.1:${ntls_port};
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

    location / { return 301 https://${domain}\$request_uri; }
}

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    http2 on;
    server_name ${domain};
    root /var/www/html;

    ssl_certificate     ${cert};
    ssl_certificate_key ${key};
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_ciphers         ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305;
    ssl_prefer_server_ciphers on;
    ssl_session_cache   shared:SSL:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;
    add_header Strict-Transport-Security "max-age=63072000" always;

    location ${tls_path} {
        if (\$http_upgrade != "websocket") { return 404; }
        proxy_pass         http://127.0.0.1:${tls_port};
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
}

change_domain_flow() {
    show_cursor
    modal_header "CHANGE DOMAIN"
    echo -e "  Current : ${GREEN}${VPS_DOMAIN}${NC}"
    echo ""
    local new_domain
    read -e -r -p "  New domain : " new_domain
    if [[ -z "$new_domain" ]]; then set_msg "Domain change cancelled" "$YELLOW"; hide_cursor; return; fi
    if ! [[ "$new_domain" =~ ^[A-Za-z0-9.-]+$ ]]; then set_msg "Invalid characters in domain" "$RED"; hide_cursor; return; fi
    if [[ "$new_domain" == "$VPS_DOMAIN" ]]; then set_msg "Same as current — nothing to do" "$YELLOW"; hide_cursor; return; fi

    echo ""
    echo -e "${YELLOW}  This will:${NC}"
    echo -e "    1. Request a Let's Encrypt cert for ${new_domain}"
    echo -e "    2. Rewrite the nginx vhost and reload"
    echo -e "${YELLOW}  Ensure ${new_domain}'s A/AAAA records already point here.${NC}"
    echo ""
    local confirm
    read -e -r -p "  Continue? [y/N] : " confirm
    if [[ "${confirm,,}" != "y" ]]; then set_msg "Cancelled" "$YELLOW"; hide_cursor; return; fi

    echo ""
    echo -e "${CYAN}  Requesting cert from Let's Encrypt...${NC}"
    if ! certbot certonly --webroot -w /var/www/html \
        --non-interactive --agree-tos \
        --register-unsafely-without-email \
        -d "$new_domain"; then
        set_msg "Certbot failed — domain unchanged" "$RED"
        pause_any_key
        hide_cursor; return
    fi

    cp /etc/nginx/sites-available/vless /etc/nginx/sites-available/vless.bak
    render_nginx_vhost "$new_domain" "$TLS_PATH" "$NTLS_PATH"
    if ! nginx -t >/dev/null 2>&1; then
        mv /etc/nginx/sites-available/vless.bak /etc/nginx/sites-available/vless
        set_msg "nginx -t failed — reverted vhost" "$RED"
        hide_cursor; return
    fi

    systemctl reload nginx
    sed -i "s|^VPS_DOMAIN=.*|VPS_DOMAIN=\"${new_domain}\"|" "$CONF"
    VPS_DOMAIN="$new_domain"
    rm -f /etc/nginx/sites-available/vless.bak

    set_msg "Domain changed to ${new_domain}" "$GREEN"
    hide_cursor
}

show_web_panel_info() {
    local env_file="/etc/xray/web-panel.env"
    if [[ ! -f "$env_file" ]]; then
        modal_header "WEB PANEL"
        echo -e "  ${YELLOW}Web panel is not installed yet.${NC}"
        echo ""
        echo -e "  Choose ${CYAN}Install Web Panel${NC} from Settings first."
        echo -e "${BLUE}${BAR}${NC}"
        pause_any_key
        return
    fi
    # shellcheck disable=SC1091
    # shellcheck source=/etc/xray/web-panel.env
    source "$env_file"
    modal_header "WEB PANEL"
    echo -e "  URL      : ${GREEN}http://${VPS_DOMAIN}${WEB_PANEL_PATH:-/panel/}${NC}"
    echo -e "  HTTPS    : ${YELLOW}https://${VPS_DOMAIN}${WEB_PANEL_PATH:-/panel/}${NC}"
    echo -e "  User     : ${GREEN}${WEB_PANEL_USER:-admin}${NC}"
    echo -e "  Password : ${GREEN}${WEB_PANEL_PASSWORD}${NC}"
    echo ""
    echo -e "  Service  : ${CYAN}$(systemctl is-active vless-web-panel 2>/dev/null || echo unknown)${NC}"
    echo -e "${BLUE}${BAR}${NC}"
    pause_any_key
}

install_web_panel_flow() {
    show_cursor
    modal_header "INSTALL WEB PANEL"
    echo -e "  This installs a password-protected panel at:"
    echo -e "  ${GREEN}https://${VPS_DOMAIN}/panel/${NC}"
    echo ""
    echo -ne "  Continue? ${YELLOW}[y/N]${NC}: "
    read_key
    echo ""
    case "$KEY" in
        y|Y) ;;
        *) set_msg "Web panel install cancelled" "$YELLOW"; hide_cursor; return ;;
    esac
    echo -e "  ${CYAN}Installing web panel...${NC}"
    if /bin/bash /home/admin/install-vless-web-panel.sh >/tmp/vless-web-panel-install.log 2>&1; then
        set_msg "Web panel installed" "$GREEN"
        show_web_panel_info
    else
        set_msg "Web panel install failed; see /tmp/vless-web-panel-install.log" "$RED"
        echo -e "${RED}  Install failed. Last output:${NC}"
        tail -n 20 /tmp/vless-web-panel-install.log 2>/dev/null
        echo -e "${BLUE}${BAR}${NC}"
        pause_any_key
    fi
    hide_cursor
}

change_dns_flow() {
    show_cursor
    modal_header "CHANGE DNS"
    echo -e "  Current resolvers:"
    grep "nameserver" /etc/resolv.conf 2>/dev/null | sed 's/^/    /' || echo "    (none)"
    echo ""
    echo -e "  [1] Google       ${CYAN}8.8.8.8 / 8.8.4.4${NC}"
    echo -e "  [2] Cloudflare   ${CYAN}1.1.1.1 / 1.0.0.1${NC}"
    echo -e "  [3] OpenDNS      ${CYAN}208.67.222.222 / 208.67.220.220${NC}"
    echo -e "  [4] Custom"
    echo -e "  [0] Back"
    echo ""
    local opt
    read -e -r -p "  Choose : " opt

    local dns1="" dns2=""
    case "$opt" in
        1) dns1="8.8.8.8";        dns2="8.8.4.4" ;;
        2) dns1="1.1.1.1";        dns2="1.0.0.1" ;;
        3) dns1="208.67.222.222"; dns2="208.67.220.220" ;;
        4)
            read -e -r -p "  Primary   : " dns1
            read -e -r -p "  Secondary : " dns2
            if [[ -z "$dns1" ]]; then set_msg "Primary DNS required" "$RED"; hide_cursor; return; fi
            ;;
        0|"") set_msg "DNS change cancelled" "$YELLOW"; hide_cursor; return ;;
        *)    set_msg "Invalid option" "$RED"; hide_cursor; return ;;
    esac

    { echo "nameserver $dns1"; [[ -n "$dns2" ]] && echo "nameserver $dns2"; } > /etc/resolv.conf
    set_msg "DNS updated (${dns1}${dns2:+, ${dns2}})" "$GREEN"
    hide_cursor
}

# ─── Filter Mode ─────────────────────────────
enter_filter() {
    MODE="filter"
    while [[ "$MODE" == "filter" ]]; do
        render
        read_key
        case "$KEY" in
            $'\e')         FILTER=""; MODE="list" ;;
            ''|$'\n')      MODE="list" ;;
            $'\x7f'|$'\b') FILTER="${FILTER%?}" ;;
            $'\e[A')       (( SEL > 0 )) && (( SEL-- )) ;;
            $'\e[B')       (( SEL++ )) ;;
            [[:print:]])   FILTER+="$KEY" ;;
        esac
    done
}

# ─── VLESS Panel (user list) ─────────────────
panel_loop() {
    load_users
    local visible
    while true; do
        render
        clear_msg  # status messages clear after one render
        read_key
        case "$KEY" in
            q|Q)           return ;;
            $'\e[A'|k)     (( SEL > 0 )) && (( SEL-- )) ;;
            $'\e[B'|j)     (( SEL++ )) ;;
            g)             SEL=0 ;;
            G)             read -r -a visible <<< "$(filtered_indices)"; SEL=$((${#visible[@]} - 1)) ;;
            ''|$'\n')      view_detail ;;
            a|A)           prompt_add ;;
            d)             confirm_delete ;;
            r)             prompt_renew ;;
            '/')           enter_filter ;;
            $'\e')         FILTER="" ;;
            o|O)           show_recent_online ;;
            t|T)           show_traffic_usage ;;
            '?')           show_help ;;
        esac
    done
}

# ─── Settings Submenu ────────────────────────
settings_menu() {
    local options=("System Health" "Restart Xray" "Change Domain" "Change DNS" "Install Web Panel" "Show Web Panel Info")
    local actions=("system_health_flow" "restart_xray_flow" "change_domain_flow" "change_dns_flow" "install_web_panel_flow" "show_web_panel_info")
    local sel=0
    local n=${#options[@]}

    while true; do
        clear_screen
        echo -e "${BLUE}${BAR}${NC}"
        echo -e " ${CYAN}${BOLD}SETTINGS${NC} · ${GREEN}${VPS_DOMAIN}${NC}"
        echo -e "${BLUE}${BAR}${NC}"
        if [[ -n "$MSG" ]]; then
            echo -e " ${MSG_COLOR}${MSG}${NC}"
        fi
        echo ""
        local i
        for i in "${!options[@]}"; do
            if [[ "$i" -eq "$sel" ]]; then
                printf " ${YELLOW}▸${NC} ${INV} [%d] %-20s ${NC}\n" "$((i+1))" "${options[$i]}"
            else
                printf "   ${YELLOW}[%d]${NC} %s\n" "$((i+1))" "${options[$i]}"
            fi
        done
        echo ""
        printf '   %b[0]%b Back\n' "$YELLOW" "$NC"
        echo ""
        echo -e "${BLUE}${BAR}${NC}"
        echo -e " ${DIM}↑↓${NC} nav  ${DIM}⏎${NC} select  ${DIM}1-${n}${NC} jump  ${DIM}0${NC}/${DIM}q${NC} back"
        clear_msg
        read_key
        case "$KEY" in
            $'\e[A'|k)     (( sel > 0 )) && (( sel-- )) ;;
            $'\e[B'|j)     (( sel < n - 1 )) && (( sel++ )) ;;
            ''|$'\n')      "${actions[$sel]}" ;;
            1)             system_health_flow ;;
            2)             restart_xray_flow ;;
            3)             change_domain_flow ;;
            4)             change_dns_flow ;;
            5)             install_web_panel_flow ;;
            6)             show_web_panel_info ;;
            0|q|Q|$'\e')   return ;;
        esac
    done
}

# ─── Top Menu ────────────────────────────────
cyber_line() {
    echo -e " ${BLUE}+----------------------------------------------------------+${NC}"
}

cyber_row() {
    local text=$1 width=56 plain pad
    plain=$(printf '%b' "$text" | sed -E 's/\x1B\[[0-9;]*[A-Za-z]//g')
    pad=$((width - ${#plain}))
    (( pad < 0 )) && pad=0
    printf " ${BLUE}|${NC} %b%*s ${BLUE}|${NC}\n" "$text" "$pad" ""
}

top_menu() {
    local options=("VLESS PANEL" "SYSTEM SETTINGS")
    local descs=("VLESS accounts, links, traffic" "Xray, domain, DNS tools")
    local actions=("panel_loop" "settings_menu")
    local sel=0
    local n=${#options[@]}

    hide_cursor
    while true; do
        clear_screen
        local xs ns u_count online_count status_line
        xs=$(systemctl is-active xray 2>/dev/null)
        ns=$(systemctl is-active nginx 2>/dev/null)
        u_count=$(wc -l < "$USERDB" 2>/dev/null | tr -d ' ')
        : "${u_count:=0}"
        online_count=$(online_users_count)
        status_line="$(dot "$xs") xray   $(dot "$ns") nginx   ${CYAN}${u_count}${NC} users   ${GREEN}${online_count}${NC} online"

        echo ""
        cyber_line
        cyber_row "${CYAN}${BOLD}                   PemburuJanda Panel${NC}"
        cyber_line
        cyber_row "${DIM}Domain${NC} : ${GREEN}${VPS_DOMAIN}${NC}"
        cyber_row "${DIM}Status${NC} : ${status_line}"
        cyber_line
        if [[ -n "$MSG" ]]; then
            cyber_row "${MSG_COLOR}${MSG}${NC}"
            cyber_line
        fi
        echo ""

        local i marker style reset
        for i in "${!options[@]}"; do
            if [[ "$i" -eq "$sel" ]]; then
                marker="${YELLOW}>>${NC}"
                style="${BOLD}${CYAN}"
                reset="${NC}"
            else
                marker="${DIM}::${NC}"
                style="${NC}"
                reset="${NC}"
            fi
            cyber_line
            cyber_row "${marker} ${YELLOW}[$((i+1))]${NC} ${style}${options[$i]}${reset}"
            cyber_row "   ${DIM}${descs[$i]}${NC}"
        done
        cyber_line
        cyber_row "${DIM}::${NC} ${YELLOW}[0]${NC} QUIT CONSOLE"
        cyber_line
        echo ""
        cyber_line
        cyber_row "${DIM}Controls${NC} : ${CYAN}up/down${NC} nav  ${CYAN}enter${NC} select  ${CYAN}1-${n}${NC} jump  ${CYAN}q${NC} quit"
        cyber_line
        echo ""
        cyber_line
        cyber_row "${DIM}Version       : Vless Xray Autoscript v1${NC}"
        cyber_row "${DIM}Autoscript by : Ropeah(PemburuJanda)${NC}"
        cyber_line
        clear_msg
        read_key
        case "$KEY" in
            $'\e[A'|k)   (( sel > 0 )) && (( sel-- )) ;;
            $'\e[B'|j)   (( sel < n - 1 )) && (( sel++ )) ;;
            ''|$'\n')    "${actions[$sel]}" ;;
            1)           panel_loop ;;
            2)           settings_menu ;;
            0|q|Q)       break ;;
        esac
    done
    show_cursor
    clear_screen
    echo -e "${BLUE}  Console closed.${NC}"
}

# ─── Entry Point ─────────────────────────────
load_config
init_db
auto_cleanup
top_menu
