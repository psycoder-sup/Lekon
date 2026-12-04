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
fail() { echo "restore_check.sh: $*" >&2; exit 1; }
# Nine older dumps, so retention has something to remove.
for week in 01 02 03 04 05 06 07 08 09; do mkdir -p "$dest/weekly/2020-01-${week}T000000Z"; done

# A run that fails (nothing listens on port 1) leaves no dump behind: nothing that counts toward retention or looks newest.
if PGPASSWORD=postgres scripts/supabase-backup.sh --dest "$dest" --db-url "postgresql://postgres@127.0.0.1:1/postgres" 2>"$dest/failed.log"; then
  fail "a dump of a database that is not there succeeded"
fi
[ -s "$dest/failed.log" ] || fail "the failed run kept no error output for the log"
[ "$(ls -1 "$dest/weekly" | wc -l | tr -d ' ')" = 9 ] || fail "the failed run changed the kept dumps: $(ls -1A "$dest/weekly")"
[ -z "$(ls -1A "$dest/weekly" | grep '^\.' || true)" ] || fail "the failed run left a partial dump: $(ls -1A "$dest/weekly")"
echo "ok     a failed dump leaves nothing behind and removes no kept dump"

db="postgresql://postgres@127.0.0.1:${port}/postgres"
psql_local() { PGPASSWORD=postgres psql "$db" -X -q -t -A -v ON_ERROR_STOP=1 -c "$1"; }
# Two throwaway accounts: one deleted before the dump (so the dump's own ledger has it), one deleted after (only the old project's ledger
# has it, and the restore brings it back).
before="$(psql_local "select tests.create_user('ledger-before-$$@example.test')")"
after="$(psql_local "select tests.create_user('ledger-after-$$@example.test')")"
psql_local "delete from auth.users where id = '$before'" >/dev/null

# The local stack's fixed development password, never a real one.
PGPASSWORD=postgres scripts/supabase-backup.sh --dest "$dest" --db-url "$db"
[ "$(ls -1A "$dest/weekly" | wc -l | tr -d ' ')" = 8 ] || fail "retention did not keep exactly 8 weekly dumps: $(ls -1A "$dest/weekly")"
latest="$(ls -1d "$dest"/weekly/* | sort | tail -1)"
[ -s "$latest/data.sql" ] && [ -s "$latest/manifest.json" ] || fail "the newest dump, $latest, is not this run's"
echo "ok     a good dump is kept as the newest, with the 7 most recent older ones"
[ -d "$dest/monthly/$(date -u +%Y-%m)" ] || { echo "the first dump of the month was not kept as the monthly dump" >&2; exit 1; }
psql_local "delete from auth.users where id = '$after'" >/dev/null
PGPASSWORD=postgres scripts/supabase-deleted-ledger.sh export --db-url "$db" > "$dest/ledger.csv"
scripts/supabase-deleted-ledger.sh from-dump "$latest" > "$dest/dump-ledger.csv"
head -n 1 "$dest/dump-ledger.csv" | grep -q '^# lekon deleted-accounts ledger v1; source=dump; from=' || fail "from-dump wrote no provenance line"
grep -q "^$before," "$dest/dump-ledger.csv" || fail "the dump's ledger lacks the account deleted before the dump"
! grep -q "^$after," "$dest/dump-ledger.csv" || fail "the dump's ledger holds an account deleted after the dump"
grep -q "^$after," "$dest/ledger.csv" && grep -q "^$before," "$dest/ledger.csv" || fail "the old project's ledger lacks a deletion"
echo "ok     the ledger of the old project has both deletions, the dump's only the one before it"
out="$(scripts/supabase-restore-test.sh "$latest" --ledger "$dest/ledger.csv" | tee /dev/stderr)"
grep -q "Deleted again 1 account(s) that the restore brought back" <<<"$out" || fail "the restore did not delete again the account deleted after the dump"
echo "ok     the account deleted after the dump came back with the restore and was deleted again"
