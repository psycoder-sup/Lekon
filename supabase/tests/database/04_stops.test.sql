-- The global stops and the tombstone purge (docs/design/sync.md §6, §7): sign-ups stop at 400 MB, pushes that add data stop at
-- 450 MB, and tombstones older than 180 days are purged, with a resync for devices whose cursor is older than the purge.
-- The thresholds live in app_config, so the tests lower them instead of filling the database.
begin;
create extension if not exists pgtap with schema extensions;
select plan(28);

-- Sign-up stop (the Before User Created hook).
select is(private.before_user_created('{"user": {}}'), '{}'::jsonb, 'below 400 MB the hook lets a sign-up through');
update public.app_config set signup_stop_bytes = 0;
select is(private.before_user_created('{"user": {}}'),
  '{"error": {"http_code": 403, "message": "Lekon is not taking new accounts right now."}}'::jsonb, 'past the stop the hook refuses a sign-up');
select ok(has_function_privilege('supabase_auth_admin', 'private.before_user_created(jsonb)', 'execute'), 'the auth server may run the hook');
select ok(not has_function_privilege('authenticated', 'private.before_user_created(jsonb)', 'execute')
          and not has_function_privilege('anon', 'private.before_user_created(jsonb)', 'execute'), 'the API roles may not');
update public.app_config set signup_stop_bytes = 400 * 1024 * 1024;
select is((select signup_stop_bytes from public.app_config), 419430400::bigint, 'the sign-up stop is 400 MB');
select is((select push_block_bytes from public.app_config), 471859200::bigint, 'the push block is 450 MB');

-- Push block: once the database passes it, only changes that add no data pass.
select tests.create_user('block@example.test') as uid, tests.clock(-60000) as c1, tests.clock(-50000) as c2 \gset
select tests.act_as(:'uid');
create function pg_temp.push(rows jsonb) returns text language sql as $$ select tests.refusal(format('select tests.push(%L)', rows)) $$;
grant execute on function pg_temp.push(jsonb) to authenticated;
select is(pg_temp.push(jsonb_build_array(
  tests.project('a1111111-0000-4000-8000-000000000001', 'Q4 planning', :'c1'),
  tests.project('a1111111-0000-4000-8000-000000000002', 'Garden', :'c1'),
  tests.task('11111111-1111-4111-8111-111111111111', 'Water the plants', :'c1'))), 'ok', 'below the block pushes pass');
select tests.act_as_owner();
update public.app_config set push_block_bytes = 0;
select tests.act_as(:'uid');
select is(pg_temp.push(jsonb_build_array(tests.project(gen_random_uuid(), 'new', :'c2'))), 'lekon:database_full', 'a new row is refused');
select is(pg_temp.push(jsonb_build_array(tests.project('a1111111-0000-4000-8000-000000000001', 'Q4 planning and more', :'c2'))),
  'lekon:database_full', 'an edit that grows a row is refused');
select is(pg_temp.push(jsonb_build_array(tests.project('a1111111-0000-4000-8000-000000000001', 'Q4 plan', :'c2'))), 'ok', 'an edit that shrinks a row passes');
select is(pg_temp.push(jsonb_build_array(tests.tombstone('projects', 'a1111111-0000-4000-8000-000000000002', tests.clock(-40000)))), 'ok', 'a tombstone passes');
select is((select count(*)::int from public.projects where deleted), 1, 'and deletes the row');
-- A row that ends as a tombstone may not grow either: new notes and a newer tombstone in one change are refused.
select is(pg_temp.push(jsonb_build_array(jsonb_build_object('table', 'tasks', 'id', '11111111-1111-4111-8111-111111111111',
  'fields', (tests.task('11111111-1111-4111-8111-111111111111', 'Water the plants', :'c1') -> 'fields') || jsonb_build_object('notes', repeat('n', 20000)),
  'clocks', (tests.task('11111111-1111-4111-8111-111111111111', 'x', :'c1') -> 'clocks') || jsonb_build_object('notes', :'c2', 'deleted', tests.clock(-30000))))),
  'lekon:database_full', 'a tombstone whose columns grow is refused');
select is((select notes from public.tasks), null, 'and the notes are not stored');
select is(pg_temp.push(jsonb_build_array(tests.tombstone('tasks', '11111111-1111-4111-8111-111111111111', tests.clock(-30000)))), 'ok',
  'a bare tombstone that keeps the columns passes');
select tests.act_as_owner();
update public.app_config set push_block_bytes = 450 * 1024 * 1024;

