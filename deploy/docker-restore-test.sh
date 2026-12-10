#!/bin/bash
# Restore the database from object storage into a throwaway PostgreSQL, check
# that it starts and holds the data, print what it holds, and remove it. See
# docs/docker.md, "Restore test".
#
#   deploy/docker-restore-test.sh                     the latest backup and all the WAL after it
#   deploy/docker-restore-test.sh --target TIME       point in time, e.g. '2026-11-23 14:05:00+02'
#
# The live database is not touched: the restore runs in containers of the
# restore-test service of compose.production.yml (the image of db, the
# pgBackRest settings of .env, none of the stack's volumes), on a volume this
# script creates and deletes, and the restored PostgreSQL archives nothing and
# listens on no port. It reads the bucket only.
set -Eeuo pipefail
cd "$(dirname "$0")/.."

ENV_FILE="${ENV_FILE:-.env}"
export ENV_FILE
TIMEOUT="${RESTORE_TEST_TIMEOUT:-900}"   # s for the restored PostgreSQL to finish recovery

# As in deploy/docker-deploy.sh.
env_value() {
  sed -n "s/^$1=//p" "$ENV_FILE" 2>/dev/null | tail -n1 | sed -e "s/^'\\(.*\\)'\$/\\1/" -e 's/^"\(.*\)"$/\1/'
}
COMPOSE_FILE="${COMPOSE_FILE:-$(env_value COMPOSE_FILE)}"
COMPOSE_FILE="${COMPOSE_FILE:-compose.production.yml}"
export COMPOSE_FILE
unset "${!DATABASE_@}" "${!PGBACKREST_@}" "${!MEDIA_S3_@}" SITE_ADDRESS ADMIN_ADDRESS WWW_ADDRESS IMAGE_TAG 2>/dev/null || true

compose() { docker compose --env-file "$ENV_FILE" "$@"; }
log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

target_args=()
case "${1:-}" in
  "") ;;
  --target)
    [[ -n ${2:-} ]] || die "usage: $0 [--target 'YYYY-MM-DD HH:MM:SS+TZ']"
    target_args=(--type=time "--target=$2" --target-action=promote)
    ;;
  *) die "usage: $0 [--target 'YYYY-MM-DD HH:MM:SS+TZ']" ;;
esac

[[ -f $ENV_FILE ]] || die "$ENV_FILE not found"
[[ -n $(env_value PGBACKREST_REPO1_S3_KEY) ]] || die "PGBACKREST_REPO1_S3_KEY is not set in $ENV_FILE: there is no backup to restore"

project=$(compose config 2>/dev/null | sed -n 's/^name: //p' | head -n1)
name="${project:-edp}-restore-test-$(date '+%Y%m%d-%H%M%S')"
# A volume of its own, never one of the stack's: created here, deleted at the end.
volume=$name
# PostgreSQL 15: the data directly in the volume.
DATA=/var/lib/postgresql/data

cleanup() {
  local code=$?
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker volume rm "$volume" >/dev/null 2>&1 || true
  if [[ $code -eq 0 ]]; then log "Removed the throwaway container and volume"; fi
  exit "$code"
}
trap cleanup EXIT

restore_test() { compose run --rm --no-deps -T --volume "$volume:$DATA" restore-test "$@"; }

# Built only when missing, as the deploy does: a rebuild without the build
# cache gives the image a new ID, and every deploy would then warn that db
# runs an older image (docs: "Database changes").
log "Database image"
docker image inspect "$(compose config --images db | head -n1)" >/dev/null 2>&1 \
  || compose build --quiet db

log "What the repository holds"
compose run --rm --no-deps -T restore-test pgbackrest --stanza=edp info

docker volume create "$volume" >/dev/null
log "Restoring into the volume $volume${target_args:+ (${target_args[1]})}"
started=$SECONDS
restore_test pgbackrest --stanza=edp restore ${target_args[@]+"${target_args[@]}"}

log "Starting the restored PostgreSQL (no archiving, no TCP)"
# The restore wrote restore_command (archive-get, reading the bucket) into
# postgresql.auto.conf; PostgreSQL replays the WAL, then opens for writing.
compose run -d --no-deps --name "$name" --volume "$volume:$DATA" restore-test \
  postgres -c archive_mode=off -c "listen_addresses=" >/dev/null

sql() { docker exec "$name" psql -X -v ON_ERROR_STOP=1 -At -c "$1"; }
deadline=$((SECONDS + TIMEOUT))
until [[ $(sql 'select pg_is_in_recovery()' 2>/dev/null || true) == f ]]; do
  if [[ $(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null) != true ]]; then
    docker logs --tail 60 "$name" >&2 || true
    die "the restored PostgreSQL stopped during recovery"
  fi
  if (( SECONDS > deadline )); then
    docker logs --tail 60 "$name" >&2 || true
    die "the restored PostgreSQL is still recovering after ${TIMEOUT}s"
  fi
  sleep 3
done
docker logs "$name" 2>&1 | grep -E 'recovery stopping|last completed transaction|redo done|consistent recovery state' || true

log "What the restored database holds"
tables=$(sql "select count(*) from information_schema.tables where table_schema = 'public'")
(( tables > 0 )) || die "the restored database has no tables"
admins=$(sql 'select count(*) from admin_users')
projects=$(sql 'select count(*) from projects where published_at is not null')
files=$(sql 'select count(*) from files')
edited=$(sql "select coalesce(greatest((select max(updated_at) from projects), (select max(updated_at) from files))::text, '-')")
echo "tables in public:      $tables"
echo "admin users:           $admins"
echo "published projects:    $projects"
echo "media files:           $files"
echo "latest change:         $edited"
echo "restored and recovered in $((SECONDS - started))s"
log "Restore test passed"
