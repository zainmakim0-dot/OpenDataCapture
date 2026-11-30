#!/usr/bin/env bash
#
# Checks what the Caddyfiles of the web and playground images answer, which nothing else runs: the
# end-to-end suite serves both apps with Vite. Each Caddyfile serves a throwaway site root laid out
# like the app's dist/, and the responses are held to what lets a browser pick up a new release: a
# page is revalidated on every load, a content-hashed asset is cached for good, and a file that does
# not exist is a 404 that is never cached, not index.html.
#
# Each Caddyfile is mounted unmodified into the image its Dockerfile serves from. Where there is no
# Docker, set CADDY_BIN to a caddy binary of that image's version: the Caddyfile is then run from a
# copy that differs only in its port, its root and a global block that turns the admin API off and
# binds to loopback.

set -euo pipefail
IFS=$'\n\t'

[ "${BASH_VERSINFO:-0}" -ge 5 ] || (echo "Error: Bash >= 5.0 is required for this script" >&2 && exit 1)

projectRoot="$(cd "$(dirname "${BASH_SOURCE[0]}")" && cd .. && pwd)"
caddyBin="${CADDY_BIN:-}"

if [ -z "$caddyBin" ] && ! command -v docker >/dev/null; then
  echo "Error: Docker is required, unless CADDY_BIN names a caddy binary to use instead" >&2
  exit 1
fi

port=18474
baseUrl="http://127.0.0.1:$port"
container="opendatacapture-check-caddyfiles-$$"
previewOrigin="https://preview.example.org"
immutable="public, max-age=31536000, immutable"
asset="index-Bq3kT9xZ.js"
runtimeEntry="runtime/v1/zod@3.x/index.js"

workDir="$(mktemp -d)"
siteRoot="$workDir/srv"
serverPid=""
app=""
status=""
problems=()
failures=()

stopServer() {
  if [ -n "$serverPid" ]; then
    kill "$serverPid" 2>/dev/null || true
    wait "$serverPid" 2>/dev/null || true
    serverPid=""
  fi
  if [ -z "$caddyBin" ]; then
    docker rm --force "$container" >/dev/null 2>&1 || true
  fi
}

