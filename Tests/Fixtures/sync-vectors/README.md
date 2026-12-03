# Sync test vectors

Shared cases for Lekon's sync rules (`docs/design/sync.md` §3). The Swift client
(`Tests/LekonSyncTests/VectorTests.swift`) runs them now; the Postgres
`sync_push` (phase 3) and the Windows client must pass the same files. Nothing
here depends on Swift: plain JSON, UTF-8, no comments.

## Values

- **Clocks** are hybrid logical clock strings,
  `<wall ms, 13 digits>-<counter, 4 lowercase hex>-<device id>`. Compare them as
  plain strings (byte order); the fixed width makes that time order, and the
  device id breaks a tie.
- **Field values** are JSON `null`, booleans, numbers or strings. Timestamps
  (`*_at`, `waiting_since`) are epoch seconds as JSON numbers and must travel
  unchanged, with no rounding. Flags (`archived`, `present`) are booleans.
- **Ids** are lowercase UUIDs. A tag link's id is `<task_id>|<context_id>`, a
  commitment's `<task_id>|<local_day>`.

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

## `hlc.json`

- `next`: the clock a device stamps after `previous` (or `null`) at wall time
  `now_ms`: `max(now_ms, previous ms)`; the counter is `previous counter + 1`
  when the previous clock's millisecond is not behind the wall clock, otherwise
  0; a counter past `ffff` moves to the next millisecond with counter 0. The
  result carries `device`.
- `order`: `earlier` sorts before `later`.

## `merge.json`: `merge(current, incoming)`

What both `sync_push` and a client do with two versions of one row. For each
group:

- the greater clock wins and brings that side's values for the group's
  columns (a missing clock loses to any clock; equal clocks are the same write,
  so `current` keeps its own);
- `meta` is a join instead: its clock is the greater one, `updated_at` the
  greater value, and `created_at` with its `source` come from the side with the
  smaller `(created_at, source)`.

Check `merge(current, incoming) == expect` and, for every case here,
`merge(incoming, current) == expect` too. `current` may be `null` (the result
is `incoming`).

## `apply.json`: a client applying a pull

Input: the device id, its `last_hlc`, the wall clock `now_ms`, the outcome of
the push that ran just before (`last_push`: `accepted`, `refused_clock_skew`,
`refused_not_entitled`, `refused_conflict`), the local model (`local`: every
row the device knows, each with `dirty`, the groups not yet acknowledged by the
server; a row the device deleted carries only its `deleted` clock) and the
pulled rows (`incoming`, in server order).

Steps:

1. Merge pulled rows of the same id in order, then merge each into the local
   row (`merge(local, pulled)`). A group is dirty after the merge when it
   differs (clock or values) from the pulled row; a deleted row can only have
   `deleted` dirty.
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
      back archived). If it has none (this device deleted it and never pushed
      the tombstone): after `refused_clock_skew`, stop with `push_first`;
      otherwise the task gets `project_id = null` and the note
      `"Lekon took this task out of its project: the project was undone on this device before sync could share it."`
      appended to its notes after a blank line, and a tag link gets
      `present = false`.
   3. Live contexts with `archived = false` whose labels are equal after
      folding ASCII `A`–`Z` to lowercase (nothing else) keep the smallest id.
      Every other one gets `archived = true`; each of its live tag links gets
      `present = false`, and the same task's link to the kept context gets
      `present = true` unless it is already live.
   A reference to a row that is in neither the model nor the pull stops with
   `missing_reference` naming that row.

`expect` is either the whole model afterwards (`records`, every row with its
`dirty` groups sorted) and `last_hlc`, or an `error` with `kind`, `table` and
`id`. On an error nothing is applied.
