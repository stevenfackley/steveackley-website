#!/usr/bin/env bash
# Host side of the production deploy, run as root on the shared hub (Qavren-Web-Server) by
# the SSM command that .github/workflows/deploy.yml sends. Docker here is the rootful daemon,
# shared with the hub's other tenants (blackbook, certavoice, fairsquare, kinsketch, ...), so
# this script only ever touches this app's containers, files and images.
#
#   host-deploy.sh <aws-region> <image-ref>
#
# Order: read settings (any failure exits before the running stack is touched), stage the new
# files, pull, start, wait for health, then for a page that reads the database. Green: drop this app's unused images and dangling images.
# Red: put the previous files back and start the previous image again, then fail.
#
# No secret is passed in on the command line or printed. The host's instance role reads them
# from SSM Parameter Store (inline policy steveackleyorg-hub-read, infra/iam.tf).
set -euo pipefail
umask 077

REGION=${1:?usage: host-deploy.sh <aws-region> <image-ref>}
IMAGE_REF=${2:?usage: host-deploy.sh <aws-region> <image-ref>}

APP=steveackleyorg
DIR=/opt/$APP
INCOMING=$DIR/.incoming
PARAMS=/$APP/prod
REPO=ghcr.io/stevenfackley/steveackley-web
WEB=steveackley-web
TUNNEL=steveackley-tunnel
COMPOSE=(docker compose -f compose.prod.yaml)

if ! [[ "$IMAGE_REF" =~ ^ghcr\.io/stevenfackley/steveackley-web@sha256:[0-9a-f]{64}$ ]]; then
  echo "ERROR: refusing image ref '$IMAGE_REF': expected $REPO@sha256:<digest>"
  exit 1
fi

mkdir -p "$DIR"
cd "$DIR"

# One deploy at a time. The workflow already serializes runs; this also covers a person
# running the script by hand while a deploy is in flight.
exec 9>"$DIR/.deploy.lock"
if ! flock -w 600 9; then
  echo "ERROR: another deploy has held $DIR/.deploy.lock for 10 minutes"
  exit 1
fi

# --- 1. Settings. Nothing that is running changes until all of these succeed. ---------------
get_param() {
  aws ssm get-parameter --region "$REGION" --name "$1" --with-decryption \
    --query Parameter.Value --output text
}

if ! DOTENV=$(get_param "$PARAMS/dotenv"); then
  echo "ERROR: cannot read $PARAMS/dotenv. Seed it first (infra/README.md, 'One-time setup'). Nothing was changed."
  exit 1
fi
if ! TUNNEL_TOKEN=$(get_param "$PARAMS/tunnel_token") || [ -z "$TUNNEL_TOKEN" ] || [ "$TUNNEL_TOKEN" = None ]; then
  echo "ERROR: cannot read $PARAMS/tunnel_token. Apply infra/ first. Nothing was changed."
  exit 1
fi

# The parameter is a copy of the old box's .env. Strip CRs (a copy made on Windows), drop the
# keys this script owns, then pin the schema switch: the schema is managed by qavren-db, so the
# container must never push it.
printf '%s\n' "$DOTENV" | tr -d '\r' \
  | { grep -v -E '^(CLOUDFLARE_TUNNEL_TOKEN|TUNNEL_TOKEN|IMAGE_REF|DB_PUSH_ON_BOOT)=' || true; } \
  > app.env.next
unset DOTENV
echo 'DB_PUSH_ON_BOOT=0' >> app.env.next

missing=""
# The app refuses every request without BETTER_AUTH_SECRET ("must be set in production").
for key in DATABASE_URL BETTER_AUTH_SECRET BETTER_AUTH_URL; do
  grep -q "^$key=." app.env.next || missing="$missing $key"
done
if [ -n "$missing" ]; then
  rm -f app.env.next
  echo "ERROR: $PARAMS/dotenv has no value for:$missing. Nothing was changed."
  exit 1
fi

printf 'IMAGE_REF=%s\nTUNNEL_TOKEN=%s\n' "$IMAGE_REF" "$TUNNEL_TOKEN" > .env.next
unset TUNNEL_TOKEN

if [ ! -s "$INCOMING/compose.prod.yaml" ]; then
  rm -f app.env.next .env.next
  echo "ERROR: $INCOMING/compose.prod.yaml is missing. Nothing was changed."
  exit 1
fi

# Container names are global on the daemon. Refuse to take over one that another stack owns.
for c in "$WEB" "$TUNNEL"; do
  if docker inspect "$c" >/dev/null 2>&1; then
    owner=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$c" 2>/dev/null || true)
    if [ "$owner" != "$APP" ]; then
      rm -f app.env.next .env.next
      echo "ERROR: a container named $c already exists and belongs to '${owner:-no compose project}'. Nothing was changed."
      exit 1
    fi
  fi
done

