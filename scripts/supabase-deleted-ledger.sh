#!/bin/bash
# The deletion ledger after a restore (docs/SYNC_OPERATIONS.md, "Restoring for real"). A restore from a dump made before an account was
# deleted brings the account back; private.deleted_accounts records every deletion (user id and time only), so it can be deleted again.
#
#   scripts/supabase-deleted-ledger.sh export --db-url URL > ledger.csv     the ledger of a reachable database (the old project)
#   scripts/supabase-deleted-ledger.sh from-dump DUMP_DIR > ledger.csv      the ledger inside a dump (when the old project is gone)
#   scripts/supabase-deleted-ledger.sh apply --db-url URL ledger.csv        delete every ledger account from a restored database, and
#                                                                           add the ledger's rows to its own ledger
#
# The password is read from PGPASSWORD, never from the URL. A ledger file starts with a provenance line that export and from-dump write,
#   # lekon deleted-accounts ledger v1; source=<export|dump>; from=<host or dump folder>; written=<UTC time>
# then CSV, `user_id,deleted_at`, one deletion a line; it holds no email or other personal data. apply refuses a file without that line,
# so a CSV made some other way (user ids with creation times, say) is never taken for a ledger. And apply deletes only an account with no
# activity after its ledger time: its created_at, last_sign_in_at and updated_at all at or before deleted_at, which is true of every account
# a restore brings back after its deletion. Any other ledger account is left alone and reported. Take the ledger from the old project whenever it can still be reached: a dump's ledger stops at the
# dump, so it misses the accounts deleted after it (docs/SYNC_OPERATIONS.md says what to do about those).
set -euo pipefail
die() { printf 'supabase-deleted-ledger.sh: %s\n' "$*" >&2; exit 1; }
command="${1:-}"; shift || true
db_url=""
if [ "${1:-}" = "--db-url" ]; then db_url="${2:?--db-url needs a URL}"; shift 2; fi
case "$db_url" in *://*:*@*) die "--db-url must not hold the password; set PGPASSWORD." ;; esac
uuid_re='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
header='# lekon deleted-accounts ledger v1'
provenance() { printf '%s; source=%s; from=%s; written=%s\n' "$header" "$1" "$2" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; }

case "$command" in
    export)
        [ -n "$db_url" ] || die "export needs --db-url."
        host="$(sed -E 's#^[a-z]+://([^@/]*@)?([^/:?]+).*#\2#' <<<"$db_url")"
        rows="$(psql "$db_url" -X -q -v ON_ERROR_STOP=1 \
            -c "\\copy (select user_id, deleted_at from private.deleted_accounts order by deleted_at, user_id) to stdout with (format csv)")" \
            || die "could not read the ledger at $host."
        provenance export "$host"
        [ -z "$rows" ] || printf '%s\n' "$rows"
        ;;
    from-dump)
        dump="${1:?from-dump needs the dump folder}"
        [ -s "$dump/data.sql" ] || die "$dump has no data.sql."
        rows="$(python3 - "$dump/data.sql" <<'PY'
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
)" || die "could not read the ledger in $dump."
        provenance dump "$(basename "$dump")"
        [ -z "$rows" ] || printf '%s\n' "$rows"
        ;;
    apply)
        ledger="${1:?apply needs the ledger file}"
        [ -n "$db_url" ] || die "apply needs --db-url."
        [ -f "$ledger" ] || die "no ledger file at $ledger."
        # Refuse a file that is not a ledger before anything is deleted: no provenance line, or a line that is not 'user id,time'.
        first="$(head -n 1 "$ledger")"
        [[ "$first" == "$header; source="* ]] \
            || die "$ledger does not start with the provenance line export and from-dump write ('$header; source=…'). Nothing was deleted."
        printf 'Ledger: %s\n' "${first#\# }"
        rows_file="$(mktemp -t lekon-ledger)"
        trap 'rm -f "$rows_file"' EXIT
        tail -n +2 "$ledger" > "$rows_file"
        while IFS=, read -r user_id deleted_at; do
            [[ "$user_id" =~ $uuid_re ]] && [ -n "$deleted_at" ] || die "$ledger has a line that is not 'user id,deletion time': $user_id"
        done < "$rows_file"
        psql "$db_url" -X -q -t -A -v ON_ERROR_STOP=1 --single-transaction <<SQL
create temp table ledger (user_id uuid primary key, deleted_at timestamptz not null) on commit drop;
\\copy ledger from '$rows_file' with (format csv)
-- Only accounts with no activity after their deletion: a restore brings back exactly such accounts. Anything else is not this ledger's.
create temp table skipped on commit drop as
  select u.id, u.created_at, u.last_sign_in_at, u.updated_at, l.deleted_at from auth.users u join ledger l on l.user_id = u.id
  where u.created_at > l.deleted_at or coalesce(u.last_sign_in_at, u.created_at) > l.deleted_at or coalesce(u.updated_at, u.created_at) > l.deleted_at;
with gone as (delete from auth.users u using ledger l where u.id = l.user_id and u.id not in (select id from skipped) returning u.id)
select format('Deleted again %s account(s) that the restore brought back (%s in the ledger).', (select count(*) from gone),
              (select count(*) from ledger));
select format('Skipped %s account(s) with activity after their ledger deletion time, left alone:', (select count(*) from skipped));
select format('  skipped %s: deleted_at %s, created_at %s, last_sign_in_at %s, updated_at %s', id, deleted_at, created_at,
              coalesce(last_sign_in_at::text, 'none'), coalesce(updated_at::text, 'none')) from skipped order by id;
-- The restored project's own ledger gains the rows whose accounts are gone now, never a skipped one.
insert into private.deleted_accounts (user_id, deleted_at) select l.user_id, l.deleted_at from ledger l
where not exists (select 1 from auth.users u where u.id = l.user_id)
on conflict (user_id) do update set deleted_at = least(private.deleted_accounts.deleted_at, excluded.deleted_at);
select format('Accounts of the ledger still present: %s.', count(*)) from auth.users u join ledger l on l.user_id = u.id;
SQL
        ;;
    *) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
