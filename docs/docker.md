# The Docker stack on costico-shared-3

zorzon.com.ro (the choice page), design., jewelry., admin. and www. run on
`costico-shared-3`, a shared ARM64 server of COSTICO, from `/srv/edp`. The old
setup (`docker-compose.prod.yml`, Caddy on 80/443, built on the server by hand)
stays as it is until the cutover.

| | |
|---|---|
| Stack | `compose.production.yml`, compose project `edp` |
| Images | built in CI for arm64 (`.github/workflows/ci.yml`): `ghcr.io/echipa-de-proiectare/zorzon2-backend` (Strapi, `docker/backend/Dockerfile`) and `-frontend` (the Vite build behind nginx, `docker/frontend/Dockerfile`), tagged with the commit |
| Strapi | Node 22, in two colours (`backend`, `backend_green`) for deploys without downtime. Strapi syncs the database schema with the content types as it starts; its health check is `/_health` |
| Database | PostgreSQL 15 with pgBackRest (`docker/postgres/`): WAL archived continuously, backups in the bucket `costico-edp-pgbackrest` |
| Uploads | the `media` volume (`/app/public/uploads`), copied every night to `costico-edp-media` |
| Proxy | Caddy (`docker/caddy/Caddyfile`), plain HTTP on `127.0.0.1:8123`. In front of it the host's Cloudflare tunnel (temporary names) and the host's own proxy on 80/443 (the real names, Let's Encrypt) |
| Settings | `.env` next to the compose file (`.env.example`), written by Ansible from costico-infrastructure |

## The names

The same site image serves the three sites; `frontend/src/site.js` tells them
apart by hostname and finds the API at `admin.` of the same domain
(`VITE_API_URL`, if set at build time, wins: that is how `npm run dev` reaches a
local Strapi). Before the cutover the stack also answers on temporary names
under `costico.eu`, whose certificate covers one level of names, so the parts
are joined with a hyphen:

| Real name | Temporary name |
|---|---|
| zorzon.com.ro | edp.costico.eu |
| design.zorzon.com.ro | design-edp.costico.eu |
| jewelry.zorzon.com.ro | jewelry-edp.costico.eu |
| admin.zorzon.com.ro | admin-edp.costico.eu |

`/sitemap.xml` on the sites is answered by Strapi (`/api/sitemap.xml`,
`/api/jewels/sitemap.xml` on jewelry.), as nginx does on the old server.

## Deploys

`deploy/docker-deploy.sh` (by hand, as the `deploy` user, from `/srv/edp`):

```bash
deploy/docker-deploy.sh             # the images of the commit checked out
deploy/docker-deploy.sh <sha>       # another commit's images
deploy/docker-deploy.sh rollback    # back to the previous colour and its frontend
deploy/docker-deploy.sh db-apply    # a change to db or backup, in a window (below)
```

A deploy starts `db` and `backup` if they are not running (it never recreates
them, [Database changes](#database-changes)), pulls both images, takes a dump
of the database (`backups/edp-db-predeploy-*.dump`), starts the stopped Strapi
colour with the new image, recreates the frontend, waits until the new colour
is healthy and Caddy routes to it, then stops the old one. If the new colour does not become
healthy, the old one keeps serving. A rollback does not undo the schema
changes Strapi made at start.

### Continuous deployment

Once the repository variable `DOCKER_DEPLOY` is `true`, every push to
`DOCKER_DEPLOY_BRANCH` (`docker` until the cutover, then `main`) builds the
images, rehearses the stack with them (`deploy/docker-smoke-test.sh`), pushes
them to GHCR and deploys: the job joins the tailnet (`TS_OAUTH_*`) and connects
as `deploy` with `DOCKER_DEPLOY_SSH_KEY`, which can run nothing but
`deploy/docker-ci-deploy.sh <sha>`. That script checks that the commit is on
the branch in `.env` (`DEPLOY_BRANCH`), fast-forwards the checkout to it and
runs `deploy/docker-deploy.sh`. Then the job checks that `DOCKER_SITE_URL`
answers 200.

Repository settings: the variables `DOCKER_DEPLOY`, `DOCKER_DEPLOY_BRANCH`,
`DOCKER_SITE_URL`, `CI_RUNNER_BUILD` (an ARM runner on Ubicloud,
`ubicloud-standard-4-arm`), `CI_RUNNER_DEPLOY` (`ubicloud-standard-2`) and the secrets `DOCKER_DEPLOY_SSH_KEY`,
`DOCKER_DEPLOY_HOST`, `DOCKER_DEPLOY_KNOWN_HOSTS`, `TS_OAUTH_CLIENT_ID`,
`TS_OAUTH_SECRET`.

`DEPLOY_PORT` (a repository variable, optional): the sshd port of the deploy host; unset means 22. Set it to `2222` once port 22 of the tailnet address belongs to Tailscale SSH (decision L-65 in `costico-tm/costico-infrastructure`); the host key is looked up under the bare address (`HostKeyAlias`), so `DOCKER_DEPLOY_KNOWN_HOSTS` stays as it is.

### Database changes

A deploy never rebuilds the `db` image or recreates `db` and `backup`: it
starts them with `--no-recreate`, and builds `edp-db:15` only on a host that
does not have it yet. Recreating `db` restarts PostgreSQL, and the Strapi
colour that serves loses its connections. Before this rule two things
recreated it with nothing changed in the repository: a rebuild without the
build cache, which the hosts prune every week, gives the image a new ID; and a
new Docker Compose version computes the `config-hash` label differently.

When `db` or `backup` runs another definition or image than
`compose.production.yml` and `docker/postgres/` describe, the deploy prints a
warning and goes on. The change is applied in an announced window, away from
`BACKUP_HOUR`:

```bash
deploy/docker-deploy.sh db-apply
```

It rebuilds the image and recreates `db` and `backup` where they changed.
PostgreSQL is down for a few seconds; Strapi's connection pool (knex) drops
the connections the restart closed and opens new ones, though a request that
was using one at that moment fails. A new major version of PostgreSQL is not a
`db-apply`: it needs a dump and a restore (the deploy refuses it).

## Maintenance page

When Strapi or the site's nginx does not answer, Caddy shows
`deploy/mentenanta/index.html` (mounted at `/srv/mentenanta`) with the error's
code (502, 503 or 504), `Cache-Control: no-store` and `Retry-After: 300`, on the
three sites and on admin.; www. keeps redirecting. One file, nothing loaded from
elsewhere: the logo and the favicon are inline, the fonts are the system's (as
Bulma's). design. and jewelry. name their site under the logo (a small inline
script reads the hostname).

The React app shows nothing without Strapi's data, so before a page (a GET or
HEAD that is not under `/assets/` or `/static/` and has no file extension)
Caddy asks Strapi's `/_health`: with no colour up, the page is the maintenance
page, not an empty app. That costs one request to Strapi on the same network
per page. The app's files are served without asking.

With no colour of Strapi up, the page comes after Caddy's `lb_try_duration`
(20 s); with the frontend down, after 10 s. `deploy/docker-smoke-test.sh`
checks both.

A maintenance window stops the app and keeps Caddy up:

```bash
docker compose -f compose.production.yml stop backend backend_green frontend
# ... the work ...
deploy/docker-deploy.sh             # starts a colour and the frontend again
```

Screenshots: `docs/mentenanta/`.

## Moving the data

From the old server, without stopping it: a dump of the `strapi` database
and the uploads.

```bash
# on the old server
docker exec zorzon_db pg_dump -U strapi -d strapi --format=custom --no-owner --no-acl > strapi.dump
docker run --rm -v zorzon2_strapi_media:/uploads:ro alpine tar -C /uploads -czf - . > uploads.tar.gz
```

On costico-shared-3, as `deploy`, in `/srv/edp` (the files in `backups/`):

```bash
export IMAGE_TAG=$(git rev-parse HEAD)
docker compose -f compose.production.yml up -d --wait db
docker compose -f compose.production.yml exec -T db pg_restore --clean --if-exists --no-owner \
  -U strapi -d strapi < backups/strapi.dump
docker compose -f compose.production.yml run --rm --no-deps -T --user root --entrypoint sh backend \
  -c 'tar -C /app/public/uploads -xzf - && chown -R node:node /app/public/uploads' < backups/uploads.tar.gz
deploy/docker-deploy.sh
```

## Backups

The `backup` service (`docker/backup.sh`) runs every night at `BACKUP_HOUR`:
a pgBackRest backup (full on Sundays, differential otherwise), the uploads to
the media bucket and a local dump in `backups/`, kept `BACKUP_KEEP_DAYS` days.

```bash
docker compose -f compose.production.yml exec backup /scripts/backup.sh now
docker compose -f compose.production.yml exec backup /scripts/backup.sh info
```

### Restore test

`deploy/docker-restore-test.sh` restores the latest backup (or the moment given
with `--target '2026-12-05 14:00:00+02'`) into a throwaway container and
volume, prints what the restored database holds and removes them. The live
database is not touched.

## The old setup

`docker-compose.prod.yml` and `Caddyfile` at the root, `backend/Dockerfile.prod`
and `frontend/Dockerfile.prod` are the old server's. They go away after the
cutover.
