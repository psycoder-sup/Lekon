// Lekon sync, phase 6: Settings → Account → Delete Account (docs/design/sync.md §4, "Account deletion").
//
// The app signs in again with the account's password (and the CAPTCHA) just before it calls this function, and sends that fresh access
// token. The function:
//   1. asks Supabase Auth who the token belongs to (GET /auth/v1/user), so a forged, expired or revoked token is refused;
//   2. requires that the token's session was signed in with a password in the last five minutes (the `amr` claim), so a stolen long-lived
//      session alone cannot delete an account;
//   3. deletes the auth user with the service role (DELETE /auth/v1/admin/users/{id}). Every table that holds the account's rows references
//      auth.users with `on delete cascade`, so that removes every synced row, the sync head, the entitlement, the devices and the rate
//      counters in the same transaction, and a trigger on auth.users deletes the account's entries in Auth's audit log (email, IP
//      address) with it (supabase/tests/database/08_deletion.test.sql proves both).
//
// The service role key exists only in this function's environment (SUPABASE_SERVICE_ROLE_KEY, which Supabase provides, or LEKON_SERVICE_KEY
// when the owner sets a secret key with `supabase secrets set`). It never reaches the app or this repository. Logs carry the user id only.
//
// Answers: 200 {"deleted": true}; otherwise {"error": {"code": ...}} with 401 `not_signed_in`, 403 `reauthentication_needed`, 405
// `method_not_allowed`, or 500 `server_error`. The gateway's JWT check is off for this function (config.toml): with Supabase's newer signing
// keys the gateway cannot check them, and step 1 checks every token anyway.

import { handle } from "./handler.ts";

Deno.serve((request) =>
  handle(request, {
    url: Deno.env.get("SUPABASE_URL"),
    key: Deno.env.get("LEKON_SERVICE_KEY") || Deno.env.get("SUPABASE_SERVICE_ROLE_KEY"),
  })
);
