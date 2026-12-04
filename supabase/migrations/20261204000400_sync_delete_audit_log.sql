-- Lekon sync, phase 6: deleting an account also deletes its entries in Supabase Auth's audit log (docs/design/sync.md §4, "Account
-- deletion"). GoTrue keeps a row per sign-up, sign-in, token refresh and deletion in auth.audit_log_entries, with the email address and
-- the IP address, and no foreign key to auth.users, so the cascade leaves them. This trigger removes them in the same transaction as the
-- user, whether the delete-account function or the dashboard deletes it (GoTrue writes its `user_deleted` entry before the delete, so that
-- one goes too). supabase/tests/database/08_deletion.test.sql and the API checks prove it. A dump does not carry triggers on auth.users;
-- supabase/restore/after-restore.sql puts it back.
create or replace function private.on_auth_user_deleted() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  delete from auth.audit_log_entries a
  where a.payload ->> 'actor_id' = old.id::text or a.payload -> 'traits' ->> 'user_id' = old.id::text;
  return old;
end
$$;

create trigger lekon_on_auth_user_deleted after delete on auth.users for each row execute function private.on_auth_user_deleted();
revoke all on function private.on_auth_user_deleted() from public, anon, authenticated;
