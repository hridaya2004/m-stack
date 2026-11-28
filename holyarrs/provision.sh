# shellcheck shell=bash
SERVICE=holyarrs
B="http://localhost:$(docker port holyarrs 6262/tcp | head -1 | sed 's/.*://')"
wait_for $B/api/v1/auth/state
JAR="$(mktemp)"; trap 'rm -f "$JAR"' EXIT

# hy METHOD PATH [JSON]: call with the session cookie.
hy() {
    local m=$1 p=$2
    shift 2
    call_checked -b "$JAR" -c "$JAR" -X "$m" -H 'Content-Type: application/json' -H "X-CSRF-Token: ${CSRF:-}" ${1:+--data "$1"} "$B$p"
}
creds="$(jq -n --arg u "$ADMIN_USER" --arg p "$ADMIN_PASS" '{name:$u,password:$p}')"

if curl -s $B/api/v1/auth/state | jq -e '.needs_setup == false' >/dev/null; then
    hy POST /api/v1/auth/login "$creds" >/dev/null ||
        { log "ERROR: owner exists with other credentials (uninstall HolyArrs data to start fresh)"; exit 1; }
else
    log "making the owner"
    hy POST /api/v1/auth/setup "$creds" >/dev/null
fi

CSRF="$(hy GET /api/v1/auth/me | jq -r .csrf)"

# ensure PATH JQ_TEST LABEL BODY: POST BODY to PATH unless the list there already holds a matching value (any depth).
ensure() {
    hy GET "$1" | jq -e "$2" >/dev/null && return 0
    log "adding $3"
    hy POST "$1" "$4" >/dev/null
}

# Same /media paths as the downloader sees, so no path_map is needed.
ensure /api/v1/downloaders 'any(..; .=="qbittorrent")' qBittorrent \
    "$(jq -n --arg u "$ADMIN_USER" --arg p "$ADMIN_PASS" \
        '{kind:"qbittorrent",name:"qBittorrent",url:"http://downloader:8080",username:$u,secret:$p,allow_local_network:true}')"

