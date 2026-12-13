// Run against a disposable local stack with the lekon-mcp Edge Function served.
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import type { CallToolResult } from "@modelcontextprotocol/sdk/types.js";

const api = new URL(Deno.env.get("LEKON_API_URL")!);
const key = Deno.env.get("LEKON_ANON_KEY")!;
const publishable = Deno.env.get("LEKON_PUBLISHABLE_KEY");
const db = Deno.env.get("LEKON_DB_CONTAINER")!;
if (
  api.protocol !== "http:" ||
  !["127.0.0.1", "localhost"].includes(api.hostname) ||
  api.username || api.password || !key || !/^supabase_db_[\w.-]+$/.test(db)
) {
  throw new Error("MCP checks require a disposable local Supabase stack");
}
const endpoint = new URL("/functions/v1/lekon-mcp", api);
const rpcHeaders = {
  accept: "application/json, text/event-stream",
  "content-type": "application/json",
  "mcp-protocol-version": "2025-11-25",
};
const listMessage = JSON.stringify({
  jsonrpc: "2.0",
  id: 1,
  method: "tools/list",
});
const clients: Client[] = [];
const accounts: string[] = [];

function check(value: unknown, message: string): asserts value {
  if (!value) throw new Error(message);
  console.log(`ok - ${message}`);
}

async function json(
  path: string,
  body: unknown,
  token?: string,
  expected = 200,
) {
  const response = await fetch(new URL(path, api), {
    method: "POST",
    headers: {
      apikey: key,
      "content-type": "application/json",
      ...(token ? { authorization: `Bearer ${token}` } : {}),
    },
    body: JSON.stringify(body),
    redirect: "error",
  });
  if (response.status !== expected) {
    throw new Error(`${path} returned ${response.status}`);
  }
  return await response.json();
}

async function account() {
  const session = await json("/auth/v1/signup", {
    email: `mcp-${crypto.randomUUID()}@example.test`,
    password: crypto.randomUUID(),
  });
  const id = session.user?.id;
  if (
    typeof id !== "string" || !/^[0-9a-f-]{36}$/.test(id) ||
    !session.access_token
  ) {
    throw new Error("Expected a confirmed local account");
  }
  accounts.push(id);
  return { id, token: session.access_token as string };
}

async function connect(token: string) {
  const client = new Client({ name: "lekon-mcp-check", version: "1.0.0" });
  clients.push(client);
  const transport = new StreamableHTTPClientTransport(endpoint, {
    requestInit: { headers: { authorization: `Bearer ${token}`, apikey: key } },
  });
  await client.connect(transport);
  check(
    client.getServerVersion()?.name === "Lekon" && !transport.sessionId,
    "SDK initializes without a server session",
  );
  return client;
}

async function sql(statement: string) {
  const command = new Deno.Command("docker", {
    args: [
      "exec",
      db,
      "psql",
      "-X",
      "-q",
      "-U",
      "postgres",
      "-d",
      "postgres",
      "-v",
      "ON_ERROR_STOP=1",
      "-c",
      statement,
    ],
  });
  if (!(await command.output()).success) {
    throw new Error("Local fixture SQL failed");
  }
}

function ref(millis = Date.now()): string {
  const time = millis.toString(16).padStart(12, "0");
  const suffix = crypto.randomUUID().slice(14);
  return `${time.slice(0, 8)}-${time.slice(8)}-7${suffix.slice(1)}`;
}

const list = (
  client: Client,
  args: Record<string, unknown> = {},
): Promise<CallToolResult> =>
  client.callTool({ name: "list", arguments: args });
const capture = (
  client: Client,
  title: string,
  client_ref: string,
): Promise<CallToolResult> =>
  client.callTool({ name: "capture", arguments: { title, client_ref } });
const pull = (token: string, after_seq = 0) =>
  json("/rest/v1/rpc/sync_pull", { after_seq, max_rows: 100 }, token);
const push = (token: string, rows: unknown[]) =>
  json("/rest/v1/rpc/sync_push", rows, token);

async function raw(
  status: number,
  label: string,
  token?: string,
  override: Record<string, string> = {},
  body: BodyInit = listMessage,
  method = "POST",
) {
  const response = await fetch(endpoint, {
    method,
    headers: {
      apikey: key,
      ...rpcHeaders,
      ...(token ? { authorization: `Bearer ${token}` } : {}),
      ...override,
    },
    body: method === "POST" ? body : undefined,
    redirect: "error",
  });
  check(
    response.status === status,
    `${label} (HTTP ${status}, got ${response.status})`,
  );
  await response.body?.cancel();
  return response.headers;
}

