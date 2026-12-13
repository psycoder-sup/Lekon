# Decision records

One entry per direction change — a choice a future session should not silently
reverse. Add a record only when direction changes; routine progress needs none.
When one supersedes another, say so in both.

Records 0001 to 0009 were decided 2026-10-25 to 2026-10-30, during the design
conversation that preceded any code. Record 0010 was decided 2026-11-12.

---

## 0001 — Rebuild from scratch; no prior source is carried over

**Status:** Accepted

An earlier Lekon existed and was reset deliberately. Nothing from it — code,
docs, or decision history — is inherited. Decisions here were re-derived from
requirements, and any resemblance to the earlier design is because the
requirements are the same.

---

## 0002 — Native Swift/SwiftUI, Mac first, iOS later

**Status:** Accepted; amended by
[0012](#0012--sync-through-supabase-local-first-one-account-per-person) (the
sync protocol is plain JSON over HTTPS, so a Windows client can implement it).

The task engine lives in a Swift package decoupled from SwiftUI views, so the
logic is portable later without untangling it from the UI.

**Consequence:** no cross-platform reuse today. Windows and Android are not
designed for.

---

## 0003 — Local-first with a sync hub

**Status:** Accepted; amended by
[0012](#0012--sync-through-supabase-local-first-one-account-per-person) (a
hybrid logical clock per device, last writer wins per field group).

Device SQLite (GRDB) is the source of truth for that device. A hub is the
meeting point, not the truth. Client-generated UUIDs, tombstones for deletes,
row-level last-write-wins on `updated_at`, server-assigned delta cursor.

**Consequence:** remote assistants require the hub, so the hub is not optional
in the long run — only deferred past MVP (0007).

---

## 0004 — Today is a computed view with three bands; commitment is a stamp

**Status:** Accepted

`committed_on` is a date stamp on a task whose status stays `next_action`. It
expires nightly; unfinished commitments silently return to Next Actions with no
overdue badge, because the user never promised the world, only themselves.

Today renders as **Must** (appointments, due today, overdue — fills itself with
no ritual), **Committed** (what the user picked), **Available** (what they can
pull in).

**Rejected:** a Today *bucket* you drag into. It becomes a second source of
truth, leftovers accumulate into a guilt pile, and it destroys the data needed
to notice that a task has been re-committed four days running — which is the
signal that it is not one action.

**Consequence:** commitments are logged in their own table, not as a single
overwritten column, so the day-close summary and the re-commitment diagnostic
are possible.

**Amended (owner, 2026-12-03): unfinished commitments carry over.** A
commitment no longer lapses at midnight. When the day turns, the next actions
the user committed to on the last day with any commitment, and left unfinished,
are committed to the new day on their own, through
`LekonStore.carryOverToToday()` in one transaction. Finished, dropped and
non-next-action tasks are skipped, and so is a task the user already took off
today's list, so a removal sticks. Every surface runs it: the Mac app at launch,
when the day changes while it runs, and on wake from sleep; the iPhone app on
every reload; the MCP helper on its first call each day. Running it again
changes nothing. Each day still gets its own commitment row, so the
re-commitment diagnostic keeps working: a carried row shows "Carried since
<day>", with "· 3rd day" once it has carried twice. The Mac's morning window no
longer offers carried tasks to add back one by one; it lists what was carried
over, beside Must and the AI picks.

**Why.** Adding back yesterday's list every morning was a chore the owner did
by hand anyway, and the phone and the Mac must agree on what Today holds. The
guilt-pile risk above is kept in check by the flag, its day count and the Split
link, not by dropping the list.

---

## 0005 — The AI proposes; it never files

**Status:** Accepted

A captured scrap stays in `inbox` with a proposal attached. Status changes only
when the user accepts. Proposals live in their own table, not as columns on
`tasks`, so an AI write never collides with a user edit under last-write-wins.

The AI does the mechanical transformation: verb-first rewriting, detecting a
multi-step outcome and proposing a project plus its first action, inferring
context, estimating duration, extracting dates.

It may propose any triage outcome: Next Action, Scheduled, Waiting For (with
the person), Someday, drop, and a Today commitment. It never files one. When it
cannot tell what something is, it returns a question rather than a guess — one
plausible-but-wrong item in Next Actions teaches the user to distrust the whole
list. A wrong triage call is caught when the user accepts, not by a ban on
proposing it.

