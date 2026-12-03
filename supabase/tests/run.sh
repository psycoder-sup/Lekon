#!/usr/bin/env bash
# Runs the sync server tests against the LOCAL Supabase stack (Docker): pgTAP in supabase/tests/database/ and the API checks in
# supabase/tests/api_check.py. Never points at a hosted project, and needs no key or password: it reads the local stack's
# throwaway keys from `supabase status` at run time.
#
#   supabase/tests/run.sh            # start the stack if needed, reset the local database, run everything
#
# Needs Docker running, the Supabase CLI, and python3. `supabase db reset` wipes the LOCAL database only.
set -euo pipefail
cd "$(dirname "$0")/../.."

project_id=$(sed -n 's/^project_id = "\(.*\)"/\1/p' supabase/config.toml)
db_container="supabase_db_${project_id}"

if ! supabase status >/dev/null 2>&1; then
  supabase start
fi
supabase db reset --local

psql_local() { docker exec -i "$db_container" psql -X -q -U postgres -d postgres -v ON_ERROR_STOP=1 "$@"; }

psql_local < supabase/tests/helpers.sql
{
  echo "truncate tests.sync_vectors;"
  for file in Tests/Fixtures/sync-vectors/*.json; do
    name=$(basename "$file" .json)
    printf "insert into tests.sync_vectors (name, body) values ('%s', \$lekon_vector\$" "$name"
    cat "$file"
    printf "\$lekon_vector\$::json);\n"
  done
} | psql_local

supabase test db --local supabase/tests/database

# The API checks also prove the guard and isolation through GraphQL, so pg_graphql is turned on in the local database
# (the hosted project keeps it off; supabase/README.md).
psql_local -c "create extension if not exists pg_graphql"
eval "$(supabase status -o env | grep -E '^(API_URL|ANON_KEY)=')"
# The reset restarts the auth server, and the gateway can keep pointing at the old container (502), so restart the gateway
# and wait until auth answers through it.
docker restart "supabase_kong_${project_id}" >/dev/null
for _ in $(seq 1 60); do
  curl -sf -o /dev/null -H "apikey: $ANON_KEY" "$API_URL/auth/v1/health" && break
  sleep 1
done
LEKON_API_URL="$API_URL" LEKON_ANON_KEY="$ANON_KEY" LEKON_DB_CONTAINER="$db_container" python3 supabase/tests/api_check.py
echo "All sync server tests passed."