cleanup() {
  stopServer
  rm -rf "$workDir"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$siteRoot/assets" "$siteRoot/$(dirname "$runtimeEntry")"
echo '<!doctype html><title>index</title>' >"$siteRoot/index.html"
echo '<!doctype html><title>preview</title>' >"$siteRoot/preview.html"
echo 'export default "asset";' >"$siteRoot/assets/$asset"
echo 'export default "runtime";' >"$siteRoot/$runtimeEntry"
# mktemp makes a directory only its owner can read, which is not who a container always runs as.
chmod -R a+rX "$siteRoot"

# Serves the site root with the Caddyfile of $app and returns once it answers.
startServer() {
  local caddyfile="$projectRoot/apps/$app/Caddyfile"

  if curl --silent --max-time 5 --output /dev/null "$baseUrl/"; then
    echo "Error: something else is already answering on $baseUrl" >&2
    exit 1
  fi

  if [ -n "$caddyBin" ]; then
    echo "apps/$app/Caddyfile, served by $caddyBin ($("$caddyBin" version))"
    {
      printf '{\n\tadmin off\n\tdefault_bind 127.0.0.1\n}\n'
      sed -e "s|^:80 {\$|:$port {|" -e "s|root \* /srv\$|root * $siteRoot|" "$caddyfile"
    } >"$workDir/Caddyfile"
    PLAYGROUND_PREVIEW_ORIGIN="$previewOrigin" \
      XDG_CONFIG_HOME="$workDir/config" XDG_DATA_HOME="$workDir/data" \
      "$caddyBin" run --config "$workDir/Caddyfile" --adapter caddyfile >"$workDir/server.log" 2>&1 &
    serverPid=$!
  else
    local image
    image="$(sed -n 's/^FROM \(caddy:[^ ]*\).*/\1/p' "$projectRoot/apps/$app/Dockerfile")"
    if [ -z "$image" ]; then
      echo "Error: apps/$app/Dockerfile names no caddy image" >&2
      exit 1
    fi
    echo "apps/$app/Caddyfile, served by $image"
    docker run --detach --name "$container" --publish "127.0.0.1:$port:80" \
      --env "PLAYGROUND_PREVIEW_ORIGIN=$previewOrigin" \
      --volume "$caddyfile:/etc/caddy/Caddyfile:ro" --volume "$siteRoot:/srv:ro" "$image" >/dev/null
  fi

  for _ in {1..100}; do
    if curl --silent --max-time 2 --output /dev/null "$baseUrl/"; then
      return
    fi
    sleep 0.2
  done

  echo "Error: apps/$app/Caddyfile did not answer on $baseUrl" >&2
  if [ -n "$caddyBin" ]; then
    cat "$workDir/server.log" >&2
  else
    docker logs "$container" >&2 || true
  fi
  exit 1
}

# Prints the value of a header of the last response, given its name in lower case.
header() {
  local name="$1" line
  while IFS= read -r line; do
    line="${line%$'\r'}"
    if [[ "${line,,}" == "$name: "* ]]; then
      echo "${line#*: }"
      return
    fi
  done <"$workDir/headers"
}

# request <path> [<curl argument>...]
request() {
  local path="$1"
  shift
  : >"$workDir/headers"
  : >"$workDir/body"
  status="$(curl --silent --max-time 10 --output "$workDir/body" --dump-header "$workDir/headers" \
    --write-out '%{http_code}' "$@" "$baseUrl$path")" || status="no response"
}

# fetch <path> <status> <Cache-Control> [<curl argument>...]
# Starts the problems of one check with a wrong status or Cache-Control.
fetch() {
  local path="$1" expectedStatus="$2" expectedCacheControl="$3" cacheControl
  shift 3
  request "$path" "$@"
  cacheControl="$(header cache-control)"
  problems=()
  [ "$status" = "$expectedStatus" ] || problems+=("status $status, expected $expectedStatus")
  [ "$cacheControl" = "$expectedCacheControl" ] \
    || problems+=("Cache-Control '$cacheControl', expected '$expectedCacheControl'")
}

# Ends one check: with no problems it passed.
report() {
  local check="$app: $1" joined
  if [ ${#problems[@]} -eq 0 ]; then
    echo "  ok    $check"
    return
  fi
  printf -v joined '%s; ' "${problems[@]}"
  echo "  FAIL  $check: ${joined%; }"
  failures+=("$check: ${joined%; }")
}

# expectFile <path> <Cache-Control> <file in the site root>
expectFile() {
  local path="$1" cacheControl="$2" file="$3"
  fetch "$path" 200 "$cacheControl"
  cmp -s "$workDir/body" "$siteRoot/$file" || problems+=("the body is not $file")
  report "GET $path"
}

expectNotFound() {
  local path="$1"
  fetch "$path" 404 no-cache
  ! cmp -s "$workDir/body" "$siteRoot/index.html" || problems+=("the body is index.html")
  report "GET $path"
}

# no-cache is only cheap while the validator the page was sent with still earns a 304.
expectRevalidation() {
  local path="$1" etag
  request "$path"
  etag="$(header etag)"
  fetch "$path" 304 no-cache --header "If-None-Match: $etag"
  report "GET $path with If-None-Match"
}

expectPlaygroundConfig() {
  local contentType body
  fetch /config.json 200 no-store
  contentType="$(header content-type)"
  body="$(cat "$workDir/body")"
  [ "$contentType" = application/json ] \
    || problems+=("Content-Type '$contentType', expected 'application/json'")
  [ "$body" = "{\"previewOrigin\":\"$previewOrigin\"}" ] || problems+=("the body is '$body'")
  report "GET /config.json"
}

for app in web playground; do
  startServer
  expectFile / no-cache index.html
  expectFile /dashboard no-cache index.html
  expectRevalidation /index.html
  expectFile "/assets/$asset" "$immutable" "assets/$asset"
  expectNotFound /assets/missing.js
  expectFile "/$runtimeEntry" no-cache "$runtimeEntry"
  expectNotFound /runtime/v1/missing.js
  if [ "$app" = playground ]; then
    expectFile /preview.html no-cache preview.html
    expectPlaygroundConfig
  fi
  stopServer
done

if [ ${#failures[@]} -gt 0 ]; then
  echo "${#failures[@]} checks failed:" >&2
  printf '  %s\n' "${failures[@]}" >&2
  exit 1
fi

echo "Every check passed"
