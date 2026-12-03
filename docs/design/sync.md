# Sync with Supabase — design

> Status: **proposed**, design only. Nothing here is built. The decision it asks
> for is [DECISIONS.md 0012](../DECISIONS.md#0012--sync-through-supabase-local-first-one-account-per-person-proposed).
> Written 2026-12-03 from the code at `67153af` (release 0.2.5).

## The goal

Each person who uses Lekon has their own account, and their tasks follow them
to their other Macs, a future iPhone app, and the planned Windows app. The
hosted side is one Supabase project on the free plan.

Fixed by the owner before this design:

- **Accounts:** a public release. Friends each sign up for their own account
  (Supabase Auth). Row Level Security (RLS) isolates every user; one user never
  sees another's data.
- **Local-first:** the local SQLite file stays the store the app works from.
  The notch, quick capture, Glance, the MCP helper and the agent runner keep
  reading and writing it, at local speed. Sync runs in the background, the app
  works fully offline, and changes sync when the network comes back.
- **Devices:** more Macs now; an iPhone app later (not built here); the Windows
  app (Tauri) in mind. The protocol must not depend on Swift.

## What exists today

Read from `Sources/LekonCore/LekonStore.swift` and `QuickCommand.swift`.

| Table | Key | Timestamps | Deletes | Notes |
| --- | --- | --- | --- | --- |
| `tasks` | `seq` (local autoincrement) + `id` TEXT UNIQUE (lowercase UUID) | `created_at`, `updated_at` REAL seconds; `completed_at`, `dropped_at`, `waiting_since` | Only quick capture **Undo** hard-deletes a task it created | `seq` orders lists and backs the `list` cursor. Coupled invariants: `waiting_for` needs `waiting_on`, `scheduled` needs a due, `due_day` xor `due_at` |
| `projects` | `id` TEXT (UUID) | none | Undo deletes a project it created when unused, else archives it | `title` not unique; `archived` flag |
| `contexts` | `id` TEXT (UUID) | none | none (archive) | `label` is `UNIQUE COLLATE NOCASE` across **all** rows, archived included |
| `task_contexts` | (`task_id`, `context_id`) | none | `persist` deletes and reinserts every tag on every task write | |
| `commitments` | (`task_id`, `local_day`) | `committed_at`, `withdrawn_at`, `completed_at` | Undo deletes and reinserts a task's rows | Decision 0004's history table |
| `capture_requests` | (`source`, `client_ref`) | none | none | MCP `capture` idempotency and the quick capture "settled" journal (0011). Per device by nature |
| `proposals` | `id` TEXT (UUID) | `created_at`, `task_updated_at` | Re-proposing deletes the old row | Model output, one pending per task (0005, 0010) |

Facts that shape the design:

1. **Ids are already client-generated lowercase UUIDs** (`UUID().uuidString.lowercased()`
   for tasks, projects, contexts and proposals). No id rewrite is needed;
   migration only has to validate them. `seq` stays local and never syncs.
2. **Three processes write the file.** The app, the stdio MCP helper
   (`LekonMCP`, one per connected assistant, `origin` = client name) and the
   agent probe all open it through `LekonStore.open`. Change tracking therefore
   has to live in SQLite (triggers), not in app-side Swift, or MCP writes would
   never sync.
3. **`updated_at` cannot be the sync clock.** Undo (0011) writes the task's
   *old* snapshot back through `persist`, including its old `updated_at`. Under
   0003's "last write wins on `updated_at`" that restore would lose to the
   server's newer copy and Undo would silently not sync. `updated_at` stays a
   domain field ("last edited"), synced like any other, and a separate clock
   orders writes.
4. **There are hard deletes** (Undo of created tasks, projects, commitments and
   tag rows), so tombstones are needed even though the user-facing model never
   deletes (`dropped` is a status).
5. **No timestamps on projects, contexts, tag links.** The clock has to be added
   for them.
6. The app already polls the store (`refreshToday`), because the MCP helper
   writes from another process. Remote changes arriving through the app's own
   sync engine can refresh the UI directly.

Existing decisions this touches: 0002 (Windows "not designed for"), 0003 (the
hub: kept in spirit, two rules changed), 0007 (MVP has no hub or sync —
superseded for sync), 0008 (encrypted hub vs remote MCP — still open, this
design keeps the door open), and `REVIEW.md` failure mode 6, which today calls a
sync or remote dependency a bad change. See the proposed record 0012.

## 1. Sync approach

### Options

| | Hand-rolled push/pull over Supabase (RPC + RLS, Realtime as a poke) | PowerSync + Supabase | ElectricSQL + Supabase | CloudKit / iCloud |
| --- | --- | --- | --- | --- |
| How it works | Two Postgres functions, `sync_push` and `sync_pull`, called over PostgREST with the user's JWT. A per-user change sequence is the cursor. Merge runs in Postgres and on each client by the same written rules | A hosted PowerSync service streams "buckets" defined by sync rules from Postgres logical replication into a client SQLite; writes go up through your own upload code (PostgREST) | Electric streams "shapes" (read path) over HTTP; writes are entirely yours | Apple's private database per iCloud account |
| Client fit | Any HTTP client: Swift on Mac and iPhone, TypeScript or Rust in Tauri | Swift SDK; its GRDB integration is **alpha** (shares the `DatabasePool`; schema updates not supported yet). JS and others exist | No Swift client; you would write one | Apple only — rules out Windows and conflicts with the Supabase decision |
| Free tier | Supabase free only | Supabase free **plus** PowerSync free: soft caps, 50 concurrent clients, and the instance is **deactivated after a week of inactivity** — a second pause on top of Supabase's | Electric Cloud or self-host; another service | Free, but not Supabase |
| Offline correctness | As good as the merge rules below; we own and test them | Strong read path; conflict handling on writes is still yours (it just replays your upload queue) | Read path only | Record-level, server change tags |
| Complexity | Medium: triggers, a merge module, two SQL functions, tests | Lower on the read path, but its SQLite schema is views over JSON tables, which fights `LekonStore`'s typed schema and `CHECK` constraints; GRDB bridge alpha | High for this stack | Low for Apple, impossible for Windows |
| Lock-in | Plain Postgres + PostgREST; moving off Supabase means re-pointing two functions and auth | PowerSync service and sync-rules format | Electric protocol | Apple |

### Recommendation: hand-rolled push/pull over Supabase

It is the 0003 hub design on Supabase's Postgres: client UUIDs, tombstones, a
server-assigned delta cursor. It needs one hosted service, not two, it keeps
GRDB and `LekonStore` as they are, and the protocol is two JSON calls any
platform can make. The data is small (one person's tasks), so the work
PowerSync saves at scale does not pay for its second free-tier pause, its alpha
GRDB bridge, or its schema model. Realtime is used only as a "you have changes"
poke; correctness never depends on it.

Revisit PowerSync if the Windows or iPhone client turns out to need a managed
read path, or the GRDB integration leaves alpha.

### Shape of the protocol

```
client                                   Supabase
------                                   --------
local write (any process) → trigger marks (table,row,group) dirty with an HLC
app sync loop:
  POST /rpc/sync_push {changes:[…]}  →  per user: lock, merge each change by
                                         group clock, bump user's seq, stamp
                                         row.server_seq, return accepted/rejected
  POST /rpc/sync_pull {after_seq,limit} → rows with server_seq > after_seq,
                                         ordered, has_more
  apply pulled rows locally (same merge rules), advance cursor
Realtime: subscribe to own row in sync_heads → on change, pull
fallback: pull every 15 min while the app runs, and on wake/reachability
```

**Gap-free cursor.** A global `bigserial` can commit out of order, so a puller
could skip a row whose lower sequence committed late. `sync_push` takes
`pg_advisory_xact_lock(hashtextextended(user_id::text, 0))` and assigns
`server_seq` from a per-user counter row (`sync_heads.last_seq`) updated in the
same transaction. Pushes are serialized per user (cheap: one person, a few
devices), and each user's sequence is gap-free and commit-ordered.

## 2. Data model

### Postgres (Supabase)

One table per synced entity. Every table:

```sql
user_id     uuid not null default auth.uid() references auth.users on delete cascade,
id          uuid not null,             -- the client UUID
clocks      jsonb not null,            -- {"<group>": "<hlc>"} per field group (§3)
deleted     boolean not null default false,  -- tombstone
server_seq  bigint not null,           -- per-user change sequence
server_at   timestamptz not null default now(),
primary key (user_id, id)
```

`(user_id, id)` rather than `id` alone: with a global key, a user who pushes an
id another user owns would get a conflict, which leaks that the id exists.

| Postgres table | Columns beyond the common ones | Key |
| --- | --- | --- |
| `tasks` | `title`, `notes`, `status`, `project_id`, `due_day`, `due_at`, `due_timezone`, `waiting_on`, `waiting_since`, `estimate_minutes`, `source`, `created_at`, `updated_at`, `completed_at`, `dropped_at`, `merged_into` (timestamps as `timestamptz`), with the same `CHECK`s as SQLite | `(user_id, id)` |
| `projects` | `title`, `archived` | `(user_id, id)` |
| `contexts` | `label`, `archived`; unique `(user_id, lower(label)) where not archived and not deleted` | `(user_id, id)` |
| `task_contexts` | `task_id`, `context_id`, `present boolean` | `(user_id, task_id, context_id)` |
| `commitments` | `task_id`, `local_day`, `time_zone`, `committed_at`, `withdrawn_at`, `completed_at` | `(user_id, task_id, local_day)` |
| `sync_heads` | `last_seq bigint` | `(user_id)` |

Not synced, and why:

- `capture_requests`: idempotency for one device's MCP retries and quick
  capture journal. A retry always hits the device that made it.
- `proposals`: model output from one Mac's agent. Phase 1 keeps it per device;
  see open question 4.
- `seq`, `grdb_migrations`, settings in user defaults, agent folders: local.
- Nothing from the Keychain, ever (0006).

Size guards inside `sync_push` (the 500 MB is shared by every user): title ≤
1,000 characters, notes ≤ 100 KB, waiting_on ≤ 500, and a per-user row cap
(50,000 tasks) checked by count. A change over a limit is rejected, not
truncated.

Foreign keys are not declared between synced tables on the server (a pull or a
push can arrive in any order across devices); the client enforces them on
apply (§3, "References").

### RLS and grants

```sql
alter table tasks enable row level security;   -- every synced table
create policy own_rows on tasks for select to authenticated
  using (user_id = (select auth.uid()));
create policy own_insert on tasks for insert to authenticated
  with check (user_id = (select auth.uid()));
create policy own_update on tasks for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
-- no delete policy: tombstones only; rows leave by account deletion (cascade)
revoke all on tasks from anon;
grant select, insert, update on tasks to authenticated;
```

- `sync_push` and `sync_pull` are `security invoker` with `set search_path = ''`,
  so RLS applies to them as defence in depth, and they read the user only from
  `auth.uid()`, never from an argument.
- Reports say projects created after 2026-05-30 (and free projects from
  2026-10-30) no longer expose new tables to the Data API by default; the
  migrations grant explicitly either way. Verify against Supabase's changelog
  when phase 3 starts.
- Direct PostgREST writes to the tables are possible for a signed-in user and
  can only touch their own rows. They skip merge, so a client should never use
  them; the price of a misbehaving client is its own data only.

### Local SQLite (migration `v5`, phase 1)

The domain tables do not change shape, except one fix:

- `contexts`: rebuild with a partial unique index on `label` for active rows
  only, so an archived duplicate from another device can be applied.

New tables:

```sql
-- One clock per (row, field group). dirty = not yet acknowledged by the server.
CREATE TABLE sync_clocks (tbl TEXT, row_id TEXT, grp TEXT, hlc TEXT NOT NULL,
                          dirty INTEGER NOT NULL, PRIMARY KEY (tbl, row_id, grp));
-- Single row: the account this file belongs to, the pull cursor, and the apply flag.
CREATE TABLE sync_state (id INTEGER PRIMARY KEY CHECK (id = 1), account_id TEXT,
                         device_id TEXT NOT NULL, cursor INTEGER NOT NULL DEFAULT 0,
                         applying INTEGER NOT NULL DEFAULT 0, last_hlc TEXT);
-- Staging for a pull that spans several pages (see "References").
CREATE TABLE sync_incoming (tbl TEXT, row_id TEXT, body TEXT, server_seq INTEGER);
```

Triggers on every synced table, `AFTER INSERT/UPDATE/DELETE ... WHEN
(SELECT applying FROM sync_state) = 0`: for each field group whose columns
changed (`OLD.x IS NOT NEW.x`), upsert `sync_clocks` with `hlc =
lekon_hlc()` and `dirty = 1`; on delete, the group `deleted`. `lekon_hlc()` is
a SQL function `LekonStore` registers on every connection
(`Configuration.prepareDatabase`), so the app, the MCP helper and the probe all
stamp writes the same way, and a tool that writes the file without
`LekonStore` fails loudly instead of writing an unclocked change. Triggers keep
working while signed out, so the clocks are already right on first sign-in.

`persist` currently deletes and reinserts all `task_contexts`; phase 1 changes
it to insert and delete only the difference, so an edit to a title does not
churn tag clocks.

## 3. Conflict rules

### Clock

A **hybrid logical clock** per device: `<wall ms, 13 digits>-<counter, 4 hex>-<device id>`,
fixed width so string order is time order. It is `max(local wall, last seen)`
plus a counter, and it advances past every clock the device pulls, so causal
order holds even when a Mac's clock is behind.

A clock far ahead would win every merge forever. `sync_push` rejects a change
whose wall time is more than 5 minutes ahead of the server's `now()`; the
client keeps the change queued and shows "This Mac's clock is wrong" in sync
status. The server's time comes back on every call, so the client can show the
skew.

### Merge: last writer wins per field group

0003 says row-level last-writer-wins. Per row is too coarse: editing the title
on one Mac and completing the task on another, both offline, would lose one of
them. Per single field is too fine: it can combine `status = waiting_for` from
one device with `waiting_on = NULL` from another and break the store's
invariants. So fields merge in **groups**, each group a unit:

| Table | Group | Columns |
| --- | --- | --- |
| tasks | `title` | `title` |
| | `notes` | `notes` |
| | `state` | `status`, `completed_at`, `dropped_at`, `merged_into`, `waiting_on`, `waiting_since`, `due_day`, `due_at`, `due_timezone` |
| | `project` | `project_id` |
| | `estimate` | `estimate_minutes` |
| | `meta` | `updated_at` (max of both), `created_at`, `source` (first write) |
| projects | `title`, `archived` | |
| contexts | `label`, `archived` | |
| task_contexts | `present` | per (task, context) pair: tag add and remove merge independently |
| commitments | `committed`, `withdrawn`, `completed` | each timestamp separately; a row per (task, day) |
| all | `deleted` | tombstone |

Every invariant the store checks lives inside one group, so any combination of
winning groups is a valid row. The merge for a row is: for each group, keep the
side with the greater clock; equal clocks are the same write. The same rules
run in `sync_push` (Postgres) and in the client's apply, and are pinned by a
shared set of JSON test vectors that the Swift, SQL and later TypeScript
implementations must all pass.

Other rules:

- **Delete vs edit:** a tombstone wins over edits with an older clock, and
  loses to a later one (the row comes back). In practice tombstones come only
  from Undo of something just created.
- **References:** a pulled tombstone for a project or context that a local live
  row still uses becomes `archived` instead — the same thing Undo already does
  for a used project. A task tombstone also tombstones its tag links and
  commitments. A pull is staged in `sync_incoming` until `has_more` is false and
  applied in one transaction with `PRAGMA defer_foreign_keys = ON`, because a
  row's `server_seq` is its last change, so a tag link can arrive in an earlier
  page than the task it points to.
- **Context labels:** two devices offline both create "phone". When applying
  makes two active contexts share a label (case-insensitive), every device keeps
  the smaller id, re-points tag links from the other, and archives it. The rule
  is deterministic, so every device makes the same change.
- **Undo across devices:** Undo restores through `persist`, which the triggers
  see as a new write with a new clock, so it syncs. Undo already refuses when
  `updated_at` changed; a pulled change sets `updated_at`, so Undo also refuses
  after another device touched the task — correct.
- **Commitments and time zones:** keyed by `local_day` string, so a Mac in
  another time zone commits to its own day. Decision 0004 is unaffected.
- **Duplicate titles** are never merged automatically; `clarify`'s duplicate
  check and `merge` stay the user's call.

Notes lose a concurrent offline edit under last-writer-wins. This is the one
place a user could lose typed text; see open question 6.

## 4. Auth on the Mac

**Native Sign in with Apple is not available to Lekon on the Mac.** Lekon ships
outside the Mac App Store with Developer ID, and Apple supports the Sign in with
Apple capability only for Mac App Store distribution. On the Mac, Apple sign-in
would have to go through the web OAuth flow (`ASWebAuthenticationSession`), and
Supabase's Apple web flow needs a client secret JWT that Apple caps at six
months, so the owner would rotate it twice a year.

Recommended:

- **Email one-time code** (Supabase `signInWithOtp` + `verifyOTP`, type
  `email`). The user types their address in Settings → Account, gets a 6-digit
  code, types it in. No URL scheme, no browser hand-off, the same flow on
  iPhone and Windows. A magic link would need a registered URL scheme and a
  redirect allow-list for each platform; the code avoids both.
- **Sign in with Apple** comes with the iPhone app, where it is native
  (`signInWithIdToken`, no rotating secret). Linking it to an existing email
  account uses Supabase identity linking. Optional on the Mac later via the web
  flow. See open question 2.

Tokens: the `supabase-swift` Auth module stores the session in the Keychain
(`kSecClassGenericPassword`, this-device-only) and refreshes it. Only the app
process signs in and talks to the network. The MCP helper never reads the
Keychain item and never opens a connection: sync is the app's job, and a write
the helper makes while the app is closed waits in `sync_clocks` until the app
runs. Decision 0010's rule that Lekon never touches the *agent vendor's*
credentials is unaffected: these are Lekon's own account tokens.

Signed out (the default, and forever for anyone who never signs in): Lekon is
exactly today's app. No network call, no account UI beyond a "Sign in to sync"
row in Settings.

Sign-out: the session is revoked (`signOut(scope: .local)`) and deleted from
the Keychain, the sync loop stops, and the user chooses: **Keep a copy on this
Mac** (default; the file is detached: `account_id` cleared, so the next sign-in
is treated as a first sign-in) or **Remove from this Mac** (a backup is written
first, then the store is emptied). See open question 5.

Account deletion: Settings → Account → Delete account calls a Supabase Edge
Function `delete-account`, which verifies the caller's JWT and calls
`auth.admin.deleteUser(uid)` with the service role key held only in the Edge
Function's environment. `on delete cascade` removes every row. Local data is
then handled like sign-out. The iPhone app will need the same button (App Store
rule 5.1.1(v) requires in-app deletion for apps with sign-up).

## 5. First sign-in and more Macs

First sign-in on a Mac:

1. Write a backup with `VACUUM INTO` beside the database
   (`Lekon-before-sync-<date>.sqlite`).
2. Validate that every synced id is a UUID. Any that is not (only hand-made test
   data) is rewritten in one transaction with its references.
3. Set `account_id`, a fresh `device_id`, and mark every row's clocks dirty.
4. Pull the account. If the account is empty, push everything. If both sides
   have data, ask once:
   - **Merge this Mac into your account** (default): push and pull; the merge
     rules above settle overlaps, and context labels deduplicate. Identical
     tasks made separately on two Macs stay two tasks (different ids); the
     user can merge them.
   - **Use your account's data on this Mac**: replace the local store with the
     account (the backup from step 1 stays).
5. If the file already belongs to a *different* account (`account_id` set and
   not this user), Lekon refuses to merge silently and offers only "Use this
   account's data" or cancel, so two people's tasks never mix on one Mac.

A second Mac signing in to the same account is the same flow. Each device has
its own `device_id` in the HLC and its own cursor. The MCP helper on each Mac
keeps writing its own local file; its writes sync through that Mac's app.

## 6. Supabase free plan

Numbers checked 2026-12-03 against Supabase's pricing and docs pages and
recent summaries; recheck before launch.

| Limit | Free plan | What it means for Lekon |
| --- | --- | --- |
| Database | 500 MB per project | A task with clocks is ~1 KB with indexes. 100 users × 5,000 rows ≈ 0.5 GB worst case; realistic use is a tenth. Row caps and size guards (§2) protect it. Tombstones older than 180 days are purged by `pg_cron`; a device whose cursor is older than the purge horizon does a full resync. |
| Egress | 5 GB / month | An empty pull is under 1 KB. Pulls are on Realtime pokes, on wake, and every 15 minutes as a fallback: 100 users × 2 devices × ~100 calls/day ≈ 20 MB/day. |
| Pausing | Paused after 7 days of low activity | Active users keep it awake. When paused, sync fails and the app says "Sync server is asleep" and keeps working; the owner restores the project from the dashboard. No keep-alive pinger is shipped. |
| Auth users | 50,000 MAU | Not a constraint. |
| Projects | 2 active free projects per account | One for production. Tests use the local Supabase CLI stack, not a second hosted project. |
| Backups | None on free (no daily backup, no PITR) | Every signed-in device holds a full copy. The owner runs `supabase db dump` on a schedule (owner's machine, owner's credentials). |
| Email | Built-in sender only delivers to the project's team members, about 2 emails per hour | Friends cannot get a sign-in code without **custom SMTP**. The owner needs an SMTP provider account before the first friend signs up. |
| Realtime | Concurrent connection and message caps | Only one tiny message per push; fine at this scale. |

Friends sharing the owner's project: every friend's rows sit in the owner's
Postgres. RLS keeps users apart, but the owner, as project admin, can read all
of it in the dashboard. That must be said plainly in the sign-in screen and the
privacy text (open question 3). Their usage also counts against the owner's
limits; if the project pauses or fills, sync stops for everyone (local use is
unaffected).

Keys: the app ships only the project URL and the **publishable (anon) key**,
written into `Info.plist` by `scripts/release.sh` the way it already writes
`SUFeedURL` (development builds read them from the environment). Both are
public by design; RLS is the boundary. The service role (secret) key never goes
in the app, the repository, or CI; it lives only in Supabase's own Edge Function
secrets. Anyone holding the publishable key can call sign-up, so sign-up is
invite-only at first (open question 1), with Supabase's auth rate limits on.

## 7. Security and privacy

- **Isolation tests (pgTAP)** run against the local Supabase stack in CI: user
  A cannot select, insert, update or pull user B's rows by any route
  (PostgREST tables, `sync_push` with B's ids, `sync_pull`, Realtime
  subscription to B's `sync_heads`); `anon` can do nothing; a push with
  `user_id` set to someone else is refused; deleting a user removes all their
  rows.
- **In transit:** HTTPS only (Supabase enforces TLS); no plain-HTTP fallback.
- **At rest:** Supabase encrypts storage at rest. Task text is plaintext to
  Postgres and to the project owner. The design keeps field groups as the unit
  of merge so end-to-end encryption can be added later without changing the
  protocol: the server compares only clocks, so group values could become
  ciphertext. Decision 0008 stays open; a remote MCP server would need plaintext.
- **Local file:** unchanged (folder `0700`). The Keychain holds the session,
  never SQLite (0006).
- **What leaves the device:** with sync off, nothing new. With sync on, only the
  synced tables, to the user's own account, over the two RPCs and the Realtime
  socket. No analytics, no crash reports with task text, no sync logs with task
  text (logs carry counts and ids).
- **AI engine and MCP:** unchanged. The agent still runs with no tools and no
  MCP server and never sees the Supabase session; the MCP helper never opens a
  network connection. Neither gains a route to the network through sync.
- **Review gate:** `REVIEW.md` failure mode 6 must be amended in the same PR that
  accepts 0012: sync to the user's own account through the app is allowed; a
  change that replaces local SQLite as the working store, sends data anywhere
  else, gives the MCP helper or the agent network or session access, or ships a
  service role key, is bad.

## 8. Implementation plan

Small PRs, each with its own tests. Nothing changes for signed-out users until
phase 5, and phases 1–2 need no Supabase project at all.

| # | PR | Tests |
| --- | --- | --- |
| 0 | This design and proposed decision 0012 | — |
| 1 | Local bookkeeping: migration `v5` (`sync_clocks`, `sync_state`, `sync_incoming`, triggers, `lekon_hlc()`, contexts partial unique index), tag-diffing `persist` | Every write path — store API, `apply`, `undo`, `merge`, proposals accept, MCP tools through the helper — marks exactly the groups it changed; writes with `applying = 1` mark nothing; older builds still refuse the newer schema (`NewerSchemaError`) |
| 2 | `LekonSync` module (no network): HLC, group merge, apply with staging, label dedupe, reference rules; JSON test vectors in `Tests/Fixtures/sync-vectors/` | Vector tests; randomized tests that run interleaved offline edits on 3 in-memory replicas through a fake server and assert they converge and keep every invariant |
| 3 | `supabase/` folder: migrations (tables, RLS, grants, `sync_push`, `sync_pull`, `sync_heads`, purge job), the same vectors run in SQL | pgTAP isolation and merge tests on `supabase start`; vectors agree with Swift |
| 4 | Accept 0012, amend `REVIEW.md` mode 6 and `MVP.md`; Settings → Account with email code sign-in, Keychain session, sign-out; config from `Info.plist`/env | Unit tests for session states; no network call when signed out (checked with a URL protocol stub) |
| 5 | Sync loop in the app: push, staged pull, backoff, offline and paused-project states, clock-skew status; first sign-in flow with backup and merge/replace/refuse-other-account | Engine against a local Supabase stack; e2e: two app instances with isolated databases sync a capture, a completion, an Undo |
| 6 | Realtime poke, `delete-account` Edge Function, privacy text, release config in `scripts/release.sh` (publishable key only) | Deletion removes every row (pgTAP); release dry run shows no secret key in the bundle |
| later | iPhone app on the same `LekonCore` + `LekonSync`; Windows client from the vectors; proposals sync; E2EE | |

## Open questions for the owner

1. **Who can sign up?** (a) Invite-only: sign-ups disabled, the owner invites
   each friend from the dashboard; (b) open sign-up with rate limits and a
   CAPTCHA. **Recommend (a)** until the project leaves the free plan — open
   sign-up lets strangers fill the owner's 500 MB.
2. **Sign-in methods.** (a) Email code only; (b) email code plus Sign in with
   Apple through the web flow on the Mac (twice-yearly secret rotation); (c)
   magic link. **Recommend (a) now, Apple added natively with the iPhone app.**
3. **Privacy of friends' data.** The owner can read every friend's tasks in
   the dashboard. (a) Plaintext with a plain-language notice at sign-in; (b)
   end-to-end encryption of field values before release (needs key backup and
   recovery across Mac, iPhone and Windows). **Recommend (a) for an invite-only
   friends release, and decide (b) before open sign-up.**
4. **Suggestions with several Macs.** Proposals are per device in this design,
   so two Macs with Suggestions on would each run the user's agent on the same
   inbox item. (a) Keep proposals local; the user turns Suggestions on for one
   Mac; (b) sync proposals and elect one Mac to make them. **Recommend (a)
   now, (b) with the iPhone app**, which cannot run an agent and will want to
   see proposals.
5. **Sign-out.** (a) Ask each time, defaulting to keep a detached copy; (b)
   always keep; (c) always remove. **Recommend (a).**
6. **Concurrent notes edits.** (a) Last writer wins; (b) also keep the losing
   text in a local conflict list the user can restore from. **Recommend (a)
   first, (b) if it is ever reported.**
7. **When to pay.** Free has no backups and pauses. (a) Stay free for the
   friends release, owner runs scheduled dumps; (b) Pro ($25/month: no pausing,
   daily backups) from day one. **Recommend (a), and move to Pro before open
   sign-up.**
8. **Email provider for sign-in codes.** Custom SMTP is required for anyone
   outside the owner's team; it needs an account with a provider (for example
   Resend, Postmark, Amazon SES). **Owner's choice**; any with a free tier
   covers a friends release.
9. **Project region.** Pick the region nearest most users at creation; it
   cannot be moved later. **Owner's choice.**
