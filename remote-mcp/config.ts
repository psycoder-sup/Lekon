const claudeRedirect = "https://claude.ai/api/mcp/auth_callback";
const loopback = "127.0.0.1";

function required(name: string): string {
  const value = process.env[name];
  if (!value?.trim()) throw new Error(`Missing ${name}`);
  return value;
}

function origin(name: string, local: boolean): URL {
  const url = URL.parse(required(name));
  if (
    !url || url.username || url.password || url.pathname !== "/" || url.search ||
    url.hash || (local
      ? url.protocol !== "http:" || url.hostname !== loopback || !url.port
      : url.protocol !== "https:" || Boolean(url.port))
  ) throw new Error(`Invalid origin in ${name}`);
  return url;
}

export function configuration() {
  const local = process.env.LEKON_CONNECTOR_LOCAL === "1";
  const issuer = origin("LEKON_CONNECTOR_ORIGIN", local);
  const auth = origin("LEKON_SUPABASE_URL", local);
  const database = URL.parse(required("LEKON_CONNECTOR_DATABASE_URL"));
  if (
    !database || database.protocol !== "postgresql:" || database.search || database.hash ||
    !database.password ||
    !/^lekon_connector(?:\.[\w-]+)?$/.test(database.username) ||
    (local && database.hostname !== loopback)
  ) throw new Error("Invalid connector database URL");
  const clientId = required("LEKON_CLAUDE_CLIENT_ID");
  const clientSecret = required("LEKON_CLAUDE_CLIENT_SECRET");
  const cookieKey = required("LEKON_CONNECTOR_COOKIE_KEY");
  if (clientSecret.length < 32 || cookieKey.length < 32 || clientSecret === cookieKey) {
    throw new Error("Configure independent OAuth and cookie secrets");
  }
  const turnstile = local ? undefined : required("LEKON_TURNSTILE_SITE_KEY");
  if (turnstile && !/^[\w-]+$/.test(turnstile)) throw new Error("Invalid Turnstile site key");
  const port = Number(local ? issuer.port : process.env.PORT ?? "8080");
  if (!Number.isInteger(port) || port < 1 || port > 65_535) throw new Error("Invalid connector port");
  return {
    local,
    issuer: issuer.origin,
    resource: new URL("/mcp", issuer).href,
    metadata: new URL("/.well-known/oauth-protected-resource/mcp", issuer).href,
    port,
    auth: auth.origin,
    publishableKey: required("LEKON_SUPABASE_PUBLISHABLE_KEY"),
    database: database.href,
    databaseCA: local ? undefined : required("LEKON_CONNECTOR_DATABASE_CA"),
    redirect: local ? "http://127.0.0.1:57631/callback" : claudeRedirect,
    clientId,
    clientSecret,
    cookieKey,
    turnstile,
  };
}

export type Configuration = ReturnType<typeof configuration>;
