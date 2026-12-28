# syntax=docker/dockerfile:1.29@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183
# Reusable nginx base image, designed to live BEHIND a reverse proxy
# (HAProxy / Traefik / Angie / nginx) on a docker network.
#
# nginx mainline compiled from source with the family kit (kit/nginx-build.sh),
# plus brotli, zstd and headers-more dynamic modules and a separate metrics server
# on :8080 exposing stub_status for nginx-prometheus-exporter.
#
# Consumers (an SPA repo, a static-site repo): FROM <this image>, drop the site into
# /app and, optionally, supply a custom /etc/nginx/nginx.conf. The baked nginx.conf
# serves /app on :80 with SPA-friendly defaults, baseline security headers and
# X-Forwarded-For trust for any RFC1918/ULA hop.

# The family Wolfi base (kit/wolfi-base.digest). Refreshed by hand in release passes; CI verifies
# its Chainguard signature before building on it. `apk upgrade` below still refreshes packages on
# every rebuild.
ARG WOLFI_IMAGE=cgr.dev/chainguard/wolfi-base:latest@sha256:0832f44406b8c9adac5783a829e2cae1daa7a7f32f56e61135f13151995385fc

# Sources compiled here. Each sha256 is of the tarball at the URL below; update both in one commit.
# nginx mainline: https://nginx.org/download/ (the .asc signature was verified with nginx.org's keys).
ARG NGINX_VERSION=1.31.11
ARG NGINX_SHA256=70a9423c0adb82c6092ce2aed7b724c0fb5a50ca15749b1be36f5d76eb19915e
# ngx_brotli has no release since 1.0.0rc; this is its current master. patches/ngx_brotli-ranges.patch
# fixes the Range handling of .br siblings and of a 416 response.
ARG NGX_BROTLI_COMMIT=53e0fb55f250f48fe80c0ddbf6c0f7103cdbaae1
ARG NGX_BROTLI_SHA256=27a4352dae4ba4922f9f013f3f0d02359aceeef2701872efa42849c3ba05457a
# zstd-nginx-module 0.1.1, the tag the Alpine package built.
ARG ZSTD_MODULE_VERSION=0.1.1
ARG ZSTD_MODULE_SHA256=707d534f8ca4263ff043066db15eac284632aea875f9fe98c96cea9529e15f41
# headers-more v0.42.
ARG HEADERS_MORE_COMMIT=e30b10e0bb1cfb042d76ba3a865410ff95d65660
ARG HEADERS_MORE_SHA256=7ae52431c2dd9dd98970d05b4b017e55b9261af1bdfdbf827633daf730503503
# baseline or v3 (x86-64-v3 / armv9-a); CI passes it per matrix leg.
ARG UARCH=baseline

FROM ${WOLFI_IMAGE} AS build
ARG NGINX_VERSION
ARG NGINX_SHA256
ARG NGX_BROTLI_COMMIT
ARG NGX_BROTLI_SHA256
ARG ZSTD_MODULE_VERSION
ARG ZSTD_MODULE_SHA256
ARG HEADERS_MORE_COMMIT
ARG HEADERS_MORE_SHA256
ARG UARCH
# GCC_SPEC_FILE switches off Wolfi's default hardening so kit/cflags.sh decides every flag.
ENV GCC_SPEC_FILE=no-hardening.spec COMPILER=gcc
RUN apk upgrade --no-cache \
    && apk add --no-cache build-base bash curl patch pcre2-dev openssl-4.0-dev zlib-dev brotli-dev zstd-dev
