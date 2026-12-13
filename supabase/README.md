# Lekon sync server

The Postgres side of Lekon's sync (beta), as designed in [`docs/design/sync.md`](../docs/design/sync.md):
migrations, Row Level Security, the two RPCs `sync_push` and `sync_pull`, the sign-up stop, the tombstone purge, the Realtime
poke, and the `delete-account` Edge Function.
Everything the server does with a user's data is in these files.

This folder never holds a project URL, a key or a password (design §8). Tests run only against the local
Supabase stack in Docker; nothing here links or talks to a hosted project.

## Layout

| Path | What |
| --- | --- |
| `migrations/…_sync_rules.sql` | The wire rules in SQL: schema of field groups, input validation (`private.sync_check`), field limits, group merge (`private.sync_merge`), clocks, ASCII-only label folding |
| `migrations/…_sync_tables.sql` | `tasks`, `projects`, `contexts`, `task_contexts`, `commitments`, `devices` (20 per account; a new one at the cap replaces the one seen longest ago, never the Suggestions Mac), `sync_heads`, `entitlements`, `app_config`; RLS, grants, the write guard, the new-account trigger |
| `migrations/…_sync_rpc.sql` | `sync_push`, `sync_pull`, rate limits, the push block |
| `migrations/…_sync_jobs.sql` | The Before User Created hook (sign-up stop) and the daily tombstone purge (`pg_cron`) |
| `migrations/…_sync_exact_numbers.sql` | `extra_float_digits = 1` on both RPCs: the hosted Postgres prints doubles with 15 digits otherwise, and a round trip would change timestamps |
| `migrations/…_sync_realtime_no_deletes.sql` | The Realtime publication carries inserts and updates only: Realtime cannot check RLS for a delete and would send it to every subscriber |
| `migrations/…_sync_deleted_account.sql` | Calls from an account that no longer exists answer `not_signed_in`, so its other devices sign out at once |
| `migrations/…_sync_realtime_anon.sql` | anon may select `sync_heads` with no policy, so Realtime can check RLS for an anonymous subscriber and sends it nothing |
| `migrations/…_sync_account_deletion.sql` | Deleting a user records it in the deletion ledger (`private.deleted_accounts`: id and time only) and, best effort, deletes its entries in Supabase Auth's audit log (email, IP address) |
| `migrations/…_sync_auth_history_retention.sql` | The daily job that keeps the audit log 30 days and the ledger a year |
| `functions/delete-account/` | Settings → Delete Account: checks the caller's token with Supabase Auth, requires a password sign-in in the last five minutes, deletes the user with the service role (the cascade removes every row). `handler.test.ts` is its unit test |
| `functions/lekon-mcp/` | [Local Streamable HTTP MCP](functions/lekon-mcp/README.md) for synced task listing and Inbox capture |
| `migrations/…_mcp_connector.sql` | Private OAuth state and narrow sync functions for the [hosted connector](../remote-mcp/README.md) |
| `restore/after-restore.sql` | What a dump does not carry, put back after a restore (the new-account and deletion triggers on `auth.users`, both daily purges, the publication setting, `extra_float_digits`) |
| `config.toml` | Local stack settings. Ports are moved to `544xx` so they do not clash with other local tools; the hook is enabled |
| `tests/database/*.test.sql` | pgTAP: isolation, entitlements, limits, stops and purge, the shared vectors, the protocol, numbers, deletion (every table with a `user_id`), the Realtime publication |
| `tests/api_check.py` | The same rules through the real local HTTP API (Auth, PostgREST, GraphQL and the `delete-account` function) |
| `tests/restore_check.sh` | Dumps the local stack with the owner's backup script and restores it into a throwaway stack (`scripts/supabase-restore-test.sh`) |
| `tests/check_stack.sh` | Fails with the fix when the local stack's Realtime server is older than its database's `realtime` schema (below: Realtime never subscribes) |
| `tests/helpers.sql` | Test helpers, installed into a `tests` schema of the local database only |

## Running the tests

