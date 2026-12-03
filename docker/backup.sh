#!/bin/bash
# Backups of the production stack (the `backup` service, image edp-db:15:
# docker/postgres/Dockerfile). See docs/docker.md, "Backups".
#
#   backup.sh loop             once a day at BACKUP_HOUR: everything below, then prune
#   backup.sh now              everything below, now
#   backup.sh db TAG           the local database dump only, named edp-db-TAG-<time>.dump
#                              (deploy/docker-deploy.sh takes one before every deploy)
#   backup.sh pgbackrest TYPE  a pgBackRest backup only, TYPE full or diff
#   backup.sh media            the uploads only
#   backup.sh info             what the pgBackRest repository holds
#
# Off the server, once configured in .env (each part is skipped, with a line
# in the log, until it is):
#   - pgBackRest: a full backup on Sundays, a differential one on the other
#     days, then `check`; the db service archives the WAL continuously in
#     between. Its bucket: PGBACKREST_REPO1_*.
#   - the uploads (the media volume, Strapi's public/uploads) copied to their
#     own bucket with rclone, under media/ (copy, not sync: a file deleted
#     here stays in the bucket). MEDIA_S3_*.
# On this machine, in /backups (BACKUP_DIR on the host):
#   edp-db-<time>.dump                 pg_dump custom format; restore with pg_restore
#   edp-media-<time>.tar.gz            the uploads, only while MEDIA_S3_* is
#                                      not configured
# Files older than BACKUP_KEEP_DAYS days are deleted.
#
# When every part of the night's run has succeeded and BACKUP_HEARTBEAT_URL is
# set, the URL is requested: a monitor that misses it raises the alarm.
set -Eeuo pipefail

DIR=/backups
KEEP_DAYS="${BACKUP_KEEP_DAYS:-14}"
HOUR="${BACKUP_HOUR:-3}"
STANZA=edp
MEDIA_BUCKET="${MEDIA_S3_BUCKET:-costico-edp-media}"

log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }
stamp() { date '+%Y%m%d-%H%M%S'; }

# Every step is checked by hand (|| return 1): `set -e` does not apply inside a
# function that is called from an `if`, as run_all is in the loop below.

dump_db() {  # $1 optional tag
  local name="edp-db-${1:+$1-}$(stamp).dump"
  # Written under a temporary name: a failed or half-written dump never looks
  # like a backup.
  if ! pg_dump --format=custom --no-owner --no-acl --file "$DIR/.$name.tmp" || [[ ! -s $DIR/.$name.tmp ]]; then
    rm -f "$DIR/.$name.tmp"
    log "database: pg_dump FAILED"
    return 1
  fi
  mv "$DIR/.$name.tmp" "$DIR/$name" || return 1
  log "database: $name ($(du -h "$DIR/$name" | cut -f1))"
}

archive_media() {
  local name="edp-media-$(stamp).tar.gz"
  if ! tar -czf "$DIR/.$name.tmp" -C /media .; then
    rm -f "$DIR/.$name.tmp"
    log "media: tar FAILED"
    return 1
  fi
  mv "$DIR/.$name.tmp" "$DIR/$name" || return 1
  log "media: $name ($(du -h "$DIR/$name" | cut -f1))"
}

# --- pgBackRest -----------------------------------------------------------------

# 0 when all three secrets are set, 1 when none is; half of them is an error
# (as for archive_command, docker/postgres/pgbackrest-archive-push.sh).
pgbackrest_configured() {
  local name count=0
  for name in PGBACKREST_REPO1_S3_KEY PGBACKREST_REPO1_S3_KEY_SECRET PGBACKREST_REPO1_CIPHER_PASS; do
    if [[ -n ${!name:-} ]]; then count=$((count + 1)); fi
  done
  case $count in
    3) return 0 ;;
    0) return 1 ;;
    *) log "pgbackrest: HALF CONFIGURED: set all of PGBACKREST_REPO1_S3_KEY, PGBACKREST_REPO1_S3_KEY_SECRET and PGBACKREST_REPO1_CIPHER_PASS in .env"; return 2 ;;
  esac
}

# As the postgres user, the owner of the data files pgBackRest reads.
pgbr() { gosu postgres pgbackrest --stanza="$STANZA" "$@"; }

# Creates the stanza (the repository's metadata) on the first run and checks
# it on every other: stanza-create does nothing to a stanza that matches the
# database. Until it exists archive_command fails and the WAL waits in pg_wal,
# so the loop runs this at start, not only at night.
stanza_create() {
  pgbr stanza-create || { log "pgbackrest: stanza-create FAILED"; return 1; }
}

pgbackrest_backup() {  # $1 full or diff
  local rc=0
  pgbackrest_configured || rc=$?
  if (( rc == 1 )); then log "pgbackrest: not configured (PGBACKREST_REPO1_* in .env), skipped"; return 0; fi
  (( rc == 0 )) || return 1
  stanza_create || return 1
  pgbr --type="$1" backup || { log "pgbackrest: $1 backup FAILED"; return 1; }
  # A WAL switch, and a wait until that segment is in the bucket: archiving works.
  pgbr check || { log "pgbackrest: check FAILED (WAL archiving)"; return 1; }
  log "pgbackrest: $1 backup done"
}

