#!/bin/sh
# Move a portal's database to PostgreSQL 19, from PostgreSQL 18 (pydebuprep-portal 0.4.0
# to 0.13.1) or 17 (0.3.0 and older). Run it where you run `docker compose`, after putting
# this release's compose.yaml in place and before starting it; PROJECT names the compose
# project if you give one with -p:
#   scripts/upgrade-postgres.sh
# It stops the portal, dumps the database from the old volume ("postgres18", else "db")
# with a temporary PostgreSQL of the old version, restores it into the new volume
# "postgres19", compares every table's number of rows, and starts the portal again. The
# old volume is kept; remove it yourself once the portal works (the script prints how).
set -eu
compose() { docker compose ${PROJECT:+-p "$PROJECT"} "$@"; }
project=$(compose config | sed -n 's/^name: //p')
new="${project}_postgres19"
temp="${project}-postgres-upgrade"
moved="moved by upgrade-postgres.sh"  # a comment on the new database, once it's complete
sql() { compose exec -T db psql -U portal -d portal -tAc "$1"; }

ready() {  # CONTAINER-COMMAND...: wait for it; over TCP, as a first start isn't done before
  tries=0
  until "$@" pg_isready -q -h 127.0.0.1 -U portal -d portal; do
    tries=$((tries + 1))
    [ "$tries" -lt 120 ] || { echo "upgrade: PostgreSQL didn't start" >&2; exit 1; }
    sleep 1
  done
}

if docker volume inspect "${project}_postgres18" >/dev/null 2>&1; then
  from=18 old="${project}_postgres18" data=/var/lib/postgresql
elif docker volume inspect "${project}_db" >/dev/null 2>&1; then
  from=17 old="${project}_db" data=/var/lib/postgresql/data
else
  echo "upgrade: no volume ${project}_postgres18 or ${project}_db, so nothing to move;"
  echo "start the portal as usual (PROJECT=<name> if you use docker compose -p)."
  exit 0
fi

# Is there a PostgreSQL 19 database already? Look before stopping anything.
if docker volume inspect "$new" >/dev/null 2>&1; then
  compose up -d --wait db
  ready compose exec -T db
  comment=$(sql "SELECT shobj_description(oid, 'pg_database') FROM pg_database WHERE datname = 'portal'")
  if [ "$comment" = "$moved" ]; then
    echo "upgrade: already on PostgreSQL 19; nothing to do."
    echo "upgrade: the old volume $old is still there: docker volume rm $old"
    exit 0
  fi
  echo "upgrade: $new has a database that this script didn't finish moving: the new" >&2
  echo "release was started before upgrading, or an earlier run stopped halfway. The old" >&2
  echo "database is still in $old. To move it, and lose what is in $new, run:" >&2
  echo "  docker compose ${PROJECT:+-p $PROJECT }down && docker volume rm $new && ${PROJECT:+PROJECT=$PROJECT }$0" >&2
  exit 1
fi

echo "upgrade: stopping $project (its volumes are kept)"
compose down
trap 'docker stop "$temp" >/dev/null 2>&1 || true; docker rm -f "$temp" >/dev/null 2>&1 || true' EXIT

echo "upgrade: reading the old database from $old with PostgreSQL $from"
docker run -d --name "$temp" --network none -v "$old:$data" "postgres:$from" >/dev/null
ready docker exec "$temp"

echo "upgrade: starting PostgreSQL 19 on the new volume"
compose up -d --wait db
ready compose exec -T db

echo "upgrade: copying the database"
docker exec "$temp" pg_dump -U portal -d portal -Fc --no-owner \
  | compose exec -T db pg_restore -U portal -d portal --no-owner --exit-on-error --single-transaction

count() {  # CONTAINER-COMMAND...: the schema revision, and each table's number of rows
  "$@" psql -U portal -d portal -v ON_ERROR_STOP=1 -tAc \
    "SELECT 'revision ' || (SELECT version_num FROM alembic_version) || ': ' || string_agg(
       table_name || ' ' || (xpath('//n/text()', query_to_xml(
         format('SELECT count(*) AS n FROM public.%I', table_name), false, true, '')))[1]::text,
       ', ' ORDER BY table_name COLLATE \"C\")
     FROM information_schema.tables WHERE table_schema = 'public' AND table_type = 'BASE TABLE'"
}
before=$(count docker exec "$temp")
after=$(count compose exec -T db)
echo "upgrade: PostgreSQL $from has $before"
echo "upgrade: PostgreSQL 19 has $after"
if [ -z "$before" ] || [ "$before" != "$after" ]; then
  echo "upgrade: they differ; the portal is left stopped." >&2
  exit 1
fi
sql "COMMENT ON DATABASE portal IS '$moved'" >/dev/null

compose up -d --wait
echo "upgrade: done. Once the portal works, remove the old volume with: docker volume rm $old"
