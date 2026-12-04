#!/usr/bin/env bash
# scripts/supabase-deleted-ledger.sh against the LOCAL stack (run by supabase/tests/run.sh after the pgTAP tests and API checks): export
# writes the provenance line; apply deletes an account a restore brought back (no activity after its ledger time), skips and reports a
# live account a mixed-up file names (its activity is later than the time the file gives), and refuses a file without the provenance line.
set -euo pipefail
cd "$(dirname "$0")/../.."
port=$(sed -n '/^\[db\]/,/^\[/s/^port = \([0-9]*\)/\1/p' supabase/config.toml | head -1)
db="postgresql://postgres@127.0.0.1:${port}/postgres"
export PGPASSWORD=postgres   # the local stack's fixed development password
sql() { psql "$db" -X -q -t -A -v ON_ERROR_STOP=1 -c "$1"; }
fail() { echo "FAILED $*" >&2; exit 1; }
work="$(mktemp -d -t lekon-ledger-check)"
trap 'rm -rf "$work"' EXIT

# Three throwaway accounts. `restored`: last active three days ago, deleted two days ago (the ledger says), then brought back by a
# restore. `live`: created three days ago and signed in since. `untouched`: in no ledger.
restored="$(sql "select tests.create_user('ledger-restored-$$@example.test')")"
live="$(sql "select tests.create_user('ledger-live-$$@example.test')")"
sql "update auth.users set created_at = now() - interval '3 days', updated_at = now() - interval '3 days', last_sign_in_at = now() - interval '3 days'
     where id = '$restored'" >/dev/null
sql "update auth.users set created_at = now() - interval '3 days', updated_at = now() - interval '1 hour', last_sign_in_at = now() - interval '1 hour'
     where id = '$live'" >/dev/null
deleted_at="$(sql "select (now() - interval '2 days')::text")"
created_live="$(sql "select created_at::text from auth.users where id = '$live'")"

# export writes the provenance line first.
scripts/supabase-deleted-ledger.sh export --db-url "$db" > "$work/export.csv"
head -n 1 "$work/export.csv" | grep -q '^# lekon deleted-accounts ledger v1; source=export; from=127.0.0.1; written=' \
  || fail "export did not write the provenance line: $(head -n 1 "$work/export.csv")"
echo "ok     export starts with the provenance line"

# A CSV without the provenance line deletes nothing.
printf '%s,%s\n' "$restored" "$deleted_at" > "$work/bare.csv"
if scripts/supabase-deleted-ledger.sh apply --db-url "$db" "$work/bare.csv" >/dev/null 2>"$work/bare.err"; then fail "a file without the provenance line was applied"; fi
grep -q "provenance line" "$work/bare.err" || fail "the refusal does not name the provenance line"
[ "$(sql "select count(*) from auth.users where id = '$restored'")" = 1 ] || fail "a refused file deleted an account"
echo "ok     a file without the provenance line is refused and deletes nothing"

# A ledger naming the restored account at its deletion time, and the live account at its creation time (a mixed-up file).
{ head -n 1 "$work/export.csv"; printf '%s,%s\n%s,%s\n' "$restored" "$deleted_at" "$live" "$created_live"; } > "$work/ledger.csv"
out="$(scripts/supabase-deleted-ledger.sh apply --db-url "$db" "$work/ledger.csv")"
printf '%s\n' "$out"
grep -q "Deleted again 1 account(s)" <<<"$out" || fail "apply did not delete exactly the restored account"
grep -q "Skipped 1 account(s) with activity after their ledger deletion time" <<<"$out" && grep -q "skipped $live" <<<"$out" \
  || fail "apply did not report the live account as skipped"
[ "$(sql "select count(*) from auth.users where id = '$restored'")" = 0 ] || fail "the restored account is still there"
[ "$(sql "select count(*) from auth.users where id = '$live'")" = 1 ] || fail "apply deleted a live account"
[ "$(sql "select count(*) from private.deleted_accounts where user_id = '$live'")" = 0 ] || fail "the skipped account went into the ledger"
[ "$(sql "select count(*) from private.deleted_accounts where user_id = '$restored'")" = 1 ] || fail "the deleted account is not in the ledger"
echo "ok     apply deletes the account with no activity after its ledger time and skips, and reports, the live one"
sql "delete from auth.users where id = '$live'" >/dev/null
echo "All ledger checks passed."
