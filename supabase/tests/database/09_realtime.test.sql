-- The Realtime poke (docs/design/sync.md §8, phase 6). Realtime applies RLS to inserts and updates only, so the publication must carry no
-- deletes (or truncates), which would reach every subscriber. 01_isolation.test.sql proves an update reaches only its own account; the live
-- tests (LocalStackRealtimeTests) prove it through the Realtime server, a deleted account included.
begin;
create extension if not exists pgtap with schema extensions;
select plan(9);

select is((select array_agg(format('%s.%s', schemaname, tablename) order by 1) from pg_publication_tables where pubname = 'supabase_realtime'),
  array['public.sync_heads'], 'Realtime publishes sync_heads and nothing else');
select is((select pubdelete from pg_publication where pubname = 'supabase_realtime'), false, 'Realtime publishes no deletes');
select is((select pubtruncate from pg_publication where pubname = 'supabase_realtime'), false, 'Realtime publishes no truncates');
select is((select pubupdate from pg_publication where pubname = 'supabase_realtime'), true, 'Realtime publishes updates, the poke');

-- An anonymous subscriber (anyone with the publishable key) must hear nothing. Realtime can check RLS for a role only when the role may
-- select the table; anon may, and no policy shows it a row (20261204000300_sync_realtime_anon.sql).
select ok(has_table_privilege('anon', 'public.sync_heads', 'select'), 'anon may select sync_heads, so Realtime can check its RLS');
select ok(not has_table_privilege('anon', 'public.sync_heads', 'insert') and not has_table_privilege('anon', 'public.sync_heads', 'update')
          and not has_table_privilege('anon', 'public.sync_heads', 'delete'), 'anon may not write sync_heads');
select is_empty($$ select policyname from pg_policies where schemaname = 'public' and tablename = 'sync_heads'
                   and (roles && array['anon', 'public']::name[]) $$, 'no policy on sync_heads applies to anon');
select tests.create_user('rt@example.test') as rt \gset
insert into realtime.subscription (subscription_id, entity, claims) values
  ('cccccccc-1111-4111-8111-cccccccccccc', 'public.sync_heads', '{"role": "anon"}'::jsonb),
  ('dddddddd-1111-4111-8111-dddddddddddd', 'public.sync_heads', jsonb_build_object('role', 'authenticated', 'sub', :'rt'));
select is((select coalesce(array_agg(s order by s), '{}') from realtime.apply_rls(jsonb_build_object(
    'schema', 'public', 'table', 'sync_heads', 'action', 'U',
    'columns', jsonb_build_array(jsonb_build_object('name', 'user_id', 'type', 'uuid', 'value', :'rt'),
                                 jsonb_build_object('name', 'last_seq', 'type', 'int8', 'value', 5)),
    'identity', jsonb_build_array(jsonb_build_object('name', 'user_id', 'type', 'uuid', 'value', :'rt')),
    'pk', jsonb_build_array(jsonb_build_object('name', 'user_id', 'type', 'uuid')))) r, unnest(r.subscription_ids) s),
  array['dddddddd-1111-4111-8111-dddddddddddd']::uuid[], 'a change reaches its own account and not an anonymous subscriber');
select is((select count(*)::int from realtime.apply_rls(jsonb_build_object(
    'schema', 'public', 'table', 'sync_heads', 'action', 'U',
    'columns', jsonb_build_array(jsonb_build_object('name', 'user_id', 'type', 'uuid', 'value', :'rt'),
                                 jsonb_build_object('name', 'last_seq', 'type', 'int8', 'value', 5)),
    'identity', jsonb_build_array(jsonb_build_object('name', 'user_id', 'type', 'uuid', 'value', :'rt')),
    'pk', jsonb_build_array(jsonb_build_object('name', 'user_id', 'type', 'uuid')))) r
    where 'cccccccc-1111-4111-8111-cccccccccccc'::uuid = any (r.subscription_ids) or array_length(r.errors, 1) > 0), 0,
  'and no error event goes to anyone');

select * from finish();
rollback;
