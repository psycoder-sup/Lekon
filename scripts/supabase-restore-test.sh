#!/bin/bash
# Restores a backup into a fresh, throwaway local Supabase stack and checks it (docs/SYNC_OPERATIONS.md, "The quarterly
# restore test"; docs/design/sync.md §6). The owner runs it every quarter on the latest weekly dump; supabase/tests/restore_check.sh
# runs it on a dump of the local stack.
#
#   scripts/supabase-restore-test.sh DUMP_DIR [--ledger FILE]
#       DUMP_DIR: a folder with roles.sql, schema.sql, data.sql and manifest.json. FILE: a deletion ledger
#       (scripts/supabase-deleted-ledger.sh); its accounts are deleted again after the restore, and none may remain.
#
# The throwaway stack is its own Supabase project (lekon-restore, ports 545xx), so the development stack (lekon, ports 544xx) is
# never touched. It restores the three files as Supabase's guide does, applies supabase/restore/after-restore.sql (settings a dump
# does not carry), compares every table's row count with the manifest, runs the pgTAP suite against the restored database, and
# removes the stack, with its data, at the end. Keep it running with LEKON_KEEP_RESTORE=1 to look around.
#
# Needs Docker running, the Supabase CLI and psql.
set -euo pipefail
cd "$(dirname "$0")/.."
repo="$PWD"
die() { printf 'supabase-restore-test.sh: %s\n' "$*" >&2; exit 1; }

dump="${1:-}" ledger=""
[ "${2:-}" != "--ledger" ] || ledger="${3:?--ledger needs a file}"
[ -n "$dump" ] && [ -d "$dump" ] || die "usage: scripts/supabase-restore-test.sh DUMP_DIR [--ledger FILE]"
[ -z "$ledger" ] || [ -f "$ledger" ] || die "no ledger file at $ledger."
for file in roles.sql schema.sql data.sql manifest.json; do [ -s "$dump/$file" ] || die "$dump has no $file."; done
if [ -f "$dump/SHA256SUMS" ]; then (cd "$dump" && shasum -a 256 -c SHA256SUMS >/dev/null) || die "the dump's checksums do not match."; fi
for tool in supabase psql python3 docker; do command -v "$tool" >/dev/null 2>&1 || die "missing tool: $tool"; done

work="$(mktemp -d -t lekon-restore)"
mkdir -p "$work/supabase"
# The repository's local settings with another project id and ports, and without the services a restore does not need.
python3 - "$repo/supabase/config.toml" "$work/supabase/config.toml" <<'PY'
import re, sys
text = open(sys.argv[1]).read()
text = re.sub(r'^project_id = ".*"$', 'project_id = "lekon-restore"', text, count=1, flags=re.M)
text = re.sub(r'\b544(\d\d)\b', r'545\1', text)
text = text.replace("inspector_port = 8083", "inspector_port = 8093")
for section in ("studio", "inbucket", "local_smtp", "analytics", "edge_runtime"):
    text = re.sub(r'(^\[' + section + r'\]\n(?:#.*\n)*enabled = )true', r'\1false', text, flags=re.M)
open(sys.argv[2], "w").write(text)
PY
grep -q '^project_id = "lekon-restore"' "$work/supabase/config.toml" || die "could not write the restore stack's settings."
db="postgresql://postgres:postgres@127.0.0.1:54522/postgres"

stop_stack() {
    if [ "${LEKON_KEEP_RESTORE:-0}" = 1 ]; then
        printf 'Kept the restore stack: %s (stop it with: supabase stop --workdir %s --no-backup)\n' "$db" "$work"
    else
        supabase stop --workdir "$work" --no-backup >/dev/null 2>&1 || true
        rm -rf "$work"
    fi
}
trap stop_stack EXIT

printf '== Starting a throwaway stack (lekon-restore)\n'
supabase start --workdir "$work" >"$work/start.log" 2>&1 || { cat "$work/start.log" >&2; die "the restore stack did not start."; }

