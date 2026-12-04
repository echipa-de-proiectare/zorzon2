# The database image of compose.production.yml (edp-db:15): PostgreSQL 15, the
# version the old server runs, plus pgBackRest, which archives the WAL and takes
# the backups to object storage, and rclone, which copies the uploads there.
# The db, backup and restore-test services all run it. See docs/docker.md,
# "Backups".
#
# The tag of the image in compose.production.yml is the major version:
# deploy/docker-deploy.sh compares it with the one of the running database.

# The official rclone image, for its static binary.
FROM rclone/rclone:1.75.2@sha256:2687085f718d3c628f7fdfb77c52a1d344332aed543110bb88088f2c70d43eb5 AS rclone

# The Debian release is pinned (bookworm, as on the old server): the data is
# restored from a dump, but a later move to another release changes the
# collation library under the indexes.
FROM docker.io/library/postgres:15-bookworm

# From the PostgreSQL apt repository the base image is built with. Pinned, so
# the db and backup containers always run the same version; 2.55.1 is the first
# that works with an Object Lock bucket. The suffix is the Debian release
# (pgdg12: bookworm): when the base moves to another one the install fails here
# instead of picking another version.
ARG PGBACKREST_VERSION=2.60.1-1.pgdg12+1
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends "pgbackrest=$PGBACKREST_VERSION" ca-certificates curl; \
    rm -rf /var/lib/apt/lists/*; \
    rm -f /etc/pgbackrest.conf; \
    install -d -o postgres -g postgres -m 750 /var/spool/pgbackrest /var/log/pgbackrest

COPY --from=rclone /usr/local/bin/rclone /usr/local/bin/rclone
COPY pgbackrest.conf /etc/pgbackrest/pgbackrest.conf
COPY pgbackrest-archive-push.sh /usr/local/bin/pgbackrest-archive-push
