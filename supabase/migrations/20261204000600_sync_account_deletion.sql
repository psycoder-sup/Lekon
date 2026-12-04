-- Lekon sync, phase 6: what else an account deletion does (docs/design/sync.md §4, "Account deletion"; docs/SYNC_OPERATIONS.md).
--
-- A trigger on auth.users runs in the same transaction as the deletion, whether the delete-account function or the dashboard deletes the
-- user, and does two things the cascade cannot:
--
-- 1. Records the deletion in private.deleted_accounts: the user id and the time, nothing else (no email, no IP address, no data). A
--    restore from a backup made before the deletion would bring the account back; scripts/supabase-deleted-ledger.sh deletes every id in
--    this ledger from a restored database. Required: if the ledger cannot be written, the deletion fails and nothing is deleted.
-- 2. Deletes the account's entries in Supabase Auth's audit log (auth.audit_log_entries keeps the email and IP address of every sign-up,
--    sign-in and token refresh, with no foreign key to the user; GoTrue writes its `user_deleted` entry before the delete, so it goes
--    too). Best effort: auth.audit_log_entries is Supabase's table, and a change to it must never block an account deletion, so a failure
--    is a warning and the deletion goes ahead. The daily purge (20261204000500_sync_auth_history_retention.sql, which runs earlier but only on a schedule) removes what is left
--    after 30 days anyway.
--
-- A dump does not carry triggers on auth.users; supabase/restore/after-restore.sql puts this one back.
--
-- An earlier draft of this change shipped as version 20261204000400 (the audit log delete alone, on local stacks only). This version is
-- new so a database that applied that draft still applies this one, and every statement is safe on such a database.

create table if not exists private.deleted_accounts (
  user_id    uuid primary key,
  deleted_at timestamptz not null default now()
);
alter table private.deleted_accounts enable row level security;
revoke all on private.deleted_accounts from public, anon, authenticated;

create or replace function private.on_auth_user_deleted() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  insert into private.deleted_accounts (user_id) values (old.id)
  on conflict (user_id) do update set deleted_at = excluded.deleted_at;
  begin
    delete from auth.audit_log_entries a
    where a.payload ->> 'actor_id' = old.id::text or a.payload -> 'traits' ->> 'user_id' = old.id::text;
  exception when others then
    raise warning 'lekon: could not delete the audit log entries of deleted account %: % (%)', old.id, sqlerrm, sqlstate;
  end;
  return old;
end
$$;
revoke all on function private.on_auth_user_deleted() from public, anon, authenticated;

drop trigger if exists lekon_on_auth_user_deleted on auth.users;
create trigger lekon_on_auth_user_deleted after delete on auth.users for each row execute function private.on_auth_user_deleted();
