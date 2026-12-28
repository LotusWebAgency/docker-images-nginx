# nginx

Reusable nginx base image for static sites and SPAs, designed to live
**behind a reverse proxy** (HAProxy / Traefik / Angie / nginx) on a
docker network. TLS, HTTP/2 and public-internet exposure are handled
by the proxy in front; this layer just serves files fast and cheap.

Published as [`lotuswebagency/nginx`](https://hub.docker.com/r/lotuswebagency/nginx)
for `linux/amd64` and `linux/arm64`. Coming from `dementev/nginx`? See
[Migrating from `dementev/nginx`](#migrating-from-dementevnginx).

`FROM` it in your project's Dockerfile, drop your build output into
`/app`, and you're done.

## Tags

| Tag | Contents |
|---|---|
| `latest` | The newest build. |
| `1.31.11` | The exact nginx version inside the image. |
| `1.31` | The newest patch of that nginx minor. |
| `latest-v3`, `1.31.11-v3`, `1.31-v3` | The same builds compiled for x86-64-v3 (amd64) or armv9-a (arm64). |

Version tags are read out of the image *after* it is built and tested, so a tag
can never claim a version the image does not run. Lifecycle and pinning:
[SUPPORT.md](SUPPORT.md).

**The `-v3` tags are for newer CPUs only.** On amd64 they need x86-64-v3 (AVX2, BMI1/2,
FMA: Intel Haswell / AMD Excavator and later) and exit with code 127 and a message on an
older CPU instead of dying with `SIGILL` later. On arm64 they target armv9-a with SVE2
(Neoverse N2/V2 and later: Graviton4, Axion, Cobalt 100, Grace), not Graviton2/3, Ampere or
Apple silicon. If you are unsure, use the tags without the suffix.

## What's in the image

- **[Wolfi](https://github.com/wolfi-dev)** base, pinned by digest, refreshed in release passes;
  the weekly rebuild runs `apk upgrade`.
- **nginx mainline**, compiled from the sha256-pinned source tarball with the family build kit
  (`kit/nginx-build.sh`): PIE, full RELRO, stack protector, `_FORTIFY_SOURCE=3`, CET on amd64
  and branch protection on arm64. `nginx -V` lists the configure arguments.
- **brotli** static and filter modules ([ngx_brotli](https://github.com/google/ngx_brotli),
  with a patch for Range requests on `.br` siblings), **zstd** static and filter modules
  ([zstd-nginx-module](https://github.com/tokers/zstd-nginx-module)) and **headers-more**
  ([headers-more-nginx-module](https://github.com/openresty/headers-more-nginx-module)), as
  dynamic modules in `/usr/lib/nginx/modules`. The baked config loads brotli and zstd.
- **stub_status** on a separate metrics server (`:8080`) for
  `nginx-prometheus-exporter` scrape, with `/healthz` for liveness.
- A small C probe (`/usr/local/bin/healthcheck`) for the `HEALTHCHECK`, so the image
  carries no `curl`, `wget` or `nc`.
- `su-exec` + a small entrypoint, for the optional rootless mode below.
- User `nginx` is 101:101, as in the official image.
- No setuid/setgid bits, busybox network applets removed, and a `nginx -t` gate so a typo in the
  baked config fails the build.
- No `ca-certificates`, no `tzdata`: this nginx makes no outbound TLS
  calls and logs in UTC. Add either back in a downstream image if needed.

Only what is listed above is built and tested. The `nginx -V` of the Alpine-based
`dementev/nginx` also showed modules (xslt, image_filter, geoip, perl, njs, ...) that its
image never installed; they are not here either.

## Default behavior

- Listens on `:80` (with `SO_REUSEPORT`), serves `/app/` as an SPA:
  - `try_files $uri $uri/ /index.html` for client-side routing. A directory without its own
    `index.html` gets the SPA shell too (a slash-less directory URL first redirects to `/images/`).
  - `/assets/` cached `1y, immutable` (Vite/webpack content-hashed names), whatever the file
    extension (`^~`, so it wins over the image-extension rule). A missing file there is a 404,
    not the SPA shell.
  - Other static assets outside `/assets/` (svg/png/woff/…) cached `7d`.
  - `/index.html` and every other HTML file outside `/assets/` and `/.well-known/` served
    `no-store, must-revalidate` (per-request CSP nonce friendly).
  - `/.well-known/` served as static files (ACME challenges, `security.txt`, app links); a missing
    one is a 404, and `apple-app-site-association` is sent as `application/json`.
  - Dotfiles anywhere else, and below `/.well-known/`, are a 403.
  - `.mjs` is `application/javascript` and `.apk` is `application/vnd.android.package-archive`
    (both added to `/etc/nginx/mime.types`, so a custom `nginx.conf` that includes it gets them too).
- Emits baseline security headers (HSTS, X-Frame-Options,
  Referrer-Policy, Permissions-Policy, X-Content-Type-Options) on
  **every** response. CSP is intentionally not set: tune per app. See [HSTS](#hsts).
- Trusts `X-Forwarded-For` from any RFC1918 / loopback / ULA hop, so
  `$remote_addr` and access logs reflect the real client IP.
- Returns `pong` on `/ping`.
- Listens on `:8080`, exposes `stub_status` (RFC1918 + loopback) and
  `/healthz` (returns `ok`).
- Compression: pre-compressed `.br` / `.zst` / `.gz` siblings served
  via `*_static`. Runtime brotli/zstd are off (the proxy in front does
  any re-encoding); gzip stays on as a runtime fallback.
- File-descriptor + stat cache (`open_file_cache`, 2000 entries).
- `absolute_redirect off`: redirects stay relative so the internal
  container hostname can't leak via `Location:`.
- Healthcheck: `/usr/local/bin/healthcheck` requests `http://127.0.0.1:8080/healthz` every 10s.

### Tuning targets

Tuned for "small footprint, fast on the hot path":

- 2 workers, 512 connections each (1024 slots, well above any sane
  proxy pool). Override with `worker_processes` in a downstream
  `nginx.conf` if you need more.
- Sized for static delivery: `sendfile + tcp_nopush + tcp_nodelay`,
  `sendfile_max_chunk 2m` to keep tail latency predictable, no `aio`
  (page-cache hits dominate; threads sat idle).
- **Buffered access log** (`buffer=32k flush=5s`): one `write()` per
  ~32 KiB instead of one per request. The Docker log driver reads
  stdout through a pipe and `json-file` can block the writing worker,
  so unbuffered logging shows up as request latency under load. Cost:
  logs lag by up to 5s, and the tail is lost on `SIGKILL` (a graceful
  `SIGQUIT` stop flushes).
- `keepalive_requests 10000`: the only client is the proxy in front,
  reusing a handful of long-lived connections; nginx's default of 1000
  forces a needless TCP re-handshake every 1000 requests.
- `reset_timedout_connection on`, `log_not_found off`.
- HTTP/1.1 only on the proxy hop. HTTP/2 multiplexing buys nothing on a
  small persistent backend pool, and HTTP/3 (QUIC/UDP) is pointless on
  a docker bridge with zero packet loss. Both are compiled in if you
  replace the config.

> **Security note:** because XFF is trusted from any private range, do
> NOT publish `:80` directly to the public internet. The trusted-proxy
> assumption is what makes that safe.

## HSTS

The default is `Strict-Transport-Security: max-age=63072000`, for the answering host only. To
cover every subdomain and allow preloading, do it once you know all of them serve HTTPS:

```dockerfile
RUN sed -i 's/max-age=63072000/max-age=63072000; includeSubDomains; preload/' /etc/nginx/security-headers.conf
```

Changed default: the image used to send `includeSubDomains; preload`. A browser that stored that
policy keeps it until it receives the new header from the same host over HTTPS, and a domain
already on the [preload list](https://hstspreload.org) stays there until you remove it.

The header does not depend on `X-Forwarded-Proto`: browsers ignore HSTS received over plain HTTP.

## Using as a base

```dockerfile
# Your project's Dockerfile
FROM lotuswebagency/nginx:latest
COPY --from=build /app/dist /app
```

That's it for an SPA: the default vhost already does try_files,
caching, and security headers.

### Read-only root filesystem, no capabilities

Run it as 101:101 with every capability dropped. Only the pid and temp
paths need to be writable:

```yaml
services:
  frontend:
    image: lotuswebagency/nginx:latest
    user: "101:101"
    read_only: true
    cap_drop: [ALL]
    security_opt: ["no-new-privileges:true"]
    tmpfs:
      - /run/nginx:uid=101,gid=101
      - /var/lib/nginx/tmp:uid=101,gid=101
```

`tests.sh` runs this, and two more variants: the default root master with
`cap_add: [CHOWN, SETUID, SETGID]` (it chowns its temp dirs and switches the workers to
`nginx`; use plain `tmpfs` mounts there), and `NGINX_DROP_MASTER=true` with the same three
capabilities. Without a capability the master cannot do its part and nginx exits at startup.

### Rootless mode

The master runs as root by default and the `user nginx;` directive
handles worker privilege separation, matching the stock nginx image.
Set `NGINX_DROP_MASTER=true` to run the master as `nginx` too:

```yaml
services:
  frontend:
    image: lotuswebagency/nginx:latest
    environment:
      NGINX_DROP_MASTER: "true"
```

Ports 80/8080 still bind (Docker sets
`net.ipv4.ip_unprivileged_port_start=0` inside the container), and the
image already ships `/run/nginx` and `/var/lib/nginx/tmp` owned by
`nginx`, so nothing else needs adjusting. nginx logs one warning that
`user nginx;` is ignored: expected, a non-root master can't switch
users. The entrypoint needs `CHOWN`, `SETUID` and `SETGID` to hand over the log pipes and
drop the privileges; the master holds no capability afterwards. Setting `user: "101:101"`
instead needs none.

`NGINX_USER` (default `nginx`) is the user the master drops to. If it does not exist, the
container exits with an error.

### Custom vhost

To replace the default `:80` server block, ship your own
`/etc/nginx/conf.d/default.conf`, but FIRST replace the inline `server
{ listen 80 … }` block in `/etc/nginx/nginx.conf` with
`include /etc/nginx/conf.d/*.conf;` (the default config doesn't
auto-include `conf.d/`; that's deliberate, so the simplest case stays
single-file).

The `set_real_ip_from` / `real_ip_header X-Forwarded-For` block is at
`http{}` level in the base config, so any custom server block
automatically gets correct client IPs without per-vhost includes.

Security headers live in `/etc/nginx/security-headers.conf` and are
`include`d, not inherited: `add_header` does **not** merge across
config levels, so any `location` that sets a header of its own (the
cache-control ones do) drops everything inherited from `server`. Add
the same `include` to every location you give its own headers.

### Dynamic modules

The modules sit in `/usr/lib/nginx/modules`, and `/var/lib/nginx/modules` (the
prefix-relative path) points at it, so a `load_module "modules/<file>.so";` line works:

| Module | Files |
|---|---|
| brotli | `ngx_http_brotli_filter_module.so`, `ngx_http_brotli_static_module.so` |
| zstd | `ngx_http_zstd_filter_module.so`, `ngx_http_zstd_static_module.so` |
| headers-more | `ngx_http_headers_more_filter_module.so` |
| stream, mail | `ngx_stream_module.so`, `ngx_mail_module.so` (nginx's own, built as dynamic) |

The baked config loads brotli and zstd. Add `load_module` for the others in your own `nginx.conf`.

Alpine's `include /etc/nginx/modules/*.conf;` loads nothing here: `/etc/nginx/modules` does not exist, so list each `load_module` line yourself.

## Prometheus

Drop a `nginx-prometheus-exporter` sidecar in compose and point it at
`<this-container>:8080/stub_status`. One exporter can scrape multiple
nginx containers via repeated `--nginx.scrape-uri=...`.

```yaml
services:
  nginx-exporter:
    image: nginx/nginx-prometheus-exporter:1.5.5
    command:
      - --nginx.scrape-uri=http://frontend:8080/stub_status
      - --nginx.scrape-uri=http://admin:8080/stub_status
    expose: ["9113"]
```

## Tests

`IMAGE=lotuswebagency/nginx:latest ./tests.sh` layers a fixture SPA on top of an image you
already built (it never builds one) and asserts the behavior this image promises: SPA
fallback (directories included), `/.well-known/` and dotfiles, cache headers, MIME types,
security headers on every location and the HSTS opt-in, `.br`/`.zst`/`.gz` sibling
selection (and Range on a sibling), runtime gzip, PCRE JIT in `nginx -V`, the stream and mail
module files, the `load_module` lines for brotli, zstd and headers-more, `:8080` healthz/stub_status,
the healthcheck probe, user 101:101, no setuid files, the three read-only runs with
`--cap-drop ALL`, and rootless mode. CI runs the kit's ELF audit (`kit/elf-audit.sh`) and
microarchitecture gate (`kit/uarch.sh`: a `-v3` image must refuse an emulated Nehalem CPU, a
baseline image must run) separately. `TESTS=smoke` runs the subset that CI repeats for arm64
under QEMU.

## CI

`.github/workflows/ci.yml` calls the shared reusable workflow in
[LotusWebAgency/docker-images-workflows](https://github.com/LotusWebAgency/docker-images-workflows), once for
`baseline` and once for `v3`. A PR builds `linux/amd64`, runs `tests.sh`, the ELF audit, the
microarchitecture check and a Trivy gate (fails on fixable CRITICAL/HIGH) without publishing, plus a
`linux/arm64` build that runs the smoke subset under QEMU; merging to `main` publishes the
`linux/amd64` + `linux/arm64` manifests to Docker Hub as `lotuswebagency/nginx` with the version tags
derived from the built image, SBOM, max-mode provenance and Cosign keyless signing. A weekly cron
rebuilds to pick up base-image and package updates.

## Versioning

nginx, the three modules and the Wolfi base are pinned in the `Dockerfile` (source tarballs
by sha256, the base by digest) and bumped by hand in release passes. Wolfi runtime libraries
(OpenSSL, PCRE2, zlib, brotli, zstd) float: the weekly rebuild runs `apk upgrade`, and a build
publishes only after `tests.sh` and the Trivy gate pass.

To pin this image, pin its digest; every digest is Cosign-signed and carries an SBOM:

```dockerfile
FROM lotuswebagency/nginx:1.31@sha256:...
```

## Migrating from `dementev/nginx`

`dementev/nginx` stays available as it is; new work happens in `lotuswebagency/nginx`. Change the
image name; the contract (baked `nginx.conf`, port 80, `:8080` metrics and `/healthz`,
`/app`, `NGINX_DROP_MASTER`) is the same. What differs:

| | `dementev/nginx` | `lotuswebagency/nginx` |
|---|---|---|
| Base | Alpine (musl) | Wolfi (glibc) |
| nginx | 1.30 stable line, Alpine's package | mainline 1.31, compiled from source |
| OpenSSL | 3.5 | 4.0 |
| User | `nginx` UID 101, GID 102 (and the `www-data` group) | `nginx` 101:101, as in the official image; no other group |
| Binary | `/usr/sbin/nginx` | `/usr/bin/nginx` (Wolfi merges `/usr/sbin`); it is on `PATH` either way |
| Healthcheck | `wget` | `/usr/local/bin/healthcheck`; the image has no `wget`, `nc` or `curl` |
| Modules | brotli, zstd | brotli, zstd, headers-more; stream and mail as dynamic modules |
| Tags | `1.30.9`, `1.30`, `latest` | `1.31.11`, `1.31`, `latest`, plus `-v3` |
| Log paths | compiled defaults under `/var/lib/nginx/logs` | `/dev/stderr` and `/dev/stdout` |
| Signature | `vdementev/docker-workflows`, `vdementev/nginx-docker` | `LotusWebAgency/docker-images-workflows`, `LotusWebAgency/docker-images-nginx` |

Things to check on the way over:

- Files that a bind mount or volume gives to GID 102 are no longer group-readable by the
  `nginx` user. Chown them to 101:101, or make them world-readable (the usual static
  site is).
- A downstream image that ran `apk add` for Alpine packages needs the Wolfi package names, and
  anything that called `wget` inside the container needs another client.
- nginx 1.31 is the mainline branch: it gets features and fixes first, and the `1.30` tags
  stay on the old line.
- A custom `nginx.conf` keeps working unchanged, including `load_module "modules/…"` lines and
  `/run/nginx/nginx.pid`. `/var/log/nginx` exists (owned by `nginx`), so configs that log there start.

## Security and provenance

Every published digest is built by the shared pipeline in
[LotusWebAgency/docker-images-workflows](https://github.com/LotusWebAgency/docker-images-workflows).
Pull requests build, test and scan without publishing; `main` is
branch-protected, so nothing reaches Docker Hub without a green check behind it.
A Trivy gate fails the build on any *fixable* CRITICAL or HIGH finding, and each
published digest carries an SBOM, max-mode SLSA provenance and a keyless Cosign
signature.

Verify what you pulled:

```sh
cosign verify \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity-regexp '^https://github\.com/LotusWebAgency/docker-images-workflows/\.github/workflows/build-image\.yml@' \
  --certificate-github-workflow-repository LotusWebAgency/docker-images-nginx \
  --certificate-github-workflow-ref refs/heads/main \
  lotuswebagency/nginx:latest
```

[SECURITY.md](SECURITY.md) is the reporting channel and the response
targets; [SUPPORT.md](SUPPORT.md) covers tag lifecycle, pinning and
patch cadence.

Issues and pull requests:
[github.com/LotusWebAgency/docker-images-nginx](https://github.com/LotusWebAgency/docker-images-nginx).
Need this kind of infrastructure built or maintained for your own stack?
[lotuswebagency.com](https://lotuswebagency.com).

Packaging in this repository is MIT licensed, see [LICENSE](LICENSE). nginx, ngx_brotli,
zstd-nginx-module, headers-more and the Wolfi packages keep their own upstream licenses; the image
ships their notices under `/usr/share/licenses/`, and this repository's own license as
`/usr/share/licenses/lotuswebagency-nginx/LICENSE`.

## Related images

The Lotus Web Agency image family on Docker Hub:

| Image | What it does |
|---|---|
| [`lotuswebagency/php`](https://hub.docker.com/r/lotuswebagency/php) — [source](https://github.com/LotusWebAgency/docker-images-php) | PHP 7.0 to 8.5 compiled from source on Wolfi, hardened and signed |
| [`lotuswebagency/mysql-percona`](https://hub.docker.com/r/lotuswebagency/mysql-percona) — [source](https://github.com/LotusWebAgency/docker-images-mysql-percona) | Percona Server for MySQL 8.4 and 9.7 LTS with XtraBackup, compiled from source with PGO and hardened |
| [`lotuswebagency/nginx-nodejs`](https://hub.docker.com/r/lotuswebagency/nginx-nodejs) — [source](https://github.com/LotusWebAgency/docker-images-nginx-nodejs) | Rootless Node.js runtime behind Nginx, with sanitized logs and optional Loki delivery |
| [`lotuswebagency/angie`](https://hub.docker.com/r/lotuswebagency/angie) — [source](https://github.com/LotusWebAgency/docker-images-angie) | Public-facing reverse proxy and TLS terminator: Angie, the nginx fork, with brotli, zstd and cache-purge |
| [`lotuswebagency/nginx`](https://hub.docker.com/r/lotuswebagency/nginx) — [source](https://github.com/LotusWebAgency/docker-images-nginx) | nginx mainline for static sites and SPAs behind that proxy |
| [`lotuswebagency/adminer`](https://hub.docker.com/r/lotuswebagency/adminer) — [source](https://github.com/LotusWebAgency/docker-images-adminer) | Adminer 6 with ten database drivers and native dumps and restores, for reaching the databases above |
| [`lotuswebagency/deploy`](https://hub.docker.com/r/lotuswebagency/deploy) — [source](https://github.com/LotusWebAgency/docker-images-deploy) | Docker CLI, buildx, compose, ssh, rsync and friends for CI and deploy jobs, with an sshd sidecar mode |
| [`lotuswebagency/postgres`](https://hub.docker.com/r/lotuswebagency/postgres) — [source](https://github.com/LotusWebAgency/docker-images-postgres) | Percona Server for PostgreSQL 19 compiled from source on Wolfi, with pgvector, pg_cron and pg_tde, a drop-in for the official image |

Built by [Lotus Web Agency](https://lotuswebagency.com) and [Vasilii Dementev](https://vasiliidementev.com).
