# Agent instructions

Shared instructions for Claude Code and Codex. Read `AGENT.md` for the project
overview, commands, conventions, and Git workflow, then read `docs/MVP.md`,
`docs/MCP_CONTRACT.md`, and `docs/DECISIONS.md` for scope and design.

The maintainer's review-gate scripts (the `local-review` skill and its hooks) are not part of this repository. `.claude/settings.json` and `.codex/hooks.json` call them from `.agents/` (gitignored) and do nothing when that folder is absent.

## Commands

The build and test commands are in `AGENT.md` under "Commands". Before you open a PR,
run from the repo root:

```bash
swift build --scratch-path /tmp/lekon-build
swift test --scratch-path /tmp/lekon-build
python3 scripts/mcp_smoke.py /tmp/lekon-build/debug/LekonMCP
```

## Review and PRs

Review: REVIEW.md says what a bad change looks like here and how findings are reported. The local review is the main review; no automatic reviewer runs on GitHub.

Local review (maintainers with the private `.agents/` gate installed): run the `local-review` skill (`/local-review` in Claude Code, `$local-review` in Codex) before `gh pr create`. It runs a code review and a security review in fresh reviewer sessions under `REVIEW.md` and records the result in `.local-code-review-status.csv` (gitignored). Hooks deny `gh pr create` until that file records both reviews of `HEAD`, each passed or accepted by the user. Any new commit makes the status stale. The hooks are a guardrail against forgetting the review, not a security boundary: `bash -c`, a script or `gh api` still reach GitHub. The hooks are in `.claude/settings.json` (Claude Code) and `.codex/hooks.json` (Codex, after you trust the project and approve the hooks in `/hooks`).

PRs: before gh pr create, read .github/pull_request_template.md and fill every section in its order, keeping each heading as written; do not use a Summary/Test plan body. A hook denies a body that skips a heading.

## Model preferences

- Never use Astra (including `gpt-6-astra`) unless the user explicitly commands its use, including for subagents, reviews, panels, or fallbacks.
- Default pstack roles to `gpt-6.1-sol` with `reasoning_effort: high` (pstack budget: medium); pass model and reasoning effort separately.
- If a configured model is unavailable, inherit the parent only when it is not Astra; otherwise ask for an available non-Astra model.
- Skip and report an unavailable different-family judge rather than selecting Astra automatically.
