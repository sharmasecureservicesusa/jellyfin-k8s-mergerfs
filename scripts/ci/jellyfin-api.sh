#!/usr/bin/env bash
# Drive the Jellyfin 12.4 first-time setup and media verification flow
# (GEMINI.md §6). Talks to http://127.0.0.1:8096 via kubectl port-forward.
# Fully unattended; never prints credentials, tokens or auth headers.
set -euo pipefail

JELLYFIN_URL="${JELLYFIN_URL:-http://127.0.0.1:8096}"
JELLYFIN_URL="${JELLYFIN_URL%/}"
RUN_ID="${RUN_ID:-local}"
CI_MOVIE_NAME="${CI_MOVIE_NAME:-CI Sample (2026)}"
SCAN_TIMEOUT="${JELLYFIN_SCAN_TIMEOUT:-300}"

AUTH_TOKEN=""
ADMIN_PASSWORD=""
API_BODY_FILE=""
API_TEXT=""
DL_FILE=""
DL_STATUS=0
CHECKS=()

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    printf 'ERROR: required command not found: %s\n' "$1" >&2
    exit 1
  }
}
for tool in curl jq awk sed tr date mktemp; do require_cmd "$tool"; done

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

mask_secret() {
  [ "${GITHUB_ACTIONS:-}" = "true" ] || return 0
  printf '::add-mask::%s\n' "$1"
}

pass() {
  CHECKS+=("$1")
  printf 'PASS %s\n' "$1"
}

fail() {
  printf 'FAIL %s\n' "$*" >&2
  printf 'SUMMARY: %s PASS, 1 FAIL\n' "${#CHECKS[@]}" >&2
  exit 1
}

# Strip credential-derived values from anything that might reach the log.
sanitize() {
  local text=${1:-} cleaned
  if [ -n "$ADMIN_PASSWORD" ]; then text=${text//"$ADMIN_PASSWORD"/'***'}; fi
  if [ -n "$AUTH_TOKEN" ]; then text=${text//"$AUTH_TOKEN"/'***'}; fi
  cleaned=$(printf '%s' "$text" |
    sed -E 's/("(Pw|Password|AccessToken|api_key)"[[:space:]]*:[[:space:]]*")[^"]*"/\1***"/g')
  printf '%s' "${cleaned:0:400}"
}

http_code() { printf '%s' "${1##*$'\n'}"; }
file_size() { wc -c < "$1" | tr -d '[:space:]'; }

generate_password() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 16
  else
    head -c 32 /dev/urandom | base64 | tr -d '\n=/+'
  fi
}

# api METHOD PATH EXPECTED_CODES BODY|- [extra curl args...]
# Sets API_STATUS, API_BODY_FILE and API_TEXT; fails on transport/status errors.
api() {
  local method=$1 path=$2 expected=$3 body=$4
  shift 4
  local url=$path out code errtext
  case "$path" in
    http://*|https://*) ;;
    *) url="$JELLYFIN_URL$path" ;;
  esac
  local -a args=(-sS --max-time 120 -X "$method"
                 -H 'Content-Type: application/json' -H 'Accept: application/json')
  if [ -n "$AUTH_TOKEN" ]; then
    args+=(-H "Authorization: MediaBrowser Token=\"$AUTH_TOKEN\"")
  fi
  if [ "$body" != "-" ]; then args+=(--data "$body"); fi
  if [ $# -gt 0 ]; then args+=("$@"); fi
  API_BODY_FILE=$(mktemp "$TMP_DIR/api.XXXXXX")
  # A kubectl port-forward can briefly drop; retry transport errors only.
  for attempt in 1 2 3; do
    if out=$(curl "${args[@]}" -o "$API_BODY_FILE" -w '\n%{http_code}' \
               "$url" 2>"$TMP_DIR/curl.err"); then break; fi
    if [ "$attempt" -eq 3 ]; then
      errtext=$(sanitize "$(cat "$TMP_DIR/curl.err")")
      printf 'ERROR: %s %s failed: %s\n' "$method" "$path" "$errtext" >&2
      fail "api request $method $path"
    fi
    sleep 2
  done
  code=$(http_code "$out")
  API_TEXT=$(cat "$API_BODY_FILE")
  case ",$expected," in
    *",$code,"*) ;;
    *)
      errtext=$(sanitize "$API_TEXT")
      printf 'ERROR: %s %s returned %s (expected %s): %s\n' \
        "$method" "$path" "$code" "$expected" "$errtext" >&2
      fail "api status $method $path" ;;
  esac
}

