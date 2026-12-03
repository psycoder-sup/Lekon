-- sync_push and sync_pull end to end (docs/design/sync.md §1, §3): group merge on the server, a gap-free sequence, paging,
-- tombstones that keep their columns, the end-of-call label check with ASCII-only folding, and malformed input refused.
begin;
create extension if not exists pgtap with schema extensions;
select plan(33);

select tests.create_user('protocol@example.test') as uid, tests.clock(-60000) as c1, tests.clock(-50000) as c2, tests.clock(-40000) as c3 \gset
select tests.act_as(:'uid');
create function pg_temp.push(rows jsonb) returns text language sql as $$ select tests.refusal(format('select tests.push(%L)', rows)) $$;
grant execute on function pg_temp.push(jsonb) to authenticated;

-- Merge by group clock: a title edit from one device and a completion from another both survive, whatever order they arrive in.
select is((tests.push(jsonb_build_array(tests.task('11111111-1111-4111-8111-111111111111', 'Call the bakery', :'c1'))) ->> 'last_seq')::int, 1,
  'the first change gets sequence 1');
select is(pg_temp.push(jsonb_build_array(jsonb_build_object('table', 'tasks', 'id', '11111111-1111-4111-8111-111111111111',
  'fields', (tests.task('11111111-1111-4111-8111-111111111111', 'Call the bakery', :'c1') -> 'fields') || '{"status": "done", "completed_at": 1793329260.5}',
  'clocks', (tests.task('11111111-1111-4111-8111-111111111111', 'x', :'c1') -> 'clocks') || jsonb_build_object('state', :'c3')))), 'ok', 'device B completes the task');
select is(pg_temp.push(jsonb_build_array(jsonb_build_object('table', 'tasks', 'id', '11111111-1111-4111-8111-111111111111',
  'fields', (tests.task('11111111-1111-4111-8111-111111111111', 'Call the bakery about Sunday', :'c1') -> 'fields'),
  'clocks', (tests.task('11111111-1111-4111-8111-111111111111', 'x', :'c1') -> 'clocks') || jsonb_build_object('title', :'c2')))), 'ok', 'device A, offline, renames it');
select is((select row(title, status, completed_at)::text from public.tasks), row('Call the bakery about Sunday', 'done', 1793329260.5::double precision)::text,
  'both edits survive');
select is((select clocks ->> 'state' from public.tasks), :'c3', 'each group keeps its own clock');
select is((select clocks ->> 'title' from public.tasks), :'c2', 'each group keeps its own clock (title)');
select is((tests.push(jsonb_build_array(tests.task('11111111-1111-4111-8111-111111111111', 'stale', :'c1'))) ->> 'accepted')::int, 0,
  'an older change is accepted but changes nothing');
select is((select last_seq from public.sync_heads), 3::bigint, 'and takes no sequence');
select is((select title from public.tasks), 'Call the bakery about Sunday', 'an older title never wins');

-- Timestamps travel unchanged: double precision, no rounding.
select is(pg_temp.push(jsonb_build_array(tests.task('22222222-2222-4222-8222-222222222222', 't', :'c1',
  '{"updated_at": 1793329210.123456789, "created_at": 0.1}'))), 'ok', 'a task with fine-grained times is pushed');
select is((select row(updated_at, created_at)::text from public.tasks where id = '22222222-2222-4222-8222-222222222222'),
  row(1793329210.123456789::double precision, 0.1::double precision)::text, 'its times are stored as the same doubles');
select is((select r -> 'row' -> 'fields' -> 'created_at' from jsonb_array_elements(public.sync_pull(0, 100) -> 'rows') r
           where r -> 'row' ->> 'id' = '22222222-2222-4222-8222-222222222222'), '0.1'::jsonb, 'and pulled back unchanged');

-- A tombstone keeps the row's columns, so another device can bring the row back archived.
select is(pg_temp.push(jsonb_build_array(tests.project('a1111111-0000-4000-8000-000000000001', 'Q4 planning', :'c1'),
                                         tests.tombstone('projects', 'a1111111-0000-4000-8000-000000000001', :'c2'))), 'ok', 'a project and its tombstone in one call');
select is((select r -> 'row' from jsonb_array_elements(public.sync_pull(0, 100) -> 'rows') r where r -> 'row' ->> 'table' = 'projects'),
  jsonb_build_object('table', 'projects', 'id', 'a1111111-0000-4000-8000-000000000001', 'fields', '{"title": "Q4 planning", "archived": false}'::jsonb,
                     'clocks', jsonb_build_object('title', :'c1', 'archived', :'c1', 'deleted', :'c2'), 'deleted', true),
  'the pulled tombstone carries its columns');
select is(pg_temp.push(jsonb_build_array(tests.tombstone('projects', 'a1111111-0000-4000-8000-0000000000ff', :'c2'))), 'ok',
  'a bare tombstone for a row the server never saw is stored');
select is((select r -> 'row' -> 'fields' from jsonb_array_elements(public.sync_pull(0, 100) -> 'rows') r where r -> 'row' ->> 'id' = 'a1111111-0000-4000-8000-0000000000ff'),
  '{}'::jsonb, 'and pulled with no fields');
select is(pg_temp.push(jsonb_build_array(tests.project('a1111111-0000-4000-8000-000000000001', 'Q4 planning', :'c3', true))), 'ok', 'a later edit');
select is((select deleted from public.projects where id = 'a1111111-0000-4000-8000-000000000001'), false, 'brings the row back');

