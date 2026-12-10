#!/bin/bash
# Deploy the Docker stack without downtime (blue/green). See docs/docker.md.
#
#   deploy/docker-deploy.sh             deploy the images of the commit that is checked out
#   deploy/docker-deploy.sh <tag>       deploy another image tag (a commit SHA in GHCR)
#   deploy/docker-deploy.sh rollback    switch back to the previous colour (no pull)
#
#   deploy/docker-deploy.sh db-apply    apply a change to the db or backup service, in a window
#
#   DEPLOY_BUILD=1 deploy/docker-deploy.sh        build the images here instead of pulling them
#   DEPLOY_SKIP_BACKUP=1 deploy/docker-deploy.sh  no database dump before the deploy
#
# The colours are the compose services `backend` and `backend_green` (identical,
# see compose.production.yml). Normally one runs and the other is stopped. A
# deploy starts the stopped one with the new image; Strapi syncs the database
# schema as it starts. Once Docker reports it healthy and Caddy has seen it,
# the old one is stopped. If the new one does not become healthy, the old
# colour keeps serving untouched. The frontend (static files behind nginx)
# is recreated with its new image in between: nginx starts in a second and
# Caddy retries meanwhile.
set -Eeuo pipefail
cd "$(dirname "$0")/.."

ENV_FILE="${ENV_FILE:-.env}"
export ENV_FILE

# A value from the env file: NAME=value, with or without quotes around the
# value (Ansible writes single quotes). Empty when the name is not there.
env_value() {
  sed -n "s/^$1=//p" "$ENV_FILE" 2>/dev/null | tail -n1 | sed -e "s/^'\\(.*\\)'\$/\\1/" -e 's/^"\(.*\)"$/\1/'
}

# The compose files of the stack, colon-separated as Docker Compose itself
# reads them: from the environment, else COMPOSE_FILE in the env file, else
# the one file a shared host needs.
COMPOSE_FILE="${COMPOSE_FILE:-$(env_value COMPOSE_FILE)}"
COMPOSE_FILE="${COMPOSE_FILE:-compose.production.yml}"
export COMPOSE_FILE
COLOURS=(backend backend_green)
HEALTHY_TIMEOUT="${HEALTHY_TIMEOUT:-240}"   # s to wait for the new container's health check
# Caddy checks /_health of both colours every 2s (docker/caddy/Caddyfile).
PROXY_SETTLE="${PROXY_SETTLE:-6}"           # s for Caddy to see the new colour up

# The env file is the only source of the stack's settings: variables of the
# same name in the calling shell would win over it in the compose file, and
# the database container would then get other values than Strapi.
unset "${!DATABASE_@}" "${!PGBACKREST_@}" "${!MEDIA_S3_@}" SITE_ADDRESS ADMIN_ADDRESS WWW_ADDRESS IMAGE_TAG 2>/dev/null || true