**Amended 2026-11-12.** The first version of this record forbade the AI to
propose a drop, Someday, Waiting For, or Today. The operator removed that ban.
The rule that the AI proposes and never files is unchanged.

**Consequence:** proposals were deferred out of the MVP with the model layer
(0007). 0010 brings them back.

**Amended 2026-12-03.** A command the user types into the quick capture bar is
not an inbox item waiting for triage: the user asked for it to be done. 0011
lets Lekon apply the plan the agent returns for it, with Undo. Proposals for
inbox items, made in the background, still file nothing until the user accepts.

---

## 0006 — Bring your own model, with an on-device default

**Status:** Accepted, deferred past MVP

When Lekon does call a model, it is the user's: Apple Foundation Models
on-device by default (free, offline, zero config), the user's Claude Code
binary, their ChatGPT plan, their API key, or their local Ollama.

Credentials live in the Keychain and never in SQLite — the store syncs, so a key
in a table is a key on a server.

Provider auth is a **manifest shipped as config**, never a compiled-in path:
Anthropic's rules moved six times between January and October 2026.

**On Claude specifically:** third-party developers may not offer Claude.ai
login, route requests through Free/Pro/Max credentials, or collect, store or
intermediate Claude credentials, unless Anthropic agrees otherwise. The
permitted route is driving the **unmodified Claude Code binary** the user
already signed into — the binary must not be modified, its auth methods must not
be disabled, usage must not be resold or intermediated, and the Claude name may
not appear in a feature name or logo. Verified against Anthropic's legal and
compliance page on 2026-10-26.

**Consequence:** whatever the provider, output is validated before becoming a
proposal, and anything failing validation degrades to a question. A weak model
makes Lekon slower, never less trustworthy.

---

## 0007 — The MVP is stdio MCP only

