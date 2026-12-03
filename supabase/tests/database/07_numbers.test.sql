-- Numbers leave the server exactly (docs/design/sync.md §3, phase 5 item 11): the setting that makes Postgres print doubles exactly is on
-- both RPCs and on the database, and a stored timestamp comes back from sync_pull unchanged.
begin;
create extension if not exists pgtap with schema extensions;
select plan(4);

select ok(exists (select 1 from pg_proc p, unnest(p.proconfig) c where p.oid = 'public.sync_pull(bigint, integer)'::regprocedure and c = 'extra_float_digits=1'),
  'sync_pull sets extra_float_digits = 1 (repeat it in any create or replace)');
select ok(exists (select 1 from pg_proc p, unnest(p.proconfig) c where p.oid = 'public.sync_push(json)'::regprocedure and c = 'extra_float_digits=1'),
  'sync_push sets extra_float_digits = 1 (repeat it in any create or replace)');
select ok(exists (select 1 from pg_db_role_setting s, unnest(s.setconfig) c
                  where s.setdatabase = (select oid from pg_database where datname = current_database()) and s.setrole = 0 and c = 'extra_float_digits=1'),
  'the database sets extra_float_digits = 1 for new sessions');

set local extra_float_digits = 0;
select tests.create_user('numbers@example.test') as uid, tests.clock(-60000) as c1 \gset
select tests.act_as(:'uid');
select tests.push(jsonb_build_array(jsonb_build_object('table', 'tasks', 'id', '22222222-2222-4222-8222-222222222222',
  'fields', (tests.task('22222222-2222-4222-8222-222222222222', 'Exact', :'c1') -> 'fields') || '{"updated_at": 1796307961.918148}',
  'clocks', tests.task('22222222-2222-4222-8222-222222222222', 'Exact', :'c1') -> 'clocks')));
select is((public.sync_pull(0, 10) -> 'rows' -> 0 -> 'row' -> 'fields' ->> 'updated_at'), '1796307961.918148',
  'a timestamp comes back from sync_pull unrounded, even from a session with extra_float_digits = 0');

select * from finish();
rollback;
