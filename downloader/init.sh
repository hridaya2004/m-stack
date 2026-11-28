#!/usr/bin/env bash
# Pre-seed qBittorrent's config with the shared login (it has no env/API for first-run credentials).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
conf=data/qBittorrent/config/qBittorrent.conf
[ -f "$conf" ] && [ "${1:-}" != force ] && exit 0

salt="$(openssl rand -hex 16)"
hash="$(openssl kdf -keylen 64 -kdfopt digest:SHA512 -kdfopt "pass:$ADMIN_PASS" \
    -kdfopt "hexsalt:$salt" -kdfopt iter:100000 -binary PBKDF2 | base64 -w0)"
salt64="$(printf '%s' "$salt" | xxd -r -p | base64 -w0)"

if [ -f "$conf" ]; then
    # force: swap only the credentials, keep the user's other settings.
    sed -i -E '/^(WebUI\\)?(Username|Password_PBKDF2)=/d' "$conf"
    grep -q '^\[WebUI\]' "$conf" || printf '\n[WebUI]\n' >> "$conf"
    sed -i "/^\[WebUI\]/a Username=$ADMIN_USER\nPassword_PBKDF2=\"@ByteArray($salt64:$hash)\"" "$conf"
    exit 0
fi

mkdir -p "$(dirname "$conf")"
cat > "$conf" <<CONF
[BitTorrent]
Session\DefaultSavePath=/media/downloads
Session\TempPathEnabled=false

[WebUI]
Username=$ADMIN_USER
Password_PBKDF2="@ByteArray($salt64:$hash)"
HostHeaderValidation=false
CSRFProtection=false
CONF
