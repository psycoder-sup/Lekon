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
| `migrations/…_sync_tables.sql` | `tasks`, `projects`, `contexts`, `task_contexts`, `commitments`, `devices` (20 per account; a new one at the cap replaces the one seen longest ago, never the Suggestions Mac), `sync_heads`, `entitlements`, `app_config`; RLS, grants, the write guard, the new-account trigger |
| `migrations/…_sync_rpc.sql` | `sync_push`, `sync_pull`, rate limits, the push block |
| `migrations/…_sync_jobs.sql` | The Before User Created hook (sign-up stop) and the daily tombstone purge (`pg_cron`) |
| `migrations/…_sync_exact_numbers.sql` | `extra_float_digits = 1` on both RPCs: the hosted Postgres prints doubles with 15 digits otherwise, and a round trip would change timestamps |
| `config.toml` | Local stack settings. Ports are moved to `544xx` so they do not clash with other local tools; the hook is enabled |
| `tests/database/*.test.sql` | pgTAP: isolation, entitlements, limits, stops and purge, the shared vectors, the protocol |
| `tests/api_check.py` | The same rules through the real local HTTP API (Auth, PostgREST and GraphQL) |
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

Migrations apply to the hosted project with `supabase db push` from the owner's machine. The Before User Created hook also
has to be enabled in the dashboard (Authentication → Hooks, Postgres function `private.before_user_created`); the CAPTCHA,
auth rate limits and the other auth settings in design §4 and §7 are dashboard settings too. Keep the `pg_graphql`
extension disabled (Database → Extensions): Lekon does not use GraphQL. The guard and RLS hold through it anyway, which the
API checks prove by turning it on in the local stack. `sync_push` refuses bodies over 4 MB itself, but a far larger body is
read by the gateway and PostgREST before it gets there, so the hosted setup relies on the API gateway's request body limit:
check it in the project's settings or Supabase's documentation at setup, and keep it in the low megabytes if it can be set.
