export const uuid =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

export type Project = { url?: string; key?: string };

export type Task = { id: string; title: string; status: string };

export type Caller = {
  id: string;
  list: (limit: number, cursor?: string) => Promise<Task[]>;
  task: (id: string) => Promise<Task | undefined>;
  pushCapture: (
    id: string,
    title: string,
    millis: number,
    ref: string,
  ) => Promise<{
    accepted?: number;
    error?: { code?: string };
  }>;
};

export class Refusal extends Error {
  readonly status: number;
  readonly code: string;

  constructor(status: number, code: string) {
    super(code);
    this.status = status;
    this.code = code;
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

export async function authenticateLocal(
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

  const id: string = user.id;
  const data = (path: string, body?: unknown) =>
    fetch(`${url}/rest/v1/${path}`, {
      headers: { ...headers, "content-type": "application/json" },
      method: body === undefined ? "GET" : "POST",
      body: body === undefined ? undefined : JSON.stringify(body),
      signal,
      redirect: "error",
    });
  async function tasks(query: Record<string, string>): Promise<Task[]> {
    const response = await data(`tasks?${new URLSearchParams({
      user_id: `eq.${id}`,
      deleted: "eq.false",
      select: "id,title,status",
      ...query,
    })}`);
    if (!response.ok) throw new Error("task_read_failed");
    return await response.json();
  }
  return {
    id,
    list: (limit, cursor) =>
      tasks({
        order: "id.asc",
        limit: String(limit),
        ...(cursor ? { id: `gt.${cursor}` } : {}),
      }),
    task: async (id) => (await tasks({ id: `eq.${id}`, limit: "1" }))[0],
    pushCapture: async (id, title, millis) => {
      const clock = `${
        String(millis).padStart(13, "0")
      }-0000-b8011252-4f40-4961-8bc5-4f30db2d2510`;
      const stamp = millis / 1000;
      const response = await data("rpc/sync_push", [{
        table: "tasks",
        id,
        fields: {
          title,
          notes: null,
          status: "inbox",
          project_id: null,
          estimate_minutes: null,
          waiting_on: null,
          waiting_since: null,
          due_day: null,
          due_at: null,
          due_timezone: null,
          completed_at: null,
          dropped_at: null,
          merged_into: null,
          created_at: stamp,
          updated_at: stamp,
          source: "mcp:http",
        },
        clocks: {
          title: clock,
          notes: clock,
          state: clock,
          project: clock,
          estimate: clock,
          meta: clock,
        },
      }]);
      const push = await response.json();
      return response.ok
        ? push
        : { error: { code: push?.error?.code ?? "service_unavailable" } };
    },
  };
}
