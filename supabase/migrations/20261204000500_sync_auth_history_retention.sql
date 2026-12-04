-- Lekon sync, phase 6: Supabase Auth's audit log is kept 30 days, the deletion ledger a year (docs/SYNC_OPERATIONS.md).
--
-- GoTrue writes a row to auth.audit_log_entries (about 260 bytes) for every sign-in and every token refresh and revocation. A Mac refreshes
-- its session hourly, so 100 accounts with two Macs always on would add about 1.7 million rows a month and pass the 400 MB sign-up stop in
-- about four months. The daily job deletes audit entries older than 30 days (enough to look into abuse), and deletion-ledger rows older than
-- a year (backups are kept at most about three months, so an older ledger row can no longer matter to a restore). Best effort for the audit
-- log, which is Supabase's table: a failure is a warning, and the ledger is purged regardless.

create or replace function private.purge_auth_history(audit_horizon interval default interval '30 days',
                                                      ledger_horizon interval default interval '1 year')
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  audit bigint := 0;
  ledger bigint;
begin
  begin
    delete from auth.audit_log_entries a where a.created_at < now() - audit_horizon;
    get diagnostics audit = row_count;
  exception when others then
    raise warning 'lekon: could not purge the auth audit log: % (%)', sqlerrm, sqlstate;
    audit := null;
  end;
  delete from private.deleted_accounts d where d.deleted_at < now() - ledger_horizon;
  get diagnostics ledger = row_count;
  return jsonb_build_object('audit_log_entries', audit, 'deleted_accounts', ledger);
end
$$;
revoke all on function private.purge_auth_history(interval, interval) from public, anon, authenticated;

-- Daily at 03:27 UTC, ten minutes after the tombstone purge.
select cron.schedule('lekon-purge-auth-history', '27 3 * * *', 'select private.purge_auth_history()');
