# Running sync (beta)

The owner's runbook for the hosted side of sync: setting up the Supabase project, the release configuration, account deletion,
the weekly backup and the quarterly restore test (neither is run for now; see "Backups"). The design is [design/sync.md](design/sync.md); the server is
[`supabase/`](../supabase/README.md).

Nothing secret is in this repository, and nothing here asks you to put one there. The secrets live in four places only:

| Secret | Where it lives |
| --- | --- |
| The database password | The login keychain, service `lekon-supabase-db` |
| The backup disk image's passphrase | The login keychain, service `lekon-backup-image` |
| The service role (or secret) key | Supabase only: Edge Functions get it from Supabase, or from `supabase secrets set` |
| The Turnstile secret key | Supabase only: Authentication → Bot and Abuse Protection |

The project URL and the publishable key are not secret, but they are not committed either: they live in the release
configuration file (below), outside the repository.

## Setting up the hosted project

Do this once, in order. Phase 4's site pages (`psycoder-sup/psycoder-home`: the Turnstile page, privacy and terms) must be
live first, because the app links to them and the Create Account sheet loads the Turnstile page.

1. **Create the project.** In the Supabase dashboard: New project, name `lekon`, region **Seoul (`ap-northeast-2`)**. The region
   cannot change later. Free plan. Generate a strong database password and store it in the login keychain only:

   ```sh
   security add-generic-password -s lekon-supabase-db -a postgres -w    # prompts for the password
   ```

2. **Turn GraphQL off.** Database → Extensions: make sure `pg_graphql` is **disabled**. Lekon does not use it (the guard and
   RLS hold through it anyway; the API checks prove that locally).
3. **Apply the migrations** from this repository's `main`, from a checkout on your Mac:

   ```sh
   supabase link --project-ref <project ref>          # asks for the database password
   supabase db push --dry-run                         # lists every migration in supabase/migrations
   supabase db push
   ```

   Then check, in the SQL editor:

   ```sql
   select jobname, schedule from cron.job;     -- lekon-purge-tombstones 17 3 * * *, lekon-purge-auth-history 27 3 * * *
   select private.purge_auth_history();        -- {"audit_log_entries": <a number>, ...}; null there, with a warning,
                                               -- means Supabase no longer lets the database owner prune the audit log
   select pubinsert, pubupdate, pubdelete, pubtruncate from pg_publication
    where pubname = 'supabase_realtime';                                    -- t, t, f, f
   select * from pg_publication_tables where pubname = 'supabase_realtime'; -- public.sync_heads only
   select signup_stop_bytes, push_block_bytes from public.app_config;      -- 419430400 (400 MB), 471859200 (450 MB)
   select current_setting('extra_float_digits');                           -- 1 (in a new connection)
   ```

4. **Email sign-in.** Authentication → Sign In / Providers → Email: enabled; **Confirm email off**; **Secure password change
   off** (it would email a code); minimum password length **10**, password requirements **lowercase, uppercase letters, digits and symbols**. Turn off
   anonymous sign-ins, phone, and every OAuth provider. Leaked password protection stays off on the free plan (it is a Pro
   feature; turn it on with Pro).
5. **CAPTCHA.** In the Cloudflare dashboard, the Turnstile widget for `psycoder.dev` (mode Managed) has a site key, which is in
   the Turnstile page, and a secret key. Paste the **secret key** into Supabase → Authentication → **Bot and Abuse Protection**,
   with Cloudflare Turnstile as the provider. Never anywhere else.
6. **Auth rate limits.** Authentication → Rate Limits: sign-ups and sign-ins about **10 per 5 minutes per IP**; token refreshes at
   the default.
7. **The sign-up stop.** Authentication → Hooks: add a **Before User Created** hook, type Postgres, function
   `private.before_user_created`. It refuses new accounts once the database passes 400 MB.
8. **The delete-account function.**

   ```sh
   supabase functions deploy delete-account --no-verify-jwt --project-ref <project ref>
   ```

   `--no-verify-jwt` matches `supabase/config.toml`: the function checks every token with Supabase Auth itself. It uses the
   service role key Supabase gives every function (`SUPABASE_SERVICE_ROLE_KEY`). If the project's legacy API keys are ever
   turned off, create a secret key (Settings → API Keys) and give it to the function only:
   `supabase secrets set LEKON_SERVICE_KEY=<sb_secret_…> --project-ref <project ref>` (type it in a terminal; never in a file of
   this repository). Check it answers:

   ```sh
   curl -s -X POST https://<project ref>.supabase.co/functions/v1/delete-account -H "apikey: <publishable key>"
   # {"error":{"code":"not_signed_in"}}
   ```

