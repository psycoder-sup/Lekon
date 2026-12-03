-- Entitlements (docs/design/sync.md §9): beta and pro accounts push; a lapsed or never-entitled account is refused at
-- sync_push and by RLS itself, but keeps reading its rows indefinitely (owner's decision B2) and keeps its device rows.
begin;
create extension if not exists pgtap with schema extensions;
select plan(33);

select tests.create_user('beta@example.test') as beta, tests.create_user('pro@example.test') as pro,
       tests.create_user('lapsed@example.test') as lapsed, tests.create_user('none@example.test') as none_user,
       tests.clock(-60000) as clock \gset

select is((select row(plan, source, active_until)::text from public.entitlements where user_id = :'beta'), row('beta', 'beta', null::timestamptz)::text,
  'a new account gets an open-ended beta entitlement');
update public.entitlements set plan = 'pro', source = 'merchant', active_until = now() + interval '30 days' where user_id in (:'pro', :'lapsed');
update public.entitlements set plan = 'none' where user_id = :'none_user';

create function pg_temp.push_one(id uuid, title text) returns text language sql as $$
  select tests.refusal(format('select tests.push(%L)', jsonb_build_array(tests.project(id, title, tests.clock(-60000)))))
$$;
grant execute on function pg_temp.push_one(uuid, text) to authenticated;

select tests.act_as(:'beta');
select is(pg_temp.push_one(gen_random_uuid(), 'beta project'), 'ok', 'beta pushes');
select tests.act_as(:'pro');
select is(pg_temp.push_one(gen_random_uuid(), 'pro project'), 'ok', 'pro pushes');
select tests.act_as(:'lapsed');
select is(pg_temp.push_one('a1111111-0000-4000-8000-000000000001', 'pushed while paid'), 'ok', 'a paid account pushes before it lapses');

-- The subscription lapses.
select tests.act_as_owner();
update public.entitlements set active_until = now() - interval '1 day' where user_id = :'lapsed';
select tests.act_as(:'lapsed');
select ok(not private.sync_can_write(), 'a lapsed account cannot write');
select is(pg_temp.push_one(gen_random_uuid(), 'after lapse'), 'lekon:not_entitled', 'a lapsed account''s push is refused');
select is(tests.refusal_detail(format('select tests.push(%L)', jsonb_build_array(tests.project(gen_random_uuid(), 'x', :'clock')))) ? 'server_time_ms', true,
  'the refusal carries the server''s time');
select is((select count(*)::int from jsonb_array_elements(public.sync_pull(0, 100) -> 'rows')), 1, 'a lapsed account still pulls its rows');
select is((select title from public.projects), 'pushed while paid', 'a lapsed account still reads its rows');
-- RLS refuses the write by itself, even with the push marker set (as if sync_push forgot to check).
select set_config('lekon.sync_push', 'on', true);
select isnt(tests.refusal(format('insert into public.projects (id, title, archived, clocks, server_seq) values (%L, ''x'', false, %L, 99)', gen_random_uuid(), jsonb_build_object('title', :'clock', 'archived', :'clock'))),
  'ok', 'RLS refuses a lapsed account''s insert');
select is(tests.refusal('update public.projects set archived = true'), 'ok', 'an update RLS hides runs but changes nothing');
select is((select archived from public.projects), false, 'RLS refuses a lapsed account''s update');
select set_config('lekon.sync_push', '', true);
-- Device rows are not gated by the plan: a lapsed account keeps pulling and registers devices.
select is(tests.refusal('insert into public.devices (id, name, suggestions_on, last_seen_at) values (''d1111111-0000-4000-8000-000000000001'', ''MacBook Air'', true, 1793329200.5)'),
  'ok', 'a lapsed account registers a device');
select is(tests.refusal('update public.devices set suggestions_on = false, last_seen_at = 1793329300.25'), 'ok', 'a lapsed account updates its device');
select is((select last_seen_at from public.devices), 1793329300.25::double precision, 'device times are stored unrounded');

-- The control: with the marker, an entitled account's direct write passes RLS, so RLS is what refused the lapsed one.
select tests.act_as(:'pro');
select set_config('lekon.sync_push', 'on', true);
select is(tests.refusal(format('insert into public.projects (id, title, archived, clocks, server_seq) values (%L, ''x'', false, %L, 99)', gen_random_uuid(), jsonb_build_object('title', :'clock', 'archived', :'clock'))),
  'ok', 'RLS lets an entitled account''s write through');
select set_config('lekon.sync_push', '', true);

select tests.act_as(:'none_user');
select is(pg_temp.push_one(gen_random_uuid(), 'never entitled'), 'lekon:not_entitled', 'an account with plan none cannot push');
select is(tests.refusal('select public.sync_pull(0, 10)'), 'ok', 'an account with plan none can pull');

-- The beta can be closed: new accounts then get plan none.
select tests.act_as_owner();
update public.app_config set beta_open = false;
select tests.create_user('late@example.test') as late \gset
select is((select plan from public.entitlements where user_id = :'late'), 'none', 'after the beta closes a new account gets plan none');
select tests.act_as(:'late');
select is(pg_temp.push_one(gen_random_uuid(), 'late'), 'lekon:not_entitled', 'so it cannot push');
select tests.act_as(:'beta');
select is((select count(*)::int from public.app_config where not beta_open), 1, 'the app reads the beta flag');

-- Devices: at most 20 per account. Registering again never fails; a new device at the cap replaces the one seen longest ago
-- (never seen first); an account may delete its own devices. Names are at most 100 characters; nobody sees another's devices.
-- Mac 3 runs Suggestions and was seen longest ago of all; it is never the one replaced.
select is(tests.refusal($$insert into public.devices (id, name, suggestions_on, last_seen_at)
  select ('d0000000-0000-4000-8000-0000000000' || lpad(n::text, 2, '0'))::uuid, 'Mac ' || n, n = 3,
         case when n = 7 then null when n = 3 then 1 else 1000 + n end
  from generate_series(1, 20) n$$), 'ok', '20 devices fit');
select is(tests.refusal($$insert into public.devices (id, name) values ('d0000000-0000-4000-8000-000000000005', 'Mac 5 renamed')
  on conflict (user_id, id) do update set name = excluded.name$$), 'ok', 'a device at the cap registers again (upsert)');
select is((select count(*)::int from public.devices where id = 'd0000000-0000-4000-8000-000000000007' or name = 'Mac 5 renamed'), 2,
  'registering again removes nothing');
select is(tests.refusal($$insert into public.devices (id, name, last_seen_at) values ('d0000000-0000-4000-8000-000000000021', 'new Mac', 2000)$$),
  'ok', 'a 21st device registers');
select is((select array_agg(name order by name) filter (where id in ('d0000000-0000-4000-8000-000000000007', 'd0000000-0000-4000-8000-000000000021'))
           || array[count(*)::text] from public.devices), array['new Mac', '20'], 'it replaces the device never seen, and the count stays 20');
select 1 from (select tests.refusal($$insert into public.devices (id, name, last_seen_at) values ('d0000000-0000-4000-8000-000000000022', 'newer Mac', 2001)$$) as r offset 0) x where x.r is null;
select is((select count(*)::int from public.devices where id = 'd0000000-0000-4000-8000-000000000001'), 0, 'the next one replaces the device seen longest ago');
select is((select count(*)::int from public.devices where id = 'd0000000-0000-4000-8000-000000000003' and suggestions_on), 1,
  'but never the device running Suggestions');
select is(tests.refusal($$delete from public.devices where id = 'd0000000-0000-4000-8000-000000000022'$$), 'ok', 'an account deletes its own device');
select is((select count(*)::int from public.devices), 19, 'and it is gone');
select 1 from (select tests.refusal('delete from public.devices where user_id <> auth.uid()') as r offset 0) x where x.r is null;
select tests.act_as_owner();
select is((select count(*)::int from public.devices where user_id = :'lapsed'), 1, 'another account''s devices cannot be deleted');
select tests.act_as(:'beta');
select isnt(tests.refusal(format('update public.devices set name = %L', repeat('x', 101))), 'ok', 'a device name over 100 characters is refused');
select is((select count(*)::int from public.devices where user_id <> auth.uid()), 0, 'another account''s devices are invisible');

select * from finish();
rollback;