# --- media ------------------------------------------------------------------------

media_configured() { [[ -n ${MEDIA_S3_KEY:-} && -n ${MEDIA_S3_SECRET:-} ]]; }

# rclone's remote "media:", from the environment only: no configuration file
# with the key on disk (--config "" below: none at all). With the Hetzner
# provider rclone addresses the bucket as a host name,
# <bucket>.nbg1.your-objectstorage.com.
export RCLONE_CONFIG_MEDIA_TYPE=s3
export RCLONE_CONFIG_MEDIA_PROVIDER=Hetzner
export RCLONE_CONFIG_MEDIA_ACCESS_KEY_ID="${MEDIA_S3_KEY:-}"
export RCLONE_CONFIG_MEDIA_SECRET_ACCESS_KEY="${MEDIA_S3_SECRET:-}"
export RCLONE_CONFIG_MEDIA_ENDPOINT="${MEDIA_S3_ENDPOINT:-nbg1.your-objectstorage.com}"
export RCLONE_CONFIG_MEDIA_REGION="${MEDIA_S3_REGION:-nbg1}"
# The key can reach its bucket only, not the list of buckets or their creation.
export RCLONE_CONFIG_MEDIA_NO_CHECK_BUCKET=true

media_backup() {
  if ! media_configured; then
    # Until the bucket is there, the archive on the host is the only copy.
    archive_media
    return
  fi
  # copy, not sync: nothing is ever deleted in the bucket. A file changed here
  # is uploaded again; the bucket keeps the older version (versioning).
  if ! rclone --config "" copy /media "media:$MEDIA_BUCKET/media" --stats-one-line --stats-log-level NOTICE --stats 0 --log-level NOTICE; then
    log "media: rclone copy to $MEDIA_BUCKET/media FAILED"
    return 1
  fi
  log "media: copied to $MEDIA_BUCKET/media"
}

# --- the night ------------------------------------------------------------------------

prune() {
  find "$DIR" -maxdepth 1 -type f \( -name 'edp-db-*.dump' -o -name 'edp-media-*.tar.gz' \) \
    -mtime +"$KEEP_DAYS" -print -delete | sed 's/^/pruned: /'
  find "$DIR" -maxdepth 1 -type f -name '.edp-*.tmp' -mmin +120 -delete
}

heartbeat() {
  [[ -n ${BACKUP_HEARTBEAT_URL:-} ]] || return 0
  # The URL is not logged: it is as good as a password to the monitor.
  curl -fsS -m 10 -o /dev/null "$BACKUP_HEARTBEAT_URL" || { log "heartbeat: request FAILED"; return 1; }
  log "heartbeat: sent"
}

# The day each part last succeeded: a retry within the hour redoes only the
# parts that failed.
declare -A DONE=()

run_all() {
  local today type=diff failed=0
  today=$(date +%F)
  if [[ $(date +%u) == 7 ]]; then type=full; fi
  if [[ ${DONE[db]:-} != "$today" ]]; then
    if dump_db; then DONE[db]=$today; else failed=1; fi
  fi
  if [[ ${DONE[pgbackrest]:-} != "$today" ]]; then
    if pgbackrest_backup "$type"; then DONE[pgbackrest]=$today; else failed=1; fi
  fi
  if [[ ${DONE[media]:-} != "$today" ]]; then
    if media_backup; then DONE[media]=$today; else failed=1; fi
  fi
  prune
  (( failed == 0 )) || return 1
  heartbeat
}

case "${1:-loop}" in
  now) run_all ;;
  db) dump_db "${2:-manual}" ;;
  pgbackrest)
    [[ ${2:-} == full || ${2:-} == diff ]] || { echo "usage: backup.sh pgbackrest full|diff" >&2; exit 2; }
    pgbackrest_backup "$2"
    ;;
  media) media_backup ;;
  info) pgbr info ;;
  loop)
    log "daily backup at ${HOUR}:00, keeping ${KEEP_DAYS} days on the host"
    if ! media_configured; then log "media: not configured (MEDIA_S3_* in .env): archived on the host only"; fi
    stanza_ok=""
    last=""
    while true; do
      # Until the stanza exists the WAL cannot be archived: try at start and
      # every five minutes, not only at night.
      if [[ -z $stanza_ok ]]; then
        rc=0; pgbackrest_configured || rc=$?
        if (( rc == 1 )); then
          log "pgbackrest: not configured (PGBACKREST_REPO1_* in .env): no backups to object storage"
          stanza_ok=skipped
        elif (( rc == 0 )) && stanza_create; then
          log "pgbackrest: stanza $STANZA ready"
          stanza_ok=yes
        fi
      fi
      today=$(date +%F)
      # Retried every five minutes within the hour until it succeeds (the
      # database may still be starting).
      if [[ $(date +%-H) -eq $HOUR && $last != "$today" ]]; then
        if run_all; then last=$today; else log "BACKUP FAILED, will try again"; fi
      fi
      sleep 300 &
      wait $!
    done
    ;;
  *) echo "usage: backup.sh loop|now|db [tag]|pgbackrest full|diff|media|info" >&2; exit 2 ;;
esac
