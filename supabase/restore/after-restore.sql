-- Run after restoring a dump (docs/SYNC_OPERATIONS.md, "Restoring"). `supabase db dump` carries the tables, functions, policies and data, but
-- not these settings the migrations make outside any table; each statement here is safe to run again.

-- Exact numbers (20261203000500_sync_exact_numbers.sql): the database-wide setting. The setting on the two RPCs is in the dumped functions.
do $$ begin execute format('alter database %I set extra_float_digits = 1', current_database()); end $$;

-- The Realtime poke publishes no deletes (20261204000100_sync_realtime_no_deletes.sql); a fresh project's publication carries them again.
alter publication supabase_realtime set (publish = 'insert, update');

-- The daily purges (20261203000400_sync_jobs.sql, 20261204000500_sync_auth_history_retention.sql): pg_cron's job table is not in the dump.
select cron.schedule('lekon-purge-tombstones', '17 3 * * *', 'select private.purge_tombstones()');
select cron.schedule('lekon-purge-auth-history', '27 3 * * *', 'select private.purge_auth_history()');

-- The new-account trigger (20261203000200_sync_tables.sql) lives on auth.users, and the dump leaves Supabase's auth schema out. Without it a
-- new account gets no entitlement and no sync head, and every push it makes is refused as not_entitled.
drop trigger if exists lekon_on_auth_user_created on auth.users;
create trigger lekon_on_auth_user_created after insert on auth.users
  for each row execute function private.on_auth_user_created();

-- The Before User Created hook reads the database size as supabase_auth_admin (20261203000400_sync_jobs.sql). The hook itself is switched on
-- in the dashboard (Authentication → Hooks); docs/SYNC_OPERATIONS.md lists it.
grant usage on schema private to supabase_auth_admin;
grant execute on function private.before_user_created(jsonb) to supabase_auth_admin;

-- The account deletion's trigger (20261204000600_sync_account_deletion.sql: the deletion ledger and the audit log), also on auth.users.
drop trigger if exists lekon_on_auth_user_deleted on auth.users;
create trigger lekon_on_auth_user_deleted after delete on auth.users
  for each row execute function private.on_auth_user_deleted();
