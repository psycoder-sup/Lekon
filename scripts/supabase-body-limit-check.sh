#!/bin/bash
# Measures the API gateway's request body limit of a Supabase project (docs/SYNC_OPERATIONS.md, setup step 10). Supabase shows no
# setting for it, so this posts bodies of growing size to rpc/sync_push with only the publishable key and says which layer answered:
# PostgREST (a JSON error with a "code": the body got through the gateway) or the gateway itself (anything else). Nothing is written:
# the publishable key may not call sync_push.
#
#   scripts/supabase-body-limit-check.sh https://<project ref>.supabase.co <publishable key>
#
# Expected: every body up to 4.5 MB reaches PostgREST (so a 4 MB sync call, the most the app sends, always reaches sync_push, which
# refuses anything larger itself), and the 64 MB one is stopped by the gateway. If a body of 4.5 MB or less is stopped by the gateway,
# the app's 4 MB calls would fail: lower SyncBatches.Limits.server.bytes below what got through, before any release.
set -euo pipefail
url="${1:?usage: supabase-body-limit-check.sh URL PUBLISHABLE_KEY}" key="${2:?usage: supabase-body-limit-check.sh URL PUBLISHABLE_KEY}"
work="$(mktemp -d -t lekon-body)"
trap 'rm -rf "$work"' EXIT
python3 - "$url" "$key" "$work" <<'PY'
import json, subprocess, sys
url, key, work = sys.argv[1].rstrip("/"), sys.argv[2], sys.argv[3]
results = {}
for mb in (1, 3.9, 4.5, 16, 64):
    path = f"{work}/body.json"
    size = int(mb * 1024 * 1024)
    with open(path, "w") as handle:
        handle.write('[{"pad": "' + "x" * (size - 14) + '"}]')
    out = subprocess.run(["curl", "-s", "-o", f"{work}/answer", "-w", "%{http_code}", "--max-time", "120", "-X", "POST",
                          "-H", f"apikey: {key}", "-H", "Content-Type: application/json", "--data-binary", f"@{path}",
                          f"{url}/rest/v1/rpc/sync_push"], capture_output=True, text=True)
    status = out.stdout.strip() or "no answer"
    try:
        body = json.load(open(f"{work}/answer"))
        postgrest = isinstance(body, dict) and ("code" in body or "error" in body)
    except (ValueError, OSError):
        postgrest = False
    layer = "PostgREST (got through the gateway)" if postgrest else "the gateway (stopped there)"
    results[mb] = postgrest
    print(f"{mb:>5} MB: HTTP {status}, answered by {layer}")
ok = results[4.5] and results[3.9]
print("\nOK: a 4 MB sync call reaches sync_push." if ok else
      "\nPROBLEM: the gateway stops bodies of 4.5 MB or less. Lower SyncBatches.Limits.server.bytes before any release.")
print("The gateway stops very large bodies." if not results[64] else
      "Note: even 64 MB reached PostgREST; the gateway sets no low limit. sync_push still refuses anything over 4 MB.")
sys.exit(0 if ok else 1)
PY
