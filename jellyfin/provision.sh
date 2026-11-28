# shellcheck shell=bash
SERVICE=jellyfin
B=http://localhost:8096
wait_for $B/System/Info/Public
AUTH='MediaBrowser Client="stackforge", Device="provision", DeviceId="stackforge", Version="1"'

jf() { # jf METHOD PATH [JSON]
    local m=$1 p=$2
    shift 2
    local auth=$AUTH
    [ -z "${TOKEN:-}" ] || auth="$AUTH, Token=\"$TOKEN\""
    call_checked -X "$m" -H "Authorization: $auth" \
        -H 'Content-Type: application/json' ${1:+--data "$1"} "$B$p"
}

if [ "$(jf GET /System/Info/Public | jq .StartupWizardCompleted)" = false ]; then
    log "running first-run wizard"
    jf POST /Startup/Configuration '{"UICulture":"en-US","MetadataCountryCode":"US","PreferredMetadataLanguage":"en"}' >/dev/null
    jf GET /Startup/User >/dev/null
    jf POST /Startup/User "$(jq -n --arg u "$ADMIN_USER" --arg p "$ADMIN_PASS" '{Name:$u,Password:$p}')" >/dev/null
    jf POST /Startup/RemoteAccess '{"EnableRemoteAccess":true,"EnableAutomaticPortMapping":false}' >/dev/null
    jf POST /Startup/Complete >/dev/null
fi

TOKEN="$(jf POST /Users/AuthenticateByName "$(jq -n --arg u "$ADMIN_USER" --arg p "$ADMIN_PASS" '{Username:$u,Pw:$p}')" | jq -r .AccessToken)"

have="$(jf GET /Library/VirtualFolders | jq -r '.[].Name')"
for lib in Movies:movies:movies TV:tvshows:tv Anime:tvshows:anime; do
    IFS=: read -r name type dir <<<"$lib"
    grep -qx "$name" <<<"$have" && continue
    log "adding library $name"
    jf POST "/Library/VirtualFolders?name=$name&collectionType=$type&refreshLibrary=true" \
        "{\"LibraryOptions\":{\"PathInfos\":[{\"Path\":\"/media/$dir\"}]}}" >/dev/null
done

# VAAPI transcoding on the render node passed through in compose.yaml.
[ -e /dev/dri/renderD128 ] && jf GET /System/Configuration/encoding |
    jq '.HardwareAccelerationType="vaapi" | .VaapiDevice="/dev/dri/renderD128" | .EnableHardwareEncoding=true' |
    jf POST /System/Configuration/encoding "$(cat)" >/dev/null

# --- Plugins and theme. Edit these lists, rerun `./script.sh provision`. Plugins are installed, never removed. ---
REPOS=(
    "Intro Skipper|https://raw.githubusercontent.com/intro-skipper/manifest/main/12/manifest.json"
)
PLUGINS=(
    "Intro Skipper"     # skip-intro/credits buttons (third-party repo above)
    "Playback Reporting" # watch stats per user/device
    "TMDb Box Sets"     # auto-collections (e.g. all films of a franchise)
    "Fanart"            # extra artwork
    "TheTVDB"           # second metadata source for shows
)
THEME_CSS='@import url("https://cdn.jsdelivr.net/gh/lscambo13/ElegantFin@main/Theme/ElegantFin-jellyfin-theme-build-latest-minified.css");'

repos="$(jf GET /Repositories)"
for r in "${REPOS[@]}"; do
    IFS='|' read -r rname rurl <<<"$r"
    jq -e --arg u "$rurl" '.[]|select(.Url==$u)' <<<"$repos" >/dev/null && continue
    log "adding plugin repository $rname"
    repos="$(jq --arg n "$rname" --arg u "$rurl" '. + [{Name:$n,Url:$u,Enabled:true}]' <<<"$repos")"
    jf POST /Repositories "$repos" >/dev/null
done

installed="$(jf GET /Plugins | jq -r '.[].Name')"
packages="$(jf GET /Packages)"
new=0
for p in "${PLUGINS[@]}"; do
    grep -qxF "$p" <<<"$installed" && continue
    if ! pkg="$(jq -e --arg n "$p" '[.[]|select(.name==$n)][0]|select(.)' <<<"$packages")"; then
        log "plugin '$p' not found in any repository, skipped"
        continue
    fi
    log "installing plugin $p"
    jf POST "/Packages/Installed/$(jq -rn --arg n "$p" '$n|@uri')?assemblyGuid=$(jq -r .guid <<<"$pkg")&version=$(jq -r '.versions[0].version' <<<"$pkg")&repositoryUrl=$(jq -r '.versions[0].repositoryUrl' <<<"$pkg" | jq -Rr @uri)" >/dev/null
    new=1
done

if [ "$new" = 1 ]; then
    log "restarting Jellyfin to load plugins"
    sleep 15 # let the downloads finish
    jf POST /System/Restart >/dev/null || true
    sleep 5
    wait_for $B/System/Info/Public
fi

branding="$(jf GET /System/Configuration/branding)"
if [ "$(jq -r '.CustomCss // ""' <<<"$branding")" != "$THEME_CSS" ]; then
    log "applying theme"
    jf POST /System/Configuration/branding "$(jq --arg c "$THEME_CSS" '.CustomCss=$c' <<<"$branding")" >/dev/null
fi
