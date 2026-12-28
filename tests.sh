#!/usr/bin/env bash
# Tests for the nginx base image.
#
#   IMAGE=lotuswebagency/nginx:tag ./tests.sh
#
# IMAGE is required: the image is built by CI, or on the build host, never here.
# TESTS=smoke runs the subset that CI repeats for arm64 under QEMU: health, SPA routing,
# headers, MIME types, compression, modules and the read-only / cap-drop run. TESTS=full (default)
# adds the metrics server and rootless mode. CI runs the kit's ELF audit and microarchitecture gate itself.
set -euo pipefail

IMAGE="${IMAGE:?set IMAGE to the image under test}"
TESTS="${TESTS:-full}"
case "$TESTS" in full|smoke) ;; *) echo "TESTS must be full or smoke, got $TESTS" >&2; exit 2 ;; esac
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FIXTURE="lwa-nginx-test-fixture-$$"
CONTAINER="lwa-nginx-test-$$"
LABELS=(--label claude.adhoc=1)

pass=0; fail=0
ok()   { printf '  \033[32mok\033[0m   %s\n' "$1"; pass=$((pass + 1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail + 1)); }
info() { printf '\n\033[1m%s\033[0m\n' "$1"; }

tmp="$(mktemp -d)"
cleanup() {
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  docker rmi -f "$FIXTURE" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT
echo "Testing image: $IMAGE ($TESTS)"

# ── Fixture: a minimal SPA build output ─────────────────────────
mkdir -p "$tmp/app/assets"
printf '<!doctype html><title>fixture</title><div id=app></div>\n' > "$tmp/app/index.html"
printf 'BROTLI-SIBLING-PLACEHOLDER\n' > "$tmp/app/assets/app.js"
printf 'SECRET\n'    > "$tmp/app/.env"
printf 'SECRET\n'    > "$tmp/app/assets/.env"
printf '<svg/>\n'    > "$tmp/app/logo.svg"
printf '<svg/>\n'    > "$tmp/app/assets/logo-abc.svg"
# 1 KiB of compressible text, so gzip_min_length (400) is exceeded.
head -c 1024 /dev/zero | tr '\0' 'a' > "$tmp/app/big.css"
cp "$tmp/app/big.css" "$tmp/app/feed.atom"
printf 'export {}\n' > "$tmp/app/module.mjs"
printf 'APK\n'       > "$tmp/app/app.apk"
# A directory with its own index, one without, and a loose HTML page.
mkdir -p "$tmp/app/docs" "$tmp/app/images"
printf '<!doctype html><div id=docs></div>\n'  > "$tmp/app/docs/index.html"
printf '<!doctype html><div id=about></div>\n' > "$tmp/app/about.html"
printf '<svg/>\n' > "$tmp/app/images/pic.svg"
mkdir -p "$tmp/app/.well-known/sub"
printf 'Contact: mailto:security@example.com\n' > "$tmp/app/.well-known/security.txt"
printf '{"applinks":{}}\n' > "$tmp/app/.well-known/apple-app-site-association"
printf 'SECRET\n' > "$tmp/app/.well-known/.env"
printf 'SECRET\n' > "$tmp/app/.well-known/sub/.env"

# Pre-compressed siblings, the thing *_static actually serves, are made in a throwaway Wolfi stage
# (the family digest) so the image under test keeps its package set and the fixture build needs
# no emulation for arm64.
cat > "$tmp/Dockerfile" <<DOCKERFILE
FROM $(cat "$HERE/kit/wolfi-base.digest") AS compress
RUN apk add --no-cache brotli zstd gzip
COPY app/ /app/
RUN brotli -k -f /app/assets/app.js && zstd -q -k -f /app/assets/app.js && gzip -k -f /app/assets/app.js

FROM $IMAGE
COPY --from=compress /app/ /app/
DOCKERFILE

info "Building fixture"
docker build -q -t "$FIXTURE" "$tmp" >/dev/null

# ── Run ─────────────────────────────────────────────────────────
# Ephemeral host ports: a fixed pair collides with whatever else the machine
# (or a parallel CI job) happens to be running.
start() {
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  docker run -d --name "$CONTAINER" "${LABELS[@]}" "$@" \
    -p 127.0.0.1::80 -p 127.0.0.1::8080 "$FIXTURE" >/dev/null
  base="http://$(docker port "$CONTAINER" 80/tcp | head -1)"
  metrics="http://$(docker port "$CONTAINER" 8080/tcp | head -1)"
  for _ in $(seq 1 60); do
    [ "$(docker inspect -f '{{.State.Health.Status}}' "$CONTAINER" 2>/dev/null)" = healthy ] && break
    sleep 1
  done
}

# get <url> [curl args...] -> "<status>\n<headers>\n\n<body>"
get() { local url="$1"; shift; curl -sS -i --max-time 10 "$@" "$url"; }
status() { curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$@"; }
header() { get "$1" "${@:3}" | tr -d '\r' | awk -v h="$2" 'BEGIN{IGNORECASE=1} $0 ~ "^"h":" {sub("^[^:]*: *",""); print}'; }

check_eq() { # name expected actual
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; fi
}
check_match() { # name pattern actual
  if grep -Eqi -- "$2" <<<"$3"; then ok "$1"; else bad "$1 (expected to match '$2', got '$3')"; fi
}
# Under QEMU user emulation (arm64 smoke on an amd64 runner) ps shows the qemu wrapper instead of
# nginx's process titles, and the emulated kernel lacks io_setup(2) (file-aio), which nginx logs
# as an [emerg] per worker. Both are emulation artifacts, so those checks adapt.
EMU=""
NOISE='^$'
case "$(docker info -f '{{.Architecture}}'):$(docker inspect -f '{{.Architecture}}' "$IMAGE")" in
  x86_64:arm64|aarch64:amd64) EMU=1; NOISE='io_setup() failed (38' ;;
esac
proc_users() { # pattern -> sorted unique users of matching processes
  docker exec "$CONTAINER" sh -c "ps -o user,args | grep '$1' | grep -v grep" | awk '{print $1}' | sort -u | tr '\n' ' '
}
capeff() { docker exec "$CONTAINER" sh -c 'grep CapEff /proc/1/status' | awk '{print $2}'; }

start

# ── Container health ────────────────────────────────────────────
info "Container"
check_eq "healthcheck reports healthy" healthy \
  "$(docker inspect -f '{{.State.Health.Status}}' "$CONTAINER")"
check_match "nginx mainline 1.31 or newer" 'nginx/1\.(3[1-9]|[4-9][0-9])\.' \
  "$(docker run --rm "${LABELS[@]}" --network none "$IMAGE" nginx -v 2>&1)"
check_match "base is Wolfi" '^ID=wolfi$' \
  "$(docker run --rm "${LABELS[@]}" --network none "$IMAGE" cat /etc/os-release)"
check_eq "brotli + zstd modules present" 4 \
  "$(docker run --rm "${LABELS[@]}" --network none "$IMAGE" sh -c 'ls /usr/lib/nginx/modules | grep -c "brotli\|zstd"')"
check_eq "headers-more module present" 1 \
  "$(docker run --rm "${LABELS[@]}" --network none "$IMAGE" sh -c 'ls /usr/lib/nginx/modules | grep -c headers_more')"
check_match "built with PCRE JIT" '(^|[[:space:]])--with-pcre-jit([[:space:]]|$)' \
  "$(docker run --rm "${LABELS[@]}" --network none "$IMAGE" nginx -V 2>&1)"
check_eq "stream and mail modules present" 2 \
  "$(docker run --rm "${LABELS[@]}" --network none "$IMAGE" sh -c 'ls /usr/lib/nginx/modules/ngx_stream_module.so /usr/lib/nginx/modules/ngx_mail_module.so | wc -l')"
check_eq "config parses" 0 \
  "$(docker run --rm "${LABELS[@]}" --network none "$IMAGE" nginx -t >/dev/null 2>&1; echo $?)"
if [ -z "$EMU" ]; then
  check_match "workers run as nginx, not root" 'nginx' \
    "$(docker exec "$CONTAINER" sh -c "ps -o user,args | grep 'worker process' | grep -v grep | head -1")"
  check_eq "no worker process runs as root" 0 \
    "$(docker exec "$CONTAINER" sh -c "ps -o user=,args= | grep 'worker process' | grep -v grep | awk '\$1 == \"root\"' | wc -l")"
fi
check_eq "nginx user is 101:101" "101:101" \
  "$(docker run --rm "${LABELS[@]}" --network none "$IMAGE" sh -c 'echo "$(id -u nginx):$(id -g nginx)"')"
check_eq "nginx user has no login shell" "/sbin/nologin" \
  "$(docker run --rm "${LABELS[@]}" --network none "$IMAGE" sh -c "grep '^nginx:' /etc/passwd | cut -d: -f7")"
check_eq "no setuid/setgid files" 0 \
  "$(docker run --rm "${LABELS[@]}" --network none "$IMAGE" sh -c 'find / -xdev -type f -perm /6000 | wc -l')"
check_eq "upstream license notices ship with the binaries" "brotli headers-more lotuswebagency-nginx nginx zstd" \
  "$(docker run --rm "${LABELS[@]}" --network none "$IMAGE" sh -c 'for d in /usr/share/licenses/*/; do [ -n "$(ls "$d")" ] && basename "$d"; done' | grep -E '^(nginx|brotli|zstd|headers-more|lotuswebagency-nginx)$' | sort | tr '\n' ' ' | sed 's/ $//')"
check_match "nginx's own license is the upstream one, not the image's MIT" 'Igor Sysoev|NGINX' \
  "$(docker run --rm "${LABELS[@]}" --network none "$IMAGE" sh -c 'cat /usr/share/licenses/nginx/LICENSE*')"
if [ -f "$HERE/kit/KIT_REF" ]; then
  check_eq "kit-ref label matches kit/KIT_REF" "$(cat "$HERE/kit/KIT_REF")" \
    "$(docker inspect -f '{{index .Config.Labels "com.lotuswebagency.kit-ref"}}' "$IMAGE")"
fi

# ── SPA behavior ───────────────────────────────────────────────
info "SPA routing"
check_eq "/ serves 200" 200 "$(status "$base/")"
check_eq "deep link falls back to index.html" 200 "$(status "$base/some/client/route")"
check_match "fallback body is index.html" 'id=app' "$(curl -sS --max-time 10 "$base/deep/link")"
check_eq "missing asset under /assets/ is a 404, not the SPA shell" 404 \
  "$(status "$base/assets/nope.js")"
check_eq "/images/ has no index: 200, not a 403" 200 "$(status "$base/images/")"
check_match "/images/ without an index is the SPA" 'id=app' "$(curl -sS --max-time 10 "$base/images/")"
check_eq "/images reaches it in one redirect, no loop" 200 "$(status "$base/images" -L --max-redirs 1)"
for path in /docs/ /docs/index.html; do
  check_match "$path serves the directory's own index" 'id=docs' "$(curl -sS --max-time 10 "$base$path")"
done
check_eq "/docs still redirects to /docs/" "301 /docs/" "$(status "$base/docs") $(header "$base/docs" Location)"
check_match "a loose HTML page is served" 'id=about' "$(curl -sS --max-time 10 "$base/about.html")"
check_eq "a missing .html is an SPA route" 200 "$(status "$base/client/page.html")"
check_match "a missing .html gets the SPA shell" 'id=app' "$(curl -sS --max-time 10 "$base/client/page.html")"

# ── /.well-known/ ───────────────────────────────────────────────
info "/.well-known/"
check_eq "a /.well-known/ file is served" 200 "$(status "$base/.well-known/security.txt")"
check_match "... with its own content" '^Contact:' "$(curl -sS --max-time 10 "$base/.well-known/security.txt")"
check_eq "a missing /.well-known/ file is a 404, not the SPA shell" 404 "$(status "$base/.well-known/nope")"
check_eq "apple-app-site-association is application/json" "application/json" \
  "$(header "$base/.well-known/apple-app-site-association" Content-Type)"
check_eq "dotfiles under /.well-known/ are blocked" 403 "$(status "$base/.well-known/.env")"
check_eq "nested dotfiles under /.well-known/ are blocked" 403 "$(status "$base/.well-known/sub/.env")"
check_eq "/.well-known/.. does not reach a dotfile" 403 "$(status "$base/.well-known/../.env" --path-as-is)"

# ── Caching ─────────────────────────────────────────────────────
info "Cache headers"
check_match "/assets/ immutable" 'immutable' "$(header "$base/assets/app.js" Cache-Control)"
check_match "/assets/ max-age 1y" '31536000' "$(header "$base/assets/app.js" Cache-Control)"
check_match "/assets/ svg is immutable too (^~ beats the image regex)" 'immutable' "$(header "$base/assets/logo-abc.svg" Cache-Control)"
check_match "/assets/ svg max-age 1y" '31536000' "$(header "$base/assets/logo-abc.svg" Cache-Control)"
check_match "static asset 7d" '604800' "$(header "$base/logo.svg" Cache-Control)"
check_match "index.html no-store" 'no-store' "$(header "$base/index.html" Cache-Control)"
index_cache="$(header "$base/index.html" Cache-Control)"
for path in / /deep/link /images/ /docs/ /docs/index.html /about.html; do
  check_eq "$path is revalidated like /index.html" "$index_cache" "$(header "$base$path" Cache-Control)"
done

# ── MIME types ──────────────────────────────────────────────────
info "MIME types"
check_match ".mjs is JavaScript" '^application/javascript' "$(header "$base/module.mjs" Content-Type)"
check_eq ".apk is an Android package" "application/vnd.android.package-archive" \
  "$(header "$base/app.apk" Content-Type)"

# ── Security headers ────────────────────────────────────────────
info "Security headers"
SECURITY_HEADERS=(
  'X-Content-Type-Options: nosniff'
  'X-Frame-Options: SAMEORIGIN'
  'Referrer-Policy: strict-origin-when-cross-origin'
  'Permissions-Policy: camera=(), microphone=(), geolocation=()'
  # The whole line: no includeSubDomains, no preload by default.
  'Strict-Transport-Security: max-age=63072000'
)
# One path per location of the baked config, errors included.
for path in / /index.html /docs /docs/index.html /about.html /images/ /assets/app.js /assets/nope.js /logo.svg \
  /.well-known/security.txt /.well-known/nope /.well-known/apple-app-site-association /.well-known/.env \
  /.env /assets/.env /ping; do
  headers="$(get "$base$path" | tr -d '\r' | sed '/^$/q')"
  missing=""
  for want in "${SECURITY_HEADERS[@]}"; do
    grep -qixF -- "$want" <<<"$headers" || missing+="${want%%:*} "
  done
  check_eq "all security headers on $path" "" "$missing"
done
check_eq "Server header is version-less" "nginx" "$(header "$base/" Server)"
check_eq "dotfiles are blocked" 403 "$(status "$base/.env")"
check_eq "dotfiles under /assets/ are blocked" 403 "$(status "$base/assets/.env")"

# ── Compression ─────────────────────────────────────────────────
info "Compression"
check_match "brotli sibling served for Accept-Encoding: br" '^br$' \
  "$(header "$base/assets/app.js" Content-Encoding -H 'Accept-Encoding: br')"
check_match "zstd sibling served for Accept-Encoding: zstd" '^zstd$' \
  "$(header "$base/assets/app.js" Content-Encoding -H 'Accept-Encoding: zstd')"
check_match "gzip sibling served for Accept-Encoding: gzip" '^gzip$' \
  "$(header "$base/assets/app.js" Content-Encoding -H 'Accept-Encoding: gzip')"
check_match "runtime gzip for a file with no sibling" '^gzip$' \
  "$(header "$base/big.css" Content-Encoding -H 'Accept-Encoding: gzip')"
check_eq "no compression when the client asks for none" "" \
  "$(header "$base/big.css" Content-Encoding -H 'Accept-Encoding: identity')"
check_match "runtime gzip for an Atom feed" '^gzip$' \
  "$(header "$base/feed.atom" Content-Encoding -H 'Accept-Encoding: gzip')"
check_eq "brotli sibling honors a Range request" 206 \
  "$(status "$base/assets/app.js" -H 'Accept-Encoding: br' -H 'Range: bytes=0-3')"

# ── HSTS opt-in ─────────────────────────────────────────────────
info "Stronger HSTS by replacing security-headers.conf"
docker run --rm "${LABELS[@]}" --network none "$IMAGE" cat /etc/nginx/security-headers.conf \
  | sed 's/max-age=63072000/max-age=63072000; includeSubDomains; preload/' > "$tmp/security-headers.conf"
start -v "$tmp/security-headers.conf:/etc/nginx/security-headers.conf:ro"
for path in / /assets/app.js; do
  check_eq "opted-in HSTS on $path" "max-age=63072000; includeSubDomains; preload" \
    "$(header "$base$path" Strict-Transport-Security)"
done

# ── Dynamic modules ─────────────────────────────────────────────
# A user's own nginx.conf loads them with the same relative load_module lines the packages used.
info "Dynamic modules"
cat > "$tmp/modules.conf" <<'CONF'
user nginx;
pid /run/nginx/nginx.pid;
error_log /dev/stderr warn;
load_module "modules/ngx_http_brotli_filter_module.so";
load_module "modules/ngx_http_brotli_static_module.so";
load_module "modules/ngx_http_zstd_filter_module.so";
load_module "modules/ngx_http_zstd_static_module.so";
load_module "modules/ngx_http_headers_more_filter_module.so";
events { worker_connections 64; }
http {
  server {
    listen 80;
    brotli on;
    brotli_types text/css;
    more_set_headers "Server: lwa";
    more_set_headers "X-Headers-More: yes";
    location / { default_type text/css; return 200 "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"; }
  }
  server {
    listen 8080;
    location = /healthz { return 200 "ok\n"; }
  }
}
CONF
start -v "$tmp/modules.conf:/etc/nginx/nginx.conf:ro"
check_eq "load_module for brotli, zstd and headers-more starts nginx" 200 "$(status "$base/")"
check_eq "headers-more replaces the Server header" "lwa" "$(header "$base/" Server)"
check_eq "headers-more adds a header" "yes" "$(header "$base/" X-Headers-More)"
check_eq "runtime brotli filter compresses" "br" \
  "$(header "$base/" Content-Encoding -H 'Accept-Encoding: br')"
start

# ── Read-only root filesystem, all capabilities dropped ─────────
# Recommended run: `--user 101:101` (non-root from the start), no capability at all.
# Only the temp paths are writable, and they are tmpfs owned by 101.
RO_TMPFS=(--tmpfs "/run/nginx:uid=101,gid=101" --tmpfs "/var/lib/nginx/tmp:uid=101,gid=101")
info "Read-only, --cap-drop ALL, --user 101:101"
start --read-only --cap-drop ALL --security-opt no-new-privileges "${RO_TMPFS[@]}" --user 101:101
check_eq "healthy" healthy "$(docker inspect -f '{{.State.Health.Status}}' "$CONTAINER")"
check_eq "still serves the site" 200 "$(status "$base/")"
check_eq "SPA fallback still works" 200 "$(status "$base/some/route")"
check_match "brotli sibling still served" '^br$' \
  "$(header "$base/assets/app.js" Content-Encoding -H 'Accept-Encoding: br')"
if [ -z "$EMU" ]; then
  check_eq "master and workers run as nginx" "nginx " "$(proc_users 'nginx: ')"
fi
check_eq "no effective capabilities" 0000000000000000 "$(capeff)"
check_match "root filesystem is read-only (even for root)" 'Read-only file system' \
  "$(docker exec -u 0 "$CONTAINER" sh -c 'touch /etc/nginx/x 2>&1; touch /usr/x 2>&1' || true)"
check_eq "a log dir for custom configs exists, owned by nginx" "nginx:nginx 755" \
  "$(docker exec "$CONTAINER" stat -c '%U:%G %a' /var/log/nginx)"
logs=""
for _ in $(seq 1 12); do
  logs="$(docker logs "$CONTAINER" 2>&1 | tail -40)"
  grep -q 'GET /' <<<"$logs" && break
  sleep 1
done
check_match "access log reached stdout" 'GET /' "$logs"
check_eq "no alerts or emergencies in the log" 0 \
  "$(docker logs "$CONTAINER" 2>&1 | grep -v "$NOISE" | grep -Ec '\[(alert|emerg|crit)\]' || true)"

# A root master chowns its temp dirs and switches workers to nginx: CHOWN, SETUID, SETGID, nothing else.
info "Read-only, --cap-drop ALL + CHOWN SETUID SETGID (root master, default user)"
start --read-only --cap-drop ALL --cap-add CHOWN --cap-add SETUID --cap-add SETGID --security-opt no-new-privileges \
  --tmpfs /run/nginx --tmpfs /var/lib/nginx/tmp
check_eq "healthy" healthy "$(docker inspect -f '{{.State.Health.Status}}' "$CONTAINER")"
check_eq "still serves the site" 200 "$(status "$base/")"
if [ -z "$EMU" ]; then
  check_match "workers run as nginx" '^nginx $' "$(proc_users 'worker process')"
fi
check_eq "only CHOWN, SETGID and SETUID are effective" 00000000000000c1 "$(capeff)"

info "Read-only, NGINX_DROP_MASTER=true (CHOWN SETUID SETGID)"
start --read-only --cap-drop ALL --cap-add CHOWN --cap-add SETUID --cap-add SETGID \
  --security-opt no-new-privileges "${RO_TMPFS[@]}" -e NGINX_DROP_MASTER=true
check_eq "healthy" healthy "$(docker inspect -f '{{.State.Health.Status}}' "$CONTAINER")"
check_eq "still serves the site" 200 "$(status "$base/")"
if [ -z "$EMU" ]; then
  check_eq "master and workers run as nginx" "nginx " "$(proc_users 'nginx: ')"
fi
check_eq "no effective capabilities after the hand-off" 0000000000000000 "$(capeff)"

if [ "$TESTS" = full ]; then
  start

  # ── Metrics server ────────────────────────────────────────────
  info "Metrics server (:8080)"
  check_eq "/healthz returns 200" 200 "$(status "$metrics/healthz")"
  check_match "/stub_status exposes counters" 'Active connections' \
    "$(curl -sS --max-time 10 "$metrics/stub_status")"
  check_eq "unknown path on :8080 is 404" 404 "$(status "$metrics/")"
  check_eq "/ping is reachable on :80" 200 "$(status "$base/ping")"
  check_eq "/ping sends exactly one Content-Type" 1 \
    "$(get "$base/ping" | tr -d '\r' | grep -ci '^content-type:')"
  # Doubles as a real_ip test: the stub_status ACL matches on the address
  # real_ip resolved to, so a forwarded public client is denied even though
  # the TCP peer is private.
  check_eq "/stub_status denies a forwarded public client" 403 \
    "$(status "$metrics/stub_status" -H 'X-Forwarded-For: 8.8.8.8')"
  check_match "/ping answers pong" 'pong' "$(curl -sS --max-time 10 "$base/ping")"
  check_eq "the healthcheck probe sees /ping on :80" 0 \
    "$(docker exec "$CONTAINER" /usr/local/bin/healthcheck 80 /ping >/dev/null 2>&1; echo $?)"
  check_eq "the healthcheck probe fails on a 404" 1 \
    "$(docker exec "$CONTAINER" /usr/local/bin/healthcheck 8080 /nope >/dev/null 2>&1; echo $?)"
  check_eq "no wget, nc or curl in the image" 0 \
    "$(docker exec "$CONTAINER" sh -c 'command -v wget nc curl | wc -l')"

  # ── Rootless mode ─────────────────────────────────────────────
  info "NGINX_DROP_MASTER=true"
  start -e NGINX_DROP_MASTER=true
  check_eq "container is healthy with a non-root master" healthy \
    "$(docker inspect -f '{{.State.Health.Status}}' "$CONTAINER")"
  check_eq "still serves the site" 200 "$(status "$base/")"
  check_match "master process runs as nginx" '^nginx' \
    "$(docker exec "$CONTAINER" sh -c "ps -o user,args | grep 'master process' | grep -v grep | head -1" | awk '{print $1}')"
  # Also covers the buffered access_log (flush=5s) actually flushing, and the
  # entrypoint's fd chown: a non-root master that can't reopen /dev/stdout
  # logs nothing at all.
  logs=""
  for _ in $(seq 1 12); do
    logs="$(docker logs "$CONTAINER" 2>&1 | tail -40)"
    grep -q 'GET /' <<<"$logs" && break
    sleep 1
  done
  check_match "access log reached stdout as a non-root master" 'GET /' "$logs"
  out="$(docker run --rm "${LABELS[@]}" --network none -e NGINX_DROP_MASTER=true -e NGINX_USER=nope \
    "$IMAGE" nginx -v 2>&1)" && rc=0 || rc=$?
  check_eq "an unknown NGINX_USER exits non-zero instead of staying root" 1 "$rc"
  check_match "... and says why" "user 'nope' does not exist" "$out"
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
fi

# ── Result ──────────────────────────────────────────────────────
printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
