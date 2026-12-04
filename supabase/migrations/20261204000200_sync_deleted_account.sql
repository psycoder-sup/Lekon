-- Lekon sync, phase 6: calls from a deleted account (docs/design/sync.md §4, "Account deletion").
--
-- Deleting an account (the delete-account Edge Function) removes the auth user and, by cascade, every row of the account. The account's other
-- devices still hold an access token that stays valid until it expires (an hour at most). Their sync_push used to be refused as `not_entitled`
-- (the entitlement row is gone), which the app shows as "the sync beta has ended", and their sync_pull failed on the rate counters' foreign key.
-- Now every refusal, and every call, of an account that no longer exists answers `not_signed_in` (401): the app refreshes the session once, the
-- refresh is refused (the account's refresh tokens went with it), and that device shows signed out at once, keeping its tasks.
-- Nothing a deleted account sends can write a row either way: every row references auth.users (08_deletion.test.sql).

-- True when the caller's auth user still exists. Runs as owner: the API roles cannot read auth.users.
create or replace function private.sync_caller_exists() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from auth.users u where u.id = (select auth.uid()))
$$;
revoke all on function private.sync_caller_exists() from public, anon, authenticated;
grant execute on function private.sync_caller_exists() to authenticated;

-- As in 20261203000300_sync_rpc.sql, and a refusal of a caller whose account is gone becomes `not_signed_in`.
create or replace function private.sync_refusal(code text, status integer, detail jsonb default '{}'::jsonb) returns jsonb
language plpgsql volatile set search_path = '' as $$
begin
  if code <> 'not_signed_in' and auth.uid() is not null and not private.sync_caller_exists() then
    code := 'not_signed_in';
    status := 401;
    detail := '{}'::jsonb;
  end if;
  perform set_config('response.status', status::text, true);
  return jsonb_build_object('error', detail || jsonb_build_object('code', code, 'server_time_ms', private.sync_now_ms()));
end
$$;

-- As in 20261203000300_sync_rpc.sql, with the account check first.
create or replace function private.sync_take(call_kind text, changes integer) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  uid uuid := auth.uid();
  c private.sync_counters;
  now_ts timestamptz := clock_timestamp();
  today date := (clock_timestamp() at time zone 'utc')::date;
  per_minute integer := case call_kind when 'push' then 60 else 120 end;
  refusal jsonb;
begin
  -- A deleted account's devices keep an access token until it expires; their calls end their session instead of failing on the counters.
  if not private.sync_caller_exists() then return private.sync_refusal('not_signed_in', 401); end if;
  if not exists (select 1 from private.sync_counters s where s.user_id = uid and s.kind = call_kind) then
    insert into private.sync_counters (user_id, kind) values (uid, call_kind) on conflict do nothing;
  end if;
  begin
    if call_kind = 'refused' then
      select * into c from private.sync_counters s where s.user_id = uid and s.kind = 'refused' for update;
    else
      select * into c from private.sync_counters s where s.user_id = uid and s.kind = call_kind for update nowait;
    end if;
  exception when lock_not_available then
    return private.sync_busy();
  end;
  if now_ts >= c.minute_start + interval '1 minute' then c.minute_start := date_trunc('minute', now_ts); c.calls := 0; end if;
  if c.day_start <> today then c.day_start := today; c.day_changes := 0; end if;
  if c.calls >= per_minute then
    refusal := private.sync_refusal('rate_limited', 429, jsonb_build_object('limit', call_kind || '_calls_per_minute',
      'retry_after', ceil(extract(epoch from c.minute_start + interval '1 minute' - now_ts))));
  elsif call_kind = 'push' and c.day_changes + changes > 20000 then
    refusal := private.sync_refusal('rate_limited', 429, jsonb_build_object('limit', 'changes_per_day',
      'retry_after', ceil(extract(epoch from ((today + 1)::timestamp at time zone 'utc') - now_ts))));
  else
    c.calls := c.calls + 1;
    c.day_changes := c.day_changes + changes;
  end if;
  update private.sync_counters set minute_start = c.minute_start, calls = c.calls, day_start = c.day_start, day_changes = c.day_changes
  where user_id = uid and kind = call_kind;
  return refusal;
end
$$;
