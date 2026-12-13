import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import { Readable } from "node:stream";
import { pipeline } from "node:stream/promises";
import { handle } from "../supabase/functions/lekon-mcp/handler.ts";
import { interaction } from "./browser.ts";
import { configuration } from "./config.ts";
import { database } from "./database.ts";
import { authorizationServer, scope } from "./provider.ts";

const config = configuration();
const db = database(config);
const auth = authorizationServer(config, db);
const provider = auth.provider.callback();
const challenge = `Bearer resource_metadata="${config.metadata}", scope="${scope}"`;

function request(req: IncomingMessage, url: URL): Request {
  const body = ["POST", "PUT", "PATCH"].includes(req.method ?? "")
    ? Readable.toWeb(req) as ReadableStream<Uint8Array>
    : undefined;
  const headers = new Headers();
  for (let i = 0; i < req.rawHeaders.length; i += 2) {
    headers.append(req.rawHeaders[i], req.rawHeaders[i + 1]);
  }
  const init = {
    headers,
    method: req.method,
    body,
    duplex: "half",
  };
  return new Request(url, init);
}

async function respond(res: ServerResponse, response: Response) {
  res.statusCode = response.status;
  for (const [name, value] of response.headers) res.setHeader(name, value);
  if (response.body) {
    await pipeline(Readable.from(response.body), res);
  } else res.end();
}

const server = createServer(async (req, res) => {
  res.setHeader("cache-control", "no-store");
  res.setHeader("referrer-policy", "no-referrer");
  res.setHeader("x-content-type-options", "nosniff");
  res.setHeader("content-security-policy",
    "default-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'; " +
    "script-src https://challenges.cloudflare.com; frame-src https://challenges.cloudflare.com");
  try {
    const url = new URL(req.url ?? "/", config.issuer);
    if (!req.url?.startsWith("/") || url.origin !== config.issuer ||
        req.headers.host !== new URL(config.issuer).host) {
      return await respond(res, new Response(null, { status: 400 }));
    }
    if (url.pathname === "/mcp") {
      return await respond(res, await handle(request(req, url), auth.authenticate, challenge));
    }
    if (url.href === config.metadata) {
      return await respond(res, req.method === "GET" ? Response.json({
        resource: config.resource,
        authorization_servers: [config.issuer],
        scopes_supported: [scope],
        bearer_methods_supported: ["header"],
        resource_name: "Lekon",
      }) : new Response(null, { status: 405, headers: { allow: "GET" } }));
    }

    // Canonical origin and secure cookies behind the loopback HTTPS proxy.
    // Ignore any externally supplied forwarding headers.
    delete req.headers["x-forwarded-host"];
    req.headers["x-forwarded-proto"] = config.local ? "http" : "https";
    const uid = url.pathname.match(/^\/connect\/([\w-]+)$/)?.[1];
    if (uid) {
      // Chromium omits the form's Origin under no-referrer. Keep it on this origin only.
      res.setHeader("referrer-policy", "same-origin");
      res.setHeader("content-security-policy",
        `default-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'self' ${config.redirect}; ` +
        "script-src https://challenges.cloudflare.com; frame-src https://challenges.cloudflare.com");
      const response = await interaction(config, auth, req, res, uid);
      if (response) await respond(res, response);
      return;
    }
    // Only the provider's OAuth and discovery routes are public.
    if (
      !["/auth", "/token", "/token/revocation", "/jwks",
        "/.well-known/oauth-authorization-server", "/.well-known/openid-configuration"]
        .includes(url.pathname) && !/^\/auth\/[\w-]+$/.test(url.pathname) &&
      !(req.method === "POST" && url.pathname === "/session/end/confirm")
    ) return await respond(res, new Response(null, { status: 404 }));
    // The provider signs its own form-post script and uses a session-bound CSRF token on account switch.
    res.setHeader("content-security-policy",
      `default-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'self' ${config.redirect}; script-src 'none'`);
    await provider(req, res);
  } catch {
    if (!res.headersSent) await respond(res, new Response(null, { status: 503 }));
    else res.destroy();
  }
});
server.requestTimeout = 15_000;
server.headersTimeout = 10_000;
server.on("error", () => {
  console.error("Could not start the Lekon connector");
  process.exit(1);
});
server.listen(config.port, "127.0.0.1", () => console.log("Lekon connector ready"));
for (const signal of ["SIGTERM", "SIGINT"] as const) {
  process.once(signal, () => {
    server.close(async () => {
      await db.close();
      process.exit();
    });
  });
}
