import { createHash, randomUUID } from "node:crypto";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { type OAuthClientProvider, UnauthorizedError } from "@modelcontextprotocol/sdk/client/auth.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import type { OAuthTokens } from "@modelcontextprotocol/sdk/shared/auth.js";
import pg from "pg";
import { chromium, type Browser, type BrowserContext } from "playwright-core";
import { configuration } from "./config.ts";

const config = configuration();
if (!config.local) throw new Error("Use a disposable loopback Supabase stack");
const target = new URL(config.resource);
const pool = new pg.Pool({ connectionString: config.database, connectionTimeoutMillis: 5_000 });
const nativeHeaders = { apikey: config.publishableKey, "content-type": "application/json" };
const testScope = "lekon:tasks";
function captureInput() {
  const now = Date.now().toString(16).padStart(12, "0");
  return {
    title: "Synthetic connector capture",
    client_ref: `${now.slice(0, 8)}-${now.slice(8)}-7${randomUUID().slice(15)}`,
  };
}
const clients: Client[] = [];
let step = "initialization";
let browser: Browser | undefined;
let browserContext: BrowserContext;

function check(condition: unknown, label: string): asserts condition {
  step = label;
  if (!condition) throw new Error(label);
  console.log(`ok - ${label}`);
}

async function account() {
  const email = `connector-${randomUUID()}@example.test`;
  const password = randomUUID();
  const res = await fetch(new URL("/auth/v1/signup", config.auth), {
    method: "POST",
    headers: nativeHeaders,
    body: JSON.stringify({ email, password }),
    redirect: "error",
  });
  check(res.ok, "disposable Auth accepts synthetic signup");
  const { access_token: token } = await res.json();
  check(typeof token === "string", "synthetic account has a native session");
  return { email, password, token };
}

async function captureRequest(token?: string) {
  return fetch(target, {
    method: "POST",
    headers: {
      accept: "application/json, text/event-stream",
      "content-type": "application/json",
      ...(token ? { authorization: `Bearer ${token}` } : {}),
    },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/call", params: {
      name: "capture", arguments: captureInput(),
    } }),
  });
}

async function pull(token: string) {
  const response = await fetch(new URL("/rest/v1/rpc/sync_pull", config.auth), {
    method: "POST",
    headers: { ...nativeHeaders, authorization: `Bearer ${token}` },
    body: JSON.stringify({ after_seq: 0, max_rows: 100 }),
  });
  check(response.ok, "native sync pull succeeds");
  return response.json();
}

async function begin() {
  let tokens: OAuthTokens | undefined;
  let verifier = "";
  let authorization: URL | undefined;
  const state = randomUUID();
  const authProvider: OAuthClientProvider = {
    redirectUrl: config.redirect,
    clientMetadata: {
      redirect_uris: [config.redirect],
      token_endpoint_auth_method: "client_secret_post",
    },
    clientInformation: () => ({ client_id: config.clientId, client_secret: config.clientSecret, issuer: config.issuer }),
    state: () => state,
    tokens: () => tokens,
    saveTokens: (value) => { tokens = value; },
    redirectToAuthorization: (url) => { authorization = url; },
    saveCodeVerifier: (value) => { verifier = value; },
    codeVerifier: () => verifier,
  };
  const client = new Client({ name: "lekon-connector-check", version: "1.0.0" });
  clients.push(client);
  const transport = new StreamableHTTPClientTransport(target, { authProvider });
  try {
    await client.connect(transport);
    throw new Error("Expected an OAuth challenge");
  } catch (error) {
    if (!(error instanceof UnauthorizedError)) throw error;
  }
  check(
    authorization instanceof URL &&
    authorization.searchParams.get("resource") === config.resource &&
    authorization.searchParams.get("scope") === testScope &&
    authorization.searchParams.get("code_challenge_method") === "S256",
    "MCP SDK discovers OAuth and requests the exact resource and scope with S256",
  );
  return {
    client, transport, authorization, state,
    connect: () => client.connect(new StreamableHTTPClientTransport(target, { authProvider })),
    tokens: () => tokens, verifier: () => verifier,
  };
}

