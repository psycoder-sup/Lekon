# Reviewing Lekon

Policy for every review of this repo: by a person, by the maintainer's `local-review` skill
(private, in the gitignored `.agents/`), and by the PR reviewer, if the repo has one. `AGENTS.md` covers the stack and layout; this file covers what a bad
change looks like here and how to report it. Owned by the tech lead; tuned when findings
are rated.

## What failure looks like here

The rules come from the design documents and apply to the code that implements them:
`Sources/LekonCore` (store, dates, transactions), `Sources/LekonMCP` (the tools),
`Sources/LekonAgent` (the agent runner) and `Sources/LekonApp`. Read the changed
implementation before reporting a violation; do not report a planned feature as a
regression merely because it is not built yet.

1. **Capture bypasses Inbox or retries duplicate tasks.** `docs/MCP_CONTRACT.md` defines `capture` as Inbox-only and `client_ref` as an idempotency key; a retry must not create a second task.
2. **Clarification leaves a half-created project or invalid task.** `docs/MCP_CONTRACT.md` makes `clarify` a single decision including project creation, and rejects `waiting_for` without `waiting_on` and `scheduled` without `due`.
3. **Today changes task status or loses commitment history.** `docs/DECISIONS.md` decision 0004 requires computed Must/Committed/Available bands, a separate commitment history rather than an overwritten stamp, and, as amended, unfinished commitments carried over to the next day without changing status: one row per day, through `LekonStore.carryOverToToday()`, never putting back a task the user took off today.
4. **MCP dates, provenance, or incomplete reads mislead the assistant.** `docs/MCP_CONTRACT.md` assigns relative-date parsing in the user's timezone and source identity to the server, and requires cursor paging without silent truncation of the backlog.
5. **Tool descriptions let an assistant make personal or destructive decisions for the user.** The guardrails in `docs/MCP_CONTRACT.md` require explicit Today intent, asking before Someday, waiting only after contacting someone, and proposing a drop rather than deciding it; permanent deletion is outside the contract.
6. **A model call files work, touches credentials, or gets tools.** `docs/DECISIONS.md` decisions 0005 and 0010 allow a model call only through the user's own unmodified `claude` or `codex` binary, run with no tools and no MCP server, and the AI only proposes: nothing leaves `inbox` until the user accepts. The one exception is decision 0011: a command the user typed into the quick capture bar is applied as a validated plan of Lekon operations, in one transaction, with Undo, and drops, archives and bulk changes wait for Run. A change is bad if it writes a task from model output without an accept outside that path, lets a 0011 plan run a step outside its closed list or skip its confirmation, loses the typed text when the agent fails, reads, stores, or forwards a vendor credential or token, implements a vendor login flow inside Lekon, starts sign-in without a user click, modifies the binary or its auth methods, hands the agent a tool or the Lekon MCP server, or accepts a proposal outside one transaction. Sync to the user's own account, through the app process, is allowed under decision 0012 (`docs/design/sync.md`). A change is also bad if it replaces local SQLite as the working store, sends task data anywhere but the user's own account on the configured Supabase project, makes a network call from a build with no project configured or while nobody is signed in, gives the MCP helper or the agent network access or the session, stores the session anywhere but the Keychain, ships a service role key, commits any secret, the project URL or the publishable key, skips the privacy notice before sign-up or the CAPTCHA outside a debug build on the local stack, or weakens RLS, the entitlement checks, the size and rate limits, or CAPTCHA. Remote MCP stays deferred under decision 0007.
7. **Review gate weakened.** A change to `.claude/settings.json` or `.codex/hooks.json` (or, in the maintainer's private copy, `.agents/`) lets `gh pr create` through without a passing or accepted local review of `HEAD`, makes a hook block every shell call (a hook that exits 2 on its own error), or makes a hook fail when `.agents/` is absent.

## Passes

- **Bugs**: the failure modes above first, then logic errors, broken edge cases,
  regressions, unhandled failure paths.
- **Security**: injection, authentication or authorisation gaps, secrets or personal
  data in logs, errors and responses.
- **Compliance**: the change does what its PR says, follows the conventions in
  `AGENTS.md` and the decisions in `docs/DECISIONS.md`, and matches any spec or plan it cites
  (an issue, a spec or a design doc, where an unrecorded deviation is a
  finding).

## Risk tiers

The change sets the tier, not the author. A PR takes the tier of its riskiest file.

| Tier | Paths | Human approvals |
|---|---|---|
| High | `docs/MCP_CONTRACT.md`, `docs/MVP.md`, `docs/DECISIONS.md`; the review gate: `.claude/`, `.codex/`, `.github/`, `REVIEW.md`, `AGENTS.md`; CI workflows (`.github/workflows/**`), infrastructure and deployment configuration when introduced | One, plus a careful read of the evidence |
| Medium | Everything else that ships | One |
| Low | Docs, comments, tests only, fixtures, scripts | None once CI and the review are clean |

An agent's approval never counts as a person's. The person who prompted the agent that
wrote a PR is its first reviewer.

## How to report

- **Evidence or it did not happen.** Every finding names a file and line in this diff or
  the code it calls, and a concrete input or sequence that goes wrong. Do not infer a bug
  from a name or a comment. If you could not confirm it by reading the code, drop it.
- **Tag every finding** with one of:
  - **Important**: one of the failure modes above, or a correctness bug a user would hit.
  - **Nit**: style, naming, simplification. At most **3** per review; skip the rest.
  - **Pre-existing**: a real bug in code this PR did not change. Say so, so it is not
    blamed on the author, and do not block on it.
- **Flag the class, not the line.** If the same mistake appears in several places, say
  so once and list them all.
- **Do not repeat yourself.** On a re-review, read your earlier comments first. Do not
  post a finding that is already open or that the author answered.
- **Summary first line** is a count: `2 Important, 1 Nit, 0 Pre-existing.` If there is
  nothing to fix, say `No issues found.` and stop.

## Every finding gets an answer

The author fixes it or resolves the thread with a one-line reason (wrong, intentional,
not worth it). A thread left open blocks the merge.

## Re-review rounds

After the first review, review only the commits pushed since the last review. After three
rounds on one PR, stop posting line comments and ask the author whether the approach
itself is the problem.

## Do not report

- Generated SwiftPM state and build output: `.build/**`, `build/**`, `.swiftpm/**`.
- Resolved dependency lockfiles such as `Package.resolved`; review dependency intent in the manifest and inspect resolution only when diagnosing a concrete dependency defect.
- Vendored dependency source and generated artifacts; report defects in their handwritten source or configuration instead.
- Local worktree copies under `.worktrees/**` and `.claude/worktrees/**`.
- Anything CI already enforces (formatting, lint rules, type errors).

## When a review repeats itself

If the same kind of comment comes up on two PRs, it belongs in a rule, not in a third
comment: add it to `AGENTS.md` under `## Recurring review findings`, to this file, or to a test.
