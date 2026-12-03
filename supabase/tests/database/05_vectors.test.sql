-- The shared sync vectors (Tests/Fixtures/sync-vectors/, README is the spec) run against the SQL implementation, so Postgres
-- agrees with the Swift client exactly. apply.json is not run: the server runs no apply rules (docs/design/sync.md §3,
-- phase 2 item 1). The input rules are also run end to end through sync_push.
begin;
create extension if not exists pgtap with schema extensions;
select plan(13);

select ok((select count(*) from tests.sync_vectors) = 4, 'the four vector files are loaded (run supabase/tests/run.sh)');

-- merge.json: merge(current, incoming) == expect, and merge(incoming, current) == expect.
create temp table merge_results as
select c ->> 'name' as name,
       c -> 'expect' as expect,
       private.sync_merge(c -> 'current', c -> 'incoming') as forward,
       case when c -> 'current' <> 'null'::jsonb then private.sync_merge(c -> 'incoming', c -> 'current') end as reversed
from jsonb_array_elements(tests.vector('merge') -> 'cases') c;

create temp view merge_mismatches as
select name, 'forward' as direction from merge_results
where jsonb_build_object('table', forward -> 'table', 'id', forward -> 'id', 'fields', forward -> 'fields', 'clocks', forward -> 'clocks')
   <> jsonb_build_object('table', expect -> 'table', 'id', expect -> 'id', 'fields', expect -> 'fields', 'clocks', expect -> 'clocks')
union all
select name, 'reversed' from merge_results
where reversed is not null
  and jsonb_build_object('table', reversed -> 'table', 'id', reversed -> 'id', 'fields', reversed -> 'fields', 'clocks', reversed -> 'clocks')
   <> jsonb_build_object('table', expect -> 'table', 'id', expect -> 'id', 'fields', expect -> 'fields', 'clocks', expect -> 'clocks')
union all
select name, 'deleted flag' from merge_results
where expect ? 'deleted' and (expect ->> 'deleted')::boolean <> private.sync_is_tombstoned(expect -> 'clocks');

select ok((select count(*) from merge_results) > 0, 'merge.json has cases');
select is_empty('select * from merge_mismatches', 'every merge.json case agrees with Swift, both ways');

-- invalid.json: every valid row passes and every invalid row is refused.
select is_empty($$ select r from jsonb_array_elements(tests.vector('invalid') -> 'valid') r where private.sync_check(r) is not null $$,
  'every valid row of invalid.json passes the input rules');
select is_empty($$ select c ->> 'name' from jsonb_array_elements(tests.vector('invalid') -> 'invalid') c where private.sync_check(c -> 'row') is null $$,
  'every invalid row of invalid.json is refused');

-- hlc.json
select is_empty($$ select c ->> 'name' from jsonb_array_elements(tests.vector('hlc') -> 'next') c
  where private.sync_clock_next(c ->> 'previous', c ->> 'device', (c ->> 'now_ms')::bigint) is distinct from c ->> 'expect' $$,
  'hlc.json next: every clock agrees with Swift');
select is_empty($$ select c ->> 'name' from jsonb_array_elements(tests.vector('hlc') -> 'next_rejects') c
  where tests.refusal(format('select private.sync_clock_next(%L, %L, %s)', c ->> 'previous', c ->> 'device', c ->> 'now_ms')) = 'ok' $$,
  'hlc.json next_rejects: an unreadable previous clock is refused');
select is_empty($$ select c ->> 'name' from jsonb_array_elements(tests.vector('hlc') -> 'invalid') c where private.sync_is_clock(c ->> 'clock') $$,
  'hlc.json invalid: none is a clock');
select is_empty($$ select c ->> 'name' from jsonb_array_elements(tests.vector('hlc') -> 'order') c
  where not ((c ->> 'earlier') collate "C" < (c ->> 'later') collate "C")
     or not private.sync_is_clock(c ->> 'earlier') or not private.sync_is_clock(c ->> 'later') $$,
  'hlc.json order: earlier sorts before later in byte order');

-- End to end: sync_push accepts the valid rows and refuses each invalid one, changing nothing.
select tests.create_user('vectors@example.test') as uid \gset
select tests.act_as(:'uid');
select is(tests.refusal(format('select public.sync_push(%L::jsonb)', tests.vector('invalid') -> 'valid')), 'ok',
  'sync_push accepts the valid rows of invalid.json in one call');
select is_empty($$ select c ->> 'name' from jsonb_array_elements(tests.vector('invalid') -> 'invalid') c
  where tests.refusal(format('select public.sync_push(%L::jsonb)', jsonb_build_array(c -> 'row'))) not like 'lekon:invalid_input' $$,
  'sync_push refuses every invalid row of invalid.json as invalid_input');

-- A pulled row is the pushed row: values unchanged (no timestamp rounding), clocks the same.
create temp table pushed as select r from jsonb_array_elements(tests.vector('invalid') -> 'valid') r;
grant select on pushed to authenticated;
create temp table pulled as select p -> 'row' as r from jsonb_array_elements(public.sync_pull(0, 1000) -> 'rows') p;
select is((select count(*) from pulled), (select count(*) from pushed), 'every valid row comes back from sync_pull');
select is_empty($$
  select a.r ->> 'table', a.r ->> 'id' from pushed a
  left join pulled b on b.r ->> 'table' = a.r ->> 'table' and b.r ->> 'id' = a.r ->> 'id'
  where b.r is null or b.r -> 'fields' <> coalesce(a.r -> 'fields', '{}') or b.r -> 'clocks' <> a.r -> 'clocks' $$,
  'pulled rows carry exactly the pushed fields and clocks');

select * from finish();
rollback;
