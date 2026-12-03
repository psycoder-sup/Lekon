# MCP tool contract

> Status: implemented locally, with native per-write Undo still pending. MVP ships the stdio transport only;
> the same contract is the source for the remote HTTPS transport later.

The tool surface *is* the product in the MVP — it is the only way an assistant
reaches Lekon. Thirteen tools and two resources.

## Design rules

**Keep the surface small.** Every tool costs context in every client on every
turn, and clients degrade past roughly twenty. Prefer one tool with a clear
verb over three variations.

**Tool descriptions carry the method.** The model's behaviour comes from
what the description says, not from documentation it never reads. A description
that explains *when* a bucket is correct is doing the real work.

**Capture and clarify are separate tools on purpose.** `capture` cannot set a
bucket; it always lands in `inbox`. Deciding what something means is a
deliberate step, and collapsing the two is how an inbox stops being trustworthy.

**The server owns dates.** Models miscalculate dates. Natural language
("next fri", "tomorrow 9am") is parsed server-side in the user's timezone, and
the model never computes one.

**The server owns provenance.** `source` is taken from the MCP client identity
at connection time, never from a parameter — a model would forget or guess.

**Writes return the resulting object** so the assistant can confirm without a
second read.

**Errors instruct.** `waiting_for requires waiting_on — who is this blocked on?`
is worth more than an error code.

**No silent truncation.** `list` pages with a cursor. A weekly review over a
real backlog must be able to see all of it.

## Guardrails on what an assistant may do

These belong in the tool descriptions, where the model will actually read them.

| Rule | Where it lives |
| --- | --- |
| Capture freely — anything the user mentions can go to the inbox | `capture` |
| Never commit to today unless the user said so in this conversation | `commit_today` |
| Never drop or delete; surface it and let the user decide | `update`, `archive_project` |
| Ask before filing a likely duplicate; never merge or confirm distinct on your own | `clarify`, `merge` |
| Someday is a judgment about the user's life, not a text pattern — ask | `clarify` |
| Waiting-for comes *after* you ask someone, not before | `clarify` |

## Tools

### Writing

**`capture(title, notes?, client_ref?)`**
Captures a scrap. Always lands in `inbox` — no bucket, no project, no context.
`client_ref` is an idempotency key: agents retry, and a retry must not create a
duplicate.

**`clarify(id, title?, notes?, status, project?, create_project?, tags?, due?, waiting_on?, estimate_minutes?, confirm_distinct?)`**
The one call that turns an inbox item into a real action — sets everything at
once, because clarifying is a single decision. `create_project` makes a project
and files the task under it in the same call, for the common case where a scrap
turns out to be multi-step. Rejects `waiting_for` without `waiting_on`, and
`scheduled` without `due`. `notes` follows the update rule: omit preserves,
null clears.

Clarify is where duplicates get caught, so capture can stay free. Before it
writes anything, clarify compares the clarified title with every active task
(inbox included). Titles are lowercased with punctuation and whitespace
removed, then scored by character-bigram Dice similarity, which works for
Korean titles where whitespace tokens do not. Above 0.5, clarify changes
nothing and returns an error listing each candidate's `id`, `title`, `status`,
`project_title`, and `due`, and tells the assistant to ask the user. Same work
goes to `merge`. Different work is clarified again with
`confirm_distinct: true`. Done and dropped tasks are never candidates. The Mac
app's own clarify form skips the check.

**`update(id, ...)`**
Edits a task that has already been clarified. Same fields. Can set
`status: dropped`, but the description tells the model to propose that rather
than decide it.

**`merge(id, into)`**
Folds the duplicate `id` into the task the user keeps, `into`, after the user
confirmed they are the same work. The kept task's notes gain a block with the
duplicate's title (when it differs) and notes, so nothing is lost. The
duplicate becomes `dropped` with `merged_into` set to the kept task, and its
open commitment for today is withdrawn. Merge is not a completion: it stamps no
`completed_at` and leaves completion counts alone. Both tasks must be active
and different. Returns `{task, merged}`. Moving a merged task out of `dropped`
with `update` clears `merged_into`.

**`complete(id)`**
Marks done. Its own verb because it is by far the most common write and must be
unambiguous.

**`commit_today(id)`** / **`uncommit_today(id)`**
Sets or clears the Today stamp. The status does not change — a commitment is an
intention for one day, not a bucket. An unfinished one carries over to the next
day's Today on its own (decision 0004), and `uncommit_today` takes it off for
good. Description states the guardrail: only when the user explicitly said they
would do it today.

**`archive_project(id)`**
Removes a project, and only after the user asked for that project to go. It is
the app's own Archive action, the only way Lekon removes a project: the project
leaves `lekon://projects`, pickers, `list` filters and `review`, while its tasks
keep their status and still name it. Nothing is deleted. Takes the exact id,
never a title, so a fuzzy match cannot remove the wrong project. Annotated
destructive; repeating it is safe.

### Reading

**`today()`**
Returns the three bands computed server-side: `must` (appointments, due today,
overdue), `committed` (what the user picked, with done counts), `available`
(next actions, context-filtered). One call answers "what should I do now"
instead of making the assistant assemble it from three `list` calls and get the
rules wrong. The first call of each local day first carries the last day's
unfinished commitments over to today, as the apps do, so `committed` matches
what the user sees even while the Mac app is closed.

**`list(status?, project?, tag?, due_before?, limit?, cursor?)`**
The task lists. Defaults to all active buckets. Pages with a cursor.

**`show(id)`**
One task, every field, including its commitment history.

**`search(query)`**
Text match over titles and notes. Needed as soon as the backlog outgrows
browsing by bucket.

**`review()`**
The weekly review payload in one call: projects with no next action (stalled —
the most common way a todo system dies quietly), waiting-for items older than a
threshold, someday items not looked at in weeks, and commitment stats (how many
committed vs finished, which tasks keep getting re-committed). This is what
makes a guided review possible in chat with no UI.

## Resources

Reference data an assistant needs for every clarify call, exposed as MCP
resources rather than tools so they do not consume tool slots.

- `lekon://projects` — active projects with ids and titles
- `lekon://contexts` — the user's contexts and labels

## Not in the contract

- No tool deletes anything permanently. `dropped` is a status with a tombstone,
  and `archive_project` hides a project without deleting it or its tasks.
- No tool reads or writes settings.
- No bulk write. An assistant clarifying ten items makes ten calls, each one
  individually visible and individually undoable.

## Local implementation details

Tool results carry JSON in MCP text content. Field names use snake_case and timestamps use ISO8601. `show` returns `{task, commitments}`. Every task carries `project_title` alongside the `project` id when it has a project, and a merged task carries `merged_into`. `list` returns `{items, next_cursor?}` and omits `next_cursor` on the last page. Search and resource payloads are JSON arrays. Context tags accept active context ids or labels from `lekon://contexts`.

Nullable update fields distinguish omission from explicit null. Omission preserves the current value inside the write transaction. Null clears it, subject to status invariants. The implemented statuses are `inbox`, `next_action`, `waiting_for`, `scheduled`, `someday`, `done`, and `dropped`.

Due values distinguish calendar dates from instants. See [the date and query rules](../README.md#date-and-query-rules) for the accepted grammar and cursor behavior. Source records the initializing client's supplied name, not cryptographically verified authorship. There is no `source` tool argument.
