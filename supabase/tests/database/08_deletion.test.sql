-- Account deletion (docs/design/sync.md §4, "Account deletion", phase 6): deleting the auth user, which the delete-account Edge Function does
-- with the service role, removes every row the account has on the server, in every table, and nothing of anyone else's.
-- The tables are read from the catalog, so a table added later with a user_id column is covered without touching this file.
begin;
create extension if not exists pgtap with schema extensions;
select plan(13);

select tests.create_user('gone@example.test') as a, tests.create_user('stays@example.test') as b \gset

-- Every row kind an account can have: the five synced tables (live rows, a tombstone, a removed tag link), devices, and the rate counters
-- a push and a pull leave behind; the auth trigger already made the entitlement and the sync head.
create function pg_temp.fill(label text) returns void language plpgsql as $$
declare clock text := tests.clock(-60000);
begin
  perform tests.push(jsonb_build_array(
    tests.project('a1111111-0000-4000-8000-000000000001', label, clock),
    tests.context('c1111111-0000-4000-8000-000000000001', label, clock),
    tests.context('c1111111-0000-4000-8000-000000000002', label || ' old', clock),
    tests.task('11111111-1111-4111-8111-111111111111', label, clock, '{"project_id": "a1111111-0000-4000-8000-000000000001"}'),
    tests.task('11111111-1111-4111-8111-111111111112', label || ' two', clock),
    tests.tag('11111111-1111-4111-8111-111111111111', 'c1111111-0000-4000-8000-000000000001', true, clock),
    tests.tag('11111111-1111-4111-8111-111111111112', 'c1111111-0000-4000-8000-000000000002', false, clock),
    tests.commitment('11111111-1111-4111-8111-111111111111', '2026-12-03', clock),
    tests.tombstone('projects', 'a1111111-0000-4000-8000-000000000009', clock)));
  perform public.sync_pull(0, 10);
  insert into public.devices (id, name, suggestions_on) values (gen_random_uuid(), label || ' Mac', true);
end
$$;
grant execute on function pg_temp.fill(text) to authenticated;

-- Rows of `uid` in every ordinary table (but the deletion ledger, which keeps only the id and the time on purpose) of the schemas the account's data can live in (public, private, auth), found through any column
-- named user_id, plus auth.users itself. Returns the tables that still hold any.
create function pg_temp.remaining(uid uuid) returns text[] language plpgsql as $$
declare
  t record;
  n bigint;
  left_over text[] := '{}';
begin
  for t in
    select c.table_schema, c.table_name from information_schema.columns c
    join pg_class k on k.relname = c.table_name join pg_namespace s on s.oid = k.relnamespace and s.nspname = c.table_schema
    where c.column_name = 'user_id' and c.table_schema in ('public', 'private', 'auth') and k.relkind in ('r', 'p')
      -- The deletion ledger keeps the id and the time on purpose (10_auth_history.test.sql).
      and (c.table_schema, c.table_name) <> ('private', 'deleted_accounts')
  loop
    execute format('select count(*) from %I.%I where user_id::text = %L', t.table_schema, t.table_name, uid::text) into n;
    if n > 0 then left_over := left_over || format('%s.%s (%s)', t.table_schema, t.table_name, n); end if;
  end loop;
  if exists (select 1 from auth.users where id = uid) then left_over := left_over || 'auth.users'::text; end if;
  return left_over;
end
$$;

-- The tables of public and private with a user_id column, and whether each references auth.users with on delete cascade.
create function pg_temp.uncascaded() returns text[] language sql as $$
  select coalesce(array_agg(format('%s.%s', c.table_schema, c.table_name) order by 1), '{}')
  from information_schema.columns c
  join pg_class k on k.relname = c.table_name join pg_namespace s on s.oid = k.relnamespace and s.nspname = c.table_schema
  where c.column_name = 'user_id' and c.table_schema in ('public', 'private') and k.relkind in ('r', 'p')
    and (c.table_schema, c.table_name) <> ('private', 'deleted_accounts')
    and not exists (
      select 1 from pg_constraint f
      join pg_attribute a on a.attrelid = f.conrelid and a.attnum = any (f.conkey) and a.attname = 'user_id'
      where f.conrelid = k.oid and f.contype = 'f' and f.confrelid = 'auth.users'::regclass and f.confdeltype = 'c')
$$;

select is(pg_temp.uncascaded(), '{}'::text[], 'every table of public and private with a user_id column cascades from auth.users');

select tests.act_as(:'a');
select pg_temp.fill('A');
select tests.act_as(:'b');
select pg_temp.fill('B');
select tests.act_as_owner();

-- Before: both accounts have rows in every kind of table.
select cmp_ok(array_length(pg_temp.remaining(:'a'), 1), '>=', 10, 'A has rows in at least ten tables before deletion');
select is(pg_temp.remaining(:'a'), pg_temp.remaining(:'b'), 'A and B hold the same row counts in the same tables');
select ok((select count(*) from public.tasks where user_id = :'a' and deleted) = 0
          and (select count(*) from public.projects where user_id = :'a' and deleted) = 1
          and (select count(*) from public.task_contexts where user_id = :'a' and not present) = 1,
          'A has a tombstone and a removed tag link too');

-- Supabase Auth's audit log: one sign-in of each, with the email and IP address GoTrue records.
insert into auth.audit_log_entries (instance_id, id, payload, created_at, ip_address)
select '00000000-0000-0000-0000-000000000000', gen_random_uuid(),
       jsonb_build_object('action', 'login', 'actor_id', u.id, 'actor_username', u.email, 'log_type', 'account'), now(), '203.0.113.7'
from auth.users u where u.id in (:'a', :'b');

-- What GoTrue's admin delete does (auth.admin.deleteUser, hard delete): delete the auth.users row.
select is(tests.refusal(format('delete from auth.users where id = %L', :'a')), 'ok', 'deleting A''s auth user goes through the write guard');
select is(pg_temp.remaining(:'a'), '{}'::text[], 'no table holds any row of A after deletion');
select is((select count(*)::int from auth.audit_log_entries where payload ->> 'actor_id' = :'a' or payload::text like '%gone@example.test%'), 0,
  'no audit log entry of A is left, with its email or IP address');
select is((select count(*)::int from auth.audit_log_entries where payload ->> 'actor_id' = :'b'), 1, 'B''s audit log entry stays');
select cmp_ok(array_length(pg_temp.remaining(:'b'), 1), '>=', 10, 'B keeps its rows in every table');
select is((select title from public.tasks where user_id = :'b' and id = '11111111-1111-4111-8111-111111111111'), 'B', 'B''s task is unchanged');

-- A device of the deleted account still holds an access token that is good until it expires (an hour at most). Nothing it sends can bring
-- the account's rows back, and every call answers not_signed_in, so the app ends that session (its refresh token is gone) and says so.
select tests.act_as(:'a');
select is(tests.refusal(format('select tests.push(%L)', jsonb_build_array(tests.project(gen_random_uuid(), 'back', tests.clock(-60000))))),
          'lekon:not_signed_in', 'a push with the deleted account''s token answers not_signed_in');
select is(tests.refusal('select public.sync_pull(0, 10)'), 'lekon:not_signed_in', 'so does a pull');
select tests.act_as_owner();
select is(pg_temp.remaining(:'a'), '{}'::text[], 'and they leave no row behind');

select * from finish();
rollback;
