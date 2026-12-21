# Support and lifecycle

Image: [`lotuswebagency/nginx`](https://hub.docker.com/r/lotuswebagency/nginx).
Platforms: `linux/amd64`, `linux/arm64`. Usage and configuration are in [README.md](README.md).

## Tags

| Tag | Contents |
|---|---|
| `latest` | The newest build. Moves on every merge to `main` and on the weekly rebuild. |
| `1.31.11` | The exact nginx version inside the image. Republished in place (new digest, same tag) while that version is current. |
| `1.31` | The newest patch release of that nginx minor. |
| `latest-v3`, `1.31.11-v3`, `1.31-v3` | The same builds compiled for x86-64-v3 (amd64) or armv9-a (arm64). Newer CPUs only; see the [README](README.md#tags). |

Version tags are read out of the image after it is built and tested, so a tag
can never claim a version the image does not actually run.

## What "supported" means

A tag is supported while it is being rebuilt. `latest` and the current version
tags are rebuilt weekly (Monday, ~03:25 UTC) so they pick up base-image and
package security updates without anyone filing a bump. Older version tags stay
pullable, but they are frozen: no rebuilds, no CVE fixes.

The image follows nginx's mainline branch (odd minors: 1.31, 1.33, ...). There is no long-term-support
tag; if you need a frozen artifact, freeze it yourself by digest.

`dementev/nginx` (Alpine, nginx 1.30) stays available as it is; new work happens in `lotuswebagency/nginx`.
The [README](README.md#migrating-from-dementevnginx) lists what changed.

## Pinning

Pin the digest, not the tag:

```dockerfile
FROM lotuswebagency/nginx:1.31@sha256:...
```

That gives you a byte-identical base until you choose to move, while the tag in
front of it still tells you what it is. Renovate and Dependabot both understand
this form and will open a pull request when the digest changes.

## Patch cadence

| Trigger | What happens |
|---|---|
| Merge to `main` | Full build, tests, Trivy gate, publish, sign |
| Weekly cron | Same pipeline, no source change: picks up Wolfi package updates |
| nginx or module release | A hand-bumped pin in a release pass, then the same pipeline |
| Fixable CRITICAL/HIGH CVE | The build fails and nothing is published until it is fixed or explicitly accepted in `.trivyignore` |

## Breaking changes

Anything that changes the default served behavior (the baked `nginx.conf`,
the ports, UID/GID 101, the entrypoint contract) is called out in the pull request and in
the release notes. Config changes land with a test in `tests.sh` covering the
new behavior.

## Getting help

Open an issue at
[github.com/LotusWebAgency/docker-images-nginx/issues](https://github.com/LotusWebAgency/docker-images-nginx/issues).
Security reports go through [SECURITY.md](SECURITY.md) instead.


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
