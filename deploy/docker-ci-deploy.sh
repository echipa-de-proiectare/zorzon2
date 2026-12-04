#!/bin/bash
# Deploy one commit of the branch this host follows (main, or DEPLOY_BRANCH in
# .env: "docker" until the cutover): the server side of continuous deployment.
# See docs/docker.md, "Continuous deployment".
#
#   deploy/docker-ci-deploy.sh <full commit sha>
#
# GitHub Actions connects with a key that can run nothing but this script
# (forced command in the deploy user's authorized_keys). It checks that the
# commit is on that branch, fast-forwards the checkout to exactly that commit
# (compose file, Caddyfile, scripts) and runs deploy/docker-deploy.sh, which pulls the
# images CI built for the commit.
set -Eeuo pipefail

LOCK_FILE="${DEPLOY_LOCK:-/tmp/edp-docker-deploy.lock}"   # same file as deploy/docker-deploy.sh
LOCK_WAIT="${DEPLOY_LOCK_WAIT:-900}"                    # s to wait for a deploy that is already running

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# Everything runs from main(), called on the last line, so bash has read the
# whole file before `git merge` replaces it with a newer version.
main() {
  local sha="${1:-}" head
  [[ $sha =~ ^[0-9a-f]{40}$ ]] || die "usage: $0 <full commit sha>"
  cd "$(dirname "$0")/.."

  # Before touching the checkout: this must be a machine prepared for the
  # Docker stack (docs/docker.md), not the old one.
  command -v docker >/dev/null || die "docker is not installed on this machine"
  [[ -f ${ENV_FILE:-.env} ]] || die "${ENV_FILE:-.env} not found: this checkout is not set up for the Docker stack"

  # One deploy at a time, manual ones included. deploy/docker-deploy.sh inherits the
  # lock (file descriptor 9) instead of taking it again.
  exec 9>"$LOCK_FILE"
  flock -w "$LOCK_WAIT" 9 || die "another deploy has been running for more than ${LOCK_WAIT}s"
  export DEPLOY_LOCK_HELD=1

  # Not an environment variable: the forced command passes none. A line in .env.
  local branch
  # With or without quotes around the value (Ansible writes single quotes).
  branch=$(sed -n 's/^DEPLOY_BRANCH=//p' "${ENV_FILE:-.env}" | tail -n1 | tr -d "'\"")
  branch=${branch:-main}
  [[ $branch =~ ^[A-Za-z0-9._/-]+$ ]] || die "DEPLOY_BRANCH in ${ENV_FILE:-.env} is not a branch name"

  log "Fetching origin/$branch"
  git fetch --quiet origin "$branch"
  git merge-base --is-ancestor "$sha" "origin/$branch" 2>/dev/null || die "$sha is not on origin/$branch"

  head=$(git rev-parse HEAD)
  if [[ $head == "$sha" ]]; then
    log "The checkout is at ${sha:0:7}"
  elif git merge-base --is-ancestor "$sha" "$head"; then
    log "The checkout is at ${head:0:7}, which already contains ${sha:0:7}: nothing to deploy"
    exit 0
  else
    log "Updating the checkout from ${head:0:7} to ${sha:0:7}"
    git merge --ff-only --quiet "$sha"
  fi

  bash deploy/docker-deploy.sh "$sha"
  log "Deployed ${sha:0:7}"
}

main "$@"
