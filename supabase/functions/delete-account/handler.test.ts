// deno test supabase/functions/delete-account/  (run by supabase/tests/run.sh). Auth is stubbed; the live path is in api_check.py.
import { handle, signedInRecently } from "./handler.ts";

const now = 1_800_000_000;
const env = { url: "http://auth.test", key: "service-key-for-tests" };

function token(payload: Record<string, unknown>): string {
  const encode = (value: unknown) => btoa(JSON.stringify(value)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  return `${encode({ alg: "none" })}.${encode(payload)}.signature`;
}

const user = "2f5b5e71-dff9-4893-bde6-f4c28337ff31";
const fresh = token({ sub: user, amr: [{ method: "password", timestamp: now - 10 }] });

type Call = { url: string; method: string; headers: Headers };

async function run(request: Request, authUser: number | { id: string } = { id: user }, deleteStatus = 200) {
  const calls: Call[] = [];
  const original = globalThis.fetch;
  globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
    const url = String(input);
    calls.push({ url, method: init?.method ?? "GET", headers: new Headers(init?.headers) });
    if (url.endsWith("/auth/v1/user")) {
      return typeof authUser === "number" ? new Response("{}", { status: authUser }) : new Response(JSON.stringify(authUser), { status: 200 });
    }
    return new Response("{}", { status: deleteStatus });
  }) as typeof fetch;
  try {
    const response = await handle(request, env, () => now);
    return { status: response.status, body: await response.json(), calls };
  } finally {
    globalThis.fetch = original;
  }
}

function post(bearer?: string): Request {
  return new Request("http://functions.test/delete-account", { method: "POST", headers: bearer ? { Authorization: `Bearer ${bearer}` } : {} });
}

function assertEquals(actual: unknown, expected: unknown, message: string) {
  if (JSON.stringify(actual) !== JSON.stringify(expected)) throw new Error(`${message}: ${JSON.stringify(actual)} != ${JSON.stringify(expected)}`);
}

Deno.test("a fresh password session deletes its own user, with the service key", async () => {
  const result = await run(post(fresh));
  assertEquals(result.status, 200, "status");
  assertEquals(result.body, { deleted: true }, "body");
  const deletion = result.calls.find((c) => c.method === "DELETE");
  assertEquals(deletion?.url, `${env.url}/auth/v1/admin/users/${user}`, "deletes the caller");
  assertEquals(deletion?.headers.get("apikey"), env.key, "with the service key");
  assertEquals(result.calls[0].headers.get("Authorization"), `Bearer ${fresh}`, "asks auth with the caller's token");
});

Deno.test("no token, or one auth refuses, deletes nothing", async () => {
  for (const [request, authUser] of [[post(), { id: user }], [post(fresh), 401], [post("not-a-jwt"), 403]] as const) {
    const result = await run(request, authUser);
    assertEquals(result.status, 401, "status");
    assertEquals(result.body, { error: { code: "not_signed_in" } }, "body");
    assertEquals(result.calls.some((c) => c.method === "DELETE"), false, "no deletion");
  }
});

Deno.test("a token for another user than auth names deletes nothing", async () => {
  const result = await run(post(fresh), { id: "00000000-0000-4000-8000-000000000000" });
  assertEquals(result.status, 401, "status");
  assertEquals(result.calls.some((c) => c.method === "DELETE"), false, "no deletion");
});

Deno.test("an old sign-in, a refreshed session from long ago, or no password needs the password again", async () => {
  for (const amr of [[{ method: "password", timestamp: now - 3600 }], [{ method: "otp", timestamp: now }], undefined]) {
    const result = await run(post(token({ sub: user, amr })));
    assertEquals(result.status, 403, "status");
    assertEquals(result.body, { error: { code: "reauthentication_needed" } }, "body");
    assertEquals(result.calls.some((c) => c.method === "DELETE"), false, "no deletion");
  }
});

Deno.test("only POST", async () => {
  const result = await run(new Request("http://functions.test/delete-account", { method: "GET", headers: { Authorization: `Bearer ${fresh}` } }));
  assertEquals(result.status, 405, "status");
  assertEquals(result.calls.length, 0, "no call");
});

Deno.test("a failed deletion is an error, a user already gone is done", async () => {
  assertEquals((await run(post(fresh), { id: user }, 500)).status, 500, "500");
  assertEquals((await run(post(fresh), { id: user }, 404)).status, 200, "404");
});

Deno.test("signedInRecently bounds the password sign-in to five minutes, not in the future", () => {
  assertEquals(signedInRecently(token({ amr: [{ method: "password", timestamp: now - 299 }] }), now), true, "inside");
  assertEquals(signedInRecently(token({ amr: [{ method: "password", timestamp: now - 301 }] }), now), false, "outside");
  assertEquals(signedInRecently(token({ amr: [{ method: "password", timestamp: now + 3600 }] }), now), false, "future");
});