try {
  const a = await account();
  const b = await account();

  const challenge = await raw(401, "API key alone is unauthorized");
  check(
    challenge.get("www-authenticate") === "Bearer",
    "unauthorized includes a bearer challenge",
  );
  await raw(401, "anon bearer is unauthorized", key);
  if (publishable) {
    await raw(401, "publishable key alone is unauthorized", undefined, {
      apikey: publishable,
    });
    await raw(
      401,
      "publishable key cannot serve as a user bearer",
      publishable,
      { apikey: publishable },
    );
  }
  await raw(401, "invalid bearer is unauthorized", "not.a.jwt");
  await raw(403, "foreign Origin is rejected", a.token, {
    origin: "https://example.test",
  });
  await raw(403, "opaque Origin is rejected", a.token, { origin: "null" });
  const method = await raw(
    405,
    "GET declines the optional SSE stream",
    a.token,
    {},
    "",
    "GET",
  );
  check(method.get("allow") === "POST", "405 advertises POST");
  await raw(
    405,
    "DELETE cannot terminate a stateless session",
    a.token,
    {},
    "",
    "DELETE",
  );
  await raw(400, "unknown protocol version is rejected", a.token, {
    "mcp-protocol-version": "1900-01-01",
  });
  await raw(406, "missing SSE media type is rejected", a.token, {
    accept: "application/json",
  });
  await raw(406, "zero-weight media type is rejected", a.token, {
    accept: "application/json, text/event-stream;q=0",
  });
  await raw(415, "wrong request media type is rejected", a.token, {
    "content-type": "text/plain",
  });
  await raw(400, "malformed JSON reaches the SDK parser", a.token, {}, "{");
  await raw(
    400,
    "invalid UTF-8 is rejected",
    a.token,
    {},
    Uint8Array.of(0xc3, 0x28),
  );
  await raw(
    400,
    "JSON-RPC batches are rejected",
    a.token,
    {},
    `[${listMessage}]`,
  );
  await raw(413, "oversized body is rejected", a.token, {}, " ".repeat(16_385));
  const stream = new ReadableStream({
    start(controller) {
      controller.enqueue(new Uint8Array(8192));
      controller.enqueue(new Uint8Array(8193));
      controller.close();
    },
  });
  await raw(413, "oversized streaming body is rejected", a.token, {}, stream);

  const ca = await connect(a.token);
  const cb = await connect(b.token);
  const names = (await ca.listTools()).tools.map(({ name }: { name: string }) =>
    name
  ).sort();
  check(
    names.join(",") === "capture,list",
    "SDK discovers the two expected tools",
  );

  const reference = ref();
  const pair: CallToolResult[] = await Promise.all([
    capture(ca, "MCP fixture A", reference),
    capture(ca, "MCP fixture A", reference),
  ]);
  const created = pair.find((reply) => !reply.isError);
  check(created, "at least one concurrent capture succeeds");
  const first = created.structuredContent?.task as {
    id: string;
    status: string;
    title: string;
  };
  check(
    !created.isError && first?.status === "inbox",
    "SDK captures a task in Inbox",
  );
  check(
    pair.every((reply) =>
      reply.isError
        ? (reply.structuredContent?.error as { code: string })?.code === "busy"
        : (reply.structuredContent?.task as { id: string })?.id === first.id
    ),
    "concurrent retries return the same ID or the sync RPC's busy refusal",
  );
  const aPull = await pull(a.token);
  check(
    aPull.last_seq === 1 && aPull.rows.length === 1,
    "concurrent capture creates one task and one sync revision",
  );
  const row = aPull.rows.find((entry: { row: { id: string } }) =>
    entry.row.id === first.id
  )?.row;
  check(
    row?.fields.title === first.title && row?.fields.source === "mcp:http",
    "ordinary sync pull sees MCP ID, title, and source",
  );

  const replay = await capture(ca, first.title, reference);
  check(
    !replay.isError &&
      (replay.structuredContent?.task as { id: string })?.id === first.id,
    "same reference returns the same ID",
  );
  const different = await capture(ca, "Different fixture title", reference);
  check(
    different.isError &&
      (different.structuredContent?.error as { code: string })?.code ===
        "capture_conflict",
    "same reference with different title is refused",
  );
  check(
    (await pull(a.token)).last_seq === aPull.last_seq,
    "retries do not consume a sync revision",
  );
  check(
    (await capture(ca, "Old reference", ref(Date.now() - 86_401_000))).isError,
    "expired capture references are refused",
  );
  check(
    (await capture(ca, " ", ref())).isError,
    "blank capture title is refused",
  );
  check(
    (await list(ca, { limit: 101 })).isError,
    "oversized list page is refused",
  );
  check(
    (await list(ca, { user_id: b.id })).isError,
    "tool input cannot select a different owner",
  );

  const bList = (await list(cb)).structuredContent?.tasks;
  check(
    Array.isArray(bList) && bList.length === 0,
    "second caller cannot list first caller's task",
  );
  const foreign = await cb.callTool({
    name: "capture",
    arguments: {
      title: "Foreign mutation fixture",
      client_ref: reference,
      id: first.id,
      user_id: a.id,
    },
  });
  check(foreign.isError, "capture cannot target a foreign owner or task ID");
  const bCreated = await capture(cb, "MCP fixture B", reference);
  const bTask = bCreated.structuredContent?.task as { id: string };
  check(
    !bCreated.isError && bTask?.id !== first.id,
    "same capture reference creates an independent task for the second caller",
  );
  const bPull = await pull(b.token);
  check(
    (await pull(a.token)).last_seq === aPull.last_seq &&
      bPull.rows.length === 1 && bPull.rows[0].row.id === bTask.id,
    "second caller cannot change the first caller's task or sync head",
  );

  const clock = `${
    Date.now() + 1000
  }-0000-aaaaaaaa-0000-4000-8000-00000000000a`;
  const renamed = {
    ...row,
    fields: { ...row.fields, title: "Renamed through sync" },
    clocks: { ...row.clocks, title: clock },
  };
  check(
    (await push(a.token, [renamed])).accepted === 1,
    "ordinary sync push can edit an MCP capture",
  );
  check(
    (await capture(ca, first.title, reference)).isError,
    "capture replay cannot overwrite a later sync edit",
  );
  const seed = {
    ...row,
    id: crypto.randomUUID(),
    fields: { ...row.fields, title: "Seeded through sync" },
  };
  check(
    (await push(a.token, [seed])).accepted === 1,
    "ordinary sync push seeds a second task",
  );
  const page1 = (await list(ca, { limit: 1 })).structuredContent!;
  const page2 = (await list(ca, { limit: 1, cursor: page1.next_cursor }))
    .structuredContent!;
  const titles = [
    ...page1.tasks as { title: string }[],
    ...page2.tasks as { title: string }[],
  ].map((task) => task.title).sort();
  check(
    typeof page1.next_cursor === "string" && page2.next_cursor === null &&
      titles.join(",") === "Renamed through sync,Seeded through sync",
    "SDK list paginates over caller's sync changes",
  );

  const tombstone = {
    table: "tasks",
    id: first.id,
    fields: {},
    clocks: {
      deleted: `${Date.now() + 2000}-0000-aaaaaaaa-0000-4000-8000-00000000000a`,
    },
  };
  check(
    (await push(a.token, [tombstone])).accepted === 1,
    "ordinary sync push tombstones the capture",
  );
  check(
    (await capture(ca, first.title, reference)).isError &&
      ((await list(ca)).structuredContent?.tasks as { id: string }[]).every((
        task,
      ) => task.id !== first.id),
    "capture replay does not resurrect a tombstone",
  );

  await sql(
    `update public.entitlements set plan = 'none' where user_id = '${b.id}'`,
  );
  const lapsed = await capture(cb, "Lapsed account write", ref());
  check(
    lapsed.isError &&
      (lapsed.structuredContent?.error as { code: string })?.code ===
        "not_entitled",
    "sync entitlement blocks capture",
  );
  check(
    !(await list(cb)).isError,
    "lapsed account can still read under the existing sync policy",
  );

  await sql(
    `update auth.users set banned_until = now() + interval '1 hour' where id = '${b.id}'`,
  );
  await raw(
    403,
    "disabled account cannot use a previously issued bearer",
    b.token,
  );
  const logout = await fetch(new URL("/auth/v1/logout", api), {
    method: "POST",
    headers: { apikey: key, authorization: `Bearer ${a.token}` },
    redirect: "error",
  });
  check(logout.status === 204, "local Auth revokes the first session");
  await raw(401, "revoked session bearer is unauthorized", a.token);
} finally {
  await Promise.all(clients.map((client) => client.close()));
  for (const id of accounts) {
    await sql(`delete from auth.users where id = '${id}'`);
  }
}
