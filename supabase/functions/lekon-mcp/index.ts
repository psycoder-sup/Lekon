import { authenticateLocal } from "./caller.ts";
import { handle } from "./handler.ts";

Deno.serve((request) => {
  const url = Deno.env.get("SUPABASE_URL");
  // The CLI Edge Runtime uses this private Docker hostname for its local gateway.
  if (Deno.env.get("LEKON_LOCAL_MCP") !== "1" || url !== "http://kong:8000") {
    return new Response(null, { status: 404 });
  }
  return handle(request, (request) =>
    authenticateLocal(request, {
      url,
      key: Deno.env.get("SUPABASE_ANON_KEY"),
    }));
});