-- Purge.
select tests.create_user('purge@example.test') as p, tests.clock(-60000) as old, tests.clock(-30000) as later \gset
select tests.act_as(:'p');
select is(pg_temp.push(jsonb_build_array(
  tests.project('a2222222-0000-4000-8000-000000000001', 'gone', :'old'),
  tests.project('a2222222-0000-4000-8000-000000000002', 'used', :'old'),
  tests.context('c2222222-0000-4000-8000-000000000001', 'gone', :'old'),
  tests.context('c2222222-0000-4000-8000-000000000002', 'used', :'old'),
  tests.task('22222222-2222-4222-8222-000000000001', 'live', :'old', '{"project_id": "a2222222-0000-4000-8000-000000000002"}'),
  tests.task('22222222-2222-4222-8222-000000000002', 'undone', :'old'),
  tests.task('22222222-2222-4222-8222-000000000003', 'undone lately', :'old'),
  tests.tag('22222222-2222-4222-8222-000000000001', 'c2222222-0000-4000-8000-000000000002', true, :'old'),
  tests.tag('22222222-2222-4222-8222-000000000001', 'c2222222-0000-4000-8000-000000000001', false, :'old'),
  tests.commitment('22222222-2222-4222-8222-000000000002', '2026-06-01', :'old'),
  tests.tombstone('projects', 'a2222222-0000-4000-8000-000000000001', :'later'),
  tests.tombstone('projects', 'a2222222-0000-4000-8000-000000000002', :'later'),
  tests.tombstone('contexts', 'c2222222-0000-4000-8000-000000000001', :'later'),
  tests.tombstone('contexts', 'c2222222-0000-4000-8000-000000000002', :'later'),
  tests.tombstone('tasks', '22222222-2222-4222-8222-000000000002', :'later'),
  tests.tombstone('tasks', '22222222-2222-4222-8222-000000000003', :'later'),
  tests.tombstone('commitments', '22222222-2222-4222-8222-000000000002|2026-06-01', :'later'))), 'ok', 'the purge fixture is pushed');
select tests.act_as_owner();
-- Everything but the last task tombstone is older than the horizon.
update public.projects set server_at = now() - interval '181 days' where user_id = :'p';
update public.contexts set server_at = now() - interval '181 days' where user_id = :'p';
update public.task_contexts set server_at = now() - interval '181 days' where user_id = :'p';
update public.commitments set server_at = now() - interval '181 days' where user_id = :'p';
update public.tasks set server_at = now() - interval '181 days' where user_id = :'p' and id <> '22222222-2222-4222-8222-000000000003';
select (select last_seq from public.sync_heads where user_id = :'p') as last_seq \gset
select is(private.purge_tombstones(), 5::bigint, 'the purge removes five rows');
select is((select array_agg(id::text order by id) from public.projects where user_id = :'p'), array['a2222222-0000-4000-8000-000000000002'],
  'a project tombstone a live task uses stays; the other is gone');
select is((select array_agg(id::text order by id) from public.contexts where user_id = :'p'), array['c2222222-0000-4000-8000-000000000002'],
  'a context tombstone a present tag link uses stays; the other is gone');
select is((select array_agg(id::text order by id) from public.tasks where user_id = :'p'),
  array['22222222-2222-4222-8222-000000000001', '22222222-2222-4222-8222-000000000003'], 'an old task tombstone is gone; a recent one stays');
select is((select count(*)::int from public.task_contexts where user_id = :'p' and not present), 0, 'an old removed tag link is gone');
select is((select count(*)::int from public.commitments where user_id = :'p'), 0, 'an old commitment tombstone is gone');
select is((select purged_seq from public.sync_heads where user_id = :'p'), :'last_seq'::bigint, 'sync_heads records the highest purged sequence (the commitment tombstone, pushed last)');
select tests.act_as(:'p');
select is((public.sync_pull(1, 100) ->> 'resync_required')::boolean, true, 'a cursor from before the purge must resync');
select is((public.sync_pull(0, 100) -> 'resync_required'), null, 'a pull from 0 is a normal pull');
select is((public.sync_pull(:'last_seq'::bigint, 100) ->> 'has_more')::boolean, false, 'a cursor past the purge pulls normally');
select is((public.sync_pull(:'last_seq'::bigint + 1, 100) ->> 'resync_required')::boolean, true, 'a cursor past the account''s last change must resync');
select tests.act_as_owner();
select is((select schedule from cron.job where jobname = 'lekon-purge-tombstones'), '17 3 * * *', 'the purge runs daily');

select * from finish();
rollback;
