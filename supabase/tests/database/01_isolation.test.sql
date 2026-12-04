-- Per-user isolation (docs/design/sync.md §2, §8): one user can never read or write another's rows through the tables, the
-- RPCs or Realtime; anon can do nothing; synced rows change only through sync_push; deleting a user removes all their rows.
begin;
create extension if not exists pgtap with schema extensions;
select plan(35);

select tests.create_user('a@example.test') as a, tests.create_user('b@example.test') as b \gset
select '11111111-1111-4111-8111-111111111111' as task, 'a1111111-0000-4000-8000-000000000001' as project,
       'c1111111-0000-4000-8000-000000000001' as context, tests.clock(-60000) as clock \gset

-- Both users push the same ids: rows are keyed per user, so neither sees or touches the other's.
create function pg_temp.push_set(title text, clock text) returns jsonb language sql as $$
  select tests.push(jsonb_build_array(
    tests.project('a1111111-0000-4000-8000-000000000001', title, clock),
    tests.context('c1111111-0000-4000-8000-000000000001', title, clock),
    tests.task('11111111-1111-4111-8111-111111111111', title, clock, '{"project_id": "a1111111-0000-4000-8000-000000000001"}'),
    tests.tag('11111111-1111-4111-8111-111111111111', 'c1111111-0000-4000-8000-000000000001', true, clock),
    tests.commitment('11111111-1111-4111-8111-111111111111', '2026-12-03', clock)))
$$;
grant execute on function pg_temp.push_set(text, text) to authenticated;

select tests.act_as(:'b');
select is((pg_temp.push_set('B secret', :'clock') ->> 'accepted')::int, 5, 'B pushes five rows');
select tests.act_as(:'a');
select is((pg_temp.push_set('A own', :'clock') ->> 'accepted')::int, 5, 'A pushes the same ids into its own rows');

-- Reads through the tables.
select is((select count(*)::int from public.projects) + (select count(*)::int from public.contexts) + (select count(*)::int from public.tasks)
          + (select count(*)::int from public.task_contexts) + (select count(*)::int from public.commitments), 5, 'A sees exactly its five rows');
select is_empty($$
  select user_id from public.projects where user_id <> auth.uid() union all select user_id from public.contexts where user_id <> auth.uid()
  union all select user_id from public.tasks where user_id <> auth.uid() union all select user_id from public.task_contexts where user_id <> auth.uid()
  union all select user_id from public.commitments where user_id <> auth.uid() union all select user_id from public.sync_heads where user_id <> auth.uid()
  union all select user_id from public.entitlements where user_id <> auth.uid() union all select user_id from public.devices where user_id <> auth.uid() $$,
  'A reads no row of B from any table');
select is_empty($$ select 1 from public.tasks where title = 'B secret' $$, 'B''s task text is invisible to A');

-- Writes through the tables: refused, own rows or not.
select is(tests.refusal(format('insert into public.projects (id, title, archived, clocks, server_seq) values (%L, ''x'', false, ''{}'', 99)', gen_random_uuid())),
  'lekon:direct_write', 'A cannot insert a project directly');
select is(tests.refusal(format('insert into public.contexts (id, label, archived, clocks, server_seq) values (%L, ''x'', false, ''{}'', 99)', gen_random_uuid())),
  'lekon:direct_write', 'A cannot insert a context directly');
select is(tests.refusal(format('insert into public.tasks (id, clocks, server_seq) values (%L, ''{}'', 99)', gen_random_uuid())),
  'lekon:direct_write', 'A cannot insert a task directly');
select is(tests.refusal(format('insert into public.task_contexts (task_id, context_id, present, clocks, server_seq) values (%L, %L, true, ''{}'', 99)', gen_random_uuid(), gen_random_uuid())),
  'lekon:direct_write', 'A cannot insert a tag link directly');
select is(tests.refusal(format('insert into public.commitments (task_id, local_day, clocks, server_seq) values (%L, ''2026-12-03'', ''{}'', 99)', gen_random_uuid())),
  'lekon:direct_write', 'A cannot insert a commitment directly');
select isnt(tests.refusal(format('insert into public.projects (user_id, id, title, archived, clocks, server_seq) values (%L, %L, ''x'', false, ''{}'', 99)', :'b', gen_random_uuid())),
  'ok', 'A cannot insert a row as B');
select is(tests.refusal('update public.projects set title = ''changed'''), 'lekon:direct_write', 'A cannot update its project directly');
select is(tests.refusal('update public.tasks set server_seq = 1'), 'lekon:direct_write', 'A cannot rewrite its sequence directly');
select is(tests.refusal('update public.task_contexts set present = false'), 'lekon:direct_write', 'A cannot update its tag link directly');
select is(tests.refusal('update public.commitments set withdrawn_at = 1'), 'lekon:direct_write', 'A cannot update its commitment directly');
select is(tests.refusal('update public.contexts set label = ''changed'''), 'lekon:direct_write', 'A cannot update its context directly');
select isnt(tests.refusal('delete from public.tasks'), 'ok', 'A cannot delete its rows directly');
select isnt(tests.refusal('update public.sync_heads set last_seq = 0'), 'ok', 'A cannot write its sync head');
select isnt(tests.refusal('update public.entitlements set plan = ''pro'''), 'ok', 'A cannot write its entitlement');
select isnt(tests.refusal('insert into private.sync_counters (user_id) values (auth.uid())'), 'ok', 'A cannot reach the rate counters');
-- The marker sync_push sets ends with its call: a direct write after it in the same transaction is still refused.
create function pg_temp.push_then_insert() returns void language plpgsql as $f$
begin
  perform tests.push(jsonb_build_array(tests.project(gen_random_uuid(), 'marker', tests.clock(-60000))));
  insert into public.projects (id, title, archived, clocks, server_seq) values (gen_random_uuid(), 'x', false, '{}', 99);