# download URL EXPECTED_CODES [extra curl args...] -> DL_FILE, DL_STATUS
download() {
  local url=$1 expected=$2
  shift 2
  local out code errtext
  local -a args=(-sS --max-time 180)
  if [ -n "$AUTH_TOKEN" ]; then
    args+=(-H "Authorization: MediaBrowser Token=\"$AUTH_TOKEN\"")
  fi
  if [ $# -gt 0 ]; then args+=("$@"); fi
  DL_FILE=$(mktemp "$TMP_DIR/dl.XXXXXX")
  for attempt in 1 2 3; do
    if out=$(curl "${args[@]}" -o "$DL_FILE" -w '\n%{http_code}' \
               "$url" 2>"$TMP_DIR/curl.err"); then break; fi
    if [ "$attempt" -eq 3 ]; then
      errtext=$(sanitize "$(cat "$TMP_DIR/curl.err")")
      printf 'ERROR: %s failed: %s\n' "$url" "$errtext" >&2
      fail "download $url"
    fi
    sleep 2
  done
  code=$(http_code "$out")
  DL_STATUS=$code
  case ",$expected," in
    *",$code,"*) ;;
    *)
      printf 'ERROR: download %s returned %s (expected %s)\n' "$url" "$code" "$expected" >&2
      fail "download status $url" ;;
  esac
}

