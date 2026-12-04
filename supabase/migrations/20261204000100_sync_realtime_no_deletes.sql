-- Lekon sync, phase 6: the Realtime poke publishes no deletes (docs/design/sync.md §8, "Isolation and data handling").
--
-- Realtime checks each insert and update against the subscriber's RLS, so a device hears only its own account's sync_heads row. It cannot do that
-- for a delete (the row is gone), so Supabase sends every delete to every subscriber of the table, with the old row's primary key. Deleting an
-- account deletes its sync_heads row, so a client subscribed to deletes would learn the user id of every deleted account. The poke needs only
-- updates (sync_push and the purge update the row), so the publication carries inserts and updates and nothing else. The publication holds only
-- sync_heads; supabase/tests/database/09_realtime.test.sql fails if that, or this setting, changes.
alter publication supabase_realtime set (publish = 'insert, update');
