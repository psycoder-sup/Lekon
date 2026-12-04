#!/bin/bash
# Measures the API gateway's request body limit of a Supabase project (docs/SYNC_OPERATIONS.md, setup step 10). Supabase shows no
# setting for it, so this posts bodies of growing size to rpc/sync_push with only the publishable key and says which layer answered:
# PostgREST (its errors carry `Proxy-Status: PostgREST`: the body got through the gateway), the gateway (HTTP 413 without that
# header), or neither (no answer, a timeout: inconclusive, never taken for the gateway). Nothing is written: the publishable key may not
# call sync_push. Exit 0 when a 4 MB call gets through, 1 when the gateway stops one, 2 when the answer is inconclusive.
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
import subprocess, sys
url, key, work = sys.argv[1].rstrip("/"), sys.argv[2], sys.argv[3]

def classify(status, headers):
    """Which layer answered: PostgREST marks every error it sends with `Proxy-Status: PostgREST; error=...`; a 413 without it is the
    gateway's; no answer at all (a timeout, a dropped connection) or anything else proves nothing either way."""
    if any(h.lower().startswith("proxy-status:") and "postgrest" in h.lower() for h in headers):
        return "postgrest"
    if status == "413":
        return "gateway"
    return "inconclusive"

results = {}
for mb in (1, 3.9, 4.5, 16, 64):
    path = f"{work}/body.json"
    size = int(mb * 1024 * 1024)
    with open(path, "w") as handle:
        handle.write('[{"pad": "' + "x" * (size - 14) + '"}]')
    out = subprocess.run(["curl", "-s", "-o", f"{work}/answer", "-D", f"{work}/headers", "-w", "%{http_code}", "--max-time", "120",
                          "-X", "POST", "-H", f"apikey: {key}", "-H", "Content-Type: application/json", "--data-binary", f"@{path}",
                          f"{url}/rest/v1/rpc/sync_push"], capture_output=True, text=True)
    status = out.stdout.strip()
    try:
        headers = open(f"{work}/headers", errors="replace").read().splitlines()
    except OSError:
        headers = []
    layer = classify(status, headers) if status not in ("", "000") else "inconclusive"
    results[mb] = layer
    detail = {"postgrest": "answered by PostgREST (got through the gateway)", "gateway": "stopped by the gateway (413)",
              "inconclusive": "inconclusive (no answer, a timeout, or neither a PostgREST error nor a 413)"}[layer]
    print(f"{mb:>5} MB: HTTP {status if status not in ('', '000') else 'none'} (curl exit {out.returncode}), {detail}")

small = [results[3.9], results[4.5]]
if all(r == "postgrest" for r in small):
    print("\nOK: a 4 MB sync call reaches sync_push.")
    code = 0
elif "gateway" in small:
    print("\nPROBLEM: the gateway stops bodies of 4.5 MB or less. Lower SyncBatches.Limits.server.bytes before any release.")
    code = 1
else:
    print("\nINCONCLUSIVE: a 3.9 or 4.5 MB body got no clear answer. Check the network and run it again; do not release on this result.")
    code = 2
large = results[64]
print({"gateway": "The gateway stops very large bodies (64 MB got a 413).",
       "postgrest": "Note: even 64 MB reached PostgREST; the gateway sets no low limit. sync_push still refuses anything over 4 MB.",
       "inconclusive": "The 64 MB body got no clear answer (a timeout or a dropped connection is not proof of a gateway limit)."}[large])
sys.exit(code)
PY
