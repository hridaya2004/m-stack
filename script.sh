#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

# Order matters for provisioning: holyarrs links to Jellyfin, so Jellyfin must be set up first.
STACKS=(flaresolverr downloader jellyfin holyarrs nginx)

dc() { local s=$1; shift; docker compose --env-file .env -f "$s/compose.yaml" "$@"; }
each() { local s; for s in "${STACKS[@]}"; do "$@" "$s"; done; }

init() {
    if [ ! -f .env ]; then
        cp .env.example .env
        sed -i -E "s/^PUID=.*/PUID=$(id -u)/; s/^PGID=.*/PGID=$(id -g)/" .env
        [ -e /dev/dri/renderD128 ] && sed -i -E "s/^RENDER_GID=.*/RENDER_GID=$(stat -c %g /dev/dri/renderD128)/" .env
    fi
    # Created as the invoking user so the unprivileged containers can write to them.
    grep -qE '^ADMIN_PASS=.+' .env || sed -i -E "s|^ADMIN_PASS=.*|ADMIN_PASS=$(openssl rand -hex 12)|" .env
    # Some services reject short passwords; fail early instead of halfway through provisioning.
    [ "$(grep -E '^ADMIN_PASS=' .env | cut -d= -f2- | wc -c)" -gt 8 ] ||
        { echo "ADMIN_PASS in .env must be at least 8 characters. Fix it, then rerun." >&2; exit 1; }
    mkdir -p media/{downloads,movies,tv,anime} "${STACKS[@]/%//data}" jellyfin/data/{config,cache}
    # Optional per-service pre-start hook (e.g. seeding credentials).
    local s
    for s in "${STACKS[@]}"; do
        if [ -f "$s/init.sh" ]; then ( set -a; . ./.env; set +a; bash "$s/init.sh" ); fi
    done
    docker network inspect media_network >/dev/null 2>&1 || docker network create media_network >/dev/null
}

# Drop @sha256:... so pull resolves the tag again.
unpin() { sed -i -E 's|(image:[[:space:]]+[^@[:space:]]+)@sha256:[a-f0-9]+|\1|' "$1/compose.yaml"; }

# Append the pulled repo digest: image:tag -> image:tag@sha256:...
pin() {
    local img digest
    img="$(dc "$1" config --images)"
    digest="$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$img" | grep -m1 "^${img%%:*}@" || true)"
    [ -n "$digest" ] || { echo "no digest for $img, left unpinned" >&2; return; }
    sed -i -E "s|(image:[[:space:]]+)${img}\$|\1${img}@${digest#*@}|" "$1/compose.yaml"
}

refresh() { each unpin; each pull_one; each pin; }
pull_one() { dc "$1" pull -q; }
up() { dc "$1" up -d --remove-orphans; }
down() { dc "$1" down; }

# Configure every service through its API (idempotent). Each <service>/provision.sh is sourced in a subshell.
provision() {
    set -a; . ./.env; set +a
    . ./lib.sh
    local s
    for s in "${STACKS[@]}"; do
        [ -f "$s/provision.sh" ] || continue
        ( SERVICE=$s; log "configuring"; . "$s/provision.sh" )
    done
    echo "Done. Every service login: $ADMIN_USER / $ADMIN_PASS (stored in .env)"
}

# Remove containers, network, all service config (*/data) and .env. media/ is your library and is kept.
uninstall() {
    echo "This deletes all service config/databases (*/data), .env and the media_network. media/ is kept."
    if [ "${1:-}" != -y ]; then
        read -r -p "Type 'yes' to continue: " ans
        [ "$ans" = yes ] || { echo "Aborted."; exit 1; }
    fi
    each down
    docker network rm media_network >/dev/null 2>&1 || true
    rm -rf -- "${STACKS[@]/%//data}" .env
    echo "Clean. Run ./script.sh setup to start fresh."
}

case "${1:-}" in
    uninstall) uninstall "${2:-}" ;;
    provision) provision ;;
    init)   init ;;
    setup)  init; each up; provision ;;
    run)    [ -f .env ] || { echo "No .env yet, run ./script.sh setup first" >&2; exit 1; }; each up ;;
    stop)   each down ;;
    pin)    init; refresh ;;
    update) refresh; each up ;;
    *)      cat <<USAGE
Usage: $(basename "$0") {init|setup|run|provision|stop|uninstall|pin|update}
  init    create .env, media/ and data/ folders, network, pre-start hooks
  setup   init + start the stack + configure every service with our defaults (idempotent)
  run     start the stack only (docker compose up, no setup)
  provision  re-apply the service configuration only
  stop    stop the stack
  uninstall [-y]  stop everything and delete config, databases and .env (media/ is kept)
  pin     pull latest images and pin digests in each */compose.yaml (no restart)
  update  pin + recreate changed containers (no setup)
USAGE
       exit 1 ;;
esac