9. **Realtime.** Project Settings → Realtime: keep Realtime on, and keep public channels allowed (the poke joins a public
   channel; Postgres changes still check RLS for every row). Nothing else to set: the migrations publish `sync_heads`.
10. **The API gateway's request body limit.** The app sends sync calls of up to 4 MB, and `sync_push` refuses anything larger itself;
    what must hold is that the gateway lets a 4 MB call through and stops far larger bodies before PostgREST reads them. Supabase shows
    no setting or documented value for it, so measure it, with the publishable key only (nothing is written):

    ```sh
    scripts/supabase-body-limit-check.sh https://<project ref>.supabase.co <publishable key>
    ```

    Expected: the 1, 3.9 and 4.5 MB bodies are answered by PostgREST (HTTP 401, a JSON error), and the script ends with
    "OK: a 4 MB sync call reaches sync_push." The 64 MB body should be stopped by the gateway; if it reaches PostgREST too, note that
    in `supabase/README.md` (sync_push still refuses it, but PostgREST reads it first). If anything of 4.5 MB or less is stopped by the
    gateway, lower `SyncBatches.Limits.server.bytes` below what got through before any release, or every large sync would fail.
11. **Data API.** Settings → Data API: exposed schemas `public` (and `graphql_public`, harmless with `pg_graphql` off); max rows
    1000.
12. **The release configuration** (next section), then a dry run with it.
13. **Try it end to end** before any release carries it, with a debug build pointed at the hosted project (a debug build shows
    the Turnstile check for any host but the local stack):

    ```sh
    scripts/build-app.sh
    LEKON_SUPABASE_URL=https://<project ref>.supabase.co LEKON_SUPABASE_ANON_KEY=<publishable key> \
      LEKON_DATABASE_PATH=/tmp/lekon-hosted-test/lekon.sqlite build/Lekon.app/Contents/MacOS/LekonApp
    ```

    Create an account (the Turnstile check must pass), capture a task, check it in the Table Editor, sign in on a second
    instance and see the task arrive within seconds (the Realtime poke), then Settings → Account → Delete Account, and check
    in the Table Editor that the account and its rows are gone.
14. **Backups** (below): not run for now. If they are turned on, set them up and run the first one by hand.

## Release configuration

Only official releases carry the project URL and publishable key (design §8). `scripts/release.sh` reads them from a file
outside the repository, named by `LEKON_RELEASE_CONFIG`, the way `LEKON_RELEASE_SIGNER` names the signer. Keep it at:

```
~/Library/Application Support/Lekon Release/release.conf      (mode 600)
```

with exactly these two lines (from Settings → API Keys; the **publishable** key, never a secret key):

```
LEKON_SUPABASE_URL=https://<project ref>.supabase.co
LEKON_SUPABASE_PUBLISHABLE_KEY=sb_publishable_…
```

`scripts/release_sync.py` refuses anything else in the file, a file inside the repository, an `http` or path-bearing URL, and any
key that is not publishable (an `sb_secret_` key or a `service_role` JWT). A release then runs as:

```sh
LEKON_RELEASE_SIGNER=<path> LEKON_TEAM_ID=<team id> \
  LEKON_RELEASE_CONFIG="$HOME/Library/Application Support/Lekon Release/release.conf" scripts/release.sh --publish
```

