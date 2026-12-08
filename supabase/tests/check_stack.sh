#!/usr/bin/env bash
# Fails with a clear message when the running local stack mixes Supabase CLI versions in a way that breaks Realtime.
#
# `supabase db reset` recreates only the database container, on the image of the CLI that runs it; every other container keeps the image
# it was started with. After a CLI upgrade, a reset therefore puts a new Postgres image (which brings its own, newer `realtime` schema)
# next to the old Realtime server. The old server's subscription insert no longer matches the schema's unique index, so every
# postgres_changes subscription fails with Postgres 42P10 ("no unique or exclusion constraint matching the ON CONFLICT specification").
# The fix is local: `supabase stop && supabase start` recreates every container on the current CLI's images (supabase/README.md).
#
#   supabase/tests/check_stack.sh     # from the repository root; honours SUPABASE_WORKDIR like the CLI
set -euo pipefail

workdir="${SUPABASE_WORKDIR:-.}"
project_id=$(sed -n 's/^project_id = "\(.*\)"/\1/p' "$workdir/supabase/config.toml")
db="supabase_db_${project_id}" realtime="supabase_realtime_${project_id}"

# The newest realtime schema migration in the database, and the newest one the running Realtime server knows.
db_latest=$(docker exec "$db" psql -X -q -t -A -U postgres -d postgres -c "select coalesce(max(version), 0) from realtime.schema_migrations" 2>/dev/null || true)
server_latest=$(docker exec "$realtime" /app/bin/realtime rpc \
  'IO.puts(Realtime.Tenants.Migrations.migrations() |> List.last() |> elem(0))' 2>/dev/null | tail -1 || true)

if ! [[ "$db_latest" =~ ^[0-9]+$ && "$server_latest" =~ ^[0-9]+$ ]]; then
  echo "! could not compare the Realtime server with the database's realtime schema (db: '${db_latest}', server: '${server_latest}'); continuing" >&2
  exit 0
fi
if [ "$db_latest" -gt "$server_latest" ]; then
  cat >&2 <<EOF
✗ The local stack mixes Supabase CLI versions, so Realtime subscriptions fail (Postgres 42P10 in the $realtime logs).
  The database's realtime schema is at $db_latest, newer than the Realtime server ($(docker inspect -f '{{.Config.Image}}' "$realtime" 2>/dev/null)) knows ($server_latest):
  the database container was recreated by a newer CLI (\`supabase db reset\`) while Realtime kept the image it was started with.
  Fix: restart the whole stack on the current CLI's images, then run this again:
      supabase stop && supabase start
  (\`supabase stop\` keeps the local database volume. Other checkouts with the same project_id share this stack.)
EOF
  exit 1
fi
