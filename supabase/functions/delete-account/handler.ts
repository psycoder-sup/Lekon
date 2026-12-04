// The delete-account function's logic, apart from Deno.serve so handler.test.ts can call it. See index.ts.

const recentSignIn = 5 * 60;

function answer(status: number, body: unknown): Response {
  return new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json", "Cache-Control": "no-store" } });
}

function refuse(status: number, code: string): Response {
  return answer(status, { error: { code } });
}

/// The claims of a JWT, without checking its signature: only read after Supabase Auth accepted the token.
function claims(token: string): Record<string, unknown> | null {
  const part = token.split(".")[1];
  if (!part) return null;
  try {
    const base64 = part.replace(/-/g, "+").replace(/_/g, "/").padEnd(Math.ceil(part.length / 4) * 4, "=");
    return JSON.parse(new TextDecoder().decode(Uint8Array.from(atob(base64), (c) => c.charCodeAt(0))));
  } catch {
    return null;
  }
}

/// True when the session behind the token signed in with a password within `recentSignIn` seconds of `now`.
export function signedInRecently(token: string, now: number): boolean {
  const amr = claims(token)?.amr;
  if (!Array.isArray(amr)) return false;
  return amr.some((entry) => {
    const method = (entry as { method?: unknown })?.method;
    const timestamp = (entry as { timestamp?: unknown })?.timestamp;
    return method === "password" && typeof timestamp === "number" && timestamp <= now + 60 && now - timestamp <= recentSignIn;
  });
}

function serviceHeaders(key: string): Record<string, string> {
  // A legacy service_role key is a JWT and goes in Authorization too; a newer secret key (sb_secret_…) goes only in apikey.
  return key.startsWith("eyJ") ? { apikey: key, Authorization: `Bearer ${key}` } : { apikey: key };
}

export async function handle(request: Request, env: { url?: string; key?: string }, now = () => Date.now() / 1000): Promise<Response> {
  if (request.method !== "POST") return refuse(405, "method_not_allowed");
  const { url, key } = env;
  if (!url || !key) {
    console.error("delete-account: the function has no project URL or service key");
    return refuse(500, "server_error");
  }
  const token = (request.headers.get("Authorization") ?? "").match(/^Bearer\s+(\S+)$/i)?.[1];
  if (!token) return refuse(401, "not_signed_in");

  const who = await fetch(`${url}/auth/v1/user`, { headers: { apikey: key, Authorization: `Bearer ${token}` } });
  if (who.status === 401 || who.status === 403 || who.status === 404) return refuse(401, "not_signed_in");
  if (!who.ok) {
    console.error(`delete-account: auth answered ${who.status} for the caller`);
    return refuse(500, "server_error");
  }
  const user = await who.json().catch(() => null) as { id?: unknown } | null;
  const id = typeof user?.id === "string" ? user.id : null;
  if (!id || claims(token)?.sub !== id) return refuse(401, "not_signed_in");
  if (!signedInRecently(token, now())) return refuse(403, "reauthentication_needed");

  const deleted = await fetch(`${url}/auth/v1/admin/users/${encodeURIComponent(id)}`, {
    method: "DELETE",
    headers: { ...serviceHeaders(key), "Content-Type": "application/json" },
    // A hard delete: the row in auth.users goes, and the cascade with it. A soft delete would keep the rows.
    body: JSON.stringify({ should_soft_delete: false }),
  });
  if (!deleted.ok && deleted.status !== 404) {
    console.error(`delete-account: deleting ${id} failed with ${deleted.status}`);
    return refuse(500, "server_error");
  }
  console.log(`delete-account: deleted ${id}`);
  return answer(200, { deleted: true });
}
