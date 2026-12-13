# Lekon MCP over local HTTP

The local Supabase Edge Function serves Streamable HTTP at
`http://127.0.0.1:54421/functions/v1/lekon-mcp`. It exposes two tools for
tasks that have synced to the signed-in account.

| Tool | Input | Result |
| --- | --- | --- |
| `list` | Optional `limit` (1–100, default 25) and `cursor` | Task `id`, `title`, and `status`, ordered by ID. Use `next_cursor` as `cursor` until it is null. |
| `capture` | `title` and a newly generated, lowercase UUIDv7 `client_ref` | The captured Inbox task's `id`, `title`, and `status`. |

Use the same reference and title for a retry within 24 hours of the UUIDv7
timestamp. A retry keeps the same ID and sync revision. If the saved title has
changed or the task is gone, the call reports `capture_conflict`. Use a fresh
reference for a distinct capture. The server handles requests up to 16 KiB.

## Connect a local client

Use a disposable Supabase stack. Start it with `supabase start`, then run
`supabase functions serve lekon-mcp --env-file <local-env-file>` in that
working directory with `LEKON_LOCAL_MCP=1` in the file. The function also
requires the local CLI gateway hostname in `SUPABASE_URL`. The default URL
above uses the ports in this repository's config. If you changed them, use the
API URL reported by `supabase status`. For Claude's hosted OAuth connector,
see the [remote connector setup](../../../remote-mcp/README.md).

Use a local Supabase account with a confirmed email and password. The
following example uses Deno 2 and the MCP TypeScript SDK 1.29.0. Supply the
local key, email, and password via the indicated environment variables.
The example keeps the access token in the process and prints the tool names.

```ts
import { Client } from "npm:@modelcontextprotocol/sdk@1.29.0/client/index.js";
import { StreamableHTTPClientTransport } from "npm:@modelcontextprotocol/sdk@1.29.0/client/streamableHttp.js";

const api = "http://127.0.0.1:54421";
const apikey = Deno.env.get("LEKON_ANON_KEY")!; // Local anon or publishable key
const response = await fetch(`${api}/auth/v1/token?grant_type=password`, {
  method: "POST",
  headers: { apikey, "content-type": "application/json" },
  body: JSON.stringify({
    email: Deno.env.get("LEKON_LOCAL_EMAIL"),
    password: Deno.env.get("LEKON_LOCAL_PASSWORD"),
  }),
});
if (!response.ok) throw new Error(`Local sign-in failed (HTTP ${response.status})`);
const { access_token } = await response.json();

const client = new Client({ name: "lekon-local", version: "1.0.0" });
try {
  await client.connect(new StreamableHTTPClientTransport(
    new URL(`${api}/functions/v1/lekon-mcp`),
    { requestInit: { headers: { apikey, authorization: `Bearer ${access_token}` } } },
  ));
  console.log((await client.listTools()).tools.map((tool) => tool.name));
} finally {
  await client.close();
}
```

Run the example with
`deno run --allow-net=127.0.0.1:54421 --allow-env=LEKON_ANON_KEY,LEKON_LOCAL_EMAIL,LEKON_LOCAL_PASSWORD client.ts`.

The tested client is the SDK's `StreamableHTTPClientTransport`. Other native
clients need Streamable HTTP and must let you supply a user bearer on every
request. The endpoint uses JSON responses and rejects requests with an
`Origin` header. The local access token expires after the configured
`jwt_expiry` (one hour by default). Sign in again or refresh through Supabase
Auth and replace the bearer. This setup has no MCP OAuth registration or
consent flow.

## Sync behavior

Each request verifies the user session through Supabase Auth with the public
project key. It uses that same bearer for account-scoped PostgREST reads under
RLS and for capture through `sync_push`. The sync RPC owns clock merges,
entitlements, write limits, and revision allocation. Lapsed accounts may still
read under the sync policy. No separate task store or direct write path is
needed.

Completion and reopening are omitted because the app updates the task and
Today commitment history in one transaction for its local day.
`sync_push` merges supplied field groups and has no conditional task
transition or commitment lookup in that transaction. A read followed by a
push could use stale state or omit a concurrent commitment.

## Run the local check

Use the disposable stack instructions in the [Supabase README](../../README.md).
With the function served from this checkout and `SUPABASE_WORKDIR` pointing
at the disposable stack, run from the repository root.

```sh
eval "$(supabase status --workdir "$SUPABASE_WORKDIR" -o env | grep -E '^(API_URL|ANON_KEY|PUBLISHABLE_KEY)=')"
LEKON_API_URL="$API_URL" LEKON_ANON_KEY="$ANON_KEY" \
LEKON_PUBLISHABLE_KEY="$PUBLISHABLE_KEY" LEKON_DB_CONTAINER="supabase_db_lekon-2" \
deno run --allow-net --allow-env=LEKON_API_URL,LEKON_ANON_KEY,LEKON_PUBLISHABLE_KEY,LEKON_DB_CONTAINER \
  --allow-run=docker --config supabase/functions/lekon-mcp/deno.json supabase/tests/mcp_check.ts
```

Set `LEKON_DB_CONTAINER` to the name of the disposable database container.
The check creates and cleans up two synthetic users, drives the actual
endpoint with the SDK, and verifies the tools against the existing sync RPCs.
