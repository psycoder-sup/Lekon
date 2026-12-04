#!/usr/bin/env bash
# A dump restores (docs/design/sync.md §10, phase 6): dumps the LOCAL stack with the owner's backup script, then restores it into a
# throwaway stack with the quarterly restore test, which compares row counts and runs the pgTAP suite there. Run it after
# supabase/tests/run.sh, so the local database holds the accounts and rows the API checks left.
#
#   supabase/tests/restore_check.sh
#
# Needs Docker running, the Supabase CLI and psql. Touches only local stacks; the dump is written to a temporary folder and removed.
set -euo pipefail
cd "$(dirname "$0")/../.."
supabase status >/dev/null 2>&1 || { echo "the local stack is not running: run supabase/tests/run.sh first" >&2; exit 1; }
port=$(sed -n '/^\[db\]/,/^\[/s/^port = \([0-9]*\)/\1/p' supabase/config.toml | head -1)
dest="$(mktemp -d -t lekon-dump)"
trap 'rm -rf "$dest"' EXIT
# The local stack's fixed development password, never a real one.
PGPASSWORD=postgres scripts/supabase-backup.sh --dest "$dest" --db-url "postgresql://postgres@127.0.0.1:${port}/postgres"
latest="$(ls -1d "$dest"/weekly/* | sort | tail -1)"
[ -d "$dest/monthly/$(date -u +%Y-%m)" ] || { echo "the first dump of the month was not kept as the monthly dump" >&2; exit 1; }
scripts/supabase-restore-test.sh "$latest"