async function browserConsent(
  flow: Awaited<ReturnType<typeof begin>>,
  user: Awaited<ReturnType<typeof account>>,
  allow: boolean,
) {
  step = "browser sign-in";
  const page = await browserContext.newPage();
  page.setDefaultTimeout(8_000);
  try {
    // Stop the OAuth redirect in the browser and inspect it locally. No callback data leaves loopback.
    await page.route((url) => url.origin + url.pathname === config.redirect,
      (route) => route.fulfill({ body: "Callback received" }));
    const initial = await page.goto(flow.authorization.href);
    check(initial?.status() === 200 && new URL(page.url()).pathname.startsWith("/connect/"),
      `browser reaches the sign-in screen (HTTP ${initial?.status()})`);
    step = "browser fills sign-in form";
    await page.getByLabel("Email").fill(user.email);
    await page.getByLabel("Password").fill(user.password);
    const [submitted] = await Promise.all([
      page.waitForResponse((response) => response.request().method() === "POST"),
      page.getByRole("button", { name: "Sign in" }).click(),
    ]);
    check(submitted.status() === 303, `browser sign-in resumes authorization (HTTP ${submitted.status()})`);
    step = "browser consent screen";
    await page.getByRole("heading", { name: "Allow Claude to access Lekon?" }).waitFor();
    const [decision] = await Promise.all([
      page.waitForResponse((response) => response.request().method() === "POST"),
      page.getByRole("button", { name: allow ? "Allow" : "Deny", exact: true }).click(),
    ]);
    check(decision.status() === 303, `consent submission resumes authorization (HTTP ${decision.status()})`);
    step = "browser follows consent redirect";
    await page.waitForURL((url) => url.origin + url.pathname === config.redirect);
    const query = new URL(page.url()).searchParams;
    check(query.get("state") === flow.state && query.get("iss") === config.issuer,
      "callback carries the expected state and issuer");
    return query;
  } catch (error) {
    const current = new URL(page.url());
    const route = ["/connect/", "/auth/", "/callback"].find((path) => current.pathname.startsWith(path));
    console.error("Browser stopped at", route ?? "a different route");
    throw error;
  } finally {
    await page.close();
  }
}

function tokenRequest(fields: Record<string, string>) {
  return fetch(new URL("/token", config.issuer), {
    method: "POST",
    body: new URLSearchParams({
      client_id: config.clientId, client_secret: config.clientSecret, ...fields,
    }),
    redirect: "error",
  });
}

