#!/usr/bin/env bash
# Two isolated Lekon instances, each with its own empty database, sync through the LOCAL Supabase stack (supabase/, ports 544xx):
# a capture, a completion and an Undo (docs/design/sync.md, phase 5), a Realtime poke and Delete Account (phase 6). Both launch through the e2e harness with `open -g`, so neither
# takes focus; only Mac A's capture bar is typed into.
#
#   e2e/sync-two-macs.sh        # needs Docker, the Supabase CLI and the macos-e2e-kit; starts the stack if needed
#   SUPABASE_WORKDIR=<dir> e2e/sync-two-macs.sh   # a separate stack: <dir>/supabase is a copy with its own project_id and ports
set -euo pipefail
cd "$(dirname "$0")/.."
KIT_ROOT="${E2E_KIT_ROOT:-$HOME/.claude/plugins/cache/macos-e2e-kit/macos-e2e-kit/0.2.0}"

supabase status >/dev/null 2>&1 || supabase start
eval "$(supabase status -o env | grep -E '^(API_URL|ANON_KEY)=')"
export LEKON_SUPABASE_URL="$API_URL" LEKON_SUPABASE_ANON_KEY="$ANON_KEY"
project_id=$(sed -n 's/^project_id = "\(.*\)"/\1/p' "${SUPABASE_WORKDIR:-.}/supabase/config.toml")
export LEKON_DB_CONTAINER="supabase_db_${project_id}"
supabase/tests/check_stack.sh

work="$(mktemp -d "${TMPDIR:-/tmp}/lekon-sync-e2e.XXXXXX")"
serve_pid=""
down() {
  E2E_INSTANCE=syncA bash e2e/harness.sh down >/dev/null 2>&1 || true
  E2E_INSTANCE=syncB bash e2e/harness.sh down >/dev/null 2>&1 || true
  [ -z "$serve_pid" ] || { pkill -TERM -P "$serve_pid" 2>/dev/null; kill "$serve_pid" 2>/dev/null; } || true
}
trap down EXIT

# The delete-account Edge Function of this checkout, served for the run unless the stack already serves it.
function_status() { curl -s -o /dev/null -w '%{http_code}' -X POST -H "apikey: $ANON_KEY" "$API_URL/functions/v1/delete-account"; }
if [ "$(function_status)" != 401 ]; then
  supabase functions serve >"$work/functions.log" 2>&1 &
  serve_pid=$!
  for _ in $(seq 1 60); do [ "$(function_status)" = 401 ] && break; sleep 1; done
  [ "$(function_status)" = 401 ] || { cat "$work/functions.log" >&2; echo "✗ the delete-account function did not start" >&2; exit 1; }
fi

sock() { sed -n 's/.*SOCK=\(.*\)$/\1/p' | tail -1; }
sock_a="$(E2E_INSTANCE=syncA LEKON_DATABASE_PATH="$work/a/lekon.sqlite" bash e2e/harness.sh up --force | tee /dev/stderr | sock)"
# The second instance reuses the first one's build (same scratch path) through SCRATCH_PATH.
sock_b="$(E2E_INSTANCE=syncB SCRATCH_PATH=/tmp/lekon-build-e2e-syncA LEKON_DATABASE_PATH="$work/b/lekon.sqlite" bash e2e/harness.sh up --force | tee /dev/stderr | sock)"
[ -n "$sock_a" ] && [ -n "$sock_b" ] || { echo "✗ an instance did not report its socket" >&2; exit 1; }

LEKON_E2E_PEER_SOCK="$sock_b" LEKON_E2E_KIT_LIB="$KIT_ROOT/node/lib.mjs" node "$KIT_ROOT/node/runner.mjs" --dir Tests/e2e-sync --sock "$sock_a" --timeout 180000
