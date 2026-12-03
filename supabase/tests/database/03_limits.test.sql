-- Field limits, rate limits and the clock-skew bound (docs/design/sync.md §3, §7). Over a limit a change is refused, never
-- truncated, and the refusal names the change precisely.
begin;
create extension if not exists pgtap with schema extensions;
select plan(42);

select tests.create_user('limits@example.test') as uid, tests.clock(-60000) as clock \gset
select tests.act_as(:'uid');

create function pg_temp.push(rows jsonb) returns text language sql as $$ select tests.refusal(format('select tests.push(%L)', rows)) $$;
create function pg_temp.detail(rows jsonb) returns jsonb language sql as $$ select tests.refusal_detail(format('select tests.push(%L)', rows)) $$;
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
-- A refusal found at the end (the label check) still writes nothing and takes no sequence: every check runs before any write.
select is(pg_temp.push((select jsonb_agg(tests.project(gen_random_uuid(), 'p' || n, :'clock')) from generate_series(1, 400) n)
                       || jsonb_build_array(tests.context(gen_random_uuid(), 'phone', :'clock'), tests.context(gen_random_uuid(), 'PHONE', :'clock'))),
  'lekon:duplicate_label', 'a call refused by its label check');
select is((select count(*)::int from public.projects), 0, 'writes none of its rows');
select is((select last_seq from public.sync_heads), (select max(server_seq) from public.tasks), 'and takes no sequence');
-- Refused calls count against the rate limits: the refusal is returned, so the call's count commits.
select tests.act_as_owner();
select coalesce((select calls from private.sync_counters where user_id = :'uid' and kind = 'push'), 0) as calls_before \gset
select tests.act_as(:'uid');
select is(pg_temp.push('[{"table": "nope"}]'), 'lekon:invalid_input', 'a malformed call is refused');
select tests.act_as_owner();
select is((select calls from private.sync_counters where user_id = :'uid' and kind = 'push'), :'calls_before'::int + 1, 'and still counts as a push call');
select ok((select proconfig @> array['statement_timeout=5s'] from pg_proc where oid = 'public.sync_push(json)'::regprocedure),
  'sync_push runs under a 5-second statement timeout');
select tests.act_as(:'uid');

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
select is(pg_temp.push((select jsonb_agg(tests.context(gen_random_uuid(), 'c' || n, :'clock')) from generate_series(1, 1001) n)),
  'lekon:too_many_changes', '1,001 contexts in one call are refused');
select is(pg_temp.push((select jsonb_agg(tests.project(gen_random_uuid(), 'p' || n, :'clock')) from generate_series(1, 1501) n)),
  'lekon:too_many_changes', 'more than 1,500 changes in one call are refused');
select is(pg_temp.push((select jsonb_agg(tests.task(gen_random_uuid(), 't', :'clock', jsonb_build_object('notes', repeat('n', 20000)))) from generate_series(1, 220) n)),
  'lekon:too_large', 'a call over 4 MB is refused');
select tests.act_as_owner();
select is((select calls from private.sync_counters where user_id = :'uid' and kind = 'refused'), 1, 'and counts as a refused call');
select tests.act_as(:'uid');
select is(pg_temp.push('[]'), 'lekon:invalid_input', 'an empty call is refused');
select is(pg_temp.push((select jsonb_agg(tests.project(gen_random_uuid(), 'p' || n, :'clock')) from generate_series(1, 500) n)
                       || (select jsonb_agg(tests.context(gen_random_uuid(), 'c' || n, :'clock')) from generate_series(1, 1000) n)),
  'ok', '500 changes plus 1,000 contexts are accepted in one call');
-- Archived contexts take no part in label uniqueness: they count with the other changes and may split across calls.
select is(pg_temp.push((select jsonb_agg(tests.context(gen_random_uuid(), 'a' || n, :'clock', true)) from generate_series(1, 501) n)),
  'lekon:too_many_changes', '501 archived contexts in one call are refused like 501 other changes');
-- An account holds at most 1,000 active contexts; archived ones do not count.
select is(pg_temp.push(jsonb_build_array(tests.context(gen_random_uuid(), 'one more', :'clock'))), 'lekon:too_many_contexts',
  'the 1,001st active context is refused');
select is(pg_temp.push((select jsonb_agg(tests.context(gen_random_uuid(), 'old ' || n, :'clock', true)) from generate_series(1, 400) n)),
  'ok', 'archived contexts past 1,000 are accepted');
select is(pg_temp.push(jsonb_build_array(tests.context((select id from public.contexts where label = 'c1'), 'c1', tests.clock(-1000), true),
                                         tests.context(gen_random_uuid(), 'one more', :'clock'))), 'ok', 'archiving a context makes room for an active one');

-- Rate limits: 60 pushes and 120 pulls a minute, 20,000 changes a day, refused with a retry-after.
select tests.act_as_owner();
insert into private.sync_counters (user_id, kind, calls) values (:'uid', 'push', 59), (:'uid', 'pull', 119)
  on conflict (user_id, kind) do update set calls = excluded.calls, minute_start = date_trunc('minute', clock_timestamp());
select tests.act_as(:'uid');
select is(pg_temp.push(jsonb_build_array(tests.project('a1111111-0000-4000-8000-0000000000aa', 'noop', :'clock'))), 'ok', 'the 60th push of the minute passes');
select is(pg_temp.push(jsonb_build_array(tests.project('a1111111-0000-4000-8000-0000000000aa', 'noop', :'clock'))), 'lekon:rate_limited', 'the 61st push of the minute is refused');
select ok((pg_temp.detail(jsonb_build_array(tests.project('a1111111-0000-4000-8000-0000000000aa', 'noop', :'clock'))) ->> 'retry_after')::int between 1 and 60, 'with a retry-after within the minute');
select is(tests.refusal('select public.sync_pull(0, 10)'), 'ok', 'the 120th pull of the minute passes');
select is(tests.refusal('select public.sync_pull(0, 10)'), 'lekon:rate_limited', 'the 121st pull of the minute is refused');
select is(tests.refusal_detail('select public.sync_pull(0, 10)') ->> 'limit', 'pull_calls_per_minute', 'naming the pull limit');
select tests.act_as_owner();
update private.sync_counters set calls = 0, minute_start = date_trunc('minute', clock_timestamp()) - interval '1 minute' where user_id = :'uid' and kind = 'push';
select tests.act_as(:'uid');
select is(pg_temp.push(jsonb_build_array(tests.project('a1111111-0000-4000-8000-0000000000aa', 'noop', :'clock'))), 'ok', 'a new minute starts a new count');
select tests.act_as_owner();
update private.sync_counters set day_changes = 19999 where user_id = :'uid' and kind = 'push';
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
