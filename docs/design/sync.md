# Sync with Supabase — design

> Status: **accepted** ([DECISIONS.md 0012](../DECISIONS.md#0012--sync-through-supabase-local-first-one-account-per-person)).
> Phases 1 to 6 of §10 (local bookkeeping, migrations `v5` to `v7`; the
> `LekonSync` module with no network; the `supabase/` server folder, tested on
> the local stack only; Settings → Account with the `LekonAccount` module; the
> sync loop with the `LekonSyncEngine` module; the Realtime poke, account
> deletion, the release configuration and the owner's backups) are built.
> Official releases carry the project only once the owner has set up the
> hosted project ([SYNC_OPERATIONS.md](../SYNC_OPERATIONS.md)).
> Written 2026-12-03 from the code at `67153af` (release 0.2.5), and revised
> the same day with the owner's answers to the first open questions (see
> "Decided by the owner" at the end).

## The goal

Each person who uses Lekon has their own account, and their tasks follow them
to their other Macs, a future iPhone app, and the planned Windows app. The
hosted side is one Supabase project on the free plan.

Fixed by the owner before this design:

- **Accounts:** a public release. Anyone can sign up for their own account
  (Supabase Auth, email and password, behind a CAPTCHA). Row Level Security (RLS) isolates every user; one user never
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
| `tasks` | `title`, `notes`, `status`, `project_id`, `due_day`, `due_at`, `due_timezone`, `waiting_on`, `waiting_since`, `estimate_minutes`, `source`, `created_at`, `updated_at`, `completed_at`, `dropped_at`, `merged_into` (timestamps as `double precision` epoch seconds, unrounded; see §3, "Details settled when phase 2 was built", item 7), with the same `CHECK`s as SQLite | `(user_id, id)` |
| `projects` | `title`, `archived` | `(user_id, id)` |
| `contexts` | `label`, `archived`; active labels unique with ASCII-only case folding (§3, phase 2 item 6), checked at the end of each `sync_push` call | `(user_id, id)` |
| `task_contexts` | `task_id`, `context_id`, `present boolean` | `(user_id, task_id, context_id)` |
| `commitments` | `task_id`, `local_day`, `time_zone`, `committed_at`, `withdrawn_at`, `completed_at` | `(user_id, task_id, local_day)` |
| `devices` | `name`, `suggestions_on`, `last_seen_at` (for §5); not part of the sync protocol, see §3 "Details settled when phase 3 was built", item 2 | `(user_id, id)` |
| `sync_heads` | `last_seq bigint`, `purged_seq bigint`; written only by `sync_push` and the purge job. The rate counters (§7) live in `private.sync_counters`, so counting a pull does not poke the account's devices through Realtime | `(user_id)` |

Not synced, and why:

- `capture_requests`: idempotency for one device's MCP retries and quick
  capture journal. A retry always hits the device that made it.
- `proposals`: model output from one Mac's agent. They stay per device, and
  Suggestions runs on one Mac only (owner's decision, §5).
- `seq`, `grdb_migrations`, settings in user defaults, agent folders: local.
- Nothing from the Keychain, ever (0006).

Synced but small: `devices` (`device_id`, name, `suggestions_on`,
`last_seen_at`), used only for the one-Mac Suggestions rule (§5).

`sync_push` enforces field size limits, rate limits and a global size stop
(§7), because the 500 MB is shared by every user. A change over a limit is
rejected, not truncated.

Foreign keys are not declared between synced tables on the server (a pull or a
push can arrive in any order across devices); the client enforces them on
apply (§3, "References").

### RLS and grants

```sql
alter table tasks enable row level security;   -- every synced table
create policy own_rows on tasks for select to authenticated
  using (user_id = (select auth.uid()));   -- own rows stay readable whatever the plan (§9)
create policy own_insert on tasks for insert to authenticated
  with check (user_id = (select auth.uid()) and (select private.sync_can_write()));
create policy own_update on tasks for update to authenticated
  using (user_id = (select auth.uid()) and (select private.sync_can_write()))
  with check (user_id = (select auth.uid()));
-- no delete policy: tombstones only; rows leave by account deletion (cascade)
revoke all on tasks from anon;
grant select, insert, update on tasks to authenticated;
```

- `sync_push` and `sync_pull` are `security invoker` with `set search_path = ''`,
  so RLS applies to them as defence in depth, and they read the user only from
  `auth.uid()`, never from an argument.
- `private.sync_can_write()` reads the caller's row in `entitlements` (§9).
  The insert and update policies call it, so a lapsed or never-entitled
  account cannot write, refused by Postgres itself, not only by the app or
  `sync_push`, which also checks first to return a clear "sync is not active
  for this account" error. Reading needs no entitlement: a signed-in user can
  always pull their own rows.
- Reports say projects created after 2026-05-30 (and free projects from
  2026-10-30) no longer expose new tables to the Data API by default; the
  migrations grant explicitly either way (phase 3 revokes Supabase's default
  grants and grants exactly what is listed here).
- Direct PostgREST writes to the synced tables are refused by a guard trigger
  (phase 3, §3 "Details settled when phase 3 was built", item 1): they would
  skip merge, the input rules, the rate limits, the push block and the change
  sequence.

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
(SELECT applying FROM sync_state) IS NOT 1`: for each field group whose columns
changed (`OLD.x IS NOT NEW.x`), upsert `sync_clocks` with the new clock and
`dirty = 1`; on delete, the group `deleted`. A write first advances the clock
once, `UPDATE sync_state SET last_hlc = lekon_hlc(last_hlc, device_id)`, and
stamps every group it changed with that `last_hlc`, so the clock is monotonic
across processes through the database itself. `lekon_hlc(previous, device)` is
a SQL function `LekonStore` registers on every connection
(`Configuration.prepareDatabase`), with wall time from the store's clock, so
the app, the MCP helper and the probe all stamp writes the same way, and a tool
or test harness that writes the file without registering it fails with "no
such function" instead of writing an unclocked change. A missing `sync_state`
row aborts the write for the same reason. Triggers keep working while signed
out, so the clocks are already right on first sign-in.

Details settled when phase 1 was built (2026-12-03):

1. **Composite row ids.** `sync_clocks.row_id` is the row's id, or for the
   two-part keys `<task_id>|<context_id>` (`task_contexts`) and
   `<task_id>|<local_day>` (`commitments`). No UUID or day contains `|`.
2. **Tag links.** Inserting or deleting a `task_contexts` row marks its
   `present` group only, never `deleted`; the server row carries
   `present = false`.
3. **`commitments.time_zone`** belongs to the `committed` group, with
   `committed_at`.
4. **Undo restores commitments by difference** (update changed rows, delete
   extra ones, insert missing ones), like `persist` with tags, so commitments a
   plan left alone keep their clocks.
5. **Context labels.** The index keeps only active labels unique, so sync can
   apply an archived duplicate, but `saveContext` still refuses a label any
   context holds, archived included, so nothing user-visible changes.
6. **`lekon_hlc` takes `(previous, device)`** and is called once per row write,
   as above, rather than as a zero-argument function that would read and write
   `sync_state` from inside the trigger's own statement.
7. **Setup.** `v5` inserts the single `sync_state` row with a fresh lowercase
   UUID `device_id` and no `account_id`, and does not seed clocks for existing
   rows (first sign-in marks them, §5). An insert marks every data group of its
   table, not `deleted`.

`persist` used to delete and reinsert all `task_contexts`; phase 1 changes it to
insert and delete only the difference, so an edit to a title does not churn tag
clocks.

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

Notes edited on two devices offline: the newest edit wins and the other is
lost (owner's decision). This is the one place a user could lose typed text;
a local conflict list can be added later if it is ever reported.

### Details settled when phase 2 was built (2026-12-03)

Agreed with the owner while `LekonSync` was written. The JSON vectors in
`Tests/Fixtures/sync-vectors/` (their `README.md` is the exact spec) pin all of
them for the SQL and Windows implementations.

1. **Rule writes are ordinary local writes.** The client that applies a pull
   makes the rule outcomes (tombstone becomes archived, label dedupe and moved
   tag links, a task tombstone's children) as local edits: one fresh clock per
   rule pass, the groups marked dirty, pushed like any edit. `sync_push` only
   merges by group clock; it runs no rules. It refuses a call that would leave
   two active contexts with one label, checked at the end of the call so a
   label swap passes; the refused changes stay dirty, and the client pulls,
   deduplicates and pushes again. A client sends all of its dirty contexts in
   one call (past the per-call limit if it must), or the context kept by a
   dedupe and the one it archives could land in different calls and be
   refused forever. **Phase 3's `sync_push` must therefore accept all of a
   client's dirty contexts in one call, even past its per-call change limit.**
   (Refined in phase 3, item 11 below: only the dirty *active* contexts travel
   together; archived and deleted ones go first and may split.)
   The server keeps a tombstoned row's columns, so a pulled tombstone carries
   the data a client needs to bring the row back archived, and the client keeps
   those columns after the row is gone (`sync_tombstones`, migration `v6`): a
   task pulled later that still uses the project brings it back archived.
2. **Push before pull, and a reference to a row this device deleted but never
   pushed.** The client always pushes before it applies a pull, so its own
   tombstones reach the server first and come back with their columns. If the
   push was refused for **clock skew**, an apply that meets a pulled live row
   using such a row stops with "push first" and keeps the staged pages.
   Otherwise, and in particular when the account is **not entitled** to write
   (the owner's decision B2: reading never stops for a lapsed account), the
   apply goes ahead: a task that uses such a project (and only one whose
   tombstone is still dirty, never pushed) leaves the project and
   gets the line "Lekon took this task out of its project: the project was
   undone on this device before sync could share it." in its notes; a tag link
   to such a context is removed. Today only Undo of a quick capture command
   deletes a project, and nothing deletes a context.
3. **`meta` is a join on both sides:** the latest `updated_at`, the earliest
   `created_at` with its `source`, the later clock. So an Undo's restored older
   `updated_at` does not spread; other devices keep the later one.
4. **Tombstones are derived from clocks.** A row is deleted when its `deleted`
   clock is newer than every other group clock it has; the wire `deleted` flag
   is computed from that. A pushed tombstone carries only its `deleted` clock.
5. **`merged_into` pointing at a tombstoned task is cleared**, as Undo already
   does locally, by a `state` group write.
6. **Labels fold ASCII case only**, to match SQLite `NOCASE` and the local
   unique index; Postgres must do the same, not Unicode `lower()`.
7. **Timestamps travel as epoch seconds in JSON numbers, unchanged.** Phase 3
   stores them without rounding (`double precision`, not `timestamptz`), or
   Undo's exact `updated_at` check fails after a round trip.

Found while building it:

- **Migration `v6`.** `v5`'s update triggers compared text with the column's
  collation, so a case-only rename of a project title or context label
  (`NOCASE`) changed the row without stamping its group, and devices kept
  different spellings. `v6` recreates the update triggers with exact
  (`BINARY`) comparison (`v5` still creates its triggers exactly as shipped)
  and adds `sync_tombstones`, the last columns of projects and contexts a
  pulled tombstone removed.
- **Strict input.** Every pulled row is checked before it is staged (table,
  id parts, groups, fields, clocks, value kinds, whole rows, and the store's
  own CHECK and NOT NULL rules; the vectors' README lists them); a bad row
  refuses its page. Clocks parse strictly, and a pulled clock more than five
  minutes ahead of this device's wall clock is refused, so it can never become
  `last_hlc`. A device whose own clock is far behind therefore refuses pages
  until its clock is right; phase 5 shows that as the clock-skew state. A
  device also checks its own rows by the same rules before it pushes them, and
  keeps one that fails as a local error instead of sending it.
- **Local writes never depend on sync.** The trigger's `lekon_hlc` counts on
  from `last_hlc` as usual, but if that clock is unreadable or at the end of its
  range it stamps the wall clock instead of failing the write. The rule writes
  of an apply use the strict clock and fail the apply instead.
- **Push order.** A push lists rows parents first (projects, contexts, tasks,
  tag links, commitments), so a push split over several calls never leaves a
  child on the server without its parent.
- **A reference nobody has.** A pulled row that refers to a row in neither the
  local store nor the pull stops the apply with nothing changed.
- **Local-only rows.** Applying a pulled task tombstone also deletes the task's
  proposals and clears it from the capture journal, which are not synced; a
  pulled task change makes a pending proposal stale by the same rule as
  `persist`.

### Details settled when phase 3 was built (2026-12-03)

Agreed with the owner while `supabase/` was written. `supabase/README.md`
lists the refusal codes; `supabase/tests/run.sh` runs every check on the local
stack.

1. **Synced rows change only through `sync_push`.** The grants and RLS write
   policies of §2 stay (they are the second check on entitlement), and a guard
   trigger on every synced table and `sync_heads` refuses any insert, update or
   delete by the API roles (`anon`, `authenticated`) that is not made inside
   `sync_push`. `sync_push` sets a transaction-local marker
   (`set_config('lekon.sync_push', 'on', true)`) for the length of its own body
   and clears it before it returns, so a later statement in the same
   transaction cannot use it. No function the API exposes can set it; pgTAP and
   the API checks prove both. `sync_heads` and the rate counters are written
   only by helpers that run as their owner. The purge job, account deletion's
   cascade and the service role are not limited. The same holds through
   GraphQL (`pg_graphql`), which the API checks turn on locally; the hosted
   project keeps `pg_graphql` disabled anyway (Database → Extensions), since
   Lekon does not use it.
2. **`devices` is a plain table**, outside the sync protocol (its groups are not
   defined and the client's validation refuses unknown tables). The app reads
   and writes its own rows directly, and may delete them. A lapsed account
   keeps pulling, so it may still register and update its devices: only a cap
   of 20 devices per account and the field limits apply, not the plan. The cap
   never refuses: a device that registers again (an upsert of its own id) is
   left alone, and a new device at the cap replaces the one seen longest ago
   (one never seen first), so a fresh device id per sign-in never locks an
   account out. The device running Suggestions (`suggestions_on`) is never the
   one replaced.
3. **Clients purge `sync_tombstones`** past the same 180-day horizon. Migration
   `v7` adds `stored_at` (rows kept before `v7` count from the migration), and
   `SyncReplica.purgeTombstones()` removes the old ones; phase 5's sync loop
   calls it.
4. **A refusal refuses the whole call** and writes no synced row, so a refused
   parent never leaves its child on the server. Every check runs before
   anything is written: the input rules, field limits and clock skew of each
   change, then every merge in memory, the push block and the label check on
   the call's result; only a call that passes writes. A refusal is returned,
   not raised: the body is `{"error": {"code": ..., ...}}` with the HTTP status
   set through PostgREST's `response.status`, so the call commits and its rate
   count stays. `sync_push` runs under a 5-second statement timeout (a
   function setting PostgREST applies to the request). The error names the change precisely
   (its `index` in the call, `table`, `id`, and the `field` or `group` at
   fault), so phase 5 can hold back that row and send the rest. Codes:
   `not_signed_in`, `not_entitled`, `invalid_input`, `field_too_long`,
   `clock_skew`, `duplicate_label`, `too_large`, `too_many_changes`,
   `too_many_contexts`, `rate_limited` and `busy` (both with `retry_after`),
   `database_full`. Every answer and refusal carries the
   server's time (`server_time_ms`); phase 5 uses it to bound clock skew.
5. **The 450 MB push block** refuses a change that creates a row or makes a
   stored row's columns larger, whether the result is tombstoned or not (a
   tombstone carrying grown columns would otherwise let rows grow past the
   block). A tombstone that keeps its row's columns, and changes that shrink
   the columns or keep their size, pass.
6. **The purge** deletes rows whose tombstone is older than 180 days, and tag
   links with `present = false` older than 180 days, but keeps a tombstone that
   a live row still refers to (a project a live task uses, a context a present
   tag link uses, a task a live commitment, present tag link or merge refers
   to). `sync_heads.purged_seq` records the highest sequence removed, and a
   pull from a nonzero cursor below it, or past the account's `last_seq`,
   answers `resync_required`: the device pulls again from 0.
7. **Field limits count Unicode code points.** Besides §7's limits, `source`,
   `due_timezone`, `time_zone` and `due_day` are capped at 100.
8. **The SQL tests run `merge.json`, `invalid.json` and `hlc.json`**, and every
   `invalid.json` row through `sync_push` as well. `apply.json` is not run: the
   server runs no apply rules.
9. **Rate limits:** 500 changes a call besides active contexts, plus at most
   1,000 active contexts (item 11); 60 push and 120 pull calls a minute;
   20,000 changes a UTC day; 120 calls a minute refused as `busy` or
   `too_large`. A refused call counts, so failing calls cannot be repeated
   without limit. **No call waits for another call of the same account:**
   `sync_push` takes the account's push lock with `pg_try_advisory_xact_lock`,
   and the push and pull counter rows are taken with `NOWAIT`; while another
   call holds them, the call is refused at once as `busy` (429, `retry_after`
   1), committed and counted on a third counter row that is held only for an
   instant. So parallel calls from one account can never queue up to the
   statement timeout, roll back uncounted, or tie up connections other
   accounts need (the API checks run 40 parallel pushes: none waits, and
   another account's pulls take about a tenth of a second meanwhile; the check fails at 1 s). Two devices of one
   account that sync at the same moment get `busy` and retry a second later.
10. **No text holds U+0000.** Postgres text cannot store it, so a row with one
    could never be pushed and would hold up every push after it. The client
    refuses it in `SyncValidation` (its own rows before a push, and pulled
    rows), pinned by an `invalid.json` vector. `sync_push` takes its argument
    as `json` (PostgREST passes a lone unnamed json parameter the request body
    as is), so such a row reaches it and is refused with its index, table and
    id, rather than failing the whole request before it starts. The changes
    array is the request body; `{"changes": [...]}` is accepted too, but a
    U+0000 in that form cannot be traced to its row. PostgREST refuses an
    array body whose rows do not all have the same keys (`PGRST102`), so a
    client sends every row with `table`, `id`, `fields` and `clocks` (and
    `deleted` on all or none), as `SyncRow` encodes them. PostgREST passes any
    other body (a scalar) as an empty array; an empty call is refused as
    `invalid_input`.
11. **Every call is small and linear.** A call holds at most 4 MB of JSON
    (`too_large`), counted in the encoded bytes of the request body as sent
    (UTF-8, escapes as written), so phase 5 splits a push by the bytes it
    actually sends. It holds at most 500 changes besides active contexts and
    1,000 active contexts (`too_many_changes`), checked before any heavy work.
    An active context is a whole context row, not archived and not deleted:
    only those take part in label uniqueness, so only the dirty active
    contexts must travel in one call. Archived and deleted contexts count
    with the other changes, are sent before the active ones, and may split
    across calls (an archive never makes a duplicate). An account holds at
    most 1,000 active contexts (`too_many_contexts`); archived ones do not
    count, so a store with more than 1,000 contexts, most of them archived,
    still finishes its first sync. Contexts cannot be deleted in the app, but
    archiving one frees a place. **Phase 5 must explain the cap when it is
    hit:** "Sync can keep at most 1,000 active contexts. Archive the contexts
    you no longer use, and sync carries on." The same message applies when a
    Mac's own dirty active contexts pass 1,000 (`too_many_changes`). `sync_push` loads the rows a call `sync_push` loads the rows a call
    touches with one query per table, merges each row once over its changes,
    and writes with one statement per table, so the work grows linearly. On
    the local stack over HTTP, 500 new tasks with 1,000 new contexts take
    0.25 s, the same 1,500 rows edited 0.37 s, and a 4 MB call of 200 tasks
    with 20,000-character notes 0.21 s, against the 5-second timeout; the API
    checks fail above 2.5 s. A request far over 4 MB is stopped earlier by the
    hosted API gateway's own request body limit, before PostgREST reads it;
    the owner checks that limit when setting up the project (supabase/README.md).

### Details settled when phase 4 was built (2026-12-03)

Settled while Settings → Account was written; items 1 and 3 were chosen for
the owner by the coordinator of this work.

1. **No `supabase-swift`.** A small module of Lekon's own, `LekonAccount`,
   talks to Supabase Auth over `URLSession`: sign-up, password sign-in, the
   refresh grant, `PUT /user` for a new password, and `logout?scope=local`,
   plus the `id_token` grant the iPhone app will use for Sign in with Apple.
   It adds no dependency (the Swift SDK would bring about six packages for
   plain HTTP; phase 5's `sync_push` and `sync_pull` are plain POSTs too). It
   builds for iOS, so the iPhone app signs in with the same code. Its errors
   are typed (`AccountError`), so phase 5 can react to each one.
2. **Refresh.** Supabase rotates the refresh token on each use. Only one
   refresh runs at a time; a second caller waits for its result instead of
   spending the token again. Only a refusal of the token itself ends the
   session: a 400, 401 or 403 from the grant (such as
   `refresh_token_already_used`, `refresh_token_not_found` or
   `session_expired`). The session is removed from the Keychain and the state
   becomes signed out. Any other answer keeps the session to try again later:
   a rate limit (429), another 4xx (a proxy's 407, a timeout's 408, a 404 or
   409 from something in between), a server error (5xx), or no network. A refresh belongs to the session it started from: if a sign-in or
   sign-out replaced that session while it ran, its result is dropped and the
   current session wins (phase 5's loop refreshes in the background). A stored session is shown as signed in at
   launch without any call; it is refreshed only when a call needs it.
3. **The CAPTCHA on the local stack.** The local stack runs with CAPTCHA off.
   A **debug** build whose project URL is strictly loopback (`127.0.0.1`,
   `::1` or `localhost`) skips the Turnstile sheet; the skip is compiled only
   into debug builds, and a release build, or any other host, always shows
   the check. Debug builds may use plain `http` only to a loopback host.
4. **Configuration.** An official release reads `LekonSupabaseURL` and
   `LekonSupabasePublishableKey` from its `Info.plist` (written by
   `scripts/release.sh` in phase 6). A debug build reads
   `LEKON_SUPABASE_URL` and `LEKON_SUPABASE_ANON_KEY` from the environment
   first. With neither, Settings → Account says "Sync is available in
   official Lekon releases.", the app reads no Keychain item and makes no
   network call.
5. **The Keychain item** is a generic password, not synchronizable, under the
   service `<bundle id>.sync-session` (plus `.e2e.<instance>` for an e2e
   instance) with the project URL as the account, so a debug build on the
   local stack never touches a release build's session. On the Mac it lives in
   the login keychain, which never syncs to iCloud: the data protection
   keychain needs a provisioning-profile entitlement that ad hoc and
   Developer ID builds lack. On the iPhone it is
   `AfterFirstUnlockThisDeviceOnly`.
6. **Create account** needs the privacy notice (§8) and the two points above
   accepted with one checkbox, a password of at least 10 characters with
   a lowercase letter, an uppercase letter, a digit, and a symbol, and the
   password typed twice. The form is checked
   before the CAPTCHA, and the notice is checked again in `LekonAccount`
   before anything is sent.
7. **Sign-out** signs out first (revoking this session when the server can be
   reached; the Keychain item is removed either way), then: **Keep a copy**
   clears `account_id`, the pull cursor and any staged pull, and keeps every
   row and dirty clock for the next first sign-in. **Remove** is offered, and
   allowed, only when every row is already in the account: the file has an
   `account_id` and no dirty clock is left (`SyncReplica.removalRefusal()`).
   Otherwise the question offers only Keep and says why, because removing
   would leave the tasks only in a backup file. Until phase 5 sets
   `account_id` at first sign-in, Remove is never offered and Keep changes
   nothing. Remove writes `Lekon-before-sign-out-<UTC date and time>.sqlite`
   (`VACUUM INTO`, mode `0600`) beside the database, then, on the same
   connection, in one write transaction checks again that every row is in the
   account and that no other process committed since the copy
   (`PRAGMA data_version`), and empties the synced tables, proposals, the
   capture journal and the sync bookkeeping with `applying = 1` (no tombstones
   to push), under a fresh `device_id`. If another process (the MCP helper)
   wrote in between, the copy is discarded and the step runs again (three
   tries), so a write is never in neither the backup nor the store. Remove
   runs after the sign-out, so it cannot be offered again: if it fails, the
   file is detached as Keep does, and the message says the tasks stay here as
   a local copy that no longer belongs to the account. Keep and Remove run off
   the main actor, with progress shown, so the copy or a wait on another
   process's write lock never freezes the window.
8. **Settings → Account** is a tab of Settings titled "Account", with the
   section "Sync (beta)". Signed in, it says that syncing starts in a coming
   update, because the sync loop is phase 5. The privacy notice and the
   privacy and terms links show in every configured state. Account deletion
   arrives with its Edge Function in phase 6.
9. **No configured release before account deletion.** The privacy notice
   promises "Delete your account in Settings at any time". So no release may
   carry the project URL and key (phase 6's `scripts/release.sh` change)
   until the Delete account button and the `delete-account` Edge Function
   ship with or before it. Until then every shipped build is unconfigured and
   shows "Sync is available in official Lekon releases."

### Details settled when phase 5 was built (2026-12-03)

Settled while the sync loop was written (`LekonSyncEngine`, `SyncController`
in the app). The requirements carried in from the reviews of phases 2 to 4 are
items 3 to 9.

1. **A module of its own.** `LekonSyncEngine` holds what needs the network:
   `SupabaseSyncService` (`sync_push`, `sync_pull`, `devices` and
   `entitlements` over PostgREST with the session's token), `SyncBatches`
   and `SyncEngine`, one pass at a time. `LekonSync` stays free of the network.
   It builds for iOS.
2. **When passes run.** At launch, every 5 minutes while the app runs (no
   Realtime until phase 6), two seconds after a local change from any process
   (the app polls `sync_clocks` for dirty rows, so MCP writes go up too), on
   wake, and on Sync Now. A pass pushes everything, then pulls and applies. A
   debug build may set `LEKON_SYNC_POLL_SECONDS`.
3. **First sign-in** (§5) asks nothing when this Mac has no tasks, or when the
   account has none (one `sync_pull` of one row, before anything changes); it
   asks Merge or Use the account's tasks when both have tasks, and for a file
   of another account it offers Use this account's tasks, Add these tasks
   (confirmed on a second screen) or Cancel and Sign Out, which leaves the file
   as it is. `SyncReplica.adopt` writes `Lekon-before-sync-<UTC time>.sqlite`
   when the store has anything, rewrites ids that are not lowercase UUIDs,
   sets `account_id` and a fresh `device_id`, and for Merge stamps **every
   group of every live row**, a group with no clock yet included (a database
   from before `v5`). A clock more than five minutes past the wall clock
   (written while the clock ran fast) is replaced by a fresh one, only in the
   group that holds it (a group in range keeps its clock, so another device's
   newer edit to it still wins), and `last_hlc` moves back, or the server would refuse those rows for as long as
   the clock stays ahead. Use the account's tasks empties the store under
   `applying = 1` after the backup, retrying if another process wrote between
   the copy and the transaction, as Remove does.
4. **Clock skew is bounded by the server's time.** `stage` and the apply take
   `server_time_ms` from the pull answer as the bound for pulled clocks, so a
   Mac whose own clock is behind still applies what the server accepted. A
   push refused for `clock_skew` while this Mac's clock agrees with the
   server's restamps the unpushed clocks that run ahead and tries once more;
   otherwise the state is "This Mac's clock is wrong" (with how far, from the
   last answer), a soft state that retries with backoff and still pulls.
5. **A refused row holds back only itself.** `invalid_input` and
   `field_too_long` name the change; that row is held back (until it changes)
   with a sentence the user can act on, and so is every live row that refers
   to a held row the server has never seen (a task's project or `merged_into`,
   a tag link's task or context, a commitment's task), because another device
   would refuse the pull that brings the reference. A local row that
   `SyncValidation` refuses is held the same way. Settings lists what is held
   back. `too_many_contexts`, or more than 1,000 dirty active contexts, holds
   the active contexts with "Sync can keep at most 1,000 active contexts.
   Archive the contexts you no longer use, and sync carries on."
6. **Every refusal code** is handled: `busy` is retried within the pass after
   `retry_after` stretched by random jitter (×1 to ×3), up to four tries,
   because an account's devices sync at the same moment; then, like
   `rate_limited`, the pass waits `retry_after` plus jitter. `too_large` and
   `too_many_changes` split further (the batches already keep to 4 MB of
   encoded bytes, 500 changes besides active contexts and all dirty active
   contexts in one call, archived and deleted contexts first). `not_entitled`
   stops pushes and keeps pulling (B2); the lapsed state reads the plan's
   `source` once to say whether the beta or a subscription ended. A lapsed
   Mac no longer syncs after local edits (its pushes would be refused); its
   pulls keep the normal schedule, and Sync Now still runs a pass. `database_full` stops
   pushes and keeps pulling (`LastPush.refusedDatabaseFull` behaves as
   `refused_not_entitled` in the rules). `duplicate_label` pulls, applies the
   dedupe and pushes again in the same pass. `rate_limited` and `busy` from a
   pull wait their `retry_after` the same way. `not_signed_in` or a 401
   refreshes the session once; a 401 again with the fresh token is a server
   problem that waits at least a minute and keeps the session. Only a refused
   refresh token (which `AccountSession` removes) signs the Mac out, keeping
   the file attached to its account, and the loop ends only when the stored
   session is really gone, so it can never restart at once in a loop. Offline and server errors back off from 15
   seconds to 15 minutes with jitter; a paused project (HTTP 540) shows "Sync
   server is asleep".
7. **A push that failed for a passing reason skips the pull** (busy, rate
   limited, offline): applying before this Mac's own tombstones are up can
   cost a reference (§3, rule 2). A push refused for good (not entitled, full,
   clock skew) still pulls.
8. **Stuck apply recovery.** An apply (or a staged page) that fails clears
   the staged rows and pulls the whole account again from cursor 0. If that
   fails too, Settings shows a lasting error ("Sync stopped") and no pass runs
   until Sync Now. `resync_required` resets the cursor and pulls from 0; twice
   in a row is the same lasting error.
9. **Local writes are never blocked by sync.** Passes run off the main actor
   and touch the store only through `SyncReplica`'s short transactions; a
   write made during a pass is pushed by the next one. A pass that pulled
   nothing does not apply at all. An apply computes its merge on a read
   snapshot and takes the write lock only to check that no local write came
   in meanwhile (`last_hlc` and the staged rows are unchanged) and to write the
   rows that differ; if one came in, it computes again, and after ten tries
   the staged rows wait for the next pass (a test holds a capture during an
   apply on 5,000 tasks under a quarter of a second). No configured release
   ships before phase 6 (§3, phase 4 item 9): the release build still reads
   the project only from an `Info.plist` that `scripts/release.sh` does not
   write yet.
10. **Suggestions on one Mac** (§5). Each pass (at most hourly, and right
    after Suggestions changes here) registers this Mac in `devices` (its
    `device_id`, the computer name, whether Suggestions is on, `last_seen_at`).
    Turning Suggestions on while another Mac seen in the last 30 days has
    them asks "Suggestions is on for <name>. Move it to this Mac?"; moving
    switches the other row off, and that Mac turns its Suggestions off at its
    next check and says so. Offline or signed out, nothing blocks: the claim
    is kept and sent later. Sign-out deletes this Mac's row.
11. **Numbers leave the server exactly.** Supabase's Postgres runs with
    `extra_float_digits = 0`, so `sync_pull` printed doubles with 15
    significant digits and a round trip changed `updated_at` (found by the
    engine against the local stack: Undo refused after a sync). Migration
    `20261203000500_sync_exact_numbers.sql` sets `extra_float_digits = 1` on
    both RPCs and on the database. A later `create or replace` of either RPC
    must repeat the setting; `07_numbers.test.sql` fails if it is lost, and
    the API checks pin the round trip.
12. **E2E instances keep the session in memory.** A debug e2e instance does
    not write the login keychain, because each run is a new ad hoc build that
    the keychain would ask the person at the Mac about.

### Details settled when phase 6 was built (2026-12-04)

Settled while the Realtime poke, account deletion, the release configuration and
the backups were written. The runbook is [SYNC_OPERATIONS.md](../SYNC_OPERATIONS.md).

1. **The poke** (`RealtimePoke` in `LekonSyncEngine`): Phoenix channels over a
   WebSocket to `/realtime/v1/websocket`, joining Postgres changes of
   `sync_heads` (event `UPDATE`, filter `user_id=eq.<own id>`) with the
   session's access token, a heartbeat every 25 seconds, the new token sent on
   the channel when the session refreshes, and a reconnect with a fresh token
   after any close, refusal or 60 seconds of silence (backoff 1 s doubling to
   60 s, with jitter). The channel counts as subscribed only when Realtime
   confirms the Postgres subscription (`system`, `postgres_changes`, `ok`), and
   every (re)subscription runs one pass to catch up on what came before it.
2. **A poke runs a pass after a random 0.5 to 3 seconds**, because an
   account's devices are poked by the same change at the same moment and the
   server answers `busy` to their concurrent calls. A poke whose `last_seq` is
   not past this Mac's pull cursor (its own push, or a change it already
   pulled) is ignored. Pokes respect the backoff of `busy`, rate limits and
   errors.
3. **Polling stays the fallback**: every 15 minutes while the poke is
   subscribed, every 5 minutes while it is not, and at launch, on wake, after
   local changes and on Sync Now as before. A lapsed account stops the poke with
   polling (§9) and starts it again after a pass that is not refused.
4. **Realtime publishes no deletes.** Realtime checks RLS for inserts and
   updates, but sends every delete to every subscriber of the table (it cannot
   check a row that is gone). Deleting an account deletes its `sync_heads`
   row, so any client subscribed to deletes would have learned the user id of
   every deleted account; the live isolation test found it. Migration
   `20261204000100_sync_realtime_no_deletes.sql` sets the publication to
   `insert, update` (only `sync_heads` is in it), and
   `09_realtime.test.sql` fails if that changes. The live tests
   (`LocalStackRealtimeTests`) prove through the real Realtime server that a
   device hears only its own account's row, whether it asks for its own row,
   another account's row by name, or every row, and that nobody hears of a
   deleted account.
5. **Deletion re-checks the password on the server.** The app signs in again
   with the password (and the CAPTCHA) and calls `delete-account` with that new
   session; the function asks Supabase Auth whose token it is and requires a
   password sign-in in the last five minutes (the token's `amr` claim), so a
   stolen long-lived session alone cannot delete an account. It deletes the
   user (hard delete) with the service role. The gateway's JWT check is off for
   the function (`verify_jwt = false`, deployed with `--no-verify-jwt`),
   because Supabase's newer signing keys are not checked there and the
   function checks every token itself.
6. **After deletion the Mac keeps a detached local copy** (the coordinator's
   instruction for this phase): no Keep-or-Remove question, since nothing of
   the account is left to remove from, and the tasks stay usable at once.
   The account's **other devices** keep an access token that is valid for up
   to an hour; every call they make is refused as `not_signed_in` (migration
   `20261204000200_sync_deleted_account.sql`, instead of `not_entitled`, which
   would say the beta ended), their refresh is refused, and they show signed
   out at their next pass, keeping their copies attached to the deleted
   account (signing in to another account later asks, §5). Nothing they send
   can bring a row back: every row references `auth.users`.
7. **Release configuration**: `LEKON_RELEASE_CONFIG` names a file outside the
   repository (`~/Library/Application Support/Lekon Release/release.conf`)
   with exactly `LEKON_SUPABASE_URL` and `LEKON_SUPABASE_PUBLISHABLE_KEY`.
   `scripts/release_sync.py` refuses anything else, a file inside the
   repository, and any key that is not publishable. A dry run without it builds
   local-only; a real release without it stops, unless
   `LEKON_RELEASE_LOCAL_ONLY=1` ships without sync on purpose. Every build is
   scanned for secrets before signing and again in the disk image (the service
   role key and secret keys, database passwords and connection strings, the
   Turnstile secret, private keys, and the exact database password from the
   owner's keychain); a local-only build also must hold no project URL or key.
   Phase 4's item 9 is met: the Delete account button ships with the
   configuration.
8. **Backups** (`scripts/supabase-backup.sh`, `scripts/supabase-restore-test.sh`):
   the dumps are written with the password in `PGPASSWORD`, never in a URL or
   an argument, with a manifest of the database size and every table's row
   count. A dump does not carry the trigger on `auth.users` that gives new
   accounts their entitlement and sync head, the publication setting, the
   database's `extra_float_digits` or the purge job: without the trigger every
   new sign-up after a restore would be refused as `not_entitled` (the restore
   test found it). `supabase/restore/after-restore.sql` puts them back, and the
   restore test runs the whole pgTAP suite on the restored database. Storage's
   tables are left out of a restore only when the dump holds no Storage rows.
9. **Anonymous Realtime subscribers hear nothing.** Anyone has the
   publishable key, so anyone can join Postgres changes of `sync_heads` as
   `anon`. Without select on the table, Realtime could not check RLS for anon
   and sent every account's change to it as an empty event with an error: when
   any account synced, and at the cost of the free Realtime quota (found by the
   review of PR 29). Migration `20261204000300_sync_realtime_anon.sql` grants
   anon select with no policy, so RLS shows anon no row and Realtime sends it
   nothing; `09_realtime.test.sql` and an anonymous subscriber in the live
   tests pin it. anon still reads no row through the API.
10. **Deletion also removes the audit log, and leaves a ledger.** Supabase
    Auth's `auth.audit_log_entries` keeps the email and IP address of every
    sign-up, sign-in and refresh, with no foreign key to the user. A trigger on
    `auth.users` (migration `20261204000600_sync_account_deletion.sql`)
    deletes the account's entries in the same transaction as the user, for the
    function and the dashboard alike; best effort, so a change to Supabase's
    table can never block a deletion. The same trigger records the deletion in
    `private.deleted_accounts` (user id and time only, kept a year), which a
    restore uses to delete again accounts deleted after the dump
    (`scripts/supabase-deleted-ledger.sh`); the restore check proves it. Since
    GoTrue adds an audit row for every hourly token refresh, a daily job
    (`20261204000500_sync_auth_history_retention.sql`) keeps the audit log 30
    days, or 100 accounts with two Macs always on would pass the 400 MB
    sign-up stop in about four months.
11. **The secret scan reads inside files**: every member of a zip archive (the
    `.mcpb` is deflated, so its raw bytes hide everything), down to three
    levels, and text stored as UTF-16 in either byte order and alignment.
12. **Backups**: the encryption check runs `hdiutil isencrypted` on the image
    before it is opened (the mounted volume of an AES-256 sparse bundle reports
    itself as not encrypted, so the first version refused every backup); a dump
    is written into a hidden partial folder and renamed only when complete.
13. **The phase 5 review's two follow-ups are fixed.** `ApplyBusy` (local
   writes kept landing while a pull was applied) now waits 5 to 10 seconds
   (`Wait.localChanges`) and does not grow the failure backoff, which under
   continuous local edits had reached 15 minutes. And when the engine reports
   the session over while the Keychain still holds one (a sign-in replaced it
   mid-pass), Settings shows "Waiting to retry" instead of "Signed out" while
   the loop waits its minute. Sync Now goes through the same check, so neither
   ever publishes "Signed out" for a moment while the Keychain holds a session.
   A poke stop right after its start waits for the start, so a sign-out can
   never leave the poke running.

## 4. Accounts and sign-in

Owner's decisions (2026-12-03): sign-up is **open to anyone, behind a
CAPTCHA**; sign-in is **email and password**; Supabase's **Confirm email is
off**, so the project sends no auth email and needs no custom SMTP at first;
password reset by email waits for a custom SMTP provider; Sign in with Apple
comes with the iPhone app.

### Supabase settings

| Setting | Value | Why |
| --- | --- | --- |
| Email provider | on | Email and password |
| Confirm email | **off** | No email is sent, so the built-in sender's limits never matter. A new account is signed in at once |
| Secure password change | **off** | When on, it emails a reauthentication code |
| Minimum password length | 10, lowercase, uppercase letters, digits and symbols | Free plan setting |
| Leaked password protection | off on free; **on when moving to Pro** | It is a Pro plan feature |
| CAPTCHA (Bot and Abuse Protection) | **Cloudflare Turnstile** | See §7 |
| Before User Created hook | Postgres function, on | Refuses sign-ups when the database is near full (§7) |
| Anonymous sign-ins, phone, OAuth providers | off | Not used until the iPhone app adds Apple |
| Auth rate limits | tightened (§7) | |

### Sign-up and sign-in in the app

Settings → Account shows **Create account** and **Sign in**, both with email
and password. Before either call, Lekon shows the Turnstile check in a small
sheet (§7) and passes its token as `captchaToken`; with CAPTCHA on, Supabase
requires a token for sign-up, password sign-in, and password recovery, but not
for refreshing a session, so a signed-in Mac never sees the check again.

Create account also shows, and asks the user to accept:

- the privacy notice (§8),
- "There is no password reset yet. Keep this password in a password manager,"
- "Lekon does not check that this email address is yours yet; it is your
  sign-in name."

With Confirm email off, an email address is a login name, not a verified
contact: anyone can register any address, and an existing address answers
"already registered". Both are accepted for now and fixed when email
confirmation arrives with SMTP.

The app never stores the password. Lekon's own `LekonAccount` module (not
`supabase-swift`; see "Details settled when phase 4 was built") stores the
session (access and refresh token) in the Keychain, this device only, and
refreshes it. Only the app process signs in and talks to the network. The MCP
helper never reads the Keychain item and never opens a connection: sync is the
app's job, and a write the helper makes while the app is closed waits in
`sync_clocks` until the app runs. Decision 0010's rule that Lekon never
touches the *agent vendor's* credentials is unaffected: these are Lekon's own
account tokens.

### If Confirm email is turned on

The hosted project keeps Confirm email off (it was on briefly in 2026-12). The
app handles both settings without a new build; if it is turned on again, the
sign-up point above about the email address must change with it:

- **Create account** with Confirm email on answers with the new user and no
  session. That is not an error: Settings → Account shows "Check your email:
  we sent a confirmation link to <email>. Click it, then sign in.", switches
  the form to Sign in with the address filled in, and offers **Resend email**
  (`POST /auth/v1/resend`, type `signup`, behind the Turnstile check). With
  Confirm email off a session comes back and the account is signed in at once,
  as before.
- **Sign in** before the link is followed fails with `email_not_confirmed`;
  the app says "Confirm your email first…" in the same calm box, with Resend
  email.
- GoTrue answers a sign-up for an address that already has a confirmed account
  the same way (a user, no session) and sends nothing, so the app cannot say
  "already registered" any more.

### Until there is a password reset

No auth email can be sent, so "Forgot password?" is not offered. What a user
does instead:

1. **Still signed in on any device** (the common case: sessions do not expire
   on their own): Settings → Account → **Set a new password**. Lekon first
   asks macOS to confirm the person at the Mac (Touch ID or the Mac login
   password, through `LocalAuthentication`), then calls `updateUser(password:)`.
   The old password is not asked, because the user who needs this has
   forgotten it; the Mac's own login check stands in for it (owner's
   decision). Supabase's "require current password" option stays off for
   this. Every other device stays signed in.
2. **Signed out everywhere and the password is lost:** the account cannot be
   recovered, and the owner does not reset passwords on request, because
   without email there is no way to check who is asking. The tasks are not
   lost: every Mac that was signed in kept a full copy (sign-out keeps it by
   default, §5). The user creates a new account on that Mac; first sign-in
   adds this Mac's copy to it. The old account stays on the server, untouched:
   accounts are never deleted automatically (owner's decision, §7).
3. **When custom SMTP is added** (for example Resend): turn on password
   recovery (`resetPasswordForEmail`, CAPTCHA-protected) with a 6-digit
   recovery code typed into the app, so no URL scheme is needed; turn on
   Confirm email for new sign-ups; ask existing accounts to confirm their
   address at their next sign-in, without blocking sync (owner's decision).
   These become a later phase.

### Sign-out

The session is revoked (`signOut(scope: .local)`) and deleted from the
Keychain, the sync loop stops, and Lekon **asks each time**:

- **Keep a copy on this Mac** (default). The file is detached: `account_id`
  is cleared, so the Mac is local-only, and the next sign-in is a first
  sign-in.
- **Remove from this Mac.** A backup is written first (`VACUUM INTO`), then
  the store is emptied. Offered only when every row is already in the account
  (§3, "Details settled when phase 4 was built", item 7).

Signed out — the default, and forever for anyone who never signs in — Lekon is
exactly today's app: no network call, no account UI beyond a "Sign in to sync"
row in Settings.

### Turning sync off

Settings → Account → **Sync this Mac** turns sync off and on without signing
out (added 2026-12-08). It is one key, `syncEnabled`, in the app's preferences
(`UserDefaults`, the same store as every other setting; an e2e instance's own
suite). The key is absent until the switch is first used, and absent means on,
so nothing changes for anyone who never touches it. `defaults write
app.lekon.mac syncEnabled -bool false` turns it off from Terminal; the app
observes the key and follows a change from another process while it runs.

- **Off** stops the sync loop, the Realtime poke, the device check and every
  call to the sync server, and clears the status. The session stays in the
  Keychain and the file stays attached to its account (`account_id` and the
  pull cursor are kept). Local edits keep stamping `sync_clocks` as usual, so
  they wait as pending. A first sign-in question that was showing goes away,
  with nothing decided. Settings shows the account with "Signed in, sync off"
  and Sign Out, Set a New Password and Delete Account, which still call the
  server, because the person asked for them; the Sync section and Sync Now are
  hidden.
- **A pass already running** when sync goes off makes no further call: every
  call goes through a gate (`SyncGate`) that `stop()` closes, because the
  engine runs its pass in a task of its own that stopping the loop does not
  reach. The gate is asked before every HTTP attempt
  (`SupabaseSyncService.admit`), so a token refresh, the second try after a
  refused token and a device row's add after its update are stopped too. A
  request already sent finishes and its answer is acknowledged; a
  change made after the switch went off stays on this Mac, and a staged pull
  waits for the next pass, as after any failed call.
- **Stopping during first sign-in's check or join** (sync off, or Delete
  Account, which stops sync first) clears that step instead of leaving
  "Checking your account…" behind; when sync starts again, first sign-in
  checks again, after an adoption already under way has finished.
- **Sign-out, deletion and first sign-in's Cancel** start nothing until they
  are done: turning sync on meanwhile (in Settings or with `defaults write`)
  is saved, and the loop starts at the next start of sync for an account
  still signed in (a failed deletion, or the next launch).
- **On** again runs `signedIn` as at launch: the loop starts and its first pass
  pushes what changed here and pulls what changed elsewhere, with the usual
  merge rules (§3). A first sign-in question that was dismissed by turning sync
  off is asked again. A session the server ended meanwhile shows signed out at
  that first pass, as after any long sleep.
- **Signed out and off**, Settings shows only the switch, a sentence and the
  privacy notice, with no sign-in form; Lekon makes no network call, as when
  signed out with sync on.
- **A build with no sync server** shows no switch: "Sync is available in
  official Lekon releases." is unchanged.
- The MCP helper never syncs, so the switch does not concern it.

### Account deletion

Settings → Account → **Delete account** asks for the password, a confirmation
and a Turnstile check, then calls a Supabase Edge Function `delete-account`.
The function verifies the caller's JWT and calls `auth.admin.deleteUser(uid)` with the
service role key, which exists only in the Edge Function's environment.
`on delete cascade` removes every synced row and the user's `sync_heads`.
The tasks on the Mac stay as a detached local copy (phase 6, below). No backups
are kept for now (§6), so nothing of a deleted account remains on the server. The
iPhone app will need the same button (App Store rule 5.1.1(v)).

### Sign in with Apple

Not on the Mac for now: Lekon ships outside the Mac App Store with Developer
ID, and Apple supports the Sign in with Apple capability only for Mac App
Store distribution. It arrives with the iPhone app, where it is native
(`signInWithIdToken`, no rotating secret). An existing email account links an
Apple identity through Supabase identity linking.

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
5. If the file still belongs to a *different* account (`account_id` set and
   not this user, for example a session that ended without a sign-out), Lekon
   never merges silently. It offers "Use this account's data", "Add these
   tasks to this account" (named as tasks from another account, confirmed
   separately — the password-lost path in §4 needs it), or Cancel.

A second Mac signing in to the same account is the same flow. Each device has
its own `device_id` in the HLC and its own cursor. The MCP helper on each Mac
keeps writing its own local file; its writes sync through that Mac's app.

### Suggestions on one Mac

Owner's decision: proposals stay per device, and Suggestions runs on one Mac
only. The Suggestions switch stays a per-Mac setting, and a small synced
`devices` table (`device_id`, a name such as "MacBook Air", `suggestions_on`,
`last_seen_at`) lets the app enforce "one Mac": turning Suggestions on asks
"Suggestions is on for MacBook Air. Move it to this Mac?", and moving it
switches the other Mac's row off, which that Mac obeys at its next pull. A
device not seen for 30 days does not block. That Mac proposes for every inbox
item, including items captured on other devices, and its proposals show only
on that Mac. Accepting one files the task, which syncs like any other edit.

## 6. Supabase plan, region, backups

The project is in **Seoul (`ap-northeast-2`)**, chosen by the owner; a region
cannot be changed after creation. It starts on the **free plan** and moves to
**Pro** when the signals below appear.

Free plan numbers checked 2026-12-03 against Supabase's pricing and docs pages
and recent summaries; recheck before launch.

| Limit | Free plan | What it means for Lekon |
| --- | --- | --- |
| Database | 500 MB per project | Field limits, rate limits, a sign-up stop and a push block protect it (§7); there is no per-user quota. A task with clocks is ~1 KB with indexes. Tombstones older than 180 days are purged by `pg_cron`; a device whose cursor is older than the purge horizon does a full resync. |
| Egress | 5 GB / month | An empty pull is under 1 KB. Pulls happen on Realtime pokes, on wake, and every 15 minutes as a fallback: 100 users × 2 devices × ~100 calls/day ≈ 20 MB/day. |
| Pausing | Paused after 7 days of low activity | Active users keep it awake. When paused, sync fails and the app says "Sync server is asleep" and keeps working; the owner restores the project from the dashboard. No keep-alive pinger is shipped. |
| Auth users | 50,000 MAU | Not a constraint. |
| Projects | 2 active free projects per account | One for production. Tests use the local Supabase CLI stack, not a second hosted project. |
| Backups | None (no daily backup, no point-in-time recovery) | None: the owner's routine below is not run for now. Every signed-in device holds a full copy. |
| Email | Built-in sender: team members only, about 2 per hour | Unused: Confirm email and secure password change are off, so no auth email is sent. |
| Leaked password protection | Pro only | Turned on with Pro. |
| Realtime | Concurrent connection and message caps | One tiny message per push; watched as a Pro signal. |

### The owner's backup routine while on free

> **Not run for now.** The owner decided on 2026-12-07 not to run the weekly
> backup, so the hosted project has no backups (the free plan keeps none). The
> app no longer mentions backups. The routine below is kept as reference for if
> it is turned on later; turning it on means putting the retention sentence
> back into the privacy notice (§8) and the delete-account text.

- **Weekly**, a launchd job on the owner's Mac runs `supabase db dump` three
  times against the production database: roles (`--role-only`), schema, and
  data (`--data-only`), as Supabase's backup guide describes. The database
  password is read from the owner's login Keychain at run time; it is never in
  the repository, CI, or a script file.
- The dumps hold every user's tasks in plaintext, so they are written only to
  an encrypted APFS disk image (or volume), never to the repository, and to
  cloud storage only inside that encrypted image.
- **Keep** 8 weekly and 3 monthly dumps; delete older ones. So a deleted
  account's data is gone from backups within about three months, which the
  privacy notice would then need to say again.
- **Quarterly**, restore the latest dump into a local `supabase start` stack and
  run the isolation tests against it, so a backup is known to restore.
- A failed dump (for example because the project paused) raises a macOS
  notification; the owner checks the dashboard.

### Signals to move to Pro ($25/month)

Move when any one of these holds; the owner checks them monthly in the
dashboard (and the weekly dump job prints the database size):

- Database size passes **300 MB** (60 % of 500 MB), or the 400 MB sign-up
  stop in §7 refused anyone.
- Egress passes **3 GB** in a month (60 %).
- Around **100 monthly active users**, or people the owner does not know
  personally rely on it daily: no backups and pausing become an unfair risk.
- Realtime connections approach the free cap, or auth abuse needs leaked
  password protection or longer-lived controls only Pro has.
- Any restore from the weekly dump was needed, or any data was lost.

Once Lekon Pro subscriptions exist (§9), their revenue pays for Supabase Pro.

On Pro: daily backups replace the dump routine (keep one monthly dump as a
second copy), leaked password protection goes on, and the 400 MB and 450 MB
stops move up with the larger disk.

## 7. Open sign-up: abuse and safety

Open sign-up with plaintext data means strangers can create accounts and store
text in the owner's project. These measures keep one user from hurting the
service or other users.

### CAPTCHA: Cloudflare Turnstile

| | Cloudflare Turnstile | hCaptcha |
| --- | --- | --- |
| Cost | Free | Free tier |
| User friction | Usually invisible, no puzzles | Often an image puzzle |
| Privacy | No ad tracking; Cloudflare states it does not use the data for ads | Business model includes data labelling |
| Supabase support | Yes | Yes |

**Turnstile.** A native app has no web page for the widget, so a tiny static
page holding only the Turnstile widget is served from the owner's site,
`psycoder.dev` (owner's decision; see "The pages on psycoder.dev" below). The
app opens it in a `WKWebView` sheet; the page posts the token back through a
`WKScriptMessageHandler`; the app passes it to Supabase. The Turnstile site
key is public and sits in that page; the secret key goes only into Supabase's
dashboard. Tokens are single use and expire in five minutes, so the check runs
just before the auth call. The same page serves the iPhone and Windows apps
later.

### The pages on psycoder.dev

The owner's site is the repository `psycoder-sup/psycoder-home`: Astro, built
to `dist/` and served as static assets by Cloudflare Workers Builds on every
merge to its main branch (`wrangler.jsonc`, `site: 'https://psycoder.dev'`).
Phase 4 opened a PR there (`psycoder-sup/psycoder-home#6`) with:

- `public/lekon/turnstile.html`, served at `https://psycoder.dev/lekon/turnstile`
  (Workers static assets redirect the `.html` address there with a 307, so the
  app loads and checks the address without `.html`).
  Plain HTML, not an Astro page, so it carries none of the site's layout or any
  other script. It loads only `https://challenges.cloudflare.com/turnstile/v0/api.js`,
  renders the widget with Lekon's site key, and on success calls
  `window.webkit.messageHandlers.lekonTurnstile.postMessage({token})`; on
  failure it posts `{error}` with one of `expired`, `timeout`, `failed` (with
  Turnstile's `code`), `unavailable` or `not-configured`, and does not retry by
  itself, so the app offers Try Again (except for `not-configured`). Outside the app
  (no `window.webkit`) it shows "Open this from Lekon" and nothing else.
- `public/_headers` rules for the page: a Content Security
  Policy allowing scripts and frames only from `challenges.cloudflare.com`,
  `frame-ancestors 'none'`, `Referrer-Policy: no-referrer`, and
  `Cache-Control: no-store`. Workers static assets honour a `_headers` file;
  confirm in that phase.
- `src/pages/lekon/privacy.astro` and `src/pages/lekon/terms.astro`, the
  privacy policy and terms (§8), in the site's normal layout, linked from
  Lekon's Settings → Account and from the Create account sheet.
- In the Cloudflare dashboard (owner): a Turnstile widget with hostname
  `psycoder.dev`, mode "Managed", whose site key goes in the page and whose
  secret key goes in Supabase → Authentication → Bot and Abuse Protection.

The app loads the page only from that exact `https://` URL, compiled in, and
accepts messages only from the page's main frame while the web view's URL is
that page. Its main frame never navigates elsewhere; only the Turnstile frame
from `challenges.cloudflare.com` may load, and a link the person clicks opens
in their browser. The web view keeps no website data.

### Rate limits

- **Auth** (Authentication → Rate Limits): sign-ups and password sign-ins
  about 10 per 5 minutes per IP; token refreshes left at the default. CAPTCHA
  already gates sign-up and sign-in.
- **Sync**, enforced inside `sync_push` and `sync_pull` using the user's
  counter row in `private.sync_counters` (locked per user, so no new service
  is needed; kept out of `sync_heads` so counting never pokes Realtime): at most 500 changes per push call, 60 push calls and
  120 pull calls per minute, and 20,000 changes per day. Over a limit the call
  fails with a "slow down" error that carries a retry-after; the app backs off.
  Normal use is far below all of them.

### Size limits

Owner's decision: **no per-user quota.** The 500 MB is protected by limits on
each field, the rate limits above, and two global stops.

- Field limits: title ≤ 1,000 characters, notes ≤ 20,000, `waiting_on` ≤ 500,
  labels ≤ 100. Over a limit, the change is refused, never truncated, and the
  app keeps it locally and says so.
- **Global cap:** the Before User Created hook refuses new sign-ups once
  `pg_database_size()` passes **400 MB**, with "Lekon is not taking new
  accounts right now." Existing users keep syncing. At 450 MB `sync_push`
  refuses changes that add data, so the database never reaches the 500 MB
  limit, where Supabase can stop the database from accepting writes for
  everyone.

Without a quota, one account could fill the shared database: the sync rate
limits bound how fast (20,000 changes a day of at most ~21 KB each), not how
far, so a determined user could reach the 450 MB block within a day and stop
growth for everyone. Owner's decision: there is **no storage monitoring
policy** (no largest-accounts job, no per-account warning, no beta sign-up
cap). The defence is the 450 MB push block, which protects existing data, and
deleting an abusive account if it is noticed (below); the database size is
also one of the Pro signals in §6.

### Inactive and abusive accounts

- **Inactive accounts are left alone** (owner's decision): no automatic
  deletion, whatever their age. They cost a little space; the Pro signals in
  §6 cover the day that matters.
- The terms (§8) forbid storing anything but the user's own
  tasks and say the owner may delete an account that abuses the service. The
  owner deletes one from the dashboard (Authentication → Users → Delete);
  `on delete cascade` removes its rows.
- No content scanning: the owner does not read users' tasks to police them.
  Abuse is noticed through size, rate, and reports.

## 8. Security and privacy

### Privacy notice

Owner's decision: data is stored in plaintext, with a plain notice; no
end-to-end encryption for now. Shown on Create account (must be accepted) and
always in Settings → Account:

> **Before you turn on sync**
> Your tasks, projects and contexts are copied to a server run by Lekon's
> developer, on Supabase in Seoul, South Korea, so your other devices can get
> them. They are encrypted on the way and on the server's disks, but they are
> **not end-to-end encrypted: Lekon's developer can read them.** They are used
> only to sync your devices: never sold, shared, analysed, or used to train AI.
> Delete your account in Settings at any time to remove your data from the
> server. Without sync, nothing leaves this Mac.
> Sync is in **beta**: free while the beta lasts, and it may change or stop.
> Your tasks on this Mac keep working whatever happens to sync.

### Privacy policy and terms

Owner's decision: a privacy policy page and a terms page, at
`https://psycoder.dev/lekon/privacy` and `https://psycoder.dev/lekon/terms`
(§7), with a dedicated contact email for deletion requests, questions and
abuse reports. The owner has chosen the address. It is deliberately **not** in
this design or anywhere in this repository: it appears only on the live
privacy and terms pages.

- **Privacy policy:** the notice above in full: items collected (email,
  password hash kept by Supabase, synced tables, sign-in times and IP addresses
  in Supabase's auth logs, the Turnstile check run by Cloudflare), purpose
  (sync only), where (Supabase, Seoul), who can read it (the developer),
  retention (until the user deletes the account; no backups are kept, see
  §6; inactive accounts are kept), how to delete (in the app, or by writing to the
  contact address), and the contact. Korea's personal information law likely
  applies to a service offered to people in Korea; this design is not legal
  advice.
- **Terms:** the account is for the user's own tasks; no illegal content, no
  use as file storage, no automated abuse; the developer may delete an account
  that abuses the service; the service is free, offered as is, may pause or
  end, and the local copy on the user's devices is theirs. Sync is a
  **beta**, free during the beta, and may later become part of a paid Lekon
  Pro subscription with notice (§9); the local app stays free.
- Both pages say "Sync (beta)" in their title while the beta runs.

### Isolation and data handling

- **Isolation tests (pgTAP)** run against the local Supabase stack in CI: user
  A cannot select, insert, update or pull user B's rows by any route
  (PostgREST tables, `sync_push` with B's ids, `sync_pull`, Realtime
  subscription to B's `sync_heads`, by any filter, and no delete reaches
  anyone, phase 6); `anon` can do nothing; a push with
  `user_id` set to someone else is refused; field limits, rate limits and
  the 400 MB and 450 MB stops hold;
  deleting a user removes all their rows.
- **In transit:** HTTPS only (Supabase enforces TLS); no plain-HTTP fallback.
- **At rest:** Supabase encrypts storage at rest. Task text is plaintext to
  Postgres and to the project owner, as the notice says. Field groups stay the
  unit of merge, so end-to-end encryption can be added later without changing
  the protocol: the server compares only clocks. Decision 0008 stays open.
- **Local file:** unchanged (folder `0700`). The Keychain holds the session,
  never SQLite (0006).
- **What leaves the device:** with sync off, nothing new. With sync on, only the
  synced tables, to the user's own account, over the two RPCs and the Realtime
  socket, plus the Turnstile check when signing up or in. No analytics, no
  crash reports with task text, no sync logs with task text (logs carry counts
  and ids).
- **AI engine and MCP:** unchanged. The agent still runs with no tools and no
  MCP server and never sees the Supabase session; the MCP helper never opens a
  network connection. Neither gains a route to the network through sync.
- **Keys:** see "Open source and secrets" below.
- **Review gate:** `REVIEW.md` failure mode 6 is amended in the same PR that
  accepts 0012: sync to the user's own account through the app is allowed; a
  change that replaces local SQLite as the working store, sends data anywhere
  else, gives the MCP helper or the agent network or session access, ships a
  service role key, commits any secret, the project URL or the publishable
  key, or weakens RLS, entitlement checks, the size and rate limits or
  CAPTCHA, is bad.

### Open source and secrets

Owner's decision. Lekon is open source, and the sync stays inspectable:

- **Public in this repository:** the sync code (`LekonSync`, the store
  triggers), every SQL migration in `supabase/`, the RLS policies, the
  entitlement checks, `sync_push` and `sync_pull`, the Edge Functions' source,
  the test vectors and pgTAP tests, and the backup script (without
  credentials). Anyone can read exactly what the server does with their data.
- **Never in the repository** (nor in CI logs, issues or PRs): the service
  role key (Supabase Edge Function secrets only), the database password (the
  owner's Keychain only), the Turnstile secret key (Supabase auth settings
  only), payment provider keys and webhook secrets (Edge Function secrets
  only, §9), and backup credentials and dumps (the owner's Keychain and
  encrypted disk image).
- **Not committed either, though not secret:** the production project URL and
  its publishable (anon) key. `scripts/release.sh` injects them into
  `Info.plist` only for **official release builds**, from the maintainer's
  private configuration outside the repository (the way
  `LEKON_RELEASE_SIGNER` already works). A build from source has no project
  URL, so it runs **local-only**: the Account section says "Sync is available
  in official Lekon releases." Debug builds may read `LEKON_SUPABASE_URL` and
  `LEKON_SUPABASE_ANON_KEY` from the environment, for development against a
  local `supabase start` stack or a developer's own project; release builds
  ignore the environment.
- Contributors test sync end to end on the local Supabase stack; nothing in
  the test suite needs the production project.
- The contact email is kept out of the repository (§8, "Privacy policy and
  terms").

## 9. Beta now, Lekon Pro later

Owner's direction (2026-12-03): sync launches now as a **beta**, free for beta
users and labelled beta in the app ("Sync (beta)" in Settings and the sign-up
sheet) and on the policy and terms pages. Later, sync becomes a feature of a
paid **Lekon Pro** subscription; the local app stays free forever, and the
revenue also pays for Supabase Pro. Payments are not built now, but the
server enforces entitlement from the first release, so turning on paid sync
needs no change to the protocol or to RLS.

### Entitlements

```sql
create table entitlements (
  user_id     uuid primary key references auth.users on delete cascade,
  plan        text not null check (plan in ('beta','pro','none')),
  source      text not null check (source in ('beta','app_store','merchant','grant')),
  active_until timestamptz,          -- null = open-ended (the beta)
  updated_at  timestamptz not null default now()
);
-- users may read their own row; nobody but the service role writes it
alter table entitlements enable row level security;
create policy own_entitlement on entitlements for select to authenticated
  using (user_id = (select auth.uid()));
revoke insert, update, delete on entitlements from authenticated, anon;
```

- A trigger on `auth.users` insert gives every new account a row with
  `plan = 'beta'`, `source = 'beta'`, while `app_config.beta_open` is true.
  The beta flag is that row, set on the server; the app only displays it.
- `private.sync_can_write()` is true when the caller's plan is `beta` or
  `pro` and `active_until` is null or in the future. It is `security
  definer`, `stable`, and reads only the caller's own row.
- Writing is enforced in two places: the insert and update RLS policies on
  every synced table (§2) and the start of `sync_push`. The app reads the row
  only to explain the state; removing the check from the app gains nothing.
- **Reading is not gated** (owner's decision): the select policies, `sync_pull`
  and the Realtime subscription on `sync_heads` need only that the rows are
  the caller's own. A lapsed account can always pull its data.
- Later, payment webhooks (Edge Functions holding the provider's secret) set
  `plan = 'pro'` and `active_until` to the end of the paid period, plus a few
  days of slack for renewals. `source = 'grant'` lets the owner give Pro by
  hand (for example to beta testers).
- Account deletion still works whatever the entitlement: the
  `delete-account` function uses the service role.

### When the beta ends or a subscription lapses

- **Notice:** beta end is announced in the app at least 30 days ahead
  (`app_config.beta_ends_at`, read by the app), and on the policy page.
- **At the end:** each beta row becomes `plan = 'none'`, unless the user has
  subscribed. A lapsed subscription does the same at `active_until`.
- **Devices:** pushes are refused; every device shows "Sync is paused: your
  subscription has ended" (or "the sync beta has ended") and keeps working
  locally, unchanged. Local edits keep their clocks and dirty marks.
- **Server data stays readable indefinitely** (owner's decision): pulls keep
  working, only pushes stop, until the user subscribes again or deletes the
  account. A user can still sign in on a new device and get a copy of their
  data as it was when sync stopped. Because no device of the account can
  push, the server copy is frozen, so this is a read-only copy, not a free
  sync tier. A lapsed device stops polling and Realtime; it pulls only on
  first sign-in or when the user asks.
- The **30-day read grace** of the previous draft no longer means anything,
  because reads never end; it and the `read_until` column are removed. The
  30 days survive only as the notice period before the beta ends.
- Server data is kept, consistent with not deleting inactive accounts.
- **On resubscribing,** sync resumes from each device's cursor. The paused
  edits push and merge by the usual clock rules; a device whose cursor is
  older than the tombstone purge horizon does a full resync.
- The local copy always keeps working. No server state can lock a user out of
  their own Mac's tasks.

### Payments (decided later)

| Platform | Options | Notes |
| --- | --- | --- |
| iPhone | **App Store in-app purchase** (auto-renewing subscription) | Required for digital subscriptions sold in the iOS app; App Store Server Notifications V2 to an Edge Function that writes `entitlements`. |
| Mac (outside the App Store) and Windows | **Paddle**, **Lemon Squeezy** (merchants of record: they sell, collect and pay VAT and sales tax worldwide, and handle refunds), or **Stripe** (lowest fees; the owner is the seller and handles tax, unless Stripe's own merchant-of-record offering fits) | Checkout in the browser, webhook to an Edge Function, entitlement keyed by the Lekon account's user id passed as checkout metadata. |
| Both | A purchase on either platform unlocks sync everywhere | One `entitlements` row per account; an aggregator such as RevenueCat is an option if the two sources get hard to reconcile. |

The iPhone uses App Store in-app purchase in any case. The provider for the
Mac and Windows is **decided later** (owner's decision), among the options
above; a merchant of record spares the owner registering for and filing sales
taxes in many countries alone, and whichever is chosen must pay out to the
owner's country.

## 10. Implementation plan

Small PRs, each with its own tests. Nothing changes for signed-out users until
phase 5, and phases 1–2 need no Supabase project at all. Sync ships as a
beta (§9).

| # | PR | Tests |
| --- | --- | --- |
| 0 | This design and proposed decision 0012 | — |
| 1 | Local bookkeeping: migration `v5` (`sync_clocks`, `sync_state`, `sync_incoming`, triggers, `lekon_hlc()`, contexts partial unique index), tag-diffing `persist` | Every write path — store API, `apply`, `undo`, `merge`, proposals accept, MCP tools through the helper — marks exactly the groups it changed; writes with `applying = 1` mark nothing; older builds still refuse the newer schema (`NewerSchemaError`) |
| 2 | `LekonSync` module (no network): HLC, group merge, apply with staging, label dedupe, reference rules; JSON test vectors in `Tests/Fixtures/sync-vectors/`; migration `v6` (exact comparison in the update triggers) | Vector tests; randomized tests that run interleaved offline edits, quick capture commands, Undo and carry-over on 3 replicas through a fake server and assert they converge and keep every invariant |
| 3 | `supabase/` folder: migrations (tables, `devices`, `entitlements` with the beta default, `sync_can_write`, RLS, grants, `sync_push`, `sync_pull`, `sync_heads` with rate counters, field limits, Before User Created hook, tombstone purge job), the same vectors run in SQL. With the server's purge, clients purge `sync_tombstones` rows past the same horizon (a device that missed the window does a full resync anyway) | pgTAP isolation, entitlement (beta, pro, lapsed: reads allowed and writes refused, none), field-limit, rate-limit, sign-up stop, push block and merge tests on `supabase start`; vectors agree with Swift |
| 4 | Accept 0012, amend `REVIEW.md` mode 6 and `MVP.md`; the Turnstile page, privacy and terms pages in a separate PR to `psycoder-sup/psycoder-home` (§7); Settings → Account: create account, sign in, privacy notice, Keychain session, set new password behind `LocalAuthentication`, sign-out with keep/remove | Session-state unit tests; no network call when signed out (URL protocol stub); the CAPTCHA token reaches the auth call; the notice must be accepted before sign-up |
| 5 | Sync loop in the app: push, staged pull, backoff and retry-after, offline, paused, full-database, not-entitled and clock-skew states; a recovery path for an apply that keeps failing (clear the staged rows and pull again from cursor 0; if that fails too, a lasting visible error in Settings rather than silent retries); a visible error for a local row `pendingChanges` refuses; "Sync (beta)" labels; first sign-in flow with backup and merge/replace/other-account choices; Suggestions one-Mac rule | Engine against a local Supabase stack; e2e: two app instances with isolated databases sync a capture, a completion, an Undo |
| 6 | Realtime poke, `delete-account` Edge Function and the Delete account button (before or with the release config, §3 "Details settled when phase 4 was built", item 9), release config in `scripts/release.sh` (URL and publishable key from the maintainer's private configuration, official builds only), the owner's backup script and runbook in `docs/` | Deletion removes every row (pgTAP); a release dry run without the private configuration builds local-only; no secret in the bundle; a dump restores into the local stack |
| 7 | When custom SMTP is added: password recovery code, Confirm email for new accounts, confirmation for existing ones | Recovery needs CAPTCHA and a valid code |
| later | Lekon Pro: payment provider webhooks writing `entitlements`, purchase and restore UI, beta-end notices (§9); iPhone app on the same `LekonCore` + `LekonSync`, with Sign in with Apple; Windows client from the vectors; leaked password protection with Pro; end-to-end encryption if ever decided | |

## Decided by the owner (2026-12-03)

| # | Question | Decision |
| --- | --- | --- |
| 1 | Who can sign up | Anyone, protected by CAPTCHA (§4, §7) |
| 2 | Sign-in | Email and password; Confirm email off; reset by email deferred until custom SMTP; Apple with the iPhone app (§4) |
| 3 | Privacy | Plaintext, with a plain in-app notice that the project owner can read it; no end-to-end encryption for now (§8) |
| 4 | Region | Seoul, `ap-northeast-2` (§6) |
| 5 | Suggestions | Per device, on for one Mac only (§5) |
| 6 | Sign-out | Ask each time; default keeps a detached local copy (§4) |
| 7 | Notes edited on two devices offline | Newest wins (§3) |
| 8 | Plan | Free first, Pro when users grow, with the backup routine and signals in §6 |
| N1 | Turnstile page host | The owner's site `psycoder.dev` (`psycoder-sup/psycoder-home`), changed in a later phase (§7) |
| N2 | Inactive accounts | Left alone; never deleted automatically (§7) |
| N3 | Per-user quota | None; field limits, rate limits, the 400 MB sign-up stop and the 450 MB push block stay (§7) |
| N4 | Privacy policy and terms | Both pages, with a dedicated contact email chosen by the owner (§8) |
| N5 | New password while signed in | Allowed after the Mac login check (§4) |
| N6 | Accounts made before email confirmation | Asked to confirm, without blocking sync (§4) |
| — | Open source and secrets | Sync code, migrations and RLS public; secrets, the project URL and the publishable key never committed; official releases only get the URL and key, so builds from source run local-only (§8) |
| — | Contact email | Kept out of the design and the repository; only on the live privacy and terms pages (§8) |
| — | Product direction | Sync launches as a free beta, labelled beta; later a paid Lekon Pro feature, enforced server-side by entitlements; the local app stays free (§9) |
| N7 | Storage monitoring | None; field limits, rate limits, the 400 MB sign-up stop and the 450 MB push block stay (§7) |
| B2 | Server data after a lapse | Readable indefinitely; only pushes stop, until the user resubscribes or deletes the account (§9) |

## Deferred decisions

None of these blocks the beta; each is decided before payments are built.

- **B1. What beta users get when Lekon Pro starts** (for example nothing
  extra, an early-user discount, or free months through `source = 'grant'`).
- **B3. Payment provider for the Mac and Windows:** Paddle, Lemon Squeezy, or
  Stripe (§9). App Store in-app purchase on iPhone in every case.
- **B4. Price,** and whether Lekon Pro holds more than sync.

## Open questions

None at the moment.
