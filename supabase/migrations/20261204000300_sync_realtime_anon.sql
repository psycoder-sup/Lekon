-- Lekon sync, phase 6: anonymous Realtime subscribers hear nothing (docs/design/sync.md §8, "Isolation and data handling").
--
-- Anyone has the app's publishable key, so anyone can open a Realtime socket as `anon` and join Postgres changes of sync_heads. Realtime
-- checks each change against the subscriber's role: without select on the table, it could not run that check and sent every account's
-- change to the anonymous subscriber anyway, as an event with an empty record and an error. That told a stranger when any account synced,
-- and spent the project's Realtime message quota. With select granted and no policy for anon, RLS hides every row from anon, so Realtime
-- finds nothing to send. anon still reads no row through the API (no policy), and writes nothing (no grant, and the write guard).
grant select on public.sync_heads to anon;
