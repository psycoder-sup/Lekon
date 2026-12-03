-- Field limits, rate limits and the clock-skew bound (docs/design/sync.md §3, §7). Over a limit a change is refused, never
-- truncated, and the refusal names the change precisely.
begin;
create extension if not exists pgtap with schema extensions;
select plan(27);

select tests.create_user('limits@example.test') as uid, tests.clock(-60000) as clock \gset
select tests.act_as(:'uid');

create function pg_temp.push(rows jsonb) returns text language sql as $$ select tests.refusal(format('select public.sync_push(%L)', rows)) $$;
create function pg_temp.detail(rows jsonb) returns jsonb language sql as $$ select tests.refusal_detail(format('select public.sync_push(%L)', rows)) $$;
grant execute on function pg_temp.push(jsonb), pg_temp.detail(jsonb) to authenticated;

-- Field limits, in Unicode code points: title 1,000, notes 20,000, waiting_on 500, label 100.
select is(pg_temp.push(jsonb_build_array(tests.task(gen_random_uuid(), repeat('é', 1000), :'clock'))), 'ok', 'a 1,000-character title fits');
select is(pg_temp.push(jsonb_build_array(tests.task(gen_random_uuid(), repeat('x', 1001), :'clock'))), 'lekon:field_too_long', 'a 1,001-character title is refused');
select is(pg_temp.push(jsonb_build_array(tests.task(gen_random_uuid(), repeat('😀', 1000), :'clock'))), 'ok', 'characters are code points, not bytes');
select is(pg_temp.push(jsonb_build_array(tests.task(gen_random_uuid(), 't', :'clock', jsonb_build_object('notes', repeat('n', 20000))))), 'ok', '20,000 characters of notes fit');
select is(pg_temp.push(jsonb_build_array(tests.task(gen_random_uuid(), 't', :'clock', jsonb_build_object('notes', repeat('n', 20001))))), 'lekon:field_too_long', 'longer notes are refused');
select is(pg_temp.push(jsonb_build_array(tests.task(gen_random_uuid(), 't', :'clock', jsonb_build_object('status', 'waiting_for', 'waiting_on', repeat('w', 501))))),
  'lekon:field_too_long', 'a waiting_on over 500 characters is refused');
select is(pg_temp.push(jsonb_build_array(tests.context(gen_random_uuid(), repeat('l', 101), :'clock'))), 'lekon:field_too_long', 'a label over 100 characters is refused');
select is(pg_temp.push(jsonb_build_array(tests.task(gen_random_uuid(), 't', :'clock', jsonb_build_object('source', repeat('s', 101))))), 'lekon:field_too_long', 'a source over 100 characters is refused');
select is(pg_temp.detail(jsonb_build_array(tests.project(gen_random_uuid(), 'fine', :'clock'),
                                           tests.task('22222222-2222-4222-8222-222222222222', repeat('x', 1001), :'clock'))) - 'server_time_ms',
  '{"index": 1, "table": "tasks", "id": "22222222-2222-4222-8222-222222222222", "field": "title", "limit": 1000}'::jsonb,
  'the refusal names the change, its field and the limit');
select is((select count(*)::int from public.projects where title = 'fine'), 0, 'a refused call changes nothing, not even its valid rows');

-- Clock skew: a clock more than five minutes ahead of the server's time is refused.
select is(pg_temp.push(jsonb_build_array(tests.project(gen_random_uuid(), 'soon', tests.clock(290000)))), 'ok', 'a clock 4m50s ahead passes');
select is(pg_temp.push(jsonb_build_array(tests.project(gen_random_uuid(), 'future', tests.clock(310000)))), 'lekon:clock_skew', 'a clock 5m10s ahead is refused');
select is(pg_temp.detail(jsonb_build_array(tests.project('a1111111-0000-4000-8000-000000000009', 'future', tests.clock(310000)))) - 'server_time_ms',
  '{"index": 0, "table": "projects", "id": "a1111111-0000-4000-8000-000000000009", "group": "title", "max_skew_ms": 300000}'::jsonb,
  'the skew refusal names the row and group');
select ok((pg_temp.detail(jsonb_build_array(tests.project(gen_random_uuid(), 'future', tests.clock(310000)))) ->> 'server_time_ms')::bigint
          between floor(extract(epoch from clock_timestamp()) * 1000)::bigint - 5000 and floor(extract(epoch from clock_timestamp()) * 1000)::bigint + 5000,
  'it carries the server''s time so the client can show the skew');

-- At most 500 changes a call; dirty contexts travel together past it.
select is(pg_temp.push((select jsonb_agg(tests.project(gen_random_uuid(), 'p' || n, :'clock')) from generate_series(1, 501) n)),
  'lekon:too_many_changes', '501 changes in one call are refused');
select is(pg_temp.push((select jsonb_agg(tests.project(gen_random_uuid(), 'p' || n, :'clock')) from generate_series(1, 500) n)
                       || (select jsonb_agg(tests.context(gen_random_uuid(), 'c' || n, :'clock')) from generate_series(1, 600) n)),
  'ok', '500 changes plus 600 contexts are accepted in one call');

-- Rate limits: 60 pushes and 120 pulls a minute, 20,000 changes a day, refused with a retry-after.
select tests.act_as_owner();
update private.sync_counters set push_calls = 59, pull_calls = 119, minute_start = date_trunc('minute', clock_timestamp()) where user_id = :'uid';
select tests.act_as(:'uid');
select is(pg_temp.push('[]'), 'ok', 'the 60th push of the minute passes');
select is(pg_temp.push('[]'), 'lekon:rate_limited', 'the 61st push of the minute is refused');
select ok((pg_temp.detail('[]') ->> 'retry_after')::int between 1 and 60, 'with a retry-after within the minute');
select is(tests.refusal('select public.sync_pull(0, 10)'), 'ok', 'the 120th pull of the minute passes');
select is(tests.refusal('select public.sync_pull(0, 10)'), 'lekon:rate_limited', 'the 121st pull of the minute is refused');
select is(tests.refusal_detail('select public.sync_pull(0, 10)') ->> 'limit', 'pull_calls_per_minute', 'naming the pull limit');
select tests.act_as_owner();
update private.sync_counters set push_calls = 0, minute_start = date_trunc('minute', clock_timestamp()) - interval '1 minute' where user_id = :'uid';
select tests.act_as(:'uid');
select is(pg_temp.push('[]'), 'ok', 'a new minute starts a new count');
select tests.act_as_owner();
update private.sync_counters set day_changes = 19999 where user_id = :'uid';
select tests.act_as(:'uid');
select is(pg_temp.push(jsonb_build_array(tests.project(gen_random_uuid(), 'a', :'clock'), tests.project(gen_random_uuid(), 'b', :'clock'))),
  'lekon:rate_limited', 'changes past 20,000 a day are refused');
select is(pg_temp.detail(jsonb_build_array(tests.project(gen_random_uuid(), 'a', :'clock'), tests.project(gen_random_uuid(), 'b', :'clock'))) ->> 'limit',
  'changes_per_day', 'naming the daily limit');
select is(pg_temp.push(jsonb_build_array(tests.project(gen_random_uuid(), 'a', :'clock'))), 'ok', 'the 20,000th change passes');
-- The counters stay out of sync_heads, so counting a call never pokes the account's devices through Realtime.
select is((select count(*)::int from information_schema.columns where table_schema = 'public' and table_name = 'sync_heads' and column_name like '%call%'), 0,
  'sync_heads carries no rate counter');

select * from finish();
rollback;