**Status:** Accepted. The "no in-app model calls" clause is superseded by
[0010](#0010--lekon-calls-a-model-only-through-the-users-own-agent-binary), and
the "no hub, no sync, no iOS" clause by
[0012](#0012--sync-through-supabase-local-first-one-account-per-person).

MVP is the Mac app, the local SQLite store, and a stdio MCP server. No hub, no
sync, no iOS, no remote MCP, no CLI.

Clarifying happens in the user's own assistant, which pays for its own
inference. Lekon provides the store and the tools.

**Why:** it tests the thesis — *is processing an inbox through your own
assistant good enough to keep doing?* — without building a server, and with zero
exposure to vendor AI policy. If the answer is no, the model layer would have
been wasted work.

**Consequence:** ChatGPT and Grok, which were in the original requirements,
cannot connect until the hub ships. They only accept remote HTTPS MCP servers.

---

## 0008 — A remote MCP server and an encrypted hub are mutually exclusive

**Status:** Open

The hub must read task text to answer `list` and `show`, so tasks sit in
Postgres in plaintext. The alternative is a sync-only hub with remote
assistants relayed into the Mac, which restores privacy and reintroduces the
asleep-Mac problem. Not decided; not needed until the hub is built.

---

## 0009 — The MCP server is built before the Mac app

**Status:** Accepted

The first milestone is a vertical slice with no UI: the SQLite store and the
stdio MCP server, verified by connecting Claude Code and running the real loop.
The Mac app starts only after that passes. Build order is in
[MVP.md](MVP.md#build-order).

**Why:** 0007 says the MVP exists to answer whether processing an inbox
through your own assistant is good enough to keep doing. A UI with no MCP server
cannot answer that question at all. An MCP server with no UI can, because
capture, clarify and list cover the whole loop.

**Rejected:** starting with the Mac app shell. It is the most visible order and
the slowest to learn from. Also rejected: a schema-and-engine milestone with no
server, which ends in unit tests that prove the types compile and nothing about
the product.

**Consequence:** for the length of milestone 1 there is nothing to look at. The
only demo is a transcript of Claude Code driving the store.

---

## 0010 — Lekon calls a model only through the user's own agent binary

**Status:** Accepted. Supersedes the "no in-app model calls" clause of 0007.

**Decided 2026-11-12.** Lekon proposes a clarification for each new inbox item.
It gets the proposal by running the user's own, unmodified `claude` or `codex`
binary, and nothing else.

**Amended 2026-11-15.** The quick capture bar no longer suggests while the user
types. Each suggestion took a model round trip of several seconds after a typing
pause, so the user usually pressed Return before it arrived, and the bar exists
to be fast. A quick capture now lands in the Inbox, where auto clarify proposes
for it like any other inbox item.

- The binary runs with no tools and no MCP server. Its only output is one JSON
  object. Lekon validates that object and stores it as a proposal. The agent
  never writes to the store.
- The user signs in through the vendor's own flow, in the vendor's own binary.
  Lekon has no login button and starts no login.
- Lekon never reads, stores, or forwards credentials or session tokens. It does
  not read the vendor's credential files or keychain entries and does not set
  token environment variables.
- Lekon does not modify the binary or remove any of its sign-in methods, and it
  does not pay for, resell, or intermediate usage. Each user's own plan or key
  pays.
- The rule from 0005 holds: a proposal files nothing until the user accepts it.
  Output that fails validation degrades to a question, per 0006.
- The vendor manifest holds flags, models, and minimum versions, per 0006, so a
  policy change is a manifest edit.
- Codex 0.172 always sends the user's global `$CODEX_HOME/AGENTS.md` to the
  model, and no flag or config key turns that off. Lekon runs Codex with
  `CODEX_HOME` set to its own folder beside the agent folder, so Codex keeps
  its state there and never loads the user's global instructions or config.
  That folder and the agent folder Codex runs in outlive one run, and Codex
  reads `AGENTS.md` from both, so before every launch Lekon removes `AGENTS.md`
  and `AGENTS.override.md` from them, and it refuses either folder when it is
  a symlink. It holds one symlink, `auth.json`, to the user's own
  `~/.codex/auth.json`, so Codex still signs in as the user. Lekon creates the
  link and never opens the file. When the login needs a refresh, Codex writes
  the new tokens through that link into `~/.codex/auth.json` and takes
  `~/.codex/auth.json.lock`, as it does in any run; the owner accepted this on
  2026-12-01. Lekon itself never adds to the user's global instruction files.
- Claude Code adds its auto-memory file for the agent folder,
  `~/.claude/projects/<folder>/memory/MEMORY.md`, to the request as user
  instructions, even with `--setting-sources ""`. Lekon runs `claude` with
  `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1`, so it reads no memory.
  `scripts/claude_memory_check.py` and `scripts/codex_tool_check.py` check
  that no planted instruction file reaches a request.

**Why.** 0007 deferred model calls because of vendor-policy exposure. For Claude
that premise changed. Anthropic's legal page now has a section on running Claude
Code inside a product, and a passage on end users signing in to the unmodified
binary. Both are quoted below. Lekon's reading is that the carve-out for an end
user signing in to the unmodified Claude Code binary with their own subscription
covers an app that drives a binary the user installed and signed in to. That is
a reading. The page's own examples are hosted platforms, and it does not
mention desktop apps. The design above follows the page's conditions.

**What Anthropic says.** Quoted from
<https://code.claude.com/docs/en/legal-and-compliance>, fetched 2026-11-12.
Section "Can customers offer Claude Code in their products?":

> Unless we've mutually agreed otherwise, preinstalling or running Claude Code
> in your products or services (e.g. in hosted sandboxes or other agent
> infrastructure) requires agreeing to our Commercial Terms of Service and
> complying with the conditions below:
>
> * **The Claude Code binary must not be modified.** Claude Code must be
>   installed and run as published by Anthropic, and customers may not remove,
>   disable, or restrict any authentication method built into it (including
>   methods that permit signing in with a Claude account or the user's own API
>   key).
> * **Customers may not pay for, resell, or intermediate Claude usage on their
>   end users' behalf.** Each end user must authenticate with their own
>   Anthropic API key, Claude subscription plan credentials, or 3P inference
>   provider credential (Amazon Bedrock, Google Cloud's Agent Platform,
>   Microsoft Foundry). That usage is billed directly to the end user under
>   their own agreement with Anthropic or, for third-party inference providers,
>   with the applicable provider.

Section "Authentication and credential use", same page and date:

> Developers building products or services that interact with Claude's
> capabilities, including those using the Agent SDK, should use API key
> authentication through Claude Console or a supported cloud provider.
> Anthropic does not permit third-party developers to offer Claude.ai login into
> their own applications, or to route requests through Free, Pro, Max, or Ultra
> plan credentials on behalf of their users. Moreover, developers may not
> collect, store, or intermediate Claude.ai credentials or session tokens —
> sign-in to a Claude account must complete through Anthropic's own flow.

> Nor does it prevent an end user from signing in to the unmodified Claude Code
> binary with their own Claude subscription, including where a platform hosts
> Claude Code as described under *Can customers offer Claude Code in their
> products?* above.

On names, the page says: "You can accurately say, in plain text, that your
product has Claude Code preinstalled or that it runs Claude Code. But you can't
use the Claude Code or Anthropic names or logos as part of your own product,
feature, or company name, in your own logo, or in a way that suggests Anthropic
built, endorses, or is partnered with your product." Lekon's feature is called
Suggestions.

**What this record does not claim.**

- The page tells developers building products to "use API key authentication
  through Claude Console or a supported cloud provider." The subscription route
  above rests on the carve-out and on the reading described under "Why". The page
  does not state it for apps like Lekon.
- The page requires agreeing to the Commercial Terms of Service for this use.
  Whoever ships Lekon must do that before a release that includes Suggestions.
  This record does not say it has been done.
- The page says Anthropic "reserves the right to take measures to enforce these
  restrictions and may do so without prior notice." The page has no change
  history, so the fetch date above is the only date it gives us. Decision 0006
  records that Anthropic's rules moved six times between January and October
  2026. Re-read the page before each release.
- The same page says "Advertised usage limits for Pro, Max, and Ultra plans
  assume ordinary, individual usage of Claude Code and the Agent SDK." Settings
  copy tells the user that the vendor's terms and the user's own plan apply.
- The page says nothing about Codex. OpenAI's wording on third-party use of
  `codex` is not written down in a source we could fetch. The Codex backend
  records the current wording before it is coded.
- Codex wording, fetched 2026-11-30 when the owner chose to build the Codex
  backend. No OpenAI page we found says whether an app may run the user's own
  `codex`, signed in by the user, under the user's ChatGPT plan, and none
  forbids it. The Codex non-interactive mode page says "`codex exec` reuses
  saved CLI authentication by default" and calls API keys "the right default
  for automation". The Sign in with ChatGPT terms (effective November 4, 2026)
  govern apps that run their own ChatGPT sign-in, which Lekon does not. Their
  rules still match what Lekon does: "Requests must originate from the user's
  local runtime", must "arise from their activity or expressly authorized
  automations", and must not use "one user's subscription to fulfill another
  user's requests". The Settings notice is that express authorization. Re-read
  these pages before each release, as for the Anthropic page.

**Consequence:** `docs/MVP.md` moves `LekonAI` and Proposals out of the deferred
table. `REVIEW.md` failure mode 6 now guards the new rule. The proposal store is
in `LekonCore`: proposals live in their own table, and accepting one is a single
transaction that files the task and marks the proposal accepted.

---

## 0011 — Quick capture commands are applied, with Undo

**Status:** Accepted. Amends 0005 and 0010 for the quick capture bar only.

**Decided 2026-12-03** by the owner. With Suggestions on, Return in the quick
capture bar (Command-Shift-L) sends the typed text to the user's agent, run as
in 0010: the user's own binary, no tools, no MCP server, one JSON object out.
That object is a plan of steps from a closed list of Lekon operations: capture,
create a task (bucket, project or new project, contexts, due, waiting on,
estimate, today), edit a task, complete, commit or uncommit today, drop a task,
create, rename or archive a project. `CommandRequest.validate` keeps only steps
that name listed ids and that the store would accept, and `LekonStore.apply`
runs the plan in one transaction. The agent never writes to the store.

- Lekon applies the plan without asking, and the notch shows a one-line result
  with Undo. `LekonStore.undo` puts every touched task, commitment and project
  back, and removes what the plan created, in one transaction. It refuses when
  anything it would put back changed afterwards: a touched task, its
  commitments, a touched project, or a project the plan created that another
  task now uses.
- Dropping a task, archiving a project, and changing more than three existing
  tasks in one plan wait for **Run** in the notch. **Cancel** runs nothing and
  saves the text to Inbox as typed.
- The typed text is never lost. Option-Return, Suggestions turned off, text
  longer than the 2,000 characters the agent reads, an agent that is
  unavailable, fails, times out, or returns nothing usable, a plan that
  changes nothing, and a plan the store refuses all save the text to Inbox as
  typed; the notch says why. Before the bar closes, the text goes into a
  journal in the app's defaults. The transaction that applies the plan or
  saves the text also records the submission as settled, so a quit or crash
  while the agent works or a plan waits for Run is saved to Inbox at the next
  launch, exactly once.
- The bar closes as soon as Return is pressed, so it never blocks the user.
- The notch stays out of the way (owner, 2026-12-03, follow-up). The working
  line, a result and a fallback note each open the notch for 2.5 seconds, or
  longer while the pointer is on it, and fold back. While the agent works, or
  a plan waits for Run, the folded notch's sun turns slowly (with Reduce
  Motion it pulses in place) and the counts stay. A result has a Done button
  that folds it at once. A plan waiting for Run stays open until Run or
  Cancel. For five minutes after it folds, a hover over the notch shows the
  last result with Undo above the usual list and project switcher.
- Background proposals for inbox items keep the 0005 rule.

**Why.** The owner wants to run Lekon by typing what they mean, and a typed
command is the user's own decision, which 0005 exists to protect. Undo and the
confirmation for drops, archives and bulk changes keep a wrong plan cheap to
take back.

---

## 0012 — Sync through Supabase, local-first, one account per person

**Status:** Accepted 2026-12-03 (owner), with phase 4 of the design. Design in
[design/sync.md](design/sync.md). It supersedes the "no hub, no sync, no iOS"
clause of 0007, amends 0003 and 0002, and `REVIEW.md` failure mode 6 changed
in the same PR.

The owner wants each person's tasks on their other Macs, a future iPhone app,
and the planned Windows app, through one Supabase project in Seoul
(`ap-northeast-2`), on the free plan first and Pro when users grow. Sign-up is
open to anyone, and Row Level Security keeps every user's rows apart.

- The local SQLite file stays the working store. The app, the notch, quick
  capture, Glance, the MCP helper and the agent runner read and write it as
  today. Sync is a background job in the app process, and Lekon works fully
  offline and fully signed out.
- The protocol is Lekon's own: two Postgres functions, `sync_push` and
  `sync_pull`, over Supabase's Data API with the user's session, a gap-free
  per-user change sequence as the cursor, and Realtime only as a poke.
  PowerSync and ElectricSQL were considered and not chosen (design §1).
- **Amends 0003.** Client UUIDs, tombstones and the server cursor stay. Two
  rules change: writes are ordered by a hybrid logical clock per device, not by
  `updated_at` (Undo writes an old `updated_at` back, so it would never sync),
  and last-writer-wins applies per field group, not per row, so two devices
  editing different parts of a task both keep their edit. Notes edited on two
  devices offline: the newest wins. SQLite triggers stamp the clocks, so
  writes from the MCP helper sync too.
- Only the app process talks to Supabase. The MCP helper and the agent get no
  network access and never see the session. The session lives in the Keychain,
  never in SQLite (0006).
- **Open source and secrets.** Sync code, SQL migrations, RLS policies and
  entitlement checks are public in this repository. Secrets never are: the
  service role key, database password, Turnstile secret, payment keys and
  backup credentials live in Supabase secrets or the owner's Keychain. The
  project URL and publishable key are not committed either; only official
  release builds get them, so a build from source runs local-only.
- Accounts are email and password behind a Cloudflare Turnstile CAPTCHA, with
  Confirm email off, so no auth email is sent and no SMTP provider is needed
  yet. Password reset by email waits for one; until then a signed-in device
  can set a new password after the Mac's own login check, and a user who loses
  it everywhere starts a new account from a Mac's local copy. Sign-out asks
  each time and keeps a detached local copy by default. When email
  confirmation arrives, existing accounts are asked to confirm without sync
  being blocked. Sign in with Apple
  comes with the iPhone app; a Developer ID Mac app cannot use it natively.
- Open sign-up is protected by a CAPTCHA page served from the owner's site
  (`psycoder.dev/lekon/turnstile`, in `psycoder-sup/psycoder-home`), auth and sync rate limits, field size limits, a sign-up
  stop at 400 MB and a push block at 450 MB, and account deletion in the app.
  There is no per-user quota, no storage monitoring policy, and inactive
  accounts are never deleted automatically.
- A privacy policy and terms on `psycoder.dev/lekon/`, with a dedicated
  contact email that appears only on those live pages, never in this
  repository.
- **Beta now, Lekon Pro later.** Sync launches as a free beta, labelled beta
  in the app and the policy. Later it becomes a feature of a paid Lekon Pro
  subscription, and the local app stays free. A per-user `entitlements` row,
  written only by the server, is enforced in RLS and in `sync_push` and
  `sync_pull` from the first release. When the beta ends or a subscription
  lapses, pushes stop while the user's data stays readable on the server
  indefinitely, and every device keeps working locally. Payments are decided
  later: App Store in-app purchase on iPhone, and a provider for the Mac and
  Windows chosen then.
- Proposals stay per device, and Suggestions runs on one Mac per account.
- **Amends 0002.** The protocol is plain JSON over HTTPS so the Windows (Tauri)
  client can implement it from the shared test vectors.
- Data is plaintext in the hosted Postgres, and the app says plainly that the
  project owner can read it. No end-to-end encryption for now; 0008 stays
  open, and field groups stay the unit so values can be encrypted later.

**Why.** Using Lekon from more than one device needs a meeting point, which
0003 always planned and 0007 only deferred. Supabase gives Postgres, auth and
RLS in one free service, and a protocol of our own keeps GRDB, the store's
invariants, and the option to leave.

**Decided by the owner, 2026-12-03:** open sign-up with CAPTCHA; email and
password with Confirm email off; plaintext with a notice; Seoul; Suggestions on
one Mac; sign-out asks and keeps a copy by default; newest notes edit wins;
free plan first; the CAPTCHA, privacy and terms pages on `psycoder.dev`; no
automatic deletion of inactive accounts; no per-user quota; a new password can
be set on a signed-in Mac after its login check; older accounts confirm their
email without blocking; the open-source and secrets policy; the contact email
only on the live pages; sync as a beta, later a paid Lekon Pro feature.
No storage monitoring policy; after a lapse, data stays readable and only
pushes stop. **Deferred until payments are built:** what beta users get when
Pro starts, the payment provider for the Mac and Windows, and price (design,
"Deferred decisions"). Nothing else is open.

---

## 0013 — An iPhone app starts on local data, ahead of sync

**Status:** Accepted (owner, 2026-12-03)

The owner asked for an iPhone app now, before the hub exists. It is built in
`iOS/` on the same Swift package: `LekonCore` builds for iOS 18 unchanged except
for where the home folder comes from, and the screens read and write only
through `LekonStore`, by way of the `LekonMobile` view models.

- Version one keeps its own database in the app's sandbox. It does not see the
  Mac's data yet. Sync, accounts and auth stay deferred under 0007 and arrive
  as their own design, behind `LekonStore`, so no screen changes for them.
- Screens: Today with its three bands (0004), Inbox, the clarified lists,
  projects with archive, a task screen that clarifies or edits, and plain quick
  capture to Inbox (a + button, a Home Screen quick action, and a Shortcuts
  action).
- Unfinished Today items carry over to the next day's Today on their own
  (owner, 2026-12-03). When the phone loads Today it commits the unfinished
  next actions from the last day with any commitment, through
  `LekonStore.carryOverToToday()`, in one transaction, and marks them "Carried
  since". A task the user already removed from today is not put back. The Mac
  follows the same rule; 0004's amendment states it for both apps.
- No AI. Suggestions and quick capture commands (0010, 0011) run the user's own
  `claude` or `codex` binary, which cannot run on an iPhone. Once sync exists,
  the Mac can make proposals for inbox items captured on the phone, and the
  phone shows and accepts them under 0005.

**Why.** Starting now lets the phone's screens and store be proven on local data
while the sync design is settled, and keeping every read and write behind
`LekonStore` means the sync work does not reach into the UI.

**Consequence.** Until sync lands, the phone and the Mac are two separate
Lekons. The app is not distributed yet: no App ID, profile or TestFlight build
exists. The MVP table's "iOS app" row now points here.

---

## 0014 — Delegate list and capture to a Claude remote connector

**Status:** Proposed for the hosted connector. This narrows the remote MCP
deferral in 0007 and extends the sync hub in 0012.

The connector is an optional HTTPS service for users with an existing Lekon
account. Its only operations are listing synced task IDs, titles and statuses,
and capturing titles to the Inbox. The user signs in to Lekon and consents to
sharing these operations with Claude. The existing local SQLite and stdio
paths and the no-tools rules for the in-app agent still apply.

Lekon verifies identity through Supabase Auth. A separate authorization
server registers one trusted confidential Claude client, requires an exact
callback and Authorization Code with S256 PKCE, and issues opaque tokens
for the one MCP resource. The hosted MCP exchanges no bearer with Supabase.
Its database login uses a private set of functions for the verified account.
Capture goes through the same RLS, entitlements, and sync-push rules as the
native app.

See the [remote connector setup](../remote-mcp/README.md) for the boundaries,
test coverage and owner-side setup.
