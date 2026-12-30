#!/bin/bash
# Allow only Cloudflare (and listed IPs) to reach one app's Nginx vhost.

NGINX_ROOT=${NGINX_ROOT:-/etc/nginx}
BACKUP_DIR=${BACKUP_DIR:-/root/nginx-backups}
IPFILE="$NGINX_ROOT/waf-allowedIPs"

die() { echo "ERROR: $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run as root (sudo)."
command -v nginx >/dev/null || die "nginx not found."

read -rp "Enter application name: " APP
[[ "$APP" =~ ^[A-Za-z0-9_-]+$ ]] || die "Invalid application name."

VHOST="$NGINX_ROOT/sites-available/$APP"
[[ -f "$VHOST" ]] || die "Vhost not found: $VHOST"
[[ -e "$NGINX_ROOT/sites-enabled/$APP" ]] || echo "WARNING: $APP is not in sites-enabled under this name."

nginx -t >/dev/null 2>&1 || die "nginx -t already fails. Fix that first (nothing changed)."

TMP=$(mktemp) || die "mktemp failed."
trap 'rm -f "$TMP" "$TMP.new"' EXIT
CHANGED=0
NEW_IPFILE=0

# 1. Allowed IP list
if [[ -e "$IPFILE" ]]; then
    echo "SKIP: $IPFILE already exists."
    grep -q '173\.245\.48\.0/20' "$IPFILE" || echo "WARNING: it may not contain the Cloudflare ranges. Check it."
else
    cat > "$IPFILE" <<'IPS' || die "Could not write $IPFILE"
# Cloudflare IPv4 ranges
173.245.48.0/20 1;
103.21.244.0/22 1;
103.22.200.0/22 1;
103.31.4.0/22 1;
141.101.64.0/18 1;
108.162.192.0/18 1;
190.93.240.0/20 1;
188.114.96.0/20 1;
197.234.240.0/22 1;
198.41.128.0/17 1;
162.158.0.0/15 1;
104.16.0.0/13 1;
104.24.0.0/14 1;
172.64.0.0/13 1;
131.0.72.0/22 1;

# Cloudflare IPv6 ranges
2400:cb00::/32 1;
2606:4700::/32 1;
2803:f800::/32 1;
2405:b500::/32 1;
2405:8100::/32 1;
2a06:98c0::/29 1;
2c0f:f248::/32 1;
IPS
    chmod 644 "$IPFILE"
    NEW_IPFILE=1
    CHANGED=1
    echo "ADDED: $IPFILE"
fi

# 2. geo block (top of the vhost)
if grep -qE '^[[:space:]]*geo[[:space:]].*\$allowed([[:space:]{]|$)' "$VHOST"; then
    echo "SKIP: geo \$allowed block already present."
    : > "$TMP"
else
    cat > "$TMP" <<GEO
geo \$realip_remote_addr \$allowed {
    proxy 127.0.0.1;
    default 0;
    include "$IPFILE";
}

GEO
    CHANGED=1
    echo "ADDED: geo \$allowed block."
fi
cat "$VHOST" >> "$TMP"

# 3. In each server block: 403 check, and location / if missing and @backend exists
BACKEND=0
grep -qE '^[[:space:]]*location[[:space:]]+@backend([[:space:]{]|$)' "$VHOST" && BACKEND=1

awk -v backend="$BACKEND" '
# Pass 1 maps each server block; pass 2 writes the result.
function clean(s) { gsub(/"[^"]*"|\047[^\047]*\047/, "", s); sub(/#.*/, "", s); return s }
function note(m) { print m " in server block " cur > "/dev/stderr" }
FNR == 1 { depth = 0; n = 0; cur = 0; pend = 0; blk = ""; cand = 0 }
{
    c = clean($0)
    if (!cur && c ~ /^[[:space:]]*server[[:space:]]*(\{|$)/) { cur = ++n; base = depth; pend = 1 }
    if (NR == FNR && cur) {
        # a multi-line check previously written by this script
        if (cand && FNR == cand + 1 && $0 != "        return 403;") { other[cur] = 1; cand = 0 }
        if (cand && FNR == cand + 2) {
            if ($0 == "    }") { drop[cand] = drop[cand+1] = drop[cand+2] = 1; ours[cur]++; first[cur] = cand }
            else other[cur] = 1
            cand = 0
        }
    }
    if (cur && !pend && depth == base + 1) {
        if (NR == FNR) {
            if ($0 == "    if ($allowed = 0) { return 403; }") { drop[FNR] = 1; ours[cur]++; first[cur] = FNR }
            else if ($0 == "    if ($allowed = 0) {") cand = FNR
            else if (c ~ /^[[:space:]]*if[[:space:]]*\([[:space:]]*\$allowed[[:space:]]*(=|!=)/) other[cur] = 1
        }
        if (c ~ /^[[:space:]]*location[[:space:]]+\/[[:space:]]*(\{|$)/) { blk = "root"; opened = 0; hasroot[cur] = 1 }
        if (c ~ /^[[:space:]]*location[[:space:]]+@backend([[:space:]{]|$)/) { blk = "be"; opened = 0 }
    }
    o = gsub(/\{/, "{", c); x = gsub(/\}/, "}", c)
    depth += o - x
    if (blk != "") {
        if (o) opened = 1
        if (opened && depth <= base + 1) {
            if (NR == FNR) { if (blk == "be") beend[cur] = FNR; else rootend[cur] = FNR }
            blk = ""
        }
    }
    if (pend && o && NR == FNR) openline[cur] = FNR
    if (NR != FNR) {
        target = cur ? (rootend[cur] ? rootend[cur] : openline[cur]) : 0
        keep = cur && (other[cur] || (ours[cur] == 1 && first[cur] == target + 1))
        if (!(cur && drop[FNR] && !keep)) print
        if (cur && FNR == openline[cur] && !hasroot[cur] && backend) {
            print "    location / {\n        try_files $uri @backend;\n    }"
            note("ADDED: location /")
        }
        if (cur && FNR == target) {
            if (keep) note("SKIP: 403 check already")
            else {
                print "    if ($allowed = 0) {\n        return 403;\n    }"
                note(ours[cur] ? "MOVED: 403 check" : "ADDED: 403 check")
            }
        }
    }
    if (pend && o) pend = 0
    if (cur && !pend && depth <= base) cur = 0
}
END { if (!n) exit 3 }
' "$TMP" "$TMP" > "$TMP.new" || die "No server block found, or edit failed. Vhost unchanged."

cmp -s "$VHOST" "$TMP.new" || CHANGED=1

if (( ! CHANGED )); then
    echo "All rules already present. Nothing to do."
    exit 0
fi

mkdir -p "$BACKUP_DIR" || die "Could not create $BACKUP_DIR"
BACKUP="$BACKUP_DIR/$APP.$(date +%Y%m%d_%H%M%S)"
cp -p "$VHOST" "$BACKUP" || die "Backup failed."

rollback() {
    cat "$BACKUP" > "$VHOST"
    (( NEW_IPFILE )) && rm -f "$IPFILE"
    echo "Changes rolled back." >&2
}

cat "$TMP.new" > "$VHOST" || { rollback; die "Could not write vhost."; }

if ! nginx -t; then
    rollback
    die "nginx -t failed. Nginx was not reloaded."
fi

if systemctl reload nginx 2>/dev/null || nginx -s reload; then
    echo "Nginx reloaded. Backup: $BACKUP"
else
    rollback
    die "Reload failed."
fi