resolve_url() {
  local ref=$1 base=$2
  case "$ref" in
    http://*|https://*) printf '%s' "$ref" ;;
    /*)                 printf '%s%s' "$JELLYFIN_URL" "$ref" ;;
    *)                  printf '%s/%s' "$base" "$ref" ;;
  esac
}

# 1. Startup wizard (no auth needed before setup is complete).
api POST /Startup/Configuration 200,204 \
  '{"UICulture":"en-US","MetadataCountryCode":"CA","PreferredMetadataLanguage":"en"}'
pass startup-configuration

# 2. GET first (initializes the default user), then set the admin password.
api GET /Startup/User 200 -
pass startup-user
ADMIN_PASSWORD=${CI_ADMIN_PASSWORD:-$(generate_password)}
mask_secret "$ADMIN_PASSWORD"
# StartupController.User expects "Password" (AuthenticateByName uses "Pw").
api POST /Startup/User 200,204 "{\"Name\":\"ci-admin\",\"Password\":\"$ADMIN_PASSWORD\"}"
pass startup-user-create

api POST /Startup/RemoteAccess 200,204 \
  '{"EnableRemoteAccess":true,"EnableAutomaticPortMapping":false}'
pass startup-remote-access
api POST /Startup/Complete 200,204 -
pass startup-complete

# 5. Authenticate by name; every later call uses the MediaBrowser token header.
api POST /Users/AuthenticateByName 200 \
  "{\"Username\":\"ci-admin\",\"Pw\":\"$ADMIN_PASSWORD\"}" \
  -H "Authorization: MediaBrowser Client=\"ci\", Device=\"gha\", DeviceId=\"gha-$RUN_ID\", Version=\"1.0\""
AUTH_TOKEN=$(jq -r '.AccessToken // empty' "$API_BODY_FILE")
USER_ID=$(jq -r '.User.Id // empty' "$API_BODY_FILE")
[ -n "$AUTH_TOKEN" ] || fail "authentication returned no AccessToken"
mask_secret "$AUTH_TOKEN"
pass authenticate

# /Startup/Complete returns before the server finishes loading; authenticated
# library calls can reply 503 "Jellyfin Server is loading" briefly afterwards.
for _ in $(seq 1 30); do
  api GET /Library/VirtualFolders 200,503 -
  case "$API_TEXT" in
    *"Jellyfin Server is loading"*) sleep 2 ;;
    *) break ;;
  esac
done
pass server-loaded

# 6. Add the /media/Movies library (returns 204).
api POST '/Library/VirtualFolders?name=Movies&collectionType=movies&paths=/media/Movies&refreshLibrary=true' \
  204 '{"LibraryOptions":{}}'
pass library-movies

api GET /Library/VirtualFolders 200 -
FOLDERS_TEXT=$(jq -c '.' "$API_BODY_FILE")
printf 'Virtual folders: %s\n' "$(sanitize "$FOLDERS_TEXT" | cut -c1-800)"
[ -n "$(jq -r '[.. | strings | select(contains("/media/Movies"))] | first // empty' "$API_BODY_FILE")" ] || \
  fail "virtual folder /media/Movies missing"
pass virtual-folder-path

# refreshLibrary=true starts a scan; calling /Library/Refresh while it runs
# CANCELS it. Wait for the short initial scan to finish, then refresh again.
sleep 20
api POST /Library/Refresh 200,204 -
pass library-refresh

# 7. Bounded poll until the CI movie is indexed. A FUSE merge can settle after
# the first scan; refresh again at most once per minute while polling.
last_refresh=$(date +%s)
items_path='/Items?Recursive=true&IncludeItemTypes=Movie'
if [ -n "$USER_ID" ]; then items_path="${items_path}&userId=${USER_ID}"; fi
deadline=$(( $(date +%s) + SCAN_TIMEOUT ))
MOVIE_ID=""
while [ "$(date +%s)" -lt "$deadline" ]; do
  api GET "$items_path" 200 -
  MOVIE_ID=$(jq -r --arg n "$CI_MOVIE_NAME" \
    '[.Items[]? | select(.Name == $n) | .Id] | first // empty' "$API_BODY_FILE")
  [ -z "$MOVIE_ID" ] || break
  now=$(date +%s)
  if [ $((now - last_refresh)) -ge 60 ]; then
    api POST /Library/Refresh 200,204 -
    last_refresh=$now
  fi
  sleep 5
done
if [ -z "$MOVIE_ID" ]; then
  printf 'ERROR: movies indexed after %ss: %s\n' "$SCAN_TIMEOUT" \
    "$(jq -r '[(.Items[]?.Name) // empty] | join(", ")' "$API_BODY_FILE")" >&2
  fail "CI movie '$CI_MOVIE_NAME' not indexed within ${SCAN_TIMEOUT}s"
fi
pass "library-scan ($CI_MOVIE_NAME)"

# 8. Direct stream: 206 with a non-empty body.
download "$JELLYFIN_URL/Videos/$MOVIE_ID/stream?static=true" 206 \
  -H 'Range: bytes=0-1048575'
stream_size=$(file_size "$DL_FILE")
[ "$stream_size" -gt 0 ] || fail "direct stream returned empty body ($DL_STATUS)"
pass "direct-stream (206, $stream_size bytes)"

# 9. Transcode: master playlist -> variant playlist -> first .ts/.mp4 segment.
api GET "/Videos/$MOVIE_ID/master.m3u8?MediaSourceId=$MOVIE_ID&VideoCodec=h264&AudioCodec=aac&MaxStreamingBitrate=2000000" \
  200 -
variant=$(awk '!/^#/ && NF { print; exit }' <<< "$API_TEXT")
[ -n "$variant" ] || fail "master playlist has no variant: $(sanitize "$API_TEXT")"
pass transcode-master-playlist
variant_url=$(resolve_url "$variant" "$JELLYFIN_URL/Videos/$MOVIE_ID")
api GET "$variant_url" 200 -
segment=$(awk '!/^#/ && NF && /\.ts|\.mp4/ { print; exit }' <<< "$API_TEXT")
[ -n "$segment" ] || fail "variant playlist has no .ts/.mp4 segment: $(sanitize "$API_TEXT")"
segment_url=$(resolve_url "$segment" "${variant_url%/*}")
download "$segment_url" 200,206
segment_size=$(file_size "$DL_FILE")
[ "$segment_size" -gt 0 ] || fail "transcode segment returned empty body ($DL_STATUS)"
pass "transcode-segment ($segment_size bytes)"

printf '\n=== jellyfin-api checks ===\n'
printf '| Check | Result |\n| --- | --- |\n'
for check in "${CHECKS[@]}"; do
  printf '| %s | PASS |\n' "$check"
done
printf '\nSUMMARY: %s PASS, 0 FAIL\n' "${#CHECKS[@]}"
