-- Lekon sync, phase 5: numbers leave the server exactly as they arrived (docs/design/sync.md §3, phase 2 item 7).
--
-- Supabase's Postgres runs with extra_float_digits = 0, so turning a double precision column into JSON (to_jsonb, in sync_to_wire)
-- printed 15 significant digits: an epoch timestamp such as 1796307961.918148 came back from sync_pull as 1796307961.91815. The
-- pulled updated_at then differed from the device's own, the meta join took the rounded one, and Undo, which compares updated_at
-- exactly, refused after a round trip. With extra_float_digits above 0, Postgres prints the shortest text that reads back as the
-- same double. Set on both RPCs (sync_push reads stored rows the same way before it merges and writes them back), so it holds
-- whatever the session or database default is.
alter function public.sync_pull(bigint, integer) set extra_float_digits = 1;
alter function public.sync_push(json) set extra_float_digits = 1;