Without `LEKON_RELEASE_CONFIG`, `--dry-run` builds local-only (Settings → Account says "Sync is available in official Lekon
releases.") and a real release stops; `LEKON_RELEASE_LOCAL_ONLY=1` ships a release without sync on purpose. Every build is
scanned for the service role key, a secret key, database passwords and connection strings, the Turnstile secret, private keys,
and the exact database password from your keychain; a local-only build must also hold no project URL or key.

The project URL is baked into every release. A new project (another URL) needs a new release, and copies that have not
updated keep calling the old one.

## Account deletion

Settings → Account → Delete Account asks for the password and a confirmation, then the Turnstile check. The app signs in again
with that password and calls the `delete-account` function with the new session; the function deletes the auth user with the
service role, and `on delete cascade` removes every row of the account (pgTAP `08_deletion.test.sql` checks every table that
has a `user_id`). The Mac keeps its tasks as a local copy that belongs to no account. The account's other devices are signed
out at their next sync and keep their copies.

A trigger on `auth.users` (migration `20261204000600`) does two more things in the same transaction:

- It records the deletion in `private.deleted_accounts`: the user id and the time, nothing else. A restore uses it to delete the
  account again (below). Rows are kept a year, longer than any backup.
- It deletes the account's entries in Supabase Auth's audit log (`auth.audit_log_entries`: sign-ups, sign-ins and token
  refreshes with the email and IP address, which have no foreign key to the user), the deletion's own entry included. This step is
  best effort: if a Supabase change ever refuses it, the account is still deleted, with a warning in the database log, and the
  daily purge removes the entries within 30 days.

**The audit log is kept 30 days.** GoTrue adds a row for every sign-in and every hourly token refresh, about 260 bytes each, so 100
accounts with two Macs always on would pass the 400 MB sign-up stop in about four months. The daily job
`lekon-purge-auth-history` (03:27 UTC) deletes audit entries older than 30 days and ledger rows older than a year.

To delete an account by hand (an abuse report, or a request to the contact address): Authentication → Users → the user →
Delete user. That is the same deletion, audit log included.

**What remains after a deletion.** On the server, only the ledger row: the account's random user id and the deletion time, for a
year. No backups are kept for now (see "Backups"), so nothing else remains. If backups are turned on again, the account's data stays in the encrypted backups made before the deletion until they rotate out: weekly dumps are kept 8
weeks and monthly dumps 3 months, so a deleted account is gone from every backup at most about three months (and up to a week
more, as dumps are weekly) after it was deleted.

A restore from a backup made before a deletion brings that account back, so every real restore ends by deleting the ledger's
accounts again (`scripts/supabase-deleted-ledger.sh`, "Restoring for real", step 5). **The gap:** the ledger is only as complete
as the copy you take it from. Taken from the old project, it has every deletion. If the old project is gone, the ledger comes from
the newest dump and misses the accounts deleted between that dump and the loss (at most a week). Those accounts come back, and
nothing on the server says they were deleted: delete them again from what you know (deletion requests to the contact address;
`delete-account: deleted <id>` lines in the Edge Function logs, which Supabase keeps only about a day on the free plan), and
otherwise they stay until their owners delete them again.

## Backups

> **Not run for now.** The owner decided on 2026-12-07 not to run the weekly backup, so the hosted project has no backups (the
> free plan keeps none); every signed-in device still holds a full copy. The app no longer mentions backups. The procedure below,
> and the quarterly restore test after it, are kept as reference for if the backup is turned on later. Turning it on means
> putting the retention sentence back into the privacy notice and the delete-account text (`AccountText` in
> `Sources/LekonAccount/Turnstile.swift`, design §8), and into the live privacy page.

The free plan has no backups, so the owner would keep them (design §6): every week a dump of roles, schema and data into an
encrypted disk image, keeping 8 weekly and 3 monthly dumps. They hold every user's tasks in plaintext: never put them in the
repository, and in cloud storage only inside the encrypted image.

**One-time setup:**

1. The disk image's passphrase, then the image (APFS, AES-256, grows as needed):

   ```sh
   security add-generic-password -s lekon-backup-image -a lekon -w     # prompts for a new passphrase; keep a copy offline too
   mkdir -p ~/Backups/Lekon
   security find-generic-password -s lekon-backup-image -w | hdiutil create -size 5g -type SPARSEBUNDLE -fs APFS \
     -encryption AES-256 -stdinpass -volname "Lekon Backups" ~/Backups/Lekon/lekon-sync.sparsebundle
   ```

2. The connection, from the dashboard's **Connect** button, **Session pooler** (the direct address is IPv6 only on the free
   plan), in `~/Library/Application Support/Lekon Backup/backup.conf`:

   ```
   LEKON_BACKUP_DB_HOST=aws-0-ap-northeast-2.pooler.supabase.com
   LEKON_BACKUP_DB_PORT=5432
   LEKON_BACKUP_DB_USER=postgres.<project ref>
   LEKON_BACKUP_IMAGE=~/Backups/Lekon/lekon-sync.sparsebundle
   ```

3. The weekly job, `~/Library/LaunchAgents/dev.psycoder.lekon-backup.plist` (Sundays at 10:00; replace `<repository>` with the
   path of your Lekon checkout, which must stay on `main`):

   ```xml
   <?xml version="1.0" encoding="UTF-8"?>
   <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
   <plist version="1.0"><dict>
     <key>Label</key><string>dev.psycoder.lekon-backup</string>
     <key>ProgramArguments</key><array><string>/bin/bash</string><string>-lc</string><string>&lt;repository&gt;/scripts/supabase-backup.sh</string></array>
     <key>StartCalendarInterval</key><dict><key>Weekday</key><integer>0</integer><key>Hour</key><integer>10</integer><key>Minute</key><integer>0</integer></dict>
     <key>StandardOutPath</key><string>/tmp/lekon-backup.log</string>
     <key>StandardErrorPath</key><string>/tmp/lekon-backup.log</string>
   </dict></plist>
   ```

   ```sh
   launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.psycoder.lekon-backup.plist
   launchctl kickstart gui/$(id -u)/dev.psycoder.lekon-backup     # the first run, now
   ```

   The first run may ask whether `security` may read the two keychain items: choose **Always Allow**. Docker must be running
   (the Supabase CLI dumps through a container).