# --- 2. Stage. ---------------------------------------------------------------------------------
# Two saved sets of files:
#   *.prev  what was on disk before this run; put back if the new files fail before anything
#           restarts (they do not validate, or the pull fails).
#   *.good  what the last green deploy started; the rollback target once containers restarted.
FILES=(compose.prod.yaml .env app.env)
save_set() { local f; for f in "${FILES[@]}"; do cp -p "$f" "$f.$1"; done; }
load_set() { local f; for f in "${FILES[@]}"; do cp -p "$f.$1" "$f"; done; }
have_set() { local f; for f in "${FILES[@]}"; do [ -f "$f.$1" ] || return 1; done; }

HAVE_PREV=0
if [ -f compose.prod.yaml ] && [ -f .env ] && [ -f app.env ]; then
  save_set prev
  HAVE_PREV=1
fi
restore_prev() { if [ "$HAVE_PREV" = 1 ]; then load_set prev; fi; }

HAVE_GOOD=0
if have_set good; then
  HAVE_GOOD=1
  echo "last good image: $(sed -n 's/^IMAGE_REF=//p' .env.good)"
fi

cp "$INCOMING/compose.prod.yaml" compose.prod.yaml
mv -f app.env.next app.env
mv -f .env.next .env

if ! "${COMPOSE[@]}" config --quiet; then
  restore_prev
  echo "ERROR: compose.prod.yaml does not validate. The previous files are back; nothing was restarted."
  exit 1
fi
pulled=0
for attempt in 1 2 3; do
  if "${COMPOSE[@]}" pull --quiet; then pulled=1; break; fi
  echo "pull attempt $attempt failed"
  sleep 10
done
if [ "$pulled" != 1 ]; then
  restore_prev
  echo "ERROR: pull failed. The previous files are back; nothing was restarted."
  exit 1
fi

# --- 3. Start and wait for health. -------------------------------------------------------------
# `up` itself waits for web to be healthy before it starts the tunnel (depends_on), and exits
# non-zero if web turns unhealthy; the loop then confirms both containers are up.
wait_healthy() {
  local h t
  for _ in $(seq 1 40); do
    h=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$WEB" 2>/dev/null || echo missing)
    t=$(docker inspect --format '{{.State.Status}}' "$TUNNEL" 2>/dev/null || echo missing)
    echo "  web=$h tunnel=$t"
    if [ "$h" = healthy ] && [ "$t" = running ]; then
      # A bad tunnel token makes cloudflared exit and restart; make sure it stays up.
      sleep 5
      t=$(docker inspect --format '{{.State.Status}}' "$TUNNEL" 2>/dev/null || echo missing)
      [ "$t" = running ] && return 0
    fi
    sleep 3
  done
  return 1
}

# The healthcheck (/api/health) is liveness only: it answers 200 without touching the database,
# so a wrong DATABASE_URL or a query regression still reads "healthy". Before a set is saved as
# the last good one, fetch /blog from inside the container: it reads qavren-db, and an error
# there is a 500. postgres-js retries an unreachable host forever, so each try is capped.
wait_ready() {
  for _ in $(seq 1 6); do
    if docker exec "$WEB" wget -q -T 10 -O /dev/null http://127.0.0.1:3000/blog; then
      echo "  /blog answers: the database is reachable"
      return 0
    fi
    sleep 5
  done
  echo "  /blog never answered 200: the app cannot read its database"
  return 1
}

UP_OK=0
if "${COMPOSE[@]}" up -d --remove-orphans; then UP_OK=1; fi

if [ "$UP_OK" = 1 ] && wait_healthy && wait_ready; then
  echo "deployed $IMAGE_REF"
  save_set good
  # Green. Remove this app's images that no container uses (pulled by digest, so they are
  # untagged), then dangling images. Never `docker system prune -a`: on this shared host it
  # would delete every other tenant's images that are not running at this moment.
  current=$(docker inspect --format '{{.Image}}' "$WEB")
  docker images --no-trunc --format '{{.Repository}} {{.ID}}' \
    | awk -v repo="$REPO" -v cur="$current" '$1 == repo && $2 != cur { print $2 }' \
    | sort -u | xargs -r docker rmi >/dev/null 2>&1 || true
  docker image prune -f >/dev/null || true
  exit 0
fi

echo "ERROR: the new deploy did not become healthy and ready"
"${COMPOSE[@]}" logs --no-color --tail 80 web cloudflared || true

if [ "$HAVE_GOOD" = 1 ]; then
  echo "rolling back to the last good files and image"
  load_set good
  if "${COMPOSE[@]}" up -d --remove-orphans && wait_healthy && wait_ready; then
    echo "rolled back: $(docker inspect --format '{{.Config.Image}}' "$WEB") is serving again"
  else
    # Often a database outage, which no image can fix: the containers stay up and recover
    # with the database.
    echo "ERROR: the rollback did not become healthy and ready either"
    "${COMPOSE[@]}" logs --no-color --tail 80 web cloudflared || true
  fi
else
  # No green deploy on this host yet: nothing to go back to. Stop (not remove) the containers so a
  # crash-looping app does not sit on the shared host; `docker logs steveackley-web` still works.
  "${COMPOSE[@]}" stop || true
fi
exit 1
