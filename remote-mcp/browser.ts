import type { IncomingMessage, ServerResponse } from "node:http";
import { uuid } from "../supabase/functions/lekon-mcp/caller.ts";
import type { Configuration } from "./config.ts";
import { type AuthorizationServer, scope } from "./provider.ts";

function page(title: string, content: string, status = 200): Response {
  return new Response(`<!doctype html>
<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>${title} | Lekon</title><main><h1>${title}</h1>${content}</main></html>`, {
    status,
    headers: { "content-type": "text/html; charset=utf-8" },
  });
}

function signInPage(siteKey?: string, failed = false): Response {
  const check = siteKey
    ? `<script src="https://challenges.cloudflare.com/turnstile/v0/api.js" async defer></script>
       <div class="cf-turnstile" data-sitekey="${siteKey}"></div>`
    : "";
  return page("Sign in to Lekon", `
    <p>Use your existing Lekon email and password to connect Claude.</p>
    ${failed ? '<p role="alert">Sign-in failed. Check your credentials and complete the verification again.</p>' : ""}
    <form method="post">
      <p><label>Email <input name="email" type="email" autocomplete="username" required maxlength="320"></label></p>
      <p><label>Password <input name="password" type="password" autocomplete="current-password" required maxlength="4096"></label></p>
      ${check}
      <button type="submit">Sign in</button>
    </form>`, failed ? 401 : 200);
}

async function form(req: IncomingMessage): Promise<URLSearchParams | undefined> {
  if (req.headers["content-type"]?.split(";")[0] !== "application/x-www-form-urlencoded") return;
  // Keep the body out of URLs, logs and the authorization provider's state.
  const buffer = new Uint8Array(24_576);
  let size = 0;
  for await (const chunk of req) {
    if (size + chunk.length > buffer.length) return;
    buffer.set(chunk, size);
    size += chunk.length;
  }
  return new URLSearchParams(new TextDecoder().decode(buffer.subarray(0, size)));
}

async function supabaseSignIn(config: Configuration, data: URLSearchParams): Promise<string | undefined> {
  const email = data.get("email");
  const password = data.get("password");
  const captcha = data.get("cf-turnstile-response");
  if (!email || email.length > 320 || !password || password.length > 4096 ||
      (config.turnstile && (!captcha || captcha.length > 4096))) return;
  const headers = { apikey: config.publishableKey, "content-type": "application/json" };
  const response = await fetch(`${config.auth}/auth/v1/token?grant_type=password`, {
    method: "POST",
    headers,
    body: JSON.stringify({
      email,
      password,
      ...(captcha ? { gotrue_meta_security: { captcha_token: captcha } } : {}),
    }),
    redirect: "error",
    signal: AbortSignal.timeout(10_000),
  });
  if (!response.ok) {
    await response.body?.cancel();
    return;
  }
  const { user, access_token } = await response.json();
  if (typeof access_token !== "string") return;
  // Revoke only this transient identity-verification session. Native app sessions stay signed in.
  const logout = await fetch(`${config.auth}/auth/v1/logout?scope=local`, {
    method: "POST",
    headers: { ...headers, authorization: `Bearer ${access_token}` },
    redirect: "error",
    signal: AbortSignal.timeout(10_000),
  });
  await logout.body?.cancel();
  if (logout.status !== 204 || typeof user?.id !== "string" ||
      !uuid.test(user.id) || user.is_anonymous || Date.parse(user.banned_until) > Date.now() ||
      user.factors?.some((factor: { status: string }) => factor.status === "verified")) return;
  return user.id;
}

export async function interaction(
  config: Configuration,
  { provider }: AuthorizationServer,
  req: IncomingMessage,
  res: ServerResponse,
  uid: string,
): Promise<Response | undefined> {
  if (req.method !== "GET" && req.method !== "POST") return new Response(null, { status: 405 });
  if (req.method === "POST" && req.headers.origin !== config.issuer) return new Response(null, { status: 403 });

  let details;
  try {
    details = await provider.interactionDetails(req, res);
  } catch {
    return page("Connection expired", "<p>Start the connection again from Claude.</p>", 400);
  }
  if (details.uid !== uid || details.params.client_id !== config.clientId ||
      details.params.redirect_uri !== config.redirect || details.params.resource !== config.resource ||
      details.params.scope !== scope) return new Response(null, { status: 400 });

  if (details.prompt.name === "login") {
    if (req.method === "GET") return signInPage(config.turnstile);
    const data = await form(req);
    const accountId = data && await supabaseSignIn(config, data);
    if (!accountId) return signInPage(config.turnstile, true);
    await provider.interactionFinished(req, res, { login: { accountId } }, { mergeWithLastSubmission: false });
    return;
  }
  const accountId = details.session?.accountId;
  if (details.prompt.name !== "consent" || !accountId || !uuid.test(accountId)) {
    return new Response(null, { status: 400 });
  }
  if (req.method === "GET") {
    return page("Allow Claude to access Lekon?", `
      <p>Claude can list your synced task IDs, titles, and statuses, and add tasks to your Inbox.
      It can keep this access for up to 30 days. Claude receives the task information it requests.</p>
      <p>Continue to <strong>${new URL(config.redirect).hostname}</strong> after approval or denial.</p>
      <form method="post">
        <button name="decision" value="deny">Deny</button>
        <button name="decision" value="allow">Allow</button>
      </form>`);
  }
  const decision = (await form(req))?.get("decision");
  if (decision === "deny") {
    await provider.interactionFinished(req, res, { error: "access_denied" }, { mergeWithLastSubmission: false });
    return;
  }
  if (decision !== "allow") return new Response(null, { status: 400 });

  const grant = new provider.Grant({ accountId, clientId: config.clientId });
  grant.addOIDCScope(scope); // A provider-advertised scope, with no openid or identity grants.
  grant.addResourceScope(config.resource, scope);
  const grantId = await grant.save();
  await provider.interactionFinished(req, res, { consent: { grantId } });
}