Needs Docker running, the [Supabase CLI](https://supabase.com/docs/guides/cli), `python3` and `deno`. From the repository root:

```bash
supabase/tests/run.sh
supabase/tests/restore_check.sh      # after run.sh: a dump of the local stack restores (needs psql too)
```

It starts the local stack if needed, resets the **local** database (`supabase db reset --local`), installs the test helpers,
loads the JSON vectors from `Tests/Fixtures/sync-vectors/`, runs every pgTAP file (`supabase test db`) and then
`api_check.py` against the local API. The local URL and its throwaway keys come from `supabase status` at run time.
After changing `config.toml`, restart the stack (`supabase stop && supabase start`) so the auth server picks it up. `run.sh`
serves this checkout's Edge Functions (`supabase functions serve`) for the length of the run when the stack does not already
serve them.

The Swift tests against the local stack (`LocalStackTests`, `LocalStackSyncTests`, `LocalStackRealtimeTests`) run when
`LEKON_SUPABASE_URL` and `LEKON_SUPABASE_ANON_KEY` name it; the deletion tests among them need the function served:

```bash
supabase functions serve &      # unless run.sh is serving it
eval "$(supabase status -o env | grep -E '^(API_URL|ANON_KEY)=')"
LEKON_SUPABASE_URL=$API_URL LEKON_SUPABASE_ANON_KEY=$ANON_KEY LEKON_DB_CONTAINER=supabase_db_lekon swift test --filter LocalStack
```

### Realtime never subscribes (Postgres 42P10)

`supabase db reset` recreates only the database container, on the image of the CLI that runs it. Every other container keeps the image it
was started with. So after a Supabase CLI upgrade, a reset puts a new Postgres image (which brings its own, newer `realtime` schema) next to
the Realtime server of the older CLI. That server's subscription insert no longer matches the schema's unique index, so every
`postgres_changes` subscription fails: `LocalStackRealtimeTests` and the Realtime step of `e2e/sync-two-macs.sh` time out, and the
`supabase_realtime_<project_id>` logs show `42P10: there is no unique or exclusion constraint matching the ON CONFLICT specification`.
Nothing in the migrations causes it, and the hosted project is not affected (Supabase keeps its Realtime and Postgres in step).

`supabase/tests/check_stack.sh` detects it (`run.sh` and `e2e/sync-two-macs.sh` call it). The fix is local state only:

```bash
supabase stop && supabase start   # recreates every container on the current CLI's images; keeps the local database volume
```

Every checkout with the same `project_id` shares one stack, so restart it when no other checkout is mid-run. To leave the shared stack
alone, run a separate one from a copy of `supabase/` with another `project_id` and other ports, and point the CLI and the scripts at it with
`SUPABASE_WORKDIR` (the copy's `supabase/` folder sits under that directory):

```bash
mkdir -p /tmp/lekon-stack && rsync -a supabase/ /tmp/lekon-stack/supabase/
sed -i '' -e 's/^project_id = "lekon"/project_id = "lekon-2"/' -e 's/= 5442\([0-9]\)/= 5452\1/' -e 's/inspector_port = 8083/inspector_port = 8183/' /tmp/lekon-stack/supabase/config.toml
export SUPABASE_WORKDIR=/tmp/lekon-stack
supabase start && e2e/sync-two-macs.sh
```

## The protocol in brief

- `sync_push`: the request body is the JSON array of wire rows (`Tests/Fixtures/sync-vectors/README.md`), parents first,
  every row with the same keys (`table`, `id`, `fields`, `clocks`; PostgREST refuses mixed keys with `PGRST102`).
  `{"changes": [...]}` works too. Every row is checked like the client's `SyncValidation` and every merge, the push block,
  the context cap and the label check run before anything is written. Returns `{accepted, last_seq, server_time_ms}`. A call
  holds at most 4 MB, 500 changes besides active contexts and 1,000 active contexts; an account at most 1,000 active contexts. A call never waits for another call of the same account: it is refused as `busy` instead. The largest
  allowed call takes well under half a second locally (the API checks time it), against a 5-second statement timeout.
- `sync_pull(after_seq bigint, max_rows int)`: the account's rows changed after the cursor, in sequence order:
  `{rows: [{row, server_seq}], has_more, cursor, last_seq, server_time_ms}`, or `{resync_required: true}` when the cursor
  predates the tombstone purge or the account's last change.
- A refusal refuses the whole call and writes no synced row. It is returned, not raised: PostgREST answers with the HTTP
  status in the table and the body `{"error": {"code": "<code>", "server_time_ms": ..., ...}}`, with, when one change caused
  it, its `index` in the call, `table`, `id` and `field` or `group`. The call commits, so it counts against the rate limits.

| Code | HTTP | When |
| --- | --- | --- |
| `not_signed_in` | 401 | No user in the JWT |
| `not_entitled` | 403 | Plan `none`, or `active_until` passed. Pulls still work |
| `invalid_input` | 400 | A row breaks the input rules (a U+0000 in text included), the body is not a non-empty changes array, or the pull arguments are malformed |
| `field_too_long` | 400 | Over a field limit (`details.limit`) |
| `clock_skew` | 409 | A clock more than five minutes ahead of the server |
| `duplicate_label` | 409 | Two active contexts would share a label (`details.rows`) |
| `too_large` | 413 | A call over 4 MB of JSON, counted in the bytes of the body as sent |
| `too_many_changes` | 413 | More than 500 changes besides active contexts, or more than 1,000 active contexts, in one call |
| `too_many_contexts` | 409 | The account would hold more than 1,000 active contexts (archived ones do not count) |
| `rate_limited` | 429 | `limit` and `retry_after` (seconds) |
| `busy` | 429 | Another call of the same account is running; `retry_after` is 1. Calls never wait for each other |
| `database_full` | 507 | Past the 450 MB block, a change that would add data |

## Hosted project settings (owner, outside this repository)

The full checklist, with the release configuration and the backups, is [docs/SYNC_OPERATIONS.md](../docs/SYNC_OPERATIONS.md).

Migrations apply to the hosted project with `supabase db push` from the owner's machine. The Before User Created hook also
has to be enabled in the dashboard (Authentication → Hooks, Postgres function `private.before_user_created`); the CAPTCHA,
auth rate limits and the other auth settings in design §4 and §7 are dashboard settings too. Keep the `pg_graphql`
extension disabled (Database → Extensions): Lekon does not use GraphQL. The guard and RLS hold through it anyway, which the
API checks prove by turning it on in the local stack. `sync_push` refuses bodies over 4 MB itself, but a far larger body is
read by the gateway and PostgREST before it gets there, so the hosted setup relies on the API gateway's request body limit:
measure it at setup with `scripts/supabase-body-limit-check.sh` (docs/SYNC_OPERATIONS.md, step 10): a 4 MB call must get through.

Measured on the hosted project on 2026-12-07: the gateway let every test body through, a 64 MB one included, so it sets no
low limit. PostgREST reads an oversized body in full before `sync_push` refuses anything over 4 MB; the refusal still
holds, but the reading is not stopped earlier.
