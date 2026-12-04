#!/bin/bash
# The owner's weekly backup of the sync database (docs/SYNC_OPERATIONS.md, "Backups"; docs/design/sync.md §6).
#
#   scripts/supabase-backup.sh                       the weekly run: dump production into the encrypted disk image, keep
#                                                    8 weekly and 3 monthly dumps, print the database size
#   scripts/supabase-backup.sh --check-image IMAGE   only check that IMAGE is an encrypted disk image (exit 0) or not (exit 1)
#   scripts/supabase-backup.sh --dest DIR --db-url URL
#                                                    dump the database at URL (no password in it) into DIR/weekly and
#                                                    DIR/monthly instead, with the password in PGPASSWORD: for tests on the
#                                                    local stack (supabase/tests/restore_check.sh)
#
# Each dump is three files, as Supabase's backup guide describes (roles, schema, data), plus manifest.json (the time, the
# database size and every table's row count, which the restore test compares) and SHA256SUMS. They hold every user's
# tasks in plaintext, so they are written only into the encrypted disk image, never into this repository.
#
# Nothing secret is in this file or its configuration. The weekly run reads:
#   - LEKON_BACKUP_CONFIG (default: ~/Library/Application Support/Lekon Backup/backup.conf), KEY=value lines:
#       LEKON_BACKUP_DB_HOST   the session pooler host, such as aws-0-ap-northeast-2.pooler.supabase.com
#       LEKON_BACKUP_DB_PORT   5432
#       LEKON_BACKUP_DB_USER   postgres.<project ref>
#       LEKON_BACKUP_IMAGE     the encrypted APFS disk image (a .sparsebundle), such as ~/Backups/Lekon/lekon-sync.sparsebundle
#   - the database password from the login keychain, service "lekon-supabase-db";
#   - the disk image's passphrase from the login keychain, service "lekon-backup-image".
# A failure raises a macOS notification and exits non-zero; the launchd job's log keeps the details (every tool's own errors
# included). A dump is written into a hidden folder (.partial-<time>) and renamed only once it is complete, so a failed run never
# counts toward the 8 weekly and 3 monthly kept, and never looks like the newest dump.
#
# Needs Docker running (supabase db dump runs pg_dump in a container), the Supabase CLI, psql (brew install libpq) and python3.
set -euo pipefail

die() {
    printf 'supabase-backup.sh: %s\n' "$*" >&2
    if [ "${notify:-0}" = 1 ]; then
        osascript -e "display notification \"$(printf '%s' "$*" | tr -d '"\\' | cut -c1-200)\" with title \"Lekon backup failed\"" >/dev/null 2>&1 || true
    fi
    exit 1
}

dest="" db_url="" notify=0 mount="" partial=""

# An encrypted disk image, checked on the image itself before it is opened (a mounted volume of an encrypted image reports itself as
# not encrypted, so checking the volume refused every backup).
image_is_encrypted() {
    [ "$(hdiutil isencrypted "$1" 2>/dev/null | sed -n 's/^encrypted: *//p')" = "YES" ]
}

while [ $# -gt 0 ]; do
    case "$1" in
        --check-image) image_is_encrypted "${2:?}" && { echo "encrypted: $2"; exit 0; } || { echo "not encrypted: $2" >&2; exit 1; } ;;
        --dest) dest="${2:?}"; shift 2 ;;
        --db-url) db_url="${2:?}"; shift 2 ;;
        -h|--help) sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument $1" ;;
    esac
done
for tool in supabase psql python3 shasum; do command -v "$tool" >/dev/null 2>&1 || die "missing tool: $tool"; done

cleanup() {
    [ -z "$partial" ] || rm -rf "$partial"
    [ -z "$mount" ] || hdiutil detach "$mount" -quiet >/dev/null 2>&1 || hdiutil detach "$mount" -force -quiet >/dev/null 2>&1 || true
    [ -z "$mount" ] || rmdir "$mount" 2>/dev/null || true
}
trap cleanup EXIT

if [ -z "$dest" ]; then
    # The weekly run.
    notify=1
    [ -z "$db_url" ] || die "--db-url needs --dest; the weekly run reads its configuration."
    config="${LEKON_BACKUP_CONFIG:-$HOME/Library/Application Support/Lekon Backup/backup.conf}"
    [ -f "$config" ] || die "no backup configuration at $config. See docs/SYNC_OPERATIONS.md."
    host="" port="5432" user="" image=""
    while IFS='=' read -r key value; do
        case "$key" in
            ''|\#*) ;;
            LEKON_BACKUP_DB_HOST) host="$value" ;;
            LEKON_BACKUP_DB_PORT) port="$value" ;;
            LEKON_BACKUP_DB_USER) user="$value" ;;
            LEKON_BACKUP_IMAGE) image="${value/#\~/$HOME}" ;;
            *) die "$config: unknown key $key (only LEKON_BACKUP_DB_HOST, _PORT, _USER and LEKON_BACKUP_IMAGE belong there)" ;;
        esac
    done < "$config"
    [ -n "$host" ] && [ -n "$user" ] && [ -n "$image" ] || die "$config needs LEKON_BACKUP_DB_HOST, LEKON_BACKUP_DB_USER and LEKON_BACKUP_IMAGE."
    [[ "$port" =~ ^[0-9]+$ ]] || die "LEKON_BACKUP_DB_PORT must be a number."
    [ -d "$image" ] || [ -f "$image" ] || die "no disk image at $image. Create it as docs/SYNC_OPERATIONS.md describes."
    image_is_encrypted "$image" || die "the disk image at $image is not encrypted. Dumps hold every user's tasks; create it as docs/SYNC_OPERATIONS.md describes."
    PGPASSWORD="$(security find-generic-password -s lekon-supabase-db -w 2>/dev/null)" || die "no database password in the login keychain (service lekon-supabase-db)."
    export PGPASSWORD
    db_url="postgresql://${user}@${host}:${port}/postgres?sslmode=require"
    mount="$(mktemp -d -t lekon-backup)"
    security find-generic-password -s lekon-backup-image -w 2>/dev/null \
        | hdiutil attach -stdinpass -nobrowse -noautoopen -owners on -mountpoint "$mount" "$image" >/dev/null \
        || die "could not open the encrypted disk image $image (passphrase: keychain service lekon-backup-image)."
    dest="$mount"