**Each week** the job checks that the disk image is encrypted (`hdiutil isencrypted`, on the image before it is opened), prints the
database size and the row counts and keeps a `manifest.json` and `SHA256SUMS` beside the three dumps. A dump is written into a
hidden `.partial-<time>` folder and renamed only when complete, so a failed run never counts toward the 8 weekly and 3 monthly
kept and is never taken for the newest; the Supabase CLI's own errors stay in the log. A failure (a paused project, Docker not running, a locked keychain) shows a macOS notification titled "Lekon backup
failed"; check the log and the dashboard. **Monthly**, check the Pro signals in design §6 (database past 300 MB, egress past
3 GB, about 100 monthly users, Realtime connections near the cap).

## The quarterly restore test

Every three months, restore the latest weekly dump into a throwaway local stack:

```sh
security find-generic-password -s lekon-backup-image -w | hdiutil attach -stdinpass -nobrowse -readonly \
  -mountpoint /tmp/lekon-backups ~/Backups/Lekon/lekon-sync.sparsebundle
scripts/supabase-restore-test.sh "$(ls -1d /tmp/lekon-backups/weekly/* | sort | tail -1)"
hdiutil detach /tmp/lekon-backups
```

Add `--ledger <file>` (from `scripts/supabase-deleted-ledger.sh`) to also delete the ledger's accounts and check none remain. It
starts its own stack (project `lekon-restore`, ports 545xx; the development stack is untouched), checks the checksums,
restores the dump as Supabase's guide does, applies `supabase/restore/after-restore.sql`, compares every table's row count
with the manifest, runs the whole pgTAP suite (isolation included) against the restored database, and removes the stack and
its data. `supabase/tests/restore_check.sh` runs the same on a dump of the local stack, so the scripts stay tested.

## Restoring for real

A dump does not carry what lives outside the dumped schemas: `supabase/restore/after-restore.sql` puts it back (the
new-account and account-deletion triggers on `auth.users`, both daily purges, the Realtime publication's no-deletes setting, the database's `extra_float_digits`, the
hook's grants). Restoring into a **new** project:

1. Create it as in "Setting up the hosted project", steps 1 and 2, but do not push the migrations: the dump holds the schema.
2. Restore, with the new project's session pooler address and its password in `PGPASSWORD`:

   ```sh
   psql "postgresql://postgres.<new ref>@<pooler host>:5432/postgres" --single-transaction -v ON_ERROR_STOP=1 \
     -f roles.sql -f schema.sql -c 'SET session_replication_role = replica' -f data.sql \
     -c 'SET session_replication_role = DEFAULT' -f supabase/restore/after-restore.sql
   ```

   Storage's tables may refuse the load; Lekon never writes Storage, so drop their `COPY "storage"…` blocks from `data.sql`
   when they are empty (the restore test does this and stops if they are not).
3. Mark every migration as applied, so later `supabase db push` runs only new ones:
   `supabase migration repair --status applied <version> …` with each file name's number in `supabase/migrations`.
4. Steps 4 to 14 of the setup. A new project has a new URL: release a new version with the new release configuration.
5. Delete again every account in the deletion ledger. Take the ledger from the old project if it can still be reached, otherwise
   from the dump you restored (or a newer one):

   ```sh
   PGPASSWORD=<old password> scripts/supabase-deleted-ledger.sh export --db-url "postgresql://postgres.<old ref>@<pooler host>:5432/postgres" > ledger.csv
   # or, when the old project is gone:
   scripts/supabase-deleted-ledger.sh from-dump <newest dump folder> > ledger.csv
   PGPASSWORD=<new password> scripts/supabase-deleted-ledger.sh apply --db-url "postgresql://postgres.<new ref>@<pooler host>:5432/postgres" ledger.csv
   ```

   `apply` takes only a file that starts with the provenance line `export` and `from-dump` write, and deletes only accounts with no
   activity after their ledger time (created, signed in and updated at or before it), as every account a restore brings back is; any
   other ledger account is left alone and listed as skipped. Look into each skipped one before doing anything about it. It prints how
   many accounts it deleted again and should end with "Accounts of the ledger still present: 0." Keep
   `ledger.csv` with the backups (it holds ids and times only). See "What remains after a deletion" for the gap when the ledger
   comes from a dump.

## Follow-ups

- Password recovery by email, Confirm email and confirmation for existing accounts wait for a custom SMTP provider (design §4,
  phase 7).
- The two items the phase 5 review left are fixed in phase 6 (design §3, "Details settled when phase 6 was built", item 9): an
  apply kept busy by continuous local edits retries in seconds without growing the backoff, and the loop's "engine says signed
  out, Keychain says signed in" branch shows a waiting state instead of "Signed out".