for f in movie:movies show:tv show:anime; do
    k=${f%%:*} d=${f#*:}
    ensure /api/v1/library-folders "any(..; .==\"/media/$d\")" "folder /media/$d" \
        "$(jq -n --arg k "$k" --arg d "/media/$d" '{kind:$k,path:$d,label:($d|ltrimstr("/media/"))}')"
done

# Pick rules, derived from the built-in Standard (720p/1080p allowed, best quality wins, so 1080p is preferred).
# Anime wants Japanese audio; subtitles are English for everything (see settings/subtitles below).
std="$(hy GET /api/v1/pick-rules | jq '.pick_rules[]|select(.name=="Standard").id')"
stdbody="$(hy GET /api/v1/pick-rules/$std | jq .body)"
# Seeders only break ties between equal quality and points, so drop the HEVC/audio/WEB-DL bonus points:
# among releases of the same quality step, the one with more seeders wins. Penalties stay.
rule() { # rule NAME KIND AUDIO_JSON: create or update, print its id
    local body id
    body="$(jq -c --arg n "$1" --arg k "$2" --argjson l "$3" \
        '{name:$n,kinds:[$k],body:(.language=$l | .traits|=map(select(.points<0)))}' <<<"$stdbody")"
    id="$(hy GET /api/v1/pick-rules | jq --arg n "$1" '.pick_rules[]|select(.name==$n).id')"
    if [ -z "$id" ]; then
        log "adding pick rules $1" >&2
        hy POST /api/v1/pick-rules "$body" >/dev/null
        id="$(hy GET /api/v1/pick-rules | jq --arg n "$1" '.pick_rules[]|select(.name==$n).id')"
    else
        hy PUT /api/v1/pick-rules/$id "$body" >/dev/null
    fi
    echo "$id"
}
r_movie="$(rule Movies movie '{"wanted":[],"original_ok":true}')"
r_tv="$(rule "TV Series" show '{"wanted":[],"original_ok":true}')"
r_anime="$(rule Anime show '{"wanted":["ja"],"original_ok":true}')"
folders="$(hy GET /api/v1/library-folders)"
for f in movies:$r_movie tv:$r_tv anime:$r_anime; do
    fid="$(jq --arg p "/media/${f%%:*}" '.library_folders[]|select(.path==$p).id' <<<"$folders")"
    hy PUT /api/v1/library-folders/$fid "{\"label\":\"${f%%:*}\",\"default_pick_rules_id\":${f#*:}}" >/dev/null
done

# English subtitles everywhere, from keyless sites (OpenSubtitles and subdl need a personal key: add them in the app).
hy PUT /api/v1/settings/subtitles '{"languages":[{"language":"en","hearing_impaired":"normal","forced":false}],"use_built_in":true}' >/dev/null
for s in gestdown tvsubtitles yifysubtitles bsplayer; do
    ensure /api/v1/subtitle-sites "any(..; .==\"$s\")" "subtitle site $s" "{\"kind\":\"$s\",\"name\":\"$s\",\"enabled\":true}"
done

# Anime is posted in Japan up to ~2 days before the TMDB air date; the default 24h grace flags it as a fake.
# A season pack wins only after quality/points tie ("always" would take a dead pack over a well-seeded episode).
hy PUT /api/v1/settings/search "$(hy GET /api/v1/settings/search | jq -c '.early_release_grace_hours=72 | .season_pack_prefer="rank"')" >/dev/null

# Built-in sites need no Prowlarr/Jackett. 1337x, nyaa, tpb, eztv and tokyotosho have no built-in site.
for s in knaben yts subsplease; do
    ensure /api/v1/sources "any(..; .==\"$s\")" "source $s" \
        "$(jq -n --arg s "$s" '{format:"site",site:$s,name:$s,protocol:"torrent",kinds:["movie","tv"]}')"
done

# Floor of 1 seeder so there is always a fallback; among equal quality HolyArrs ranks by seeder band (1+, 10+, 50+, 200+). Lift the built-in 100 searches/hour cap (0 = no limit;
# the 2s gap between calls stays so sites do not block us).
for sid in $(hy GET /api/v1/sources | jq '.sources[]|select(.min_seeders!=1 or (.limits.searches_per_window // 0)!=0).id'); do
    hy PUT /api/v1/sources/$sid "$(hy GET /api/v1/sources | jq -c --argjson i "$sid" \
        '.sources[]|select(.id==$i)|.min_seeders=1|.limits.searches_per_window=0')" >/dev/null
done

# Jellyfin: HolyArrs needs a Jellyfin API key (a user token is refused), so make one named HolyArrs.
# Jellyfin restarts after its plugin install and serves an HTML "starting" page meanwhile: wait for real JSON.
for _ in $(seq 60); do
    curl -s http://localhost:8096/System/Info/Public | jq -e .StartupWizardCompleted >/dev/null 2>&1 && break
    sleep 2
done
JF='MediaBrowser Client="stackforge", Device="provision", DeviceId="stackforge", Version="1"'
jtok="$(curl -sS -X POST http://localhost:8096/Users/AuthenticateByName -H 'Content-Type: application/json' \
    -H "Authorization: $JF" --data "$(jq -n --arg u "$ADMIN_USER" --arg p "$ADMIN_PASS" '{Username:$u,Pw:$p}')" | jq -r .AccessToken)"
jf() { curl -sS "$@" -H "Authorization: $JF, Token=\"$jtok\""; }
keys() { jf http://localhost:8096/Auth/Keys | jq -r '.Items[]|select(.AppName=="HolyArrs").AccessToken'; }
[ -n "$(keys)" ] || jf -X POST "http://localhost:8096/Auth/Keys?app=HolyArrs" >/dev/null
jkey="$(keys)"
ms="$(jq -n --arg t "$jkey" '{kind:"jellyfin",name:"Jellyfin",url:"http://jellyfin:8096",token:$t,on_import:true,allow_local_network:true}')"
ensure /api/v1/media-servers 'any(..; .=="jellyfin")' Jellyfin "$ms"
# The stored key is masked, so test it; if refused (e.g. Jellyfin was reinstalled), replace it.
id="$(hy GET /api/v1/media-servers | jq '.media_servers[]|select(.kind=="jellyfin").id')"
hy POST /api/v1/media-servers/$id/test >/dev/null 2>&1 || {
    log "Jellyfin key refused, replacing it"
    hy PUT /api/v1/media-servers/$id "$ms" >/dev/null
    hy POST /api/v1/media-servers/$id/test >/dev/null || log "WARNING: HolyArrs cannot reach Jellyfin"
}

# Turn on every Jellyfin library (they are off by default).
hy PUT /api/v1/media-servers/$id/libraries \
    "$(hy GET /api/v1/media-servers/$id/libraries | jq -c '{keys:[.libraries[].key],scan:false}')" >/dev/null

# Skip the first-run wizard: everything it asks for is set above.
hy POST /api/v1/auth/setup/done >/dev/null