compose() { docker compose --env-file "$ENV_FILE" "$@"; }
log() { printf '\n==> %s\n' "$*"; }
warn() { printf '\nWARNING: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# One deploy at a time: a manual run and a CI deploy must not overlap.
# deploy/docker-ci-deploy.sh takes the lock itself and passes it on (file
# descriptor 9). macOS has no flock; a local rehearsal runs without the lock.
if [[ -z ${DEPLOY_LOCK_HELD:-} ]] && command -v flock >/dev/null; then
  exec 9>"${DEPLOY_LOCK:-/tmp/edp-docker-deploy.lock}"
  flock -n 9 || die "another deploy is running"
fi

# Name of the service's container (running or stopped), empty if none.
# One-off `compose run` containers (...-run-...) are not it.
container_of() { compose ps -a --format '{{.Name}}' "$1" 2>/dev/null | grep -v -- '-run-' | head -n1 || true; }
is_running() {
  local c; c=$(container_of "$1")
  [[ -n $c && $(docker inspect -f '{{.State.Running}}' "$c") == true ]]
}
health() { docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$1"; }
image_of() { docker inspect -f '{{.Config.Image}}' "$(container_of "$1")" 2>/dev/null || true; }
other() { if [[ $1 == backend ]]; then echo backend_green; else echo backend; fi; }
# The image a service gets with IMAGE_TAG (`config --images` also lists the
# images of the services it depends on, in no fixed order).
image_for() { compose config --images "$1" 2>/dev/null | grep -m1 -- ":$IMAGE_TAG\$" || true; }

# The major version of PostgreSQL in an image, from its tag: postgres:15,
# edp-db:15, postgres:15.20-bookworm all give 15.
major_of_image() {
  local tag=${1##*/}
  [[ $tag == *:* ]] || return 0
  tag=${tag#*:}
  echo "${tag%%[!0-9]*}"
}
# The major version the running db container was created with: PG_MAJOR, set
# by the official image and so by every image built on it; else its tag.
running_db_major() {
  local c major
  c=$(container_of db)
  major=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$c" 2>/dev/null | sed -n 's/^PG_MAJOR=//p' | head -n1)
  echo "${major:-$(major_of_image "$(image_of db)")}"
}

# The colour that serves now: the running one; the newer one if both run (a
# deploy that was interrupted). Empty on a first deploy.
active_colour() {
  local running=() c
  for c in "${COLOURS[@]}"; do if is_running "$c"; then running+=("$c"); fi; done
  case ${#running[@]} in
    0) echo "" ;;
    1) echo "${running[0]}" ;;
    *)
      local a b
      a=$(docker inspect -f '{{.State.StartedAt}}' "$(container_of backend)")
      b=$(docker inspect -f '{{.State.StartedAt}}' "$(container_of backend_green)")
      if [[ $a > $b ]]; then echo backend; else echo backend_green; fi
      ;;
  esac
}

wait_healthy() {  # $1 colour
  local c deadline
  c=$(container_of "$1"); deadline=$((SECONDS + HEALTHY_TIMEOUT))
  while (( SECONDS < deadline )); do
    if [[ $(health "$c") == healthy ]]; then return 0; fi
    if [[ $(docker inspect -f '{{.State.Running}}' "$c") != true ]]; then
      warn "$1 exited during start-up"
      return 1
    fi
    sleep 2
  done
  warn "$1 is not healthy after ${HEALTHY_TIMEOUT}s"
  return 1
}

# $1 is starting: wait until it is healthy and Caddy routes to it, then stop
# the other.
switch_to() {
  local target=$1 old
  old=$(other "$target")
  if ! wait_healthy "$target"; then
    compose logs --tail 60 "$target" >&2 || true
    if is_running "$old"; then
      compose stop "$target" >/dev/null 2>&1 || true
      die "$target did not become healthy; $old keeps serving"
    fi
    die "$target did not become healthy and no other colour is running"
  fi
  log "$target is healthy; giving the proxy ${PROXY_SETTLE}s to see it"
  sleep "$PROXY_SETTLE"
  if is_running "$old"; then
    log "Stopping $old (graceful)"
    compose stop "$old"
  fi
}

# A new major version of PostgreSQL cannot open the data of the old one:
# starting the new image here would fail on the existing volume. Stop instead;
# a major upgrade moves the data by hand (dump and restore, docs/docker.md).
check_database_image() {
  local running wanted have want
  running=$(image_of db)
  wanted=$(compose config --images db 2>/dev/null | head -n1 || true)
  [[ -n $running && -n $wanted && -z ${DEPLOY_ALLOW_DB_IMAGE_CHANGE:-} ]] || return 0
  have=$(running_db_major)
  want=$(major_of_image "$wanted")
  if [[ -z $have || -z $want || $have != "$want" ]]; then
    die "the database runs PostgreSQL ${have:-?} ($running) and this commit wants ${want:-?} ($wanted): a major upgrade is not a deploy (docs/docker.md)"
  fi
}

# db and backup are started when missing and never recreated by a deploy.
# Recreating db restarts PostgreSQL and the serving colour loses its
# connections. The db image is built here, on the host, and a rebuild without
# the build cache (the hosts prune it every week) gets a new ID even when
# nothing changed, which compose would take for a change. A real change to
# either service goes through db_apply, in an announced window.
start_database() {
  local image
  image=$(compose config --images db | head -n1)
  if ! docker image inspect "$image" >/dev/null 2>&1; then
    log "Building $image (not on this host yet)"
    compose build db
  fi
  # --wait: until PostgreSQL accepts connections (its health check).
  compose up -d --no-recreate --wait db
  compose up -d --no-recreate --no-deps backup
  warn_database_drift
}

# Warns, changes nothing: db or backup runs another definition or image than
# the compose file and the db image describe (a changed Dockerfile, setting
# or Compose version).
warn_database_drift() {
  local image service c want have
  image=$(docker image inspect -f '{{.Id}}' "$(compose config --images db | head -n1)" 2>/dev/null || true)
  for service in db backup; do
    c=$(container_of "$service")
    [[ -n $c ]] || continue
    want=$(compose config --hash "$service" 2>/dev/null | awk '{print $2}')
    have=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$c")
    if [[ $want != "$have" || $(docker inspect -f '{{.Image}}' "$c") != "$image" ]]; then
      warn "$service runs an older definition or image than $COMPOSE_FILE; deploys leave it as it is. In an announced window: deploy/docker-deploy.sh db-apply (docs/docker.md, \"Database changes\")"
    fi
  done
}

# The window for a change to the db or backup service (docker/postgres, their
# settings in the compose file, a new Compose version): rebuild the db image,
# recreate what changed. PostgreSQL restarts if db changed: a few seconds
# without a database; Strapi's connection pool drops the closed connections
# and opens new ones. Not run by CI.
db_apply() {
  check_database_image
  log "Rebuilding the database image"
  compose build db
  log "Recreating db and backup where they changed"
  compose up -d --no-deps --wait db
  compose up -d --no-deps backup
  log "db: $(docker inspect -f '{{.State.StartedAt}}' "$(container_of db)"), backup: $(docker inspect -f '{{.State.StartedAt}}' "$(container_of backup)")"
}

preflight() {
  command -v docker >/dev/null || die "docker is not installed on this machine"
  docker compose version >/dev/null 2>&1 || die "the docker compose plugin is not installed"
  local file
  for file in ${COMPOSE_FILE//:/ }; do
    [[ -f $file ]] || die "$file not found"
  done
  [[ -f $ENV_FILE ]] || die "$ENV_FILE not found: copy .env.example and fill it in (docs/docker.md)"
}

reload_proxy() {
  compose up -d --no-deps caddy
  # Picks up a changed Caddyfile without dropping connections.
  compose exec -T caddy caddy reload --config /etc/caddy/Caddyfile >/dev/null 2>&1 \
    || warn "caddy reload failed (docker compose logs caddy)"
}

rollback() {
  local active target image
  active=$(active_colour)
  [[ -n $active ]] || die "nothing is running; nothing to roll back from"
  target=$(other "$active")
  [[ -n $(container_of "$target") ]] || die "there is no previous container ($target) to go back to"
  image=$(image_of "$target")
  log "Rolling back from $active ($(image_of "$active")) to $target ($image)"
  warn "the database schema is not rolled back: the previous code runs on the current one"
  # `start`, not `up`: the stopped container as it is, with its old image.
  compose start "$target"
  # The frontend of the same commit, if its image is still here.
  export IMAGE_TAG=${image##*:}
  if docker image inspect "$(image_for frontend)" >/dev/null 2>&1; then
    compose up -d --no-deps frontend
  else
    warn "no frontend image for $IMAGE_TAG here: the frontend stays as it is"
  fi
  switch_to "$target"
  log "Rolled back: $target serves ($image)"
}

deploy() {
  local tag=$1 active target service
  export IMAGE_TAG="$tag"

  check_database_image

  if [[ -n ${DEPLOY_BUILD:-} ]]; then
    log "Building the images ($tag)"
    compose build backend frontend
  else
    local missing=() image
    for service in backend frontend; do
      image=$(image_for "$service")
      [[ -n $image ]] || die "no image for $service in the compose file"
      docker image inspect "$image" >/dev/null 2>&1 || missing+=("$service")
    done
    if (( ${#missing[@]} )); then
      log "Pulling the images ($tag: ${missing[*]})"
      compose pull "${missing[@]}"
    else
      log "The images are already here ($tag)"
    fi
  fi

  log "Database and backups"
  start_database

  if [[ -z ${DEPLOY_SKIP_BACKUP:-} ]]; then
    # Before Strapi changes the schema, so a deploy gone wrong can be undone by
    # restoring. A failed dump stops the deploy here: nothing has changed yet.
    log "Database dump before the deploy"
    compose exec -T backup /bin/bash /scripts/backup.sh db predeploy \
      || die "the dump before the deploy failed (DEPLOY_SKIP_BACKUP=1 deploys without it)"
  fi

  active=$(active_colour)
  if [[ -n $active ]]; then target=$(other "$active"); else target=backend; fi
  log "Starting $target with $tag${active:+ (serving now: $active)}"
  compose up -d --no-deps --force-recreate "$target"

  log "Frontend"
  compose up -d --no-deps frontend

  log "Reverse proxy"
  reload_proxy

  switch_to "$target"

  # Keep the images of the two colours (and their frontends); drop the older
  # ones of this project (DEPLOY_KEEP_IMAGES=1 keeps them all).
  if [[ -n ${DEPLOY_KEEP_IMAGES:-} ]]; then
    log "Deployed $tag: $target serves"
    return 0
  fi
  local keep_tags repo
  keep_tags=" $(image_of backend | sed 's/.*://') $(image_of backend_green | sed 's/.*://') "
  for service in backend frontend; do
    repo=$(image_for "$service"); repo=${repo%:*}
    docker images --format '{{.Repository}}:{{.Tag}}' "$repo" | while read -r image; do
      case "$keep_tags" in *" ${image##*:} "*) ;; *) docker rmi "$image" >/dev/null 2>&1 || true ;; esac
    done
  done

  log "Deployed $tag: $target serves"
}

main() {
  preflight
  case "${1:-}" in
    rollback) rollback ;;
    db-apply) db_apply ;;
    "") deploy "$(git rev-parse HEAD)" ;;
    *) deploy "$1" ;;
  esac
}

main "$@"
