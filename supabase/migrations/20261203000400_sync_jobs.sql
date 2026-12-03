-- Lekon sync, phase 3: the sign-up stop and the tombstone purge (docs/design/sync.md §6, §7).

-- Before User Created auth hook: refuses new sign-ups once the database passes app_config.signup_stop_bytes (400 MB).
-- Existing accounts keep syncing. Enabled in config.toml ([auth.hook.before_user_created]) and, for the hosted project, in the
-- dashboard (Authentication → Hooks).
create or replace function private.before_user_created(event jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
begin
  if pg_database_size(current_database()) >= (select c.signup_stop_bytes from public.app_config c where c.id = 1) then
    return jsonb_build_object('error', jsonb_build_object('http_code', 403, 'message', 'Lekon is not taking new accounts right now.'));
  end if;
  return '{}'::jsonb;
end
$$;
revoke all on function private.before_user_created(jsonb) from public, anon, authenticated;
grant usage on schema private to supabase_auth_admin;
grant execute on function private.before_user_created(jsonb) to supabase_auth_admin;

-- Deletes tombstones whose last change is older than `horizon` (180 days): deleted rows, and tag links with present = false.
-- A tombstone that a live row still refers to stays (a project a live task uses, a context a present tag link uses, a task a
-- live commitment, present tag link or merge refers to), so no device can meet a reference nobody has. Each account's
-- sync_heads.purged_seq becomes the highest sequence removed: a device whose cursor is below it may have missed a tombstone,
-- so sync_pull tells it to resync from 0. Clients purge their own sync_tombstones rows past the same horizon.
create or replace function private.purge_tombstones(horizon interval default interval '180 days') returns bigint
language plpgsql volatile security definer set search_path = '' as $$
declare
  cutoff timestamptz := now() - horizon;
  removed bigint;
begin
  with gone as (
    delete from public.projects p
    where p.deleted and p.server_at < cutoff
      and not exists (select 1 from public.tasks t where t.user_id = p.user_id and t.project_id = p.id and not t.deleted and t.title is not null)
    returning p.user_id, p.server_seq
  ), gone_contexts as (
    delete from public.contexts c
    where c.deleted and c.server_at < cutoff
      and not exists (select 1 from public.task_contexts l where l.user_id = c.user_id and l.context_id = c.id and l.present)
    returning c.user_id, c.server_seq
  ), gone_tasks as (
    delete from public.tasks k
    where k.deleted and k.server_at < cutoff
      and not exists (select 1 from public.task_contexts l where l.user_id = k.user_id and l.task_id = k.id and l.present)
      and not exists (select 1 from public.commitments m where m.user_id = k.user_id and m.task_id = k.id and not m.deleted and m.committed_at is not null)
      and not exists (select 1 from public.tasks t where t.user_id = k.user_id and t.merged_into = k.id and not t.deleted and t.title is not null)
    returning k.user_id, k.server_seq
  ), gone_links as (
    delete from public.task_contexts l where not l.present and l.server_at < cutoff returning l.user_id, l.server_seq
  ), gone_commitments as (
    delete from public.commitments m where m.deleted and m.server_at < cutoff returning m.user_id, m.server_seq
  ), all_gone as (
    select * from gone union all select * from gone_contexts union all select * from gone_tasks
    union all select * from gone_links union all select * from gone_commitments
  ), per_user as (
    select user_id, max(server_seq) seq, count(*) n from all_gone group by user_id
  ), heads as (
    update public.sync_heads h set purged_seq = greatest(h.purged_seq, u.seq), updated_at = now()
    from per_user u where h.user_id = u.user_id
    returning u.n
  )
  select coalesce(sum(n), 0) into removed from heads;
  return removed;
end
$$;
revoke all on function private.purge_tombstones(interval) from public, anon, authenticated;

-- Daily at 03:17 UTC.
create extension if not exists pg_cron with schema pg_catalog;
grant usage on schema cron to postgres;
select cron.schedule('lekon-purge-tombstones', '17 3 * * *', 'select private.purge_tombstones()');
