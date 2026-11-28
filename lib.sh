# Shared helpers for <service>/provision.sh. Sourced by script.sh (env from .env is exported).
# shellcheck shell=bash

log() { printf '  [%s] %s\n' "${SERVICE:-provision}" "$*"; }

# wait_for URL: block until the service answers HTTP (any status < 500), up to 3 minutes.
wait_for() {
    local i
    for ((i = 0; i < 90; i++)); do
        curl -s -o /dev/null --max-time 3 -w '%{http_code}' "$1" | grep -qE '^[1-4]' && return 0
        sleep 2
    done
    echo "timed out waiting for $1" >&2
    return 1
}

# call_checked CURL_ARGS...: print the response body; on HTTP >= 400 print method-less error with the body to stderr and fail.
call_checked() {
    local out code
    out="$(curl -sS -w '\n%{http_code}' "$@")" || return 1
    code="${out##*$'\n'}"
    out="${out%$'\n'*}"
    if [ "$code" -ge 400 ]; then
        echo "  request failed (HTTP $code): $out" >&2
        return 1
    fi
    printf '%s' "$out"
}

# api METHOD URL [JSON_BODY]: JSON call with the shared API key.
api() {
    local method=$1 url=$2
    shift 2
    call_checked -X "$method" -H "X-Api-Key: $API_KEY" -H 'Content-Type: application/json' ${1:+--data "$1"} "$url"
}

# add_from_schema ENDPOINT IMPLEMENTATION FIELDS_JQ EXTRA_JQ [jq args]: create an item from its schema template.
# FIELDS_JQ is a jq object {field: value}; EXTRA_JQ edits the item (name, tags...). forceSave skips live connection tests.
add_from_schema() {
    local ep=$1 impl=$2 fields=$3 extra=$4
    shift 4
    api GET "$ep/schema" |
        jq "$@" --arg impl "$impl" ".[]|select(.implementation==\$impl) | .fields |= map(.value = (($fields)[.name] // .value)) | $extra" |
        api POST "$ep?forceSave=true" "$(cat)" >/dev/null
}

# ensure_from_schema ENDPOINT IMPLEMENTATION FIELDS_JQ EXTRA_JQ [jq args]: create the item if missing; if it exists,
# compare its non-secret fields and fix drift. Either way, run the app's own connection test and warn if it fails.
# (Secrets come back masked from the API, so they cannot be compared; the test covers wrong passwords/keys.)
ensure_from_schema() {
    local ep=$1 impl=$2 fields=$3 extra=$4 cur item id
    shift 4
    cur="$(api GET "$ep" | jq -c --arg i "$impl" '[.[]|select(.implementation==$i)][0] // empty')"
    if [ -z "$cur" ]; then
        log "adding $impl"
        item="$(api GET "$ep/schema" | jq "$@" --arg impl "$impl" ".[]|select(.implementation==\$impl) | .fields |= map(.value = (($fields)[.name] // .value)) | $extra")"
        # Keep the new id so the test below validates it as the same item (else "Name should be unique").
        id="$(api POST "$ep?forceSave=true" "$item" | jq .id)"
        item="$(jq --argjson id "$id" '.id=$id' <<<"$item")"
    else
        # Stored item with our desired field values laid over it.
        item="$(jq -n "$@" --argjson c "$cur" "($fields) as \$m | \$c | .fields |= map(.value = (\$m[.name] // .value))")"
        if jq -ne --argjson a "$cur" --argjson b "$item" \
            'def pub: [.fields[]|select(.name|test("password|apikey";"i")|not)|[.name,.value]]; ($a|pub)==($b|pub)' >/dev/null; then
            log "$impl already configured"
        else
            log "fixing $impl settings"
            id="$(jq .id <<<"$cur")"
            api PUT "$ep/$id?forceSave=true" "$item" >/dev/null
        fi
    fi
    api POST "$ep/test" "$item" >/dev/null || log "WARNING: $impl connection test failed (see message above)"
}

# servarr_auth BASE_URL API_VERSION: require forms login with the shared credentials.
servarr_auth() {
    local base=$1 v=$2 cur
    cur="$(api GET "$base/api/$v/config/host")"
    jq --arg u "$ADMIN_USER" --arg p "$ADMIN_PASS" \
        '.authenticationMethod="forms" | .authenticationRequired="enabled" | .username=$u | .password=$p | .passwordConfirmation=$p' <<<"$cur" |
        api PUT "$base/api/$v/config/host/$(jq .id <<<"$cur")" "$(cat)" >/dev/null
}
