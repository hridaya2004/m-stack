# shellcheck shell=bash
SERVICE=downloader
B="http://localhost:$(docker port downloader 8080/tcp | head -1 | sed 's/.*://')"
wait_for $B/api/v2/app/version

login() { curl -s -o /dev/null -w '%{http_code}' --data-urlencode "username=$ADMIN_USER" --data-urlencode "password=$ADMIN_PASS" $B/api/v2/auth/login; }

# Existing config with a different password (e.g. from before this setup): rewrite it while stopped, then restart.
if [ "$(login)" != 204 ]; then
    log "shared login rejected (config was seeded with other credentials), resetting"
    docker stop -t 60 downloader >/dev/null
    bash downloader/init.sh force
    docker start downloader >/dev/null
    wait_for $B/api/v2/app/version
    [ "$(login)" = 204 ] || log "WARNING: still cannot log in to qBittorrent"
fi

# Listen on the published 6881 (a random port is unreachable from outside the container) and run
# every torrent at once: no queue, no speed caps, high connection limits.
jar="$(mktemp)"; trap 'rm -f "$jar"' EXIT
curl -s -o /dev/null -c "$jar" --data-urlencode "username=$ADMIN_USER" --data-urlencode "password=$ADMIN_PASS" $B/api/v2/auth/login
curl -sf -b "$jar" $B/api/v2/app/setPreferences --data-urlencode 'json={"listen_port":6881,"upnp":false,"random_port":false,"queueing_enabled":false,"dl_limit":0,"up_limit":0,"max_connec":5000,"max_connec_per_torrent":500,"max_uploads":-1,"max_uploads_per_torrent":-1}' ||
    log "WARNING: could not set qBittorrent preferences"