# Storage's tables belong to Storage's own role, so the database owner cannot load them; Lekon never writes Storage, so their data is left
# out, and only when it is empty: a dump with Storage rows stops here rather than lose them.
python3 - "$dump/data.sql" "$work/data.sql" <<'PY'
import re, sys
out, skipping, rows, kept = [], None, {}, 0
for line in open(sys.argv[1], encoding="utf-8"):
    if skipping is None and re.match(r'^COPY "storage"\.', line):
        skipping = line.split()[1]
        rows[skipping] = 0
        continue
    if skipping is not None:
        if line.rstrip("\n") == "\\.":
            skipping = None
        else:
            rows[skipping] += 1
        continue
    out.append(line)
full = {t: n for t, n in rows.items() if n}
if full:
    sys.exit(f"the dump holds Storage rows ({', '.join(f'{t}: {n}' for t, n in full.items())}), which Lekon never writes; restore them by hand")
open(sys.argv[2], "w", encoding="utf-8").writelines(out)
PY

printf '== Restoring %s\n' "$dump"
psql "$db" -X -q --single-transaction -v ON_ERROR_STOP=1 \
    -f "$dump/roles.sql" -f "$dump/schema.sql" -c 'SET session_replication_role = replica' -f "$work/data.sql" \
    -c 'SET session_replication_role = DEFAULT' -f supabase/restore/after-restore.sql >/dev/null \
    || die "the restore failed (the output above names the statement)."

printf '== Comparing row counts with the manifest\n'
python3 - "$dump/manifest.json" "$db" <<'PY'
import json, subprocess, sys
manifest = json.load(open(sys.argv[1]))
bad = []
for table, expected in manifest["rows"].items():
    got = int(subprocess.run(["psql", sys.argv[2], "-X", "-q", "-t", "-A", "-c", f"select count(*) from {table}"], check=True,
                             capture_output=True, text=True).stdout.strip())
    print(f"  {table}: {got}" + ("" if got == expected else f"  (the dump's manifest says {expected})"))
    if got != expected:
        bad.append(table)
sys.exit(f"row counts differ in {', '.join(bad)}" if bad else 0)
PY

if [ -n "$ledger" ]; then
    printf '== Deleting again the accounts of the deletion ledger\n'
    out="$(PGPASSWORD=postgres scripts/supabase-deleted-ledger.sh apply --db-url "postgresql://postgres@127.0.0.1:54522/postgres" "$ledger")" \
        || die "the deletion ledger could not be applied."
    printf '%s\n' "$out"
    grep -q 'Accounts of the ledger still present: 0\.' <<<"$out" || die "accounts of the deletion ledger are still in the restored database."
fi

printf '== The sync server tests against the restored database\n'
psql "$db" -X -q -v ON_ERROR_STOP=1 -f supabase/tests/helpers.sql >/dev/null 2>&1
{
  echo "truncate tests.sync_vectors;"
  for file in Tests/Fixtures/sync-vectors/*.json; do
    printf "insert into tests.sync_vectors (name, body) values ('%s', \$lekon_vector\$" "$(basename "$file" .json)"
    cat "$file"
    printf "\$lekon_vector\$::json);\n"
  done
} | psql "$db" -X -q -v ON_ERROR_STOP=1 >/dev/null
supabase test db --workdir "$work" --local "$repo/supabase/tests/database${LEKON_RESTORE_TEST_FILE:+/$LEKON_RESTORE_TEST_FILE}" 2>&1 | grep -v NOTICE
jobs="$(psql "$db" -X -q -t -A -c "select count(*) from cron.job where jobname in ('lekon-purge-tombstones', 'lekon-purge-auth-history')")"
[ "$jobs" = 2 ] || die "the daily purges are not scheduled after the restore."
printf '\nRestore test passed: %s restores, matches its manifest, and passes the isolation and sync tests.\n' "$dump"