COPY kit/arch.sh kit/cflags.sh kit/isa-gate-x86-64-v3.c kit/nginx-build.sh /kit/
COPY patches/ /patches/
RUN set -eux; \
    VERSION="$NGINX_VERSION" UARCH="$UARCH" ISA_GATE_IMAGE=nginx \
    TARBALL_URL="https://nginx.org/download/nginx-${NGINX_VERSION}.tar.gz" TARBALL_SHA256="$NGINX_SHA256" \
    MODULES="$(printf '%s\n' \
      "brotli=https://codeload.github.com/google/ngx_brotli/tar.gz/${NGX_BROTLI_COMMIT}@${NGX_BROTLI_SHA256}" \
      "zstd=https://codeload.github.com/tokers/zstd-nginx-module/tar.gz/refs/tags/${ZSTD_MODULE_VERSION}@${ZSTD_MODULE_SHA256}" \
      "headers-more=https://codeload.github.com/openresty/headers-more-nginx-module/tar.gz/${HEADERS_MORE_COMMIT}@${HEADERS_MORE_SHA256}")" \
    MODULE_PATCHES="brotli=/patches/ngx_brotli-ranges.patch" \
    CONFIGURE_EXTRA="--error-log-path=/dev/stderr --http-log-path=/dev/stdout" \
    /kit/nginx-build.sh nginx
# The HEALTHCHECK probe, built like the server (the v3 gate included).
COPY healthcheck.c /src/healthcheck.c
RUN set -eux; \
    CFLAGS="$(/kit/cflags.sh "$UARCH" c)"; LDFLAGS="$(/kit/cflags.sh "$UARCH" ld)"; \
    mkdir -p /out/rootfs/usr/local/bin; \
    if [ "$(/kit/arch.sh)" = amd64 ] && [ "$UARCH" = v3 ]; then \
      gcc $(/kit/cflags.sh baseline c) -DISA_GATE_IMAGE='"nginx"' -c /kit/isa-gate-x86-64-v3.c -o /tmp/isa-gate.o; \
      gcc $CFLAGS /src/healthcheck.c /tmp/isa-gate.o $LDFLAGS -o /out/rootfs/usr/local/bin/healthcheck; \
    else \
      gcc $CFLAGS /src/healthcheck.c $LDFLAGS -o /out/rootfs/usr/local/bin/healthcheck; \
    fi; \
    strip --strip-unneeded /out/rootfs/usr/local/bin/healthcheck; \
    readelf -d /out/rootfs/usr/local/bin/healthcheck | sed -n 's/.*(NEEDED).*\[\([^]]*\)\].*/so:\1/p' >> /out/runtime-dependencies; \
    sort -u -o /out/runtime-dependencies /out/runtime-dependencies

FROM ${WOLFI_IMAGE}
ARG WOLFI_IMAGE
ARG NGINX_VERSION
ARG NGX_BROTLI_COMMIT
ARG ZSTD_MODULE_VERSION
ARG HEADERS_MORE_COMMIT
ARG UARCH
LABEL org.opencontainers.image.title="nginx" \
      org.opencontainers.image.description="Reusable nginx base on Wolfi: mainline built from source, brotli + zstd + headers-more modules, Prometheus stub_status." \
      org.opencontainers.image.url="https://hub.docker.com/r/lotuswebagency/nginx" \
      org.opencontainers.image.documentation="https://github.com/LotusWebAgency/docker-images-nginx#readme" \
      org.opencontainers.image.source="https://github.com/LotusWebAgency/docker-images-nginx" \
      org.opencontainers.image.vendor="Lotus Web Agency" \
      org.opencontainers.image.authors="Vasilii Dementev https://vasiliidementev.com" \
      org.opencontainers.image.licenses="MIT AND BSD-2-Clause" \
      org.opencontainers.image.base.name="${WOLFI_IMAGE%%@*}" \
      org.opencontainers.image.base.digest="${WOLFI_IMAGE##*@}" \
      com.lotuswebagency.uarch="${UARCH}" \
      com.lotuswebagency.nginx.version="${NGINX_VERSION}" \
      com.lotuswebagency.ngx-brotli.commit="${NGX_BROTLI_COMMIT}" \
      com.lotuswebagency.zstd-nginx-module.version="${ZSTD_MODULE_VERSION}" \
      com.lotuswebagency.headers-more.commit="${HEADERS_MORE_COMMIT}"

