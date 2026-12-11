export const uuid =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

export type Project = { url?: string; key?: string };

export type Caller = {
  id: string;
  data: (path: string, body?: unknown) => Promise<Response>;
};

export class Refusal extends Error {
  constructor(readonly status: number, readonly code: string) {
    super(code);
  }
}

// Read claims only after Auth verifies the bearer and resolves the user.
function claims(token: string): Record<string, unknown> {
  try {
    const base64 = token.split(".")[1].replace(/-/g, "+").replace(/_/g, "/");
    const bytes = Uint8Array.from(atob(base64), (char) => char.charCodeAt(0));
    return JSON.parse(new TextDecoder().decode(bytes)) ?? {};
  } catch {
    return {};
  }
}

export async function authenticate(
  request: Request,
  { url, key }: Project,
): Promise<Caller> {
  const token = request.headers.get("authorization")
    ?.match(/^Bearer ([\w-]+\.[\w-]+\.[\w-]+)$/i)?.[1];
  if (!token) throw new Refusal(401, "not_signed_in");
  if (!url || !key) throw new Refusal(503, "service_unavailable");

  const headers = { apikey: key, authorization: `Bearer ${token}` };
  const signal = AbortSignal.any([request.signal, AbortSignal.timeout(10_000)]);
  const who = await fetch(`${url}/auth/v1/user`, {
    headers,
    signal,
    redirect: "error",
  });
  if ([400, 401, 403, 404].includes(who.status)) {
    const error = await who.json().catch(() => null);
    if (error?.error_code === "user_banned") {
      throw new Refusal(403, "account_disabled");
    }
    throw new Refusal(401, "not_signed_in");
  }
  if (!who.ok) throw new Refusal(503, "service_unavailable");

  const user = await who.json();
  const jwt = claims(token);
  if (
    typeof user?.id !== "string" || !uuid.test(user.id) ||
    jwt.sub !== user.id ||
    jwt.role !== "authenticated" || typeof jwt.session_id !== "string" ||
    !uuid.test(jwt.session_id)
  ) throw new Refusal(401, "not_signed_in");
  if (
    user.is_anonymous || jwt.is_anonymous ||
    Date.parse(user.banned_until) > Date.now()
  ) {
    throw new Refusal(403, "account_disabled");
  }

  return {
    id: user.id,
    data: (path, body) =>
      fetch(`${url}/rest/v1/${path}`, {
        headers: { ...headers, "content-type": "application/json" },
        method: body === undefined ? "GET" : "POST",
        body: body === undefined ? undefined : JSON.stringify(body),
        signal,
        redirect: "error",
      }),
  };
}
