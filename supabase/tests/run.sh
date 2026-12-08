#!/usr/bin/env bash
# Runs the sync server tests against the LOCAL Supabase stack (Docker): pgTAP in supabase/tests/database/, the delete-account Edge
# Function's unit tests (Deno), and the API checks in supabase/tests/api_check.py, which call that function through the local stack. Never points at a hosted project, and needs no key or password: it reads the local stack's
# throwaway keys from `supabase status` at run time.
#
#   supabase/tests/run.sh            # start the stack if needed, reset the local database, run everything
#
# Needs Docker running, the Supabase CLI, python3 and deno. `supabase db reset` wipes the LOCAL database only.
set -euo pipefail
cd "$(dirname "$0")/../.."

project_id=$(sed -n 's/^project_id = "\(.*\)"/\1/p' "${SUPABASE_WORKDIR:-.}/supabase/config.toml")
db_container="supabase_db_${project_id}"

if ! supabase status >/dev/null 2>&1; then
  supabase start
fi
supabase db reset --local
# The reset recreates the database container on this CLI's image; stop here if the rest of the stack runs an older one.
supabase/tests/check_stack.sh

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
deno test --no-prompt --quiet supabase/functions/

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
# The Edge Functions of this checkout. A stack started before supabase/functions/ existed, or from another checkout, may not serve them, so
# serve them here for the length of the run.
serve_log="$(mktemp -t lekon-functions)"
serve_pid=""
# The CLI starts its own binary under a node wrapper: stop the child first, or it outlives the run.
stop_serving() { [ -z "$serve_pid" ] || { pkill -TERM -P "$serve_pid" 2>/dev/null; kill "$serve_pid" 2>/dev/null; } || true; rm -f "$serve_log"; }
trap stop_serving EXIT
function_status() { curl -s -o /dev/null -w '%{http_code}' -X POST -H "apikey: $ANON_KEY" "$API_URL/functions/v1/delete-account"; }
if [ "$(function_status)" != 401 ]; then
  supabase functions serve >"$serve_log" 2>&1 &
  serve_pid=$!
  for _ in $(seq 1 60); do [ "$(function_status)" = 401 ] && break; sleep 1; done
  [ "$(function_status)" = 401 ] || { cat "$serve_log" >&2; echo "the delete-account function did not start" >&2; exit 1; }
fi
LEKON_API_URL="$API_URL" LEKON_ANON_KEY="$ANON_KEY" LEKON_DB_CONTAINER="$db_container" python3 supabase/tests/api_check.py
supabase/tests/ledger_check.sh
echo "All sync server tests passed."
