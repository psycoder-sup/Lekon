# Sync test vectors

Shared cases for Lekon's sync rules (`docs/design/sync.md` §3). The Swift client
(`Tests/LekonSyncTests/VectorTests.swift`) and the Postgres server
(`supabase/tests/database/05_vectors.test.sql`, run by `supabase/tests/run.sh`)
run them; the Windows client must pass the same files. Nothing
here depends on Swift: plain JSON, UTF-8, no comments.

## Values

- **Clocks** are hybrid logical clock strings,
  `<wall ms, 13 digits>-<counter, 4 lowercase hex>-<device id>`: exactly 13
  ASCII digits, a dash, 4 of `0-9a-f`, a dash, and the device id, a lowercase
  UUID. Nothing else is a clock (no sign, no uppercase). Compare them as plain
  strings (byte order); the fixed width makes that time order, and the device
  id breaks a tie.
- **Field values** are JSON `null`, booleans, numbers or strings. Timestamps
  (`*_at`, `waiting_since`) are epoch seconds as JSON numbers and must travel
  unchanged, with no rounding. Flags (`archived`, `present`) are booleans.
- **Ids** are lowercase UUIDs. A tag link's id is `<task_id>|<context_id>`, a
  commitment's `<task_id>|<local_day>` (`YYYY-MM-DD`).
- **Text** compares by UTF-8 bytes wherever order matters.

## Rows

```json
{"table": "projects", "id": "…", "fields": {"title": "Q4 planning", "archived": false},
 "clocks": {"title": "…", "archived": "…", "deleted": "…"}, "deleted": false}
```

`fields` uses the wire (Postgres) column names, without the key columns.
`clocks` has one clock per field group:

| Table | Groups and their columns |
| --- | --- |
| `projects` | `title` (title), `archived` (archived) |
| `contexts` | `label` (label), `archived` (archived) |
| `tasks` | `title` (title), `notes` (notes), `state` (status, completed_at, dropped_at, merged_into, waiting_on, waiting_since, due_day, due_at, due_timezone), `project` (project_id), `estimate` (estimate_minutes), `meta` (updated_at, created_at, source) |
| `task_contexts` | `present` (present) |
| `commitments` | `committed` (committed_at, time_zone), `withdrawn` (withdrawn_at), `completed` (completed_at) |

Every table but `task_contexts` also has a `deleted` group with no columns: its
clock is the tombstone. **A row is deleted when its `deleted` clock is greater
than every other clock it has.** The `deleted` boolean in a row is computed
from that rule; readers ignore it, and an expected row that carries it pins the
rule. A pushed tombstone carries only its `deleted` clock and no fields. A tag
link is live while `present` is true. A row is live when it is not deleted and
has fields.

