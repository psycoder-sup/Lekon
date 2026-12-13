import { generateKeyPairSync } from "node:crypto";
import { errors, interactionPolicy, Provider } from "oidc-provider";
import { Refusal, uuid } from "../supabase/functions/lekon-mcp/caller.ts";
import type { Configuration } from "./config.ts";
import type { Database } from "./database.ts";

export const scope = "lekon:tasks";

export function authorizationServer(config: Configuration, db: Database) {
  const policy = interactionPolicy.base();
  // A new connection confirms the account and asks for an explicit grant, even on a shared browser.
  policy.get("login")!.checks.add(new interactionPolicy.Check(
    "lekon_login", "Sign in to Lekon", (ctx) => !ctx.oidc.result?.login,
  ));
  policy.get("consent")!.checks.add(new interactionPolicy.Check(
    "lekon_consent", "Approve the Lekon connection", (ctx) => !ctx.oidc.result?.consent,
  ));

  // Required by the provider. Lekon serves OAuth only, with opaque access tokens and no ID tokens.
  const { privateKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const provider = new Provider(config.issuer, {
    adapter: db.Adapter,
    jwks: { keys: [{ ...privateKey.export({ format: "jwk" }), use: "sig" }] },
    clients: [{
      client_id: config.clientId,
      client_secret: config.clientSecret,
      client_name: "Claude",
      redirect_uris: [config.redirect],
      response_types: ["code"],
      grant_types: ["authorization_code", "refresh_token"],
      token_endpoint_auth_method: "client_secret_post",
      id_token_signed_response_alg: "ES256",
      scope,
    }],
    clientAuthMethods: ["client_secret_post"],
    responseTypes: ["code"],
    scopes: [scope],
    allowOmittingSingleRegisteredRedirectUri: false,
    pkce: { required: () => true },
    cookies: {
      keys: [config.cookieKey],
      short: { secure: !config.local, signed: true },
      long: { secure: !config.local, signed: true },
    },
    interactions: { policy, url: (_ctx, interaction) => `/connect/${interaction.uid}` },
    features: {
      devInteractions: { enabled: false },
      registration: { enabled: false },
      requestObjects: { enabled: false },
      userinfo: { enabled: false },
      rpInitiatedLogout: { enabled: false },
      revocation: { enabled: true },
      resourceIndicators: {
        enabled: true,
        defaultResource() {
          throw new errors.InvalidTarget("The Lekon MCP resource is required");
        },
        getResourceServerInfo(ctx, resource, client) {
          // The provider can otherwise infer the sole granted resource on code exchange/refresh.
          const params = ctx.oidc.params;
          if (resource !== config.resource || params?.resource !== resource || client.clientId !== config.clientId) {
            throw new errors.InvalidTarget("The exact Lekon MCP resource is required");
          }
          if (!params.grant_type && params.scope !== scope) {
            throw new errors.InvalidScope("The Lekon task scope is required", scope);
          }
          return { scope, accessTokenFormat: "opaque", accessTokenTTL: 900 };
        },
      },
    },
    ttl: {
      AccessToken: 900,
      Grant: 30 * 24 * 3600,
      RefreshToken: 30 * 24 * 3600,
      Session: 600,
      Interaction: 600,
    },
    issueRefreshToken: () => true,
    rotateRefreshToken: true,
    expiresWithSession: () => false,
    findAccount: async (_ctx, sub) =>
      uuid.test(sub) && await db.active(sub)
        ? { accountId: sub, claims: () => ({ sub }) }
        : undefined,
    renderError(ctx, result) {
      ctx.type = "text/plain";
      ctx.body = `Could not connect Claude to Lekon (${result.error}). Start again from Claude.`;
    },
  });
  // server.ts sets the forwarded scheme from configuration. It never trusts inbound values.
  provider.proxy = !config.local;
  provider.on("server_error", () => console.error("Connector authorization request failed"));

  async function authenticate(request: Request) {
    const value = request.headers.get("authorization")?.match(/^Bearer ([\w-]{20,200})$/i)?.[1];
    const token = value ? await provider.AccessToken.find(value) : undefined;
    if (
      !token || token.isExpired || token.aud !== config.resource ||
      token.clientId !== config.clientId || token.isSenderConstrained() ||
      !token.accountId || !uuid.test(token.accountId) || !token.grantId
    ) throw new Refusal(401, "not_signed_in");
    const grant = await provider.Grant.find(token.grantId);
    if (!grant || grant.isExpired || grant.accountId !== token.accountId || grant.clientId !== config.clientId) {
      throw new Refusal(401, "not_signed_in");
    }
    if (token.scope !== scope || grant.getResourceScope(config.resource) !== scope) {
      throw new Refusal(403, "insufficient_scope");
    }
    if (!await db.active(token.accountId)) throw new Refusal(401, "not_signed_in");
    return db.caller(token.accountId);
  }
  return { provider, authenticate };
}

export type AuthorizationServer = ReturnType<typeof authorizationServer>;
