import type { McpServer } from "mcp/server";
import type { CallToolResult } from "mcp/types";
import { z } from "zod";
import { type Caller, uuid } from "./caller.ts";

const taskFields = "id,title,status";
const captureRef =
  /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
const dayMs = 86_400_000;
const clockDevice = "b8011252-4f40-4961-8bc5-4f30db2d2510";

type Task = { id: string; title: string; status: string };

function result(value: Record<string, unknown>): CallToolResult {
  return {
    content: [{ type: "text", text: JSON.stringify(value) }],
    structuredContent: value,
  };
}

function failure(code: string): CallToolResult {
  return { ...result({ error: { code } }), isError: true };
}

async function tasks(
  caller: Caller,
  query: Record<string, string>,
): Promise<Task[]> {
  const response = await caller.data(`tasks?${new URLSearchParams({
    user_id: `eq.${caller.id}`,
    deleted: "eq.false",
    ...query,
  })}`);
  if (!response.ok) throw new Error("task_read_failed");
  return await response.json();
}

async function captureId(account: string, reference: string): Promise<string> {
  const bytes = new TextEncoder().encode(
    `lekon-http-capture:${account}:${reference}`,
  );
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes))
    .slice(0, 16);
  // A stable UUIDv8 in the caller's namespace, distinct from the app's UUIDv4s.
  digest[6] = (digest[6] & 0x0f) | 0x80;
  digest[8] = (digest[8] & 0x3f) | 0x80;
  const hex = Array.from(digest, (byte) => byte.toString(16).padStart(2, "0"))
    .join("");
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${
    hex.slice(16, 20)
  }-${hex.slice(20)}`;
}

const pushErrors = new Set([
  "busy",
  "rate_limited",
  "not_entitled",
  "database_full",
  "clock_skew",
  "not_signed_in",
  "invalid_input",
  "field_too_long",
]);

type RegisterTool = (server: McpServer, caller: Caller) => void;

async function safely(
  run: () => Promise<CallToolResult>,
): Promise<CallToolResult> {
  try {
    return await run();
  } catch {
    return failure("service_unavailable");
  }
}

const listInput = z.strictObject({
  limit: z.number().int().min(1).max(100).default(25),
  cursor: z.string().regex(uuid).optional(),
});

const captureInput = z.strictObject({
  title: z.string().trim().min(1).max(1000).refine((title) =>
    !title.includes("\0")
  ),
  client_ref: z.string().regex(captureRef),
});

export const tools: RegisterTool[] = [
  (server, caller) =>
    server.registerTool("list", {
      description:
        "List your synced, non-deleted Lekon tasks by ID. Pass next_cursor back as cursor for another page.",
      inputSchema: listInput,
      annotations: { readOnlyHint: true },
    }, ({ limit, cursor }: z.output<typeof listInput>) =>
      safely(async () => {
        const rows = await tasks(caller, {
          select: taskFields,
          order: "id.asc",
          limit: String(limit + 1),
          ...(cursor ? { id: `gt.${cursor}` } : {}),
        });
        const page = rows.slice(0, limit);
        return result({
          tasks: page,
          next_cursor: rows.length > limit ? page.at(-1)!.id : null,
        });
      })),
  (server, caller) =>
    server.registerTool("capture", {
      description:
        "Capture a title in your synced Lekon Inbox. Generate a fresh UUIDv7 for client_ref and reuse it with the same title for retries within 24 hours.",
      inputSchema: captureInput,
      annotations: { destructiveHint: false, idempotentHint: true },
    }, ({ title, client_ref }: z.output<typeof captureInput>) =>
      safely(async () => {
        const millis = Number.parseInt(
          client_ref.replaceAll("-", "").slice(0, 12),
          16,
        );
        const now = Date.now();
        if (millis < now - dayMs || millis > now + 60_000) {
          return failure("client_ref_outside_retry_window");
        }

        const id = await captureId(caller.id, client_ref);
        const clock = `${String(millis).padStart(13, "0")}-0000-${clockDevice}`;
        const stamp = millis / 1000;
        // An identical clock never replaces a stored field group. The retry
        // window closes well before the sync job can purge this task's tombstone.
        const response = await caller.data("rpc/sync_push", [{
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
        if (!response.ok) {
          const code = push?.error?.code;
          return failure(pushErrors.has(code) ? code : "service_unavailable");
        }
        if (push?.accepted !== 0 && push?.accepted !== 1) {
          return failure("service_unavailable");
        }
        const [task] = await tasks(caller, {
          select: taskFields,
          id: `eq.${id}`,
          limit: "1",
        });
        if (!task || task.title !== title) {
          return failure("capture_conflict");
        }
        return result({ task });
      })),
];
