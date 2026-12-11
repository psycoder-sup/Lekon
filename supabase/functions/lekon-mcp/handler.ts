import { McpServer } from "mcp/server";
import { WebStandardStreamableHTTPServerTransport } from "mcp/server-http";
import { SUPPORTED_PROTOCOL_VERSIONS } from "mcp/types";
import { authenticate, type Project, Refusal } from "./caller.ts";
import { tools } from "./tools.ts";

const maxBody = 16_384;

function refuse(status: number, code: string, headers?: HeadersInit): Response {
  const response = Response.json({ error: { code } }, { status, headers });
  response.headers.set("cache-control", "no-store");
  return response;
}

async function readBody(request: Request): Promise<Uint8Array<ArrayBuffer>> {
  const length = request.headers.get("content-length");
  if (length && Number(length) > maxBody) {
    throw new Refusal(413, "request_too_large");
  }
  const reader = request.body?.getReader();
  if (!reader) throw new Refusal(400, "body_required");
  const buffer = new Uint8Array(maxBody);
  let size = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) return buffer.subarray(0, size);
      if (size + value.length > maxBody) {
        void reader.cancel().catch(() => {});
        throw new Refusal(413, "request_too_large");
      }
      buffer.set(value, size);
      size += value.length;
    }
  } finally {
    reader.releaseLock();
  }
}

function accepts(header: string, type: string): boolean {
  return header.toLowerCase().split(",").some((range) => {
    const [media, ...params] = range.split(";").map((part) => part.trim());
    const weight = params.find((param) => /^q\s*=/.test(param));
    const q = weight === undefined ? 1 : Number(weight.split("=")[1]);
    return media === type && q > 0 && q <= 1;
  });
}

export async function handle(
  request: Request,
  project: Project,
): Promise<Response> {
  // This endpoint serves native clients. Reject every browser Origin, including "null".
  if (request.headers.has("origin")) return refuse(403, "origin_not_allowed");
  try {
    const caller = await authenticate(request, project);
    if (request.method !== "POST") {
      return refuse(405, "method_not_allowed", { allow: "POST" });
    }
    const protocol = request.headers.get("mcp-protocol-version");
    if (protocol !== null && !SUPPORTED_PROTOCOL_VERSIONS.includes(protocol)) {
      return refuse(400, "unsupported_protocol_version");
    }
    const accept = request.headers.get("accept") ?? "";
    if (
      !accepts(accept, "application/json") ||
      !accepts(accept, "text/event-stream")
    ) {
      return refuse(406, "not_acceptable");
    }
    if (
      request.headers.get("content-type")?.split(";")[0].trim()
        .toLowerCase() !== "application/json"
    ) {
      return refuse(415, "unsupported_media_type");
    }
    const bytes = await readBody(request);
    let body: string;
    try {
      body = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
    } catch {
      return refuse(400, "invalid_utf8");
    }
    if (body.trimStart().startsWith("[")) {
      return refuse(400, "batch_not_supported");
    }
    const headers = new Headers({
      accept: "application/json, text/event-stream",
      "content-type": "application/json",
    });
    if (protocol !== null) headers.set("mcp-protocol-version", protocol);
    const transport = new WebStandardStreamableHTTPServerTransport({
      sessionIdGenerator: undefined,
      enableJsonResponse: true,
    });
    const server = new McpServer({ name: "Lekon", version: "0.1.0" });
    for (const register of tools) register(server, caller);
    try {
      await server.connect(transport);
      const response = await transport.handleRequest(
        new Request(request.url, {
          method: "POST",
          headers,
          body,
          signal: request.signal,
        }),
      );
      response.headers.set("cache-control", "no-store");
      return response;
    } finally {
      await server.close();
    }
  } catch (error) {
    if (error instanceof Refusal) {
      const headers = error.status === 401
        ? { "www-authenticate": "Bearer" }
        : undefined;
      return refuse(error.status, error.code, headers);
    }
    return refuse(503, "service_unavailable");
  }
}
