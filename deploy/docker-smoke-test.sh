#!/bin/bash
# A rehearsal of the production stack with throwaway data: CI runs it on the
# images it has just built (.github/workflows/ci.yml), before pushing them.
#
#   deploy/docker-smoke-test.sh <image tag>     both images must be local:
#                                               ghcr.io/echipa-de-proiectare/zorzon2-{backend,frontend}:<tag>
#
# First deploy (Strapi creates its schema in an empty database), the three
# sites, the admin panel, the API, a sitemap and the www redirect through
# Caddy, a local backup, a second deploy (the other colour), a rollback and the
# maintenance page with the app stopped.
# Everything runs under its own compose project name and is removed at the end.
set -Eeuo pipefail
cd "$(dirname "$0")/.."

tag="${1:?usage: $0 <image tag>}"
port="${SMOKE_HTTP_PORT:-18123}"
work=$(cd "$(mktemp -d)" && pwd -P)
export ENV_FILE="$work/.env" COMPOSE_PROJECT_NAME="edp-smoke"

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
compose() { docker compose -f compose.production.yml --env-file "$ENV_FILE" "$@"; }
secret() { head -c 24 /dev/urandom | base64 | tr -d '\n'; }

cleanup() {
  local code=$?
  if (( code != 0 )); then compose logs --tail 80 >&2 || true; fi
  compose down --volumes --remove-orphans >/dev/null 2>&1 || true
  rm -rf "$work"
  exit "$code"
}
trap cleanup EXIT

mkdir -p "$work/backups"
cat > "$ENV_FILE" <<ENV
APP_KEYS=$(secret),$(secret)
API_TOKEN_SALT=$(secret)
ADMIN_JWT_SECRET=$(secret)
JWT_SECRET=$(secret)
TRANSFER_TOKEN_SALT=$(secret)
DATABASE_NAME=strapi
DATABASE_USERNAME=strapi
DATABASE_PASSWORD=smoke
SMTP_HOST=smtp.example.com
SMTP_PORT=587
EMAIL_FROM=ZorZon <smoke@example.com>
EMAIL_TO=smoke@example.com
HTTP_BIND=127.0.0.1:$port
BACKUP_DIR=$work/backups
ENV

get() {  # $1 host, $2 path: the status code
  curl -sS -o /dev/null -m 20 -w '%{http_code}' -H "Host: $1" -H 'X-Forwarded-Proto: https' "http://127.0.0.1:$port$2" || true
}
expect() {  # $1 host, $2 path, $3 code
  local code
  for _ in $(seq 20); do
    code=$(get "$1" "$2")
    [[ $code == "$3" ]] && { echo "$1$2 $code"; return 0; }
    sleep 3
  done
  die "$1$2 answered $code, not $3"
}

log "First deploy ($tag)"
DEPLOY_SKIP_BACKUP=1 deploy/docker-deploy.sh "$tag"

expect zorzon.com.ro / 200
expect design.zorzon.com.ro /portofoliu 200
expect jewelry.zorzon.com.ro / 200
expect admin.zorzon.com.ro /_health 204
expect admin.zorzon.com.ro /admin 200
# The public role has no permissions in an empty database.
expect admin.zorzon.com.ro /api/about 403
# The sitemaps come from Strapi, through the site's own name.
expect design.zorzon.com.ro /sitemap.xml 200
expect jewelry.zorzon.com.ro /sitemap.xml 200
code=$(get www.zorzon.com.ro /x)
[[ $code == 301 || $code == 308 ]] || die "www answered $code, not a redirect"
echo "www.zorzon.com.ro/x $code"

# A built asset of the site (the names carry a hash).
asset=$(curl -sS -m 20 -H 'Host: zorzon.com.ro' "http://127.0.0.1:$port/" | grep -oE '/assets/[^"]+\.js' | head -n1 || true)
[[ -n $asset ]] || die "no /assets/*.js in the site's index.html"
expect zorzon.com.ro "$asset" 200

log "Local backup"
compose exec -T backup /bin/bash /scripts/backup.sh db smoke
ls "$work/backups"/edp-db-smoke-*.dump >/dev/null || die "no dump in BACKUP_DIR"

log "Second deploy: the other colour takes over, db keeps running"
db_started=$(docker inspect -f '{{.State.StartedAt}}' "$(compose ps -q db)")
deploy/docker-deploy.sh "$tag"
expect admin.zorzon.com.ro /_health 204
expect zorzon.com.ro / 200
[[ $(docker inspect -f '{{.State.StartedAt}}' "$(compose ps -q db)") == "$db_started" ]] \
  || die "the second deploy restarted db"

log "Rollback"
deploy/docker-deploy.sh rollback
expect admin.zorzon.com.ro /_health 204
expect zorzon.com.ro / 200

log "db-apply with nothing changed"
deploy/docker-deploy.sh db-apply
expect admin.zorzon.com.ro /_health 204
expect zorzon.com.ro / 200

# Caddy waits up to 20 s for a colour of Strapi (lb_try_duration), hence -m 40.
# With Strapi stopped the code is 502 (the colour cannot be reached) or 503
# (both already failed the health check): either way, the page.
page() {  # $1 host, $2 path, $3 the codes allowed (a pattern): the maintenance page
  local out code
  out=$(curl -sS -m 40 -w '\n%{http_code}' -H "Host: $1" "http://127.0.0.1:$port$2" || true)
  code=${out##*$'\n'}
  # shellcheck disable=SC2053 # $3 is a pattern
  [[ $code == $3 && $out == *'Revenim în curând'* ]] \
    || die "$1$2 answered $code, not $3 with the maintenance page"
  echo "$1$2 $code, the maintenance page"
}

log "Maintenance page: Strapi stopped, then the frontend too"
compose stop backend backend_green
page zorzon.com.ro / '50[23]'
page design.zorzon.com.ro /portofoliu '50[23]'
page admin.zorzon.com.ro /api/about '50[23]'
compose stop frontend
page jewelry.zorzon.com.ro /assets/missing.js 502

log "Rehearsal passed"