# Entrypoint knobs. NGINX_DROP_MASTER=true runs the master as NGINX_USER
# instead of root; see docker-entrypoint.sh.
ENV NGINX_USER=nginx

# Runtime libraries come from Wolfi packages, resolved from what the binary and the modules link
# against (so: names), so a CVE fix in any of them arrives with the weekly rebuild.
# su-exec is the NGINX_DROP_MASTER hand-off. ca-certificates and tzdata are NOT installed: this
# nginx makes no outbound TLS calls and logs in UTC. A downstream image that needs either adds them.
RUN --mount=from=build,source=/out/runtime-dependencies,target=/tmp/runtime-dependencies \
    set -eux; \
    apk upgrade --no-cache; \
    apk add --no-cache su-exec $(cat /tmp/runtime-dependencies); \
    # 101:101, as the official nginx image. Home /nonexistent, no login shell.
    addgroup -g 101 nginx; \
    adduser -D -H -u 101 -G nginx -h /nonexistent -s /sbin/nologin nginx

COPY --from=build /out/rootfs/ /
# The pid file and the *_temp paths are owned by nginx, so a non-root master
# (NGINX_DROP_MASTER=true, or `user: 101:101`) needs no extra work. After the COPY, which
# brings its own root-owned /run/nginx.
# load_module "modules/x.so" resolves against the prefix, so users' existing lines keep working.
# .mjs and .apk are missing from nginx's mime.types. Added to that file, so a config that replaces
# nginx.conf and still includes it gets them too; the greps fail the build if the edit misses.
RUN sed -i -e 's|^\( *application/javascript  *\)js;|\1js mjs;|' \
           -e 's|^}|    application/vnd.android.package-archive          apk;\n}|' /etc/nginx/mime.types \
    && grep -Eq '^ *application/javascript +js mjs;$' /etc/nginx/mime.types \
    && grep -Eq '^ *application/vnd\.android\.package-archive +apk;$' /etc/nginx/mime.types
RUN mkdir -p /run/nginx /var/lib/nginx/tmp /var/log/nginx /app \
    && chown nginx:nginx /run/nginx /var/lib/nginx/tmp /var/log/nginx \
    && chmod 0755 /var/log/nginx \
    && ln -s /usr/lib/nginx/modules /var/lib/nginx/modules
COPY --chmod=0755 docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
COPY --chmod=0644 conf/ /etc/nginx/
COPY LICENSE /usr/share/licenses/lotuswebagency-nginx/LICENSE

# Build-time gate: a typo in the baked config, or a module that does not load, fails the build
# instead of crash-looping a container at deploy time.
#
# `nginx -t` runs as root here and can leave root-owned droppings behind, such as the pid file,
# which a non-root master (NGINX_DROP_MASTER=true) then cannot write.
RUN set -eux; \
    nginx -t; \
    rm -f /run/nginx/nginx.pid

# Final stage, last: strips setuid/setgid bits, removes the busybox applets with no job here, and
# clears the apk cache, docs and /tmp.
RUN --mount=type=bind,source=kit/harden.sh,target=/mnt/harden.sh \
    sh /mnt/harden.sh

WORKDIR /app

# The kit commit kit/ was vendored from; build-image passes it, tests.sh checks it equals kit/KIT_REF.
# Last, so a kit bump does not rebuild the layers above.
ARG KIT_REF
LABEL com.lotuswebagency.kit-ref="${KIT_REF}"

# 80   site traffic
# 8080 Prometheus stub_status + healthz (scrape target; never publish to the host)
EXPOSE 80/tcp 8080/tcp

# /healthz returns 200 from the metrics server even before any /app content exists. The probe is a
# small C program (healthcheck.c), exec form: no shell per probe.
HEALTHCHECK --interval=10s --timeout=3s --start-period=5s --retries=3 \
    CMD ["/usr/local/bin/healthcheck"]

STOPSIGNAL SIGQUIT
ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
CMD ["nginx", "-g", "daemon off;"]
