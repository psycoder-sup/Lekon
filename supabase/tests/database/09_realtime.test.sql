-- The Realtime poke (docs/design/sync.md §8, phase 6). Realtime applies RLS to inserts and updates only, so the publication must carry no
-- deletes (or truncates), which would reach every subscriber. 01_isolation.test.sql proves an update reaches only its own account; the live
-- tests (LocalStackRealtimeTests) prove it through the Realtime server, a deleted account included.
begin;
create extension if not exists pgtap with schema extensions;
select plan(4);

select is((select array_agg(format('%s.%s', schemaname, tablename) order by 1) from pg_publication_tables where pubname = 'supabase_realtime'),
  array['public.sync_heads'], 'Realtime publishes sync_heads and nothing else');
select is((select pubdelete from pg_publication where pubname = 'supabase_realtime'), false, 'Realtime publishes no deletes');
select is((select pubtruncate from pg_publication where pubname = 'supabase_realtime'), false, 'Realtime publishes no truncates');
select is((select pubupdate from pg_publication where pubname = 'supabase_realtime'), true, 'Realtime publishes updates, the poke');

select * from finish();
rollback;
