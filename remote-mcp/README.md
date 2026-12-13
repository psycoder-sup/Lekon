# Lekon remote connector for Claude

The connector lists synced task IDs, titles, and statuses, and captures new
titles in the Lekon Inbox. The user signs in to Lekon with their existing
email and password and approves this access in the browser. Accounts without
a password and accounts that require MFA need a matching browser sign-in
flow before they can use this connector.

## Connect Claude

1. Open **Customize → Connectors → Add custom connector**. In a Team or
   Enterprise organization, an authorized owner adds the connector and each
   user signs in to their own Lekon account.
2. Enter the connector's exact HTTPS URL with `/mcp` and no trailing slash.
   Select **OAuth** and **Your own OAuth client** (also labeled **Use your own
   OAuth client**).
3. Enter the client ID and secret supplied by the connector operator. Leave
   request headers empty. Select **Connect**, sign in to Lekon, and choose
   **Allow** or **Deny**.

The server registers one confidential client with the exact hosted callback
`https://claude.ai/api/mcp/auth_callback`. This registration is for the hosted
custom connector used in Claude, Desktop, mobile, and Cowork. Claude Code's CLI
uses a different client and redirect. The Mac's existing stdio integration
continues to use its local database. See [Claude's connector authentication
guide](https://claude.com/docs/connectors/building/authentication).

## Authorization and sync

- An unauthenticated `/mcp` request returns 401 with a bearer challenge.
  `/.well-known/oauth-protected-resource/mcp` publishes the exact MCP URL,
  the HTTPS origin as its authorization server, and `lekon:tasks`.
  `/.well-known/oauth-authorization-server` publishes the issuer,
  `/auth`, `/token`, S256 PKCE, and `client_secret_post`.
  The token endpoint uses form encoding. The client must send the exact
  `resource` during authorization, code exchange, and refresh. [MCP
  authorization specification](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization).
- Supabase Auth verifies the browser password and Turnstile challenge. Lekon
  revokes the temporary sign-in session with local sign-out, then retains only
  the account UUID. The connector issues opaque MCP access tokens for 15
  minutes and rotates refresh tokens within a 30-day grant. Every MCP call
  checks the grant, audience, scope, client, expiry, and active account.
- Supabase's own OAuth server issues regular Supabase access JWTs by default.
  Its docs describe OAuth JWTs with the `authenticated` audience and native
  data access. A custom token hook can set an audience by client, while the
  upstream RFC 8707 issue documents the requested resource not binding the
  tokens on exchange or refresh. This connector uses `oidc-provider` for
  OAuth and Supabase for account verification. [Supabase token
  security](https://supabase.com/docs/guides/auth/oauth-server/token-security)
  · [Supabase Auth resource indicators issue](https://github.com/supabase/auth/issues/2610).
- The MCP bearer is consumed by Lekon. The database login executes only the
  connector's account check, task read, and Inbox capture functions and owns
  no native sync table. The functions use the verified account under Lekon's
  RLS. Capture calls `sync_push` so entitlements, write limits, and sync
  revisions still apply. The MCP bearer cannot authenticate to Supabase Auth,
  PostgREST, or Storage.

## Install over HTTPS

1. Apply the connector SQL migration through the normal Supabase migration
   workflow. In an interactive admin `psql` session, run
   `\password lekon_connector` and then
   `ALTER ROLE lekon_connector LOGIN CONNECTION LIMIT 12;`. Use a new,
   generated database password. Keep the schema out of exposed Data API
   schemas. The hosted service uses the restricted direct connection or
   session pooler login for this role. Leave Supabase's OAuth server settings
   unchanged.
2. Allow the connector hostname on the Lekon Turnstile widget whose secret is
   configured in Supabase Auth. Keep Supabase password CAPTCHA enforcement
   enabled. Use the widget's site key in the connector configuration.
3. Install Node 22.14+ or 24 and run `npm ci --omit=dev` from the repository
   root. Have the service manager inject the following environment values.

   | Variable | Value |
   | --- | --- |
   | `LEKON_CONNECTOR_ORIGIN` | Public HTTPS origin without a path or explicit port. |
   | `LEKON_SUPABASE_URL` | Hosted Supabase project HTTPS origin. |
   | `LEKON_SUPABASE_PUBLISHABLE_KEY` | Project publishable key. |
   | `LEKON_CONNECTOR_DATABASE_URL` | PostgreSQL URL with the dedicated login, URL-escaped password, and no query options. |
   | `LEKON_CONNECTOR_DATABASE_CA` | PEM CA certificate for the database endpoint. The connector checks the server hostname and certificate. |
   | `LEKON_CLAUDE_CLIENT_ID` | Operator-defined ID for the one registered client. |
   | `LEKON_CLAUDE_CLIENT_SECRET` | Random client secret, at least 32 characters, shared with the authorized Claude connector administrator. |
   | `LEKON_CONNECTOR_COOKIE_KEY` | Independent random signing secret, at least 32 characters. Keep it stable across restarts. |
   | `LEKON_TURNSTILE_SITE_KEY` | Site key for the allowed hostname in step 2. |
   | `PORT` | Optional backend port. Defaults to `8080` on loopback. |

4. Run `npm run connector` under a dedicated service user. Keep the backend
   bound to loopback and leave `LEKON_CONNECTOR_LOCAL` unset. Put it behind
   a reverse proxy on HTTPS port 443. Preserve the original hostname and path,
   including `/.well-known/*`. For example, with DNS for the chosen hostname
   pointing at this machine, a Caddyfile can use:

   ```caddyfile
   mcp.example.com {
       reverse_proxy 127.0.0.1:8080
   }
   ```

   Permit Claude's cloud to reach the discovery, token and MCP routes, and
   permit users' browsers to reach the sign-in and consent routes. Keep proxy
   request logging and dependency debug logging off so authorization query
   strings, cookies, and credentials stay out of logs. [Claude network
   requirements](https://support.claude.com/en/articles/11175166-get-started-with-custom-connectors-using-remote-mcp).
5. Verify the 401 challenge and both metadata documents, then connect a
   synthetic account from Claude and verify denial, approval, list, capture,
   and a later refresh before sharing the connector.

To disable the service, stop its process and withdraw the HTTPS route.
Deleting its authorization-state records invalidates existing grants and
refresh tokens. Captured tasks remain in normal sync storage.

## Disposable stack check

Start a fresh stack using the [isolated stack
instructions](../supabase/README.md#running-the-tests), copying this checkout's
migrations before startup. In that database, set a throwaway password on the
`lekon_connector` role and enable `LOGIN` as in the HTTPS setup. Keep test
configuration in a private environment file outside the checkout.

Set `LEKON_CONNECTOR_LOCAL=1`, `LEKON_CONNECTOR_ORIGIN` to a free
`http://127.0.0.1:<port>`, `LEKON_SUPABASE_URL` and
`LEKON_SUPABASE_PUBLISHABLE_KEY` to the stack's local API origin and public
key, and `LEKON_CONNECTOR_DATABASE_URL` to its loopback Postgres connection
with the dedicated login. Set three independent throwaway client and cookie
values as above. Local mode uses the callback
`http://127.0.0.1:57631/callback`. The browser test intercepts it without a
public tunnel. Local mode requires all three service connections on loopback.

With Docker, Chrome, and Node installed, use the same private environment in
both terminals. Run `npm ci`, `npm run connector:check`, and
`npm run connector` in the first. Run `npm run connector:test` in the
second. It uses real Chromium, the MCP TypeScript SDK, and synthetic accounts
against disposable Supabase. Dispose of the stack with
`supabase stop --workdir "$SUPABASE_WORKDIR" --no-backup` after verification.
This run does not contact Claude cloud or exercise hosted CAPTCHA.

The [legacy local function](../supabase/functions/lekon-mcp/README.md) has a
separate opt-in for testing a native session. Its code returns 404 unless
both the opt-in and the local CLI gateway hostname match. The OAuth service
does not route to that function.
