#!/bin/bash
# The deletion ledger after a restore (docs/SYNC_OPERATIONS.md, "Restoring for real"). A restore from a dump made before an account was
# deleted brings the account back; private.deleted_accounts records every deletion (user id and time only), so it can be deleted again.
#
#   scripts/supabase-deleted-ledger.sh export --db-url URL > ledger.csv     the ledger of a reachable database (the old project)
#   scripts/supabase-deleted-ledger.sh from-dump DUMP_DIR > ledger.csv      the ledger inside a dump (when the old project is gone)
#   scripts/supabase-deleted-ledger.sh apply --db-url URL ledger.csv        delete every ledger account from a restored database, and
#                                                                           add the ledger's rows to its own ledger
#
# The password is read from PGPASSWORD, never from the URL. A ledger file is CSV, `user_id,deleted_at`, one deletion a line; it holds no
# email or other personal data. Take the ledger from the old project whenever it can still be reached: a dump's ledger stops at the
# dump, so it misses the accounts deleted after it (docs/SYNC_OPERATIONS.md says what to do about those).
set -euo pipefail
die() { printf 'supabase-deleted-ledger.sh: %s\n' "$*" >&2; exit 1; }
command="${1:-}"; shift || true
db_url=""
if [ "${1:-}" = "--db-url" ]; then db_url="${2:?--db-url needs a URL}"; shift 2; fi
case "$db_url" in *://*:*@*) die "--db-url must not hold the password; set PGPASSWORD." ;; esac
uuid_re='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'

case "$command" in
    export)
        [ -n "$db_url" ] || die "export needs --db-url."
        psql "$db_url" -X -q -v ON_ERROR_STOP=1 \
            -c "\\copy (select user_id, deleted_at from private.deleted_accounts order by deleted_at, user_id) to stdout with (format csv)"
        ;;
    from-dump)
        dump="${1:?from-dump needs the dump folder}"
        [ -s "$dump/data.sql" ] || die "$dump has no data.sql."
        python3 - "$dump/data.sql" <<'PY'
import csv, re, sys
inside, found = False, False
writer = csv.writer(sys.stdout, lineterminator="\n")
for line in open(sys.argv[1], encoding="utf-8"):
    if not inside:
        if re.match(r'^COPY "private"\."deleted_accounts" \("user_id", "deleted_at"\) FROM stdin;', line):
            inside = found = True
        continue
    if line.rstrip("\n") == "\\.":
        break
    user_id, deleted_at = line.rstrip("\n").split("\t")
    writer.writerow([user_id, deleted_at])
if not found:
    sys.exit("the dump has no deletion ledger (private.deleted_accounts): it predates the ledger, or it is not a Lekon dump")
PY
        ;;
    apply)
        ledger="${1:?apply needs the ledger file}"
        [ -n "$db_url" ] || die "apply needs --db-url."
        [ -f "$ledger" ] || die "no ledger file at $ledger."
        case "$ledger" in *"'"*) die "the ledger file's path may not hold a quote." ;; esac
        # Refuse a file that is not a ledger before anything is deleted.
        while IFS=, read -r user_id deleted_at; do
            [[ "$user_id" =~ $uuid_re ]] && [ -n "$deleted_at" ] || die "$ledger has a line that is not 'user id,deletion time': $user_id"
        done < "$ledger"
        psql "$db_url" -X -q -t -A -v ON_ERROR_STOP=1 --single-transaction <<SQL
create temp table ledger (user_id uuid primary key, deleted_at timestamptz not null) on commit drop;
\\copy ledger from '$ledger' with (format csv)
with gone as (delete from auth.users u using ledger l where u.id = l.user_id returning u.id)
select format('Deleted again %s account(s) that the restore brought back (%s in the ledger).', (select count(*) from gone),
              (select count(*) from ledger));
insert into private.deleted_accounts (user_id, deleted_at) select user_id, deleted_at from ledger
on conflict (user_id) do update set deleted_at = least(private.deleted_accounts.deleted_at, excluded.deleted_at);
select format('Accounts of the ledger still present: %s.', count(*)) from auth.users u join ledger l on l.user_id = u.id;
SQL
        ;;
    *) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