else
    [ -n "$db_url" ] || die "--dest needs --db-url."
    [ -n "${PGPASSWORD:-}" ] || die "--db-url takes no password: set PGPASSWORD."
    case "$db_url" in *://*:*@*) die "--db-url must not hold the password; set PGPASSWORD." ;; esac
    mkdir -p "$dest"
fi

umask 077
stamp="$(date -u +%Y-%m-%dT%H%M%SZ)"
month="$(date -u +%Y-%m)"
mkdir -p "$dest/weekly" "$dest/monthly"
# Leftovers of a run that was killed before its own cleanup.
rm -rf "$dest"/weekly/.partial-* "$dest"/monthly/.partial-*
week_dir="$dest/weekly/.partial-$stamp"
partial="$week_dir"
mkdir "$week_dir"
printf 'Dumping into %s\n' "$dest/weekly/$stamp"
# The CLI's own errors go to stderr, which the launchd job keeps in its log.
supabase db dump --db-url "$db_url" --role-only -f "$week_dir/roles.sql" >/dev/null || die "the roles dump failed (is the project paused? Check the dashboard)."
supabase db dump --db-url "$db_url" -f "$week_dir/schema.sql" >/dev/null || die "the schema dump failed."
supabase db dump --db-url "$db_url" --data-only --use-copy -f "$week_dir/data.sql" >/dev/null || die "the data dump failed."
for file in roles schema data; do [ -s "$week_dir/$file.sql" ] || die "$file.sql is empty."; done

# The size and every table's row count, for the Pro signals (design §6) and for the restore test to compare.
manifest="$(psql "$db_url" -X -q -t -A -v ON_ERROR_STOP=1 <<'SQL'
select json_build_object(
  'dumped_at', to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
  'database_bytes', pg_database_size(current_database()),
  'rows', (select json_object_agg(t, n) from (
     select 'auth.users' t, (select count(*) from auth.users) n
     union all select 'public.projects', (select count(*) from public.projects)
     union all select 'public.contexts', (select count(*) from public.contexts)
     union all select 'public.tasks', (select count(*) from public.tasks)
     union all select 'public.task_contexts', (select count(*) from public.task_contexts)
     union all select 'public.commitments', (select count(*) from public.commitments)
     union all select 'public.devices', (select count(*) from public.devices)
     union all select 'public.entitlements', (select count(*) from public.entitlements)
     union all select 'public.sync_heads', (select count(*) from public.sync_heads)) c))
SQL
)" || die "could not read the database size and row counts."
printf '%s\n' "$manifest" > "$week_dir/manifest.json"
(cd "$week_dir" && shasum -a 256 roles.sql schema.sql data.sql manifest.json > SHA256SUMS) || die "could not write the checksums."
# Complete: only now does it become a dump that counts.
mv "$week_dir" "$dest/weekly/$stamp" || die "could not move the finished dump into place."
week_dir="$dest/weekly/$stamp"
partial=""

# The first dump of each month is also the month's dump.
if [ ! -d "$dest/monthly/$month" ]; then
    cp -R "$week_dir" "$dest/monthly/.partial-$month" && mv "$dest/monthly/.partial-$month" "$dest/monthly/$month" \
        || die "could not keep this dump as the month's dump."
fi
# Keep the 8 newest weekly and 3 newest monthly dumps, so a deleted account's data is gone from backups within about three months.
prune() {
    local dir="$1" keep="$2"
    ls -1 "$dir" | sort -r | tail -n +"$((keep + 1))" | while read -r old; do rm -rf "${dir:?}/$old"; done
}
prune "$dest/weekly" 8
prune "$dest/monthly" 3

python3 - "$week_dir/manifest.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
mb = m["database_bytes"] / 1024 / 1024
print(f"Database size: {mb:.0f} MB of 500 MB" + ("  <- past 300 MB: a signal to move to Pro (docs/design/sync.md §6)" if mb >= 300 else ""))
print("Rows: " + ", ".join(f"{k} {v}" for k, v in m["rows"].items()))
PY
printf 'Kept %s weekly and %s monthly dumps.\n' "$(ls -1 "$dest/weekly" | wc -l | tr -d ' ')" "$(ls -1 "$dest/monthly" | wc -l | tr -d ' ')"