-- Paging: rows in sequence order, has_more and the cursor.
select is(jsonb_array_length(public.sync_pull(0, 2) -> 'rows'), 2, 'a page holds at most max_rows rows');
select is((public.sync_pull(0, 2) ->> 'has_more')::boolean, true, 'with has_more when there are more');
select is((select array_agg((r ->> 'server_seq')::int) from jsonb_array_elements(public.sync_pull(0, 1000) -> 'rows') r),
  (select array_agg(s::int order by s) from (select server_seq s from public.tasks union all select server_seq from public.projects) x),
  'rows come in sequence order, each with its last sequence');
select is((public.sync_pull((public.sync_pull(0, 2) ->> 'cursor')::bigint, 1000) -> 'rows' -> 0 ->> 'server_seq')::bigint,
  (select min(s) from (select server_seq s from public.tasks union all select server_seq from public.projects) x where s > (public.sync_pull(0, 2) ->> 'cursor')::bigint),
  'the next page starts after the cursor');
select ok(public.sync_pull(0, 1) ? 'server_time_ms' and tests.push(jsonb_build_array(tests.project(gen_random_uuid(), 'time', :'c1'))) ? 'server_time_ms', 'both calls return the server''s time');
select is(tests.refusal('select public.sync_pull(0, 1001)'), 'lekon:invalid_input', 'a page is at most 1,000 rows');

-- Labels: active labels stay unique, folding ASCII case only, checked at the end of the call.
select is(pg_temp.push(jsonb_build_array(tests.context('c1111111-0000-4000-8000-000000000001', 'phone', :'c1'),
                                         tests.context('c1111111-0000-4000-8000-000000000002', 'Phone', :'c1'))), 'lekon:duplicate_label',
  'two active contexts "phone" and "Phone" are refused');
select is(pg_temp.push(jsonb_build_array(tests.context('c1111111-0000-4000-8000-000000000001', 'Éte', :'c1'),
                                         tests.context('c1111111-0000-4000-8000-000000000002', 'éte', :'c1'))), 'ok',
  'non-ASCII letters are not folded ("Éte" and "éte" differ)');
select is(pg_temp.push(jsonb_build_array(tests.context('c1111111-0000-4000-8000-000000000003', 'ÉTE', :'c1', true))), 'ok',
  'an archived duplicate is allowed');
select is(pg_temp.push(jsonb_build_array(tests.context('c1111111-0000-4000-8000-000000000001', 'éte', :'c2'),
                                         tests.context('c1111111-0000-4000-8000-000000000002', 'Éte', :'c2'))), 'ok',
  'a label swap within one call passes');
select is(tests.refusal_detail(format('select tests.push(%L)', jsonb_build_array(tests.context('c1111111-0000-4000-8000-000000000004', 'ÉTE', :'c1')))) -> 'rows',
  '[{"table": "contexts", "id": "c1111111-0000-4000-8000-000000000002"}, {"table": "contexts", "id": "c1111111-0000-4000-8000-000000000004"}]'::jsonb,
  'the refusal names the contexts that collide');

-- Malformed input is refused as a whole call.
select is_empty($$ select call from unnest(array[
  'select tests.push(''{"changes": 5}'')',
  'select tests.push(''{"rows": []}'')',
  'select tests.push(''5'')',
  'select tests.push(''[1]'')',
  'select tests.push(''["tasks"]'')',
  'select tests.push(''[{"table": "projects"}]'')',
  'select tests.push(''[{"table": "projects", "id": "a1111111-0000-4000-8000-000000000001", "fields": [], "clocks": {}}]'')',
  'select tests.push(''[{"table": "projects", "id": "a1111111-0000-4000-8000-000000000001", "fields": {"title": {"x": 1}, "archived": false}, "clocks": {}}]'')',
  'select tests.push(''[{"table": "projects", "id": "a1111111-0000-4000-8000-000000000001", "clocks": {"deleted": 5}}]'')',
  'select tests.push(''[{"table": "projects", "id": "A1111111-0000-4000-8000-000000000001", "clocks": {}}]'')',
  'select tests.push(''[{"table": "sync_heads", "id": "a1111111-0000-4000-8000-000000000001", "clocks": {}}]'')',
  'select tests.push(''[{"table": "projects", "id": "a1111111-0000-4000-8000-000000000001''''; drop table public.tasks; --", "clocks": {}}]'')',
  'select tests.push(''[{"table": "tasks", "id": "11111111-1111-4111-8111-111111111111", "fields": {"estimate_minutes": 1e400}, "clocks": {}}]'')',
  'select tests.push(null)'
]) call where tests.refusal(call) not like 'lekon:invalid_input' $$, 'every malformed call is refused as invalid_input');

-- A U+0000 in a text field (jsonb cannot hold it) is refused with its row, not as a failed request.
select is(tests.refusal($$select public.sync_push('[{"table": "projects", "id": "a1111111-0000-4000-8000-000000000001", "clocks": {}}, {"table": "tasks", "id": "11111111-1111-4111-8111-111111111111", "fields": {"title": "Call\u0000 the bank"}}]'::json)$$),
  'lekon:invalid_input', 'a U+0000 in a text field is refused');
select is(tests.refusal_detail($$select public.sync_push('[{"table": "projects", "id": "a1111111-0000-4000-8000-000000000001", "clocks": {}}, {"table": "tasks", "id": "11111111-1111-4111-8111-111111111111", "fields": {"title": "Call\u0000 the bank"}}]'::json)$$) - 'server_time_ms',
  '{"index": 1, "table": "tasks", "id": "11111111-1111-4111-8111-111111111111", "reason": "a text value contains U+0000"}'::jsonb,
  'the refusal names the row');
select is(tests.refusal($$select public.sync_push('{"changes": [{"table": "tasks", "id": "11111111-1111-4111-8111-111111111111", "fields": {"title": "Call\u0000"}}]}'::json)$$),
  'lekon:invalid_input', 'in the object form too');

select * from finish();
rollback;
