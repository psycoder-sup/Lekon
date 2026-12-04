#!/usr/bin/env bash
# Two isolated Lekon instances, each with its own empty database, sync through the LOCAL Supabase stack (supabase/, ports 544xx):
# a capture, a completion and an Undo (docs/design/sync.md, phase 5). Both launch through the e2e harness with `open -g`, so neither
# takes focus; only Mac A's capture bar is typed into.
#
#   e2e/sync-two-macs.sh        # needs Docker, the Supabase CLI and the macos-e2e-kit; starts the stack if needed
set -euo pipefail
cd "$(dirname "$0")/.."
KIT_ROOT="${E2E_KIT_ROOT:-$HOME/.claude/plugins/cache/macos-e2e-kit/macos-e2e-kit/0.2.0}"

supabase status >/dev/null 2>&1 || supabase start
eval "$(supabase status -o env | grep -E '^(API_URL|ANON_KEY)=')"
export LEKON_SUPABASE_URL="$API_URL" LEKON_SUPABASE_ANON_KEY="$ANON_KEY"

work="$(mktemp -d "${TMPDIR:-/tmp}/lekon-sync-e2e.XXXXXX")"
down() {
  E2E_INSTANCE=syncA bash e2e/harness.sh down >/dev/null 2>&1 || true
  E2E_INSTANCE=syncB bash e2e/harness.sh down >/dev/null 2>&1 || true
}
trap down EXIT

sock() { sed -n 's/.*SOCK=\(.*\)$/\1/p' | tail -1; }
sock_a="$(E2E_INSTANCE=syncA LEKON_DATABASE_PATH="$work/a/lekon.sqlite" bash e2e/harness.sh up --force | tee /dev/stderr | sock)"
# The second instance reuses the first one's build (same scratch path) through SCRATCH_PATH.
sock_b="$(E2E_INSTANCE=syncB SCRATCH_PATH=/tmp/lekon-build-e2e-syncA LEKON_DATABASE_PATH="$work/b/lekon.sqlite" bash e2e/harness.sh up --force | tee /dev/stderr | sock)"
[ -n "$sock_a" ] && [ -n "$sock_b" ] || { echo "✗ an instance did not report its socket" >&2; exit 1; }

LEKON_E2E_PEER_SOCK="$sock_b" LEKON_E2E_KIT_LIB="$KIT_ROOT/node/lib.mjs" node "$KIT_ROOT/node/runner.mjs" --dir Tests/e2e-sync --sock "$sock_a" --timeout 180000
