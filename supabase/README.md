# Lekon sync server

The Postgres side of Lekon's sync (beta), as designed in [`docs/design/sync.md`](../docs/design/sync.md):
migrations, Row Level Security, the two RPCs `sync_push` and `sync_pull`, the sign-up stop, and the tombstone purge.
Everything the server does with a user's data is in these files.

This folder never holds a project URL, a key or a password (design §8). Tests run only against the local
Supabase stack in Docker; nothing here links or talks to a hosted project.

## Layout

| Path | What |
| --- | --- |
| `migrations/…_sync_rules.sql` | The wire rules in SQL: schema of field groups, input validation (`private.sync_check`), field limits, group merge (`private.sync_merge`), clocks, ASCII-only label folding |
| `migrations/…_sync_tables.sql` | `tasks`, `projects`, `contexts`, `task_contexts`, `commitments`, `devices`, `sync_heads`, `entitlements`, `app_config`; RLS, grants, the write guard, the new-account trigger |
| `migrations/…_sync_rpc.sql` | `sync_push`, `sync_pull`, rate limits, the push block |
| `migrations/…_sync_jobs.sql` | The Before User Created hook (sign-up stop) and the daily tombstone purge (`pg_cron`) |
| `config.toml` | Local stack settings. Ports are moved to `544xx` so they do not clash with other local tools; the hook is enabled |
| `tests/database/*.test.sql` | pgTAP: isolation, entitlements, limits, stops and purge, the shared vectors, the protocol |
| `tests/api_check.py` | The same rules through the real local HTTP API (Auth and PostgREST) |
| `tests/helpers.sql` | Test helpers, installed into a `tests` schema of the local database only |

## Running the tests

Needs Docker running, the [Supabase CLI](https://supabase.com/docs/guides/cli), and `python3`. From the repository root:

```bash
supabase/tests/run.sh
```

It starts the local stack if needed, resets the **local** database (`supabase db reset --local`), installs the test helpers,
loads the JSON vectors from `Tests/Fixtures/sync-vectors/`, runs every pgTAP file (`supabase test db`) and then
`api_check.py` against the local API. The local URL and its throwaway keys come from `supabase status` at run time.
After changing `config.toml`, restart the stack (`supabase stop && supabase start`) so the auth server picks it up.

## The protocol in brief

- `sync_push(changes jsonb)`: a JSON array of wire rows (`Tests/Fixtures/sync-vectors/README.md`), parents first. Each row is
  checked like the client's `SyncValidation`, then merged into the stored row by group clock. Returns
  `{accepted, last_seq, server_time_ms}`. At most 500 changes a call, not counting contexts, which always travel together.
- `sync_pull(after_seq bigint, max_rows int)`: the account's rows changed after the cursor, in sequence order:
  `{rows: [{row, server_seq}], has_more, cursor, last_seq, server_time_ms}`, or `{resync_required: true}` when the cursor
  predates the tombstone purge or the account's last change.
- A refusal refuses the whole call and changes nothing. PostgREST answers with the HTTP status in the table and a JSON body
  whose `message` is `lekon:<code>` and whose `details` is JSON with `server_time_ms` and, when one change caused it, its
  `index` in the call, `table`, `id` and `field` or `group`.

| Code | HTTP | When |
| --- | --- | --- |
| `not_signed_in` | 401 | No user in the JWT |
| `not_entitled` | 403 | Plan `none`, or `active_until` passed. Pulls still work |
| `invalid_input` | 400 | A row breaks the input rules, or the arguments are malformed |
| `field_too_long` | 400 | Over a field limit (`details.limit`) |
| `clock_skew` | 409 | A clock more than five minutes ahead of the server |
| `duplicate_label` | 409 | Two active contexts would share a label (`details.rows`) |
| `too_many_changes` | 413 | More than 500 non-context changes in one call |
| `rate_limited` | 429 | `details.limit` and `details.retry_after` (seconds) |
| `database_full` | 507 | Past the 450 MB block, a change that would add data |

## Hosted project settings (owner, outside this repository)

Migrations apply to the hosted project with `supabase db push` from the owner's machine. The Before User Created hook also
has to be enabled in the dashboard (Authentication → Hooks, Postgres function `private.before_user_created`); the CAPTCHA,
auth rate limits and the other auth settings in design §4 and §7 are dashboard settings too.
