#!/bin/bash
# archive_command of the db service (compose.production.yml): hands a WAL
# segment ($1, the %p of archive_command) to pgBackRest, which sends it to
# object storage. (pgBackRest checks that archive_command contains
# "pgbackrest", hence the name.) Exit 0 tells PostgreSQL the segment is archived and may be
# recycled; anything else makes it keep the segment and try again.
#
# Off-site backups are on once the three PGBACKREST_REPO1_* secrets are in
# .env (docs/docker.md, "Backups"). Until then (development,
# the rehearsal, a new host) the segment is not archived and the command
# succeeds, so PostgreSQL recycles it as it would without archiving; the log
# says so once per start.
#
# The first segment archived leaves a marker in the data directory. From then
# on a missing secret is an error, not "not configured": PostgreSQL keeps the
# WAL and retries, the log shows the failure every time, and no gap opens in
# the archive because a line went missing from .env. To stop archiving on
# purpose, delete the marker.
set -uo pipefail

MARKER="${PGDATA:-/var/lib/postgresql/data}/edp-wal-archiving"

set_count=0
for name in PGBACKREST_REPO1_S3_KEY PGBACKREST_REPO1_S3_KEY_SECRET PGBACKREST_REPO1_CIPHER_PASS; do
  if [[ -n ${!name:-} ]]; then set_count=$((set_count + 1)); fi
done

if (( set_count < 3 )); then
  if [[ -e $MARKER || $set_count -gt 0 ]]; then
    echo "pgbackrest-archive-push: ERROR: WAL archiving is half configured or its secrets are gone" \
      "(PGBACKREST_REPO1_S3_KEY, PGBACKREST_REPO1_S3_KEY_SECRET, PGBACKREST_REPO1_CIPHER_PASS);" \
      "keeping $1 until they are back (to stop archiving on purpose: rm $MARKER)" >&2
    exit 1
  fi
  if [[ ! -e /tmp/pgbackrest-archive-off ]]; then
    echo "pgbackrest-archive-push: off-site backups are not configured (PGBACKREST_REPO1_* in .env): WAL is not archived" >&2
    touch /tmp/pgbackrest-archive-off
  fi
  exit 0
fi

pgbackrest --stanza=edp archive-push "$1" || exit 1
[[ -e $MARKER ]] || touch "$MARKER"