async function main() {
  const unauthorized = await captureRequest();
  check(unauthorized.status === 401 &&
    unauthorized.headers.get("www-authenticate")?.includes(`resource_metadata="${config.metadata}"`),
    "401 advertises protected resource metadata");
  const resourceMetadata = await (await fetch(config.metadata)).json();
  check(resourceMetadata.resource === config.resource &&
    resourceMetadata.authorization_servers?.[0] === config.issuer,
    "resource metadata points at the exact resource and issuer");
  const serverMetadata = await (await fetch(new URL("/.well-known/oauth-authorization-server", config.issuer))).json();
  check(serverMetadata.issuer === config.issuer &&
    serverMetadata.authorization_response_iss_parameter_supported === true &&
    !serverMetadata.registration_endpoint,
    "issuer advertises RFC 9207 and has no dynamic registration");
  const { rows: [permissions] } = await pool.query(`
    select pg_has_role(current_user, 'authenticated', 'member') as inherits_native,
      has_table_privilege(current_user, 'public.tasks', 'select, insert, update, delete') as direct_tasks,
      has_function_privilege(current_user, 'public.sync_push(json)', 'execute') as direct_sync,
      has_function_privilege('authenticated', 'lekon_connector.capture(uuid,uuid,text)', 'execute') as user_can_broker
  `);
  check(!permissions.inherits_native && !permissions.direct_tasks && !permissions.direct_sync &&
    !permissions.user_can_broker, "broker login and native database role have separate privileges");

  const [a, b] = [await account(), await account()];
  check((await captureRequest(a.token)).status === 401, "MCP rejects a valid native Supabase JWT");
  check((await captureRequest(config.publishableKey)).status === 401, "MCP rejects the publishable key");
  const baseline = await pull(a.token);
  const flow = await begin();
  for (const [param, value, label] of [
    ["client_id", "unknown", "unknown client"],
    ["redirect_uri", config.redirect + "/wrong", "unregistered redirect"],
    ["redirect_uri", undefined, "omitted redirect"],
    ["resource", undefined, "omitted authorization resource"],
    ["resource", config.auth + "/rest/v1", "wrong authorization resource"],
    ["code_challenge", undefined, "missing PKCE challenge"],
    ["scope", "openid", "unapproved scope"],
  ] as const) {
    const url = new URL(flow.authorization);
    if (value === undefined) url.searchParams.delete(param);
    else url.searchParams.set(param, value);
    const response = await fetch(url, { redirect: "manual" });
    const location = response.headers.get("location");
    check(response.status === 400 || (location?.startsWith(config.redirect + "?") &&
      new URL(location).searchParams.has("error") && !new URL(location).searchParams.has("code")),
      `authorization refuses ${label}`);
  }
  step = "launch Chromium";
  browser = await chromium.launch({ channel: "chrome", headless: true });
  browserContext = await browser.newContext();
  const denied = await browserConsent(flow, a, false);
  check(denied.get("error") === "access_denied" && !denied.has("code"), "denial yields no code");
  check((await pull(a.token)).last_seq === baseline.last_seq, "failed and denied requests change no task state");

  // Use the existing account and a new browser grant for each code exchange.
  for (const resource of [undefined, config.auth + "/rest/v1"]) {
    const attempt = await begin();
    const query = await browserConsent(attempt, a, true);
    const code = query.get("code");
    check(code, "approval yields a code");
    const response = await tokenRequest({
      grant_type: "authorization_code", code, code_verifier: attempt.verifier(), redirect_uri: config.redirect,
      ...(resource ? { resource } : {}),
    });
    check(response.status === 400 && (await response.json()).error === "invalid_target",
      resource ? "exchange rejects a different resource" : "exchange rejects omitted resource");
  }

  const approved = await begin();
  const callback = await browserConsent(approved, a, true);
  const code = callback.get("code");
  check(code, "approval yields a code for the MCP SDK");
  const invalidRedirect = await tokenRequest({
    grant_type: "authorization_code", code, code_verifier: approved.verifier(),
    redirect_uri: config.redirect + "/wrong", resource: config.resource,
  });
  check(invalidRedirect.status === 400, "exchange rejects a different redirect");
  const invalidVerifier = await tokenRequest({
    grant_type: "authorization_code", code, code_verifier: "x".repeat(43),
    redirect_uri: config.redirect, resource: config.resource,
  });
  check(invalidVerifier.status === 400, "exchange rejects the wrong PKCE verifier");
  step = "MCP SDK code exchange";
  await approved.transport.finishAuth(code);
  const issued = approved.tokens();
  check(issued?.refresh_token && !issued.id_token && issued.scope === testScope,
    "exchange issues scoped access and refresh tokens without an ID token");
  step = "MCP SDK authenticates to the resource";
  await approved.connect();
  const names = (await approved.client.listTools()).tools.map((tool) => tool.name).sort().join(",");
  check(names === "capture,list", "MCP grant exposes only list and capture");
  const captureArgs = captureInput();
  const captured = await approved.client.callTool({ name: "capture", arguments: captureArgs });
  const task = (captured.structuredContent as { task?: { id: string; status: string } } | undefined)?.task;
  check(!captured.isError && task?.status === "inbox", "MCP SDK captures to Inbox");
  const aState = await pull(a.token);
  check(aState.rows.some((entry: { row: { id: string } }) => entry.row.id === task.id),
    "native sync sees the capture");
  const retry = await approved.client.callTool({ name: "capture", arguments: captureArgs });
  check(!retry.isError && (await pull(a.token)).last_seq === aState.last_seq, "capture retry keeps the sync revision");
  const bFlow = await begin();
  const bCode = (await browserConsent(bFlow, b, true)).get("code");
  check(bCode, "second account authorizes separately");
  await bFlow.transport.finishAuth(bCode);
  await bFlow.connect();
  const bList = await bFlow.client.callTool({ name: "list", arguments: {} });
  const bTasks = (bList.structuredContent as { tasks?: unknown[] } | undefined)?.tasks;
  check(!bList.isError && Array.isArray(bTasks) && bTasks.length === 0,
    "second account cannot list the first account's task");
  for (const path of ["/rest/v1/tasks", "/storage/v1/bucket", "/auth/v1/user"]) {
    const response = await fetch(new URL(path, config.auth), {
      headers: { ...nativeHeaders, authorization: `Bearer ${issued.access_token}` },
    });
    check([400, 401, 403].includes(response.status), `Supabase rejects connector bearer at ${path}`);
  }
  const rejectedWrite = await fetch(new URL("/rest/v1/rpc/sync_push", config.auth), {
    method: "POST",
    headers: { ...nativeHeaders, authorization: `Bearer ${issued.access_token}` },
    body: "[]",
  });
  check([400, 401, 403].includes(rejectedWrite.status), "Supabase rejects a connector bearer on the native write RPC");

  for (const resource of [undefined, config.auth + "/rest/v1"]) {
    const response = await tokenRequest({
      grant_type: "refresh_token", refresh_token: issued.refresh_token,
      ...(resource ? { resource } : {}),
    });
    check(response.status === 400 && (await response.json()).error === "invalid_target",
      resource ? "refresh rejects a different resource" : "refresh rejects omitted resource");
  }

  const lookup = createHash("sha256").update(issued.access_token).digest("hex");
  check((await pool.query(
    "update lekon_connector.oauth_state set payload = jsonb_set(payload, '{aud}', to_jsonb($2::text)) where kind = 'AccessToken' and lookup_key = $1",
    [lookup, config.auth],
  )).rowCount === 1, "test can substitute a different audience in a local token record");
  check((await captureRequest(issued.access_token)).status === 401, "MCP rejects a token for another audience");
  await pool.query(
    "update lekon_connector.oauth_state set payload = payload - 'aud' where kind = 'AccessToken' and lookup_key = $1",
    [lookup],
  );
  check((await captureRequest(issued.access_token)).status === 401, "MCP rejects a token missing its audience");
  await pool.query(
    "update lekon_connector.oauth_state set payload = jsonb_set(payload, '{aud}', to_jsonb($2::text)) - 'scope' where kind = 'AccessToken' and lookup_key = $1",
    [lookup, config.resource],
  );
  const insufficient = await captureRequest(issued.access_token);
  check(insufficient.status === 403 && insufficient.headers.get("www-authenticate")?.includes("insufficient_scope"),
    "MCP refuses capture when the resource token lacks its granted scope");
  await pool.query(
    "update lekon_connector.oauth_state set payload = jsonb_set(payload, '{scope}', to_jsonb($2::text)), expires_at = now() where kind = 'AccessToken' and lookup_key = $1",
    [lookup, testScope],
  );
  check((await captureRequest(issued.access_token)).status === 401, "MCP rejects an expired access token");
  const refreshedList = await approved.client.callTool({ name: "list", arguments: {} });
  check(!refreshedList.isError && approved.tokens()?.access_token !== issued.access_token &&
    approved.tokens()?.refresh_token !== issued.refresh_token,
    "MCP SDK refreshes an expired token and rotates its refresh token");
  check((await pull(a.token)).last_seq === aState.last_seq, "rejected credentials leave sync state unchanged");
}

try {
  await main();
} catch {
  // Assertions and browser exceptions may include URLs, headers, or form values.
  console.error(`Connector check failed at ${step}`);
  process.exitCode = 1;
} finally {
  for (const client of clients) await client.close();
  await browser?.close();
  await pool.end();
}
