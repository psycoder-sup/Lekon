-- What an account deletion leaves, and how long Supabase Auth's history is kept (docs/design/sync.md §4, phase 6): the deletion ledger
-- holds only the user id and the time; the daily job purges audit entries after 30 days and ledger rows after a year; and the audit log
-- delete is best effort, so a change to Supabase's table can never block a deletion. 08_deletion.test.sql checks the delete works today.
begin;
create extension if not exists pgtap with schema extensions;
select plan(13);

select tests.create_user('ledger@example.test') as a, tests.create_user('blocked@example.test') as b \gset

-- The ledger: written by the deletion, user id and time only.
select is((select array_agg(column_name::text order by ordinal_position) from information_schema.columns
           where table_schema = 'private' and table_name = 'deleted_accounts'), array['user_id', 'deleted_at'],
  'the deletion ledger holds the user id and the time, nothing else');
select ok(not has_table_privilege('anon', 'private.deleted_accounts', 'select')
          and not has_table_privilege('authenticated', 'private.deleted_accounts', 'select'), 'no API role can read the ledger');
delete from auth.users where id = :'a';
select is((select count(*)::int from private.deleted_accounts where user_id = :'a' and deleted_at > now() - interval '1 minute'), 1,
  'deleting an account records it in the ledger');

-- Best effort: even when the audit log refuses the delete, the account is deleted, recorded, and its rows go.
insert into auth.audit_log_entries (instance_id, id, payload, created_at)
values ('00000000-0000-0000-0000-000000000000', gen_random_uuid(), jsonb_build_object('action', 'login', 'actor_id', :'b'), now());
create function pg_temp.refuse() returns trigger language plpgsql as $$ begin raise exception 'audit log changed'; end $$;
create trigger lekon_test_refuse before delete on auth.audit_log_entries for each row execute function pg_temp.refuse();
select is(tests.refusal(format('delete from auth.users where id = %L', :'b')), 'ok', 'a failing audit log delete does not block the deletion');
select is((select count(*)::int from auth.users where id = :'b'), 0, 'the account is gone');
select is((select count(*)::int from public.entitlements where user_id = :'b'), 0, 'with its rows');
select is((select count(*)::int from private.deleted_accounts where user_id = :'b'), 1, 'and it is in the ledger');
select is((select count(*)::int from auth.audit_log_entries where payload ->> 'actor_id' = :'b'), 1, 'only the audit entry stayed');
insert into auth.audit_log_entries (instance_id, id, payload, created_at)
values ('00000000-0000-0000-0000-000000000000', gen_random_uuid(), '{"action": "token_refreshed"}', now() - interval '40 days');
select is(private.purge_auth_history() ->> 'audit_log_entries', null, 'the purge says when the audit log refused it, and does not fail');
drop trigger lekon_test_refuse on auth.audit_log_entries;

-- The daily purge: audit entries older than 30 days, ledger rows older than a year.
insert into auth.audit_log_entries (instance_id, id, payload, created_at) values
  ('00000000-0000-0000-0000-000000000000', 'eeeeeeee-0000-4000-8000-000000000001', '{"action": "token_refreshed"}', now() - interval '31 days'),
  ('00000000-0000-0000-0000-000000000000', 'eeeeeeee-0000-4000-8000-000000000002', '{"action": "token_refreshed"}', now() - interval '29 days');
insert into private.deleted_accounts (user_id, deleted_at) values
  ('ffffffff-0000-4000-8000-000000000001', now() - interval '13 months'), ('ffffffff-0000-4000-8000-000000000002', now() - interval '11 months');
select ok((private.purge_auth_history() ->> 'audit_log_entries')::int >= 1, 'the purge removes old audit entries');
select is((select array_agg(id::text order by id) from auth.audit_log_entries where id in
           ('eeeeeeee-0000-4000-8000-000000000001', 'eeeeeeee-0000-4000-8000-000000000002')),
  array['eeeeeeee-0000-4000-8000-000000000002'], 'audit entries are kept 30 days');
select is((select array_agg(user_id::text order by user_id) from private.deleted_accounts where user_id::text like 'ffffffff%'),
  array['ffffffff-0000-4000-8000-000000000002'], 'ledger rows are kept a year');
select is((select schedule from cron.job where jobname = 'lekon-purge-auth-history'), '27 3 * * *', 'the purge runs daily');

select * from finish();
rollback;
