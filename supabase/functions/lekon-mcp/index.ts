import { handle } from "./handler.ts";

Deno.serve((request) =>
  handle(request, {
    url: Deno.env.get("SUPABASE_URL"),
    key: Deno.env.get("SUPABASE_ANON_KEY"),
  })
);