end
$f$;
grant execute on function pg_temp.push_then_insert() to authenticated;
select is(tests.refusal('select pg_temp.push_then_insert()'),
  'lekon:direct_write', 'a direct write after sync_push in the same transaction is refused');
select is(tests.refusal(format('select tests.push(%L)', jsonb_build_array(tests.project(:'project', 'x', :'clock') || '{"fields": {"title": "x", "archived": false, "user_id": "00000000-0000-0000-0000-000000000000"}}'))),
  'lekon:invalid_input', 'a pushed row cannot carry a user_id');

-- Through the RPCs: A's pull returns only A's rows, and B's rows are unchanged after A pushed the same ids.
select is((select count(*)::int from jsonb_array_elements(public.sync_pull(0, 1000) -> 'rows') r where r::text like '%B secret%'), 0,
  'sync_pull returns none of B''s rows');
select tests.act_as(:'b');
select is((select array_agg(title order by title) from public.tasks), array['B secret'], 'B''s task is untouched by A''s push of the same id');
select is((select count(*)::int from jsonb_array_elements(public.sync_pull(0, 1000) -> 'rows') r where r::text like '%A own%'), 0,
  'B''s pull returns none of A''s rows');

-- anon can do nothing.
select tests.act_as_anon();
select isnt(tests.refusal('select count(*) from public.tasks'), 'ok', 'anon cannot read tasks');
select is((select count(*)::int from public.sync_heads), 0, 'anon reads no sync head (it may select, for Realtime, but no policy shows it a row)');
select isnt(tests.refusal('select public.sync_pull(0, 10)'), 'ok', 'anon cannot pull');
select isnt(tests.refusal('select tests.push(''[]'')'), 'ok', 'anon cannot push');

-- Realtime: a change to B's sync_heads row reaches only B's subscription (realtime.apply_rls is how Realtime decides).
select tests.act_as_owner();
insert into realtime.subscription (subscription_id, entity, claims) values
  ('aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa', 'public.sync_heads', jsonb_build_object('role', 'authenticated', 'sub', :'a')),
  ('bbbbbbbb-1111-4111-8111-bbbbbbbbbbbb', 'public.sync_heads', jsonb_build_object('role', 'authenticated', 'sub', :'b'));
create function pg_temp.realtime_receivers(owner uuid) returns uuid[] language sql as $$
  select coalesce(array_agg(s order by s), '{}') from realtime.apply_rls(jsonb_build_object(
    'schema', 'public', 'table', 'sync_heads', 'action', 'U',
    'columns', jsonb_build_array(jsonb_build_object('name', 'user_id', 'type', 'uuid', 'value', owner),
                                 jsonb_build_object('name', 'last_seq', 'type', 'int8', 'value', 5)),
    'identity', jsonb_build_array(jsonb_build_object('name', 'user_id', 'type', 'uuid', 'value', owner)),
    'pk', jsonb_build_array(jsonb_build_object('name', 'user_id', 'type', 'uuid')))) r, unnest(r.subscription_ids) s
$$;
select is(pg_temp.realtime_receivers(:'b'), array['bbbbbbbb-1111-4111-8111-bbbbbbbbbbbb']::uuid[], 'Realtime sends B''s head change to B only');
select is(pg_temp.realtime_receivers(:'a'), array['aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa']::uuid[], 'Realtime sends A''s head change to A only');
select tests.act_as_owner();

-- Nothing the API can call sets the write marker but sync_push: no other function in an exposed schema sets configuration,
-- and no private helper mentions the marker (the only private helper that sets configuration sets the HTTP status).
select is_empty($$
  select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname in ('public', 'graphql_public')
    and (has_function_privilege('anon', p.oid, 'execute') or has_function_privilege('authenticated', p.oid, 'execute'))
    and (p.prosrc ilike '%set_config%' or p.prosrc ilike '%lekon.sync_push%')
    and p.oid <> 'public.sync_push(json)'::regprocedure $$,
  'no API-callable function but sync_push sets configuration');
select is_empty($$
  select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'private'
    and p.prosrc ilike '%set_config%' and p.oid <> 'private.sync_refusal(text, integer, jsonb)'::regprocedure $$,
  'no private helper sets the marker or other configuration');

-- Deleting a user removes every row of theirs.
delete from auth.users where id = :'b';
select is((select count(*)::int from public.projects where user_id = :'b') + (select count(*)::int from public.contexts where user_id = :'b')
          + (select count(*)::int from public.tasks where user_id = :'b') + (select count(*)::int from public.task_contexts where user_id = :'b')
          + (select count(*)::int from public.commitments where user_id = :'b') + (select count(*)::int from public.sync_heads where user_id = :'b')
          + (select count(*)::int from public.entitlements where user_id = :'b') + (select count(*)::int from private.sync_counters where user_id = :'b')
          + (select count(*)::int from public.devices where user_id = :'b'), 0, 'deleting B removes all of B''s rows');
select is((select count(*)::int from public.tasks where user_id = :'a'), 1, 'A''s rows stay');

select * from finish();
rollback;