**Absent is not null.** A row with fields carries every column of every group
it has a clock for (`null` when empty), and no column of a group it has no
clock for. Only a bare tombstone has no fields. Comparisons (for example "a
group differs from the pulled row") treat an absent column as different from
`null`.

## Input rules (`invalid.json`)

A client checks every pulled row before it stages it, and the apply checks
again; one bad row refuses its whole page, and nothing from it is staged or
applied. A row is valid when:

- `table` is one of the five synced tables;
- `id` has one part per key (two for tag links and commitments, joined by
  `|`), each a lowercase UUID, or a `YYYY-MM-DD` day for `local_day`;
- every clock key is a group of that table and every clock is valid (above);
- no clock is more than five minutes (300,000 ms, the design's skew bound)
  ahead of the receiving device's wall clock, or it would become that device's
  `last_hlc` (`apply.json` checks this against `now_ms`; exactly five minutes
  ahead passes);
- with no fields, its only clock is `deleted` (a tag link always has fields);
- with fields, the row is whole: every group of its table has a clock and
  every column, and no field is outside the table (a tag link: `present`);
- values fit their columns: text or `null` for text (`project_id` and
  `merged_into` must be lowercase UUIDs; no text holds U+0000, which Postgres
  text cannot store, so `invalid.json` carries one as `\u0000`), a finite number or `null` for
  timestamps, a whole number that fits a signed 64-bit integer or `null` for
  `estimate_minutes`, a boolean for `archived` and `present`;
- with fields, the store's own rules hold, so writing the row can never fail:
  a task has a title that is not blank (blank = empty after removing white
  space and line breaks), a known `status` (`inbox`, `next_action`,
  `waiting_for`, `scheduled`, `someday`, `done`, `dropped`), a `waiting_on`
  that is not blank when `waiting_for`, a `due_day` or `due_at` when
  `scheduled`, never both, an `estimate_minutes` above 0 when set, and
  non-null `source`, `created_at` and `updated_at`; a project has a title and
  a context a label that are not blank; a commitment has `committed_at` and a
  `time_zone` that is not blank.

A device checks its own rows by the same rules (without the clock distance)
before it pushes them; a row that fails stays on the device as an error and is
never sent.

Table and column names in SQL come from the client's own schema, never from a
row. `invalid.json` lists `valid` rows that must pass and `invalid` rows, each
with a `name`, that must be refused.

## `hlc.json`

- `next`: the clock a device stamps after `previous` (or `null`) at wall time
  `now_ms`: `max(now_ms, previous ms)`; the counter is `previous counter + 1`
  when the previous clock's millisecond is not behind the wall clock, otherwise
  0; a counter past `ffff` moves to the next millisecond with counter 0. The
  result carries `device`.
- `next_rejects`: a `previous` that is not a valid clock is refused; the next
  clock is never computed from the wall clock alone, which could go backwards.
- `invalid`: strings that are not clocks.
- `order`: `earlier` sorts before `later`.

## `merge.json`: `merge(current, incoming)`

What both `sync_push` and a client do with two versions of one row. For each
group:

- the greater clock wins and brings that side's values for the group's
  columns (a missing clock loses to any clock; equal clocks are the same write,
  so `current` keeps its own);
- `meta` is a join instead: its clock is the greater one; `updated_at` the
  greater number (`null` loses to any number, two `null`s stay `null`); and
  `created_at` with its `source` come from the side that sorts first by
  `created_at` (`null` after every number), then by `source` (`null` before
  any text, the empty string included, then UTF-8 byte order). If neither sorts
  first they are equal. A side without a `meta` clock gives way to the other.

Check `merge(current, incoming) == expect` and, for every case here,
`merge(incoming, current) == expect` too. `current` may be `null` (the result
is `incoming`).

## `apply.json`: a client applying a pull

Input: the device id, its `last_hlc`, the wall clock `now_ms`, the outcome of
the push that ran just before (`last_push`: `accepted`, `refused_clock_skew`,
`refused_not_entitled`, `refused_conflict`, `refused_database_full`, which the
rules treat as `refused_not_entitled`), the local model (`local`: every
row the device knows, each with `dirty`, the groups not yet acknowledged by the
server; a row the device deleted carries only its `deleted` clock) and the
pulled rows (`incoming`, in server order).

Steps:

1. Merge pulled rows of the same id in order, then merge each into the local
   row (`merge(local, pulled)`). For a pulled row, a group is dirty after the
   merge when it has a clock and differs (clock or values) from the pulled
   row's group; a deleted row can only have `deleted` dirty. A local row the
   pull does not touch keeps its dirty set as it was.
2. `last_hlc` becomes the greatest of itself and every pulled clock.
3. Run the rules until a pass writes nothing. A pass that writes stamps every
   write with one new clock, `next(last_hlc, device, now_ms)`, which becomes
   `last_hlc`; each written group is marked dirty. Rows are visited in table
   order (projects, contexts, tasks, task_contexts, commitments) and by id.
   1. A tag link or commitment whose task is not live: the link gets
      `present = false`; the commitment gets a tombstone (its `deleted` clock,
      and `deleted` becomes its only dirty group). A live task whose
      `merged_into` names a task that is not live has its whole `state` group
      written with `merged_into = null`.
   2. A live task whose `project_id`, or a live tag link whose context, is not
      live: if that row has fields, write `archived = true` on it (it comes
      back archived). A client keeps the columns of a project or context that a
      pulled tombstone removed, so such a row has fields. If it has none and
      its `deleted` group is dirty (this device deleted it and never pushed the
      tombstone): after `refused_clock_skew`, stop with `push_first`;
      otherwise the task gets `project_id = null` and the note
      `"Lekon took this task out of its project: the project was undone on this device before sync could share it."`
      (its notes become the note when they are `null` or `""`, and otherwise
      the notes unchanged, a blank line `\n\n`, then the note), and a tag link
      gets `present = false`. If it has none and its `deleted` group is clean,
      stop with `missing_reference` naming it.
   3. Live contexts with `archived = false` whose labels are equal after
      folding ASCII `A`–`Z` to lowercase (nothing else) keep the smallest id.
      Every other one gets `archived = true`; each of its live tag links gets
      `present = false`, and the same task's link to the kept context gets
      `present = true` unless it is already live.
   A reference to a row that is in neither the model nor the pull stops with
   `missing_reference` naming that row. A rule clock that cannot be made (an
   invalid `last_hlc`) stops the apply too.

`expect` is either the whole model afterwards (`records`, every row with its
`dirty` groups sorted) and `last_hlc`, or an `error` with `kind`, `table` and
`id` (`invalid_input` for a row that breaks the input rules). On an error
nothing is applied.
