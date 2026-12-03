-- Lekon sync, phase 3: sync_push and sync_pull (docs/design/sync.md §1, §2, §3, §7, §9).
--
-- Both run as the caller (security invoker), so RLS and the entitlement policies apply to them too, and they read the user
-- only from auth.uid(). A refusal refuses the whole call and changes nothing. It is raised with an HTTP status PostgREST
-- passes on (PT4xx/PT5xx), a message `lekon:<code>`, and details holding JSON that always carries `server_time_ms` and, for a
-- refusal caused by one change, its `index` in the call, `table`, `id` and the `field` or `group` at fault, so a client can hold
-- back that row and send the rest.

-- The server's wall clock in milliseconds.
create or replace function private.sync_now_ms() returns bigint
language sql volatile set search_path = '' as $$
  select floor(extract(epoch from clock_timestamp()) * 1000)::bigint
$$;

create or replace function private.sync_refuse(code text, status text, detail jsonb default '{}'::jsonb) returns void
language plpgsql volatile set search_path = '' as $$
begin
  raise exception 'lekon:%', code using errcode = status,
    detail = (detail || jsonb_build_object('server_time_ms', private.sync_now_ms()))::text;
end
$$;

-- Counts a call against the caller's rate limits (§7): 60 push calls and 120 pull calls a minute, 20,000 pushed changes a UTC
-- day. Over a limit it refuses with HTTP 429 and `retry_after` in seconds. Runs as owner: the API roles cannot touch counters.
create or replace function private.sync_take(kind text, changes integer) returns void
language plpgsql volatile security definer set search_path = '' as $$
declare
  uid uuid := auth.uid();
  c private.sync_counters;
  now_ts timestamptz := clock_timestamp();
  today date := (clock_timestamp() at time zone 'utc')::date;
begin
  insert into private.sync_counters (user_id) values (uid) on conflict (user_id) do nothing;
  select * into c from private.sync_counters where user_id = uid for update;
  if now_ts >= c.minute_start + interval '1 minute' then
    c.minute_start := date_trunc('minute', now_ts); c.push_calls := 0; c.pull_calls := 0;
  end if;
  if c.day_start <> today then c.day_start := today; c.day_changes := 0; end if;
  if kind = 'push' then
    if c.push_calls >= 60 then
      perform private.sync_refuse('rate_limited', 'PT429', jsonb_build_object('limit', 'push_calls_per_minute',
        'retry_after', ceil(extract(epoch from c.minute_start + interval '1 minute' - now_ts))));
    end if;
    if c.day_changes + changes > 20000 then
      perform private.sync_refuse('rate_limited', 'PT429', jsonb_build_object('limit', 'changes_per_day',
        'retry_after', ceil(extract(epoch from ((today + 1)::timestamp at time zone 'utc') - now_ts))));
    end if;
    c.push_calls := c.push_calls + 1;
    c.day_changes := c.day_changes + changes;
  else
    if c.pull_calls >= 120 then
      perform private.sync_refuse('rate_limited', 'PT429', jsonb_build_object('limit', 'pull_calls_per_minute',
        'retry_after', ceil(extract(epoch from c.minute_start + interval '1 minute' - now_ts))));
    end if;
    c.pull_calls := c.pull_calls + 1;
  end if;
  update private.sync_counters set minute_start = c.minute_start, push_calls = c.push_calls, pull_calls = c.pull_calls,
    day_start = c.day_start, day_changes = c.day_changes where user_id = uid;
end
$$;

-- The caller's next change sequence. Runs as owner, so sync_heads stays read-only to the API roles.
create or replace function private.sync_next_seq() returns bigint
language plpgsql volatile security definer set search_path = '' as $$
declare seq bigint;
begin
  insert into public.sync_heads (user_id) values (auth.uid()) on conflict (user_id) do nothing;
  update public.sync_heads set last_seq = last_seq + 1, updated_at = now() where user_id = auth.uid() returning last_seq into seq;
  return seq;
end
$$;

create or replace function private.sync_database_bytes() returns bigint
language sql volatile security definer set search_path = '' as $$
  select pg_database_size(current_database())
$$;

-- A stored row (to_jsonb of a table row) as a wire row. A bare tombstone has no fields.
create or replace function private.sync_to_wire(tbl text, rec jsonb) returns jsonb
language sql immutable parallel safe set search_path = '' as $$
  select jsonb_build_object(
    'table', tbl,
    'id', case tbl when 'task_contexts' then (rec ->> 'task_id') || '|' || (rec ->> 'context_id')
                   when 'commitments' then (rec ->> 'task_id') || '|' || (rec ->> 'local_day')
                   else rec ->> 'id' end,
    'fields', case when exists (select 1 from jsonb_object_keys(rec -> 'clocks') k where k <> 'deleted')
                   then (select coalesce(jsonb_object_agg(c ->> 0, rec -> (c ->> 0)), '{}'::jsonb)
                         from jsonb_each(private.sync_schema() -> tbl -> 'groups') g, jsonb_array_elements(g.value) c)
                   else '{}'::jsonb end,
    'clocks', rec -> 'clocks',
    'deleted', private.sync_is_tombstoned(rec -> 'clocks'))
$$;

-- `where` for one row of a table by its key parts ($2, $3), the user being $1.
create or replace function private.sync_key_where(tbl text) returns text
language sql immutable parallel safe set search_path = '' as $$
  select case tbl when 'task_contexts' then 't.task_id = $2::uuid and t.context_id = $3::uuid'
                  when 'commitments' then 't.task_id = $2::uuid and t.local_day = $3'
                  else 't.id = $2::uuid' end
$$;

-- Sends a client's changes (wire rows, parents first). Each is merged into the stored row by group clock; a change that alters
-- the row gets the account's next sequence. Returns {accepted: rows changed, last_seq, server_time_ms}.
create or replace function public.sync_push(changes jsonb) returns jsonb
language plpgsql volatile security invoker set search_path = '' as $$
declare
  uid uuid := auth.uid();
  now_ms bigint := private.sync_now_ms();
  spec jsonb;
  change jsonb;
  idx integer := 0;
  reason text;
  field text;
  tbl text;
  parts text[];
  cur jsonb;
  merged jsonb;
  over_block boolean;
  rec jsonb;
  cols text[];
  data_cols text[];
  key_cols text[];
  accepted integer := 0;
  touched_contexts boolean := false;
  seq bigint;
  dupes jsonb;
begin
  if uid is null then perform private.sync_refuse('not_signed_in', 'PT401'); end if;
  -- Pushes are serialized per account, so each account's sequence is gap-free and commit-ordered.
  perform pg_advisory_xact_lock(hashtextextended(uid::text, 0));
  if not private.sync_can_write() then perform private.sync_refuse('not_entitled', 'PT403'); end if;
  if jsonb_typeof(changes) is distinct from 'array' then
    perform private.sync_refuse('invalid_input', 'PT400', jsonb_build_object('reason', 'changes is not an array'));
  end if;
  -- At most 500 changes a call, but a client's dirty contexts always travel together, so contexts do not count (§3, phase 2 item 1).
  if (select count(*) from jsonb_array_elements(changes) c where c ->> 'table' is distinct from 'contexts') > 500 then
    perform private.sync_refuse('too_many_changes', 'PT413', jsonb_build_object('limit', 500));
  end if;
  perform private.sync_take('push', jsonb_array_length(changes));

  for change in select value from jsonb_array_elements(changes) loop
    reason := private.sync_check(change, now_ms);
    if reason like 'clock_skew:%' then
      perform private.sync_refuse('clock_skew', 'PT409', jsonb_build_object('index', idx, 'table', change ->> 'table',
        'id', change ->> 'id', 'group', substr(reason, 12), 'max_skew_ms', 300000));
    elsif reason is not null then
      perform private.sync_refuse('invalid_input', 'PT400', jsonb_build_object('index', idx,
        'table', case when jsonb_typeof(change) = 'object' then change ->> 'table' end,
        'id', case when jsonb_typeof(change) = 'object' then change ->> 'id' end, 'reason', reason));
    end if;
    field := private.sync_field_over_limit(change);
    if field is not null then
      perform private.sync_refuse('field_too_long', 'PT400', jsonb_build_object('index', idx, 'table', change ->> 'table',
        'id', change ->> 'id', 'field', field, 'limit', private.sync_field_limits() -> field));
    end if;
    idx := idx + 1;
  end loop;

  over_block := private.sync_database_bytes() >= (select push_block_bytes from public.app_config where id = 1);
  perform set_config('lekon.sync_push', 'on', true);
  idx := 0;
  for change in select value from jsonb_array_elements(changes) loop
    tbl := change ->> 'table';
    spec := private.sync_schema() -> tbl;
    parts := string_to_array(change ->> 'id', '|');
    execute format('select private.sync_to_wire(%L, to_jsonb(t)) from public.%I t where t.user_id = $1 and %s for update',
                   tbl, tbl, private.sync_key_where(tbl))
      into cur using uid, parts[1], parts[2];
    merged := private.sync_merge(cur, jsonb_build_object('table', tbl, 'id', change ->> 'id',
      'fields', coalesce(nullif(change -> 'fields', 'null'::jsonb), '{}'::jsonb),
      'clocks', coalesce(nullif(change -> 'clocks', 'null'::jsonb), '{}'::jsonb)));
    if cur is not null and merged - 'deleted' = cur - 'deleted' then idx := idx + 1; continue; end if;
    if cur is null and merged -> 'clocks' = '{}'::jsonb then idx := idx + 1; continue; end if;
    -- Near the 500 MB limit, only changes that add no data pass (§7): no new rows, no row that grows; a tombstone always passes.
    if over_block and (cur is null or (octet_length((merged - 'deleted')::text) > octet_length((cur - 'deleted')::text)
                                       and not private.sync_is_tombstoned(merged -> 'clocks'))) then
      perform private.sync_refuse('database_full', 'PT507', jsonb_build_object('index', idx, 'table', tbl, 'id', change ->> 'id'));
    end if;
    seq := private.sync_next_seq();
    key_cols := array(select jsonb_array_elements_text(spec -> 'keys'));
    data_cols := array(select c ->> 0 from jsonb_each(spec -> 'groups') g, jsonb_array_elements(g.value) c);
    rec := jsonb_build_object('user_id', uid, 'clocks', merged -> 'clocks', 'server_seq', seq, 'server_at', now());
    for i in 1 .. array_length(key_cols, 1) loop rec := rec || jsonb_build_object(key_cols[i], parts[i]); end loop;
    for i in 1 .. array_length(data_cols, 1) loop
      rec := rec || jsonb_build_object(data_cols[i],
        case when data_cols[i] = 'estimate_minutes' and jsonb_typeof(merged -> 'fields' -> data_cols[i]) = 'number'
             then to_jsonb(private.sync_number(merged -> 'fields' -> data_cols[i])::bigint)
             else coalesce(merged -> 'fields' -> data_cols[i], 'null'::jsonb) end);
    end loop;
    cols := array['user_id'] || key_cols || data_cols || array['clocks', 'server_seq', 'server_at'];
    execute format('insert into public.%I as t (%s) select %s from jsonb_populate_record(null::public.%I, $1) on conflict (%s) do update set %s',
      tbl,
      (select string_agg(format('%I', c), ', ') from unnest(cols) c),
      (select string_agg(format('%I', c), ', ') from unnest(cols) c),
      tbl,
      (select string_agg(format('%I', c), ', ') from unnest(array['user_id'] || key_cols) c),
      (select string_agg(format('%1$I = excluded.%1$I', c), ', ') from unnest(data_cols || array['clocks', 'server_seq', 'server_at']) c))
      using rec;
    accepted := accepted + 1;
    touched_contexts := touched_contexts or tbl = 'contexts';
    idx := idx + 1;
  end loop;

  -- Active labels stay unique, folding ASCII case only, checked once at the end so a label swap within one call passes.
  if touched_contexts then
    select jsonb_agg(jsonb_build_object('table', 'contexts', 'id', d.id) order by d.id) into dupes
    from (select c.id, count(*) over (partition by private.sync_fold_label(c.label)) n
          from public.contexts c where c.user_id = uid and not c.deleted and c.label is not null and c.archived = false) d
    where d.n > 1;
    if dupes is not null then perform private.sync_refuse('duplicate_label', 'PT409', jsonb_build_object('rows', dupes)); end if;
  end if;
  perform set_config('lekon.sync_push', '', true);

  return jsonb_build_object('accepted', accepted,
    'last_seq', (select h.last_seq from public.sync_heads h where h.user_id = uid),
    'server_time_ms', private.sync_now_ms());
end
$$;

-- Reads the caller's rows changed after `after_seq`, in sequence order, at most `max_rows` (1 to 1000) per page.
-- Returns {rows: [{row, server_seq}], has_more, cursor, last_seq, server_time_ms}. A nonzero cursor from before the tombstone
-- purge, or past the account's last sequence, gets {resync_required: true} and no rows: the client pulls again from 0.
-- Needs no entitlement: a lapsed account reads its rows indefinitely (§9, B2).
create or replace function public.sync_pull(after_seq bigint default 0, max_rows integer default 500) returns jsonb
language plpgsql volatile security invoker set search_path = '' as $$
declare
  uid uuid := auth.uid();
  head public.sync_heads;
  page jsonb;
  has_more boolean;
begin
  if uid is null then perform private.sync_refuse('not_signed_in', 'PT401'); end if;
  if after_seq is null or after_seq < 0 or max_rows is null or max_rows < 1 or max_rows > 1000 then
    perform private.sync_refuse('invalid_input', 'PT400', jsonb_build_object('reason', 'after_seq must be 0 or more and max_rows 1 to 1000'));
  end if;
  perform private.sync_take('pull', 0);
  select * into head from public.sync_heads h where h.user_id = uid;
  if after_seq > 0 and (after_seq < coalesce(head.purged_seq, 0) or after_seq > coalesce(head.last_seq, 0)) then
    return jsonb_build_object('resync_required', true, 'rows', '[]'::jsonb, 'has_more', false, 'cursor', 0,
      'last_seq', coalesce(head.last_seq, 0), 'server_time_ms', private.sync_now_ms());
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('row', r.wire, 'server_seq', r.seq) order by r.seq), '[]'::jsonb) into page
  from (
    select * from (
      select t.server_seq seq, private.sync_to_wire('projects', to_jsonb(t)) wire from public.projects t where t.user_id = uid and t.server_seq > after_seq
      union all
      select t.server_seq, private.sync_to_wire('contexts', to_jsonb(t)) from public.contexts t where t.user_id = uid and t.server_seq > after_seq
      union all
      select t.server_seq, private.sync_to_wire('tasks', to_jsonb(t)) from public.tasks t where t.user_id = uid and t.server_seq > after_seq
      union all
      select t.server_seq, private.sync_to_wire('task_contexts', to_jsonb(t)) from public.task_contexts t where t.user_id = uid and t.server_seq > after_seq
      union all
      select t.server_seq, private.sync_to_wire('commitments', to_jsonb(t)) from public.commitments t where t.user_id = uid and t.server_seq > after_seq
    ) u order by u.seq limit max_rows + 1
  ) r;
  has_more := jsonb_array_length(page) > max_rows;
  if has_more then page := page - max_rows; end if;
  return jsonb_build_object('rows', page, 'has_more', has_more,
    'cursor', coalesce((page -> -1 ->> 'server_seq')::bigint, after_seq),
    'last_seq', coalesce(head.last_seq, 0), 'server_time_ms', private.sync_now_ms());
end
$$;

revoke all on function public.sync_push(jsonb) from public, anon;
revoke all on function public.sync_pull(bigint, integer) from public, anon;
grant execute on function public.sync_push(jsonb) to authenticated;
grant execute on function public.sync_pull(bigint, integer) to authenticated;

-- What the two RPCs call as the caller. The rule functions are pure; the counters and sequence run as owner on the caller's rows.
revoke all on all functions in schema private from public, anon, authenticated;
grant execute on function
  private.sync_schema(), private.sync_group_names(text), private.sync_field_limits(), private.sync_is_uuid(text),
  private.sync_is_day(text), private.sync_is_clock(text), private.sync_fold_label(text), private.sync_is_blank(text),
  private.sync_number(jsonb), private.sync_clock_ms(text), private.sync_is_tombstoned(jsonb), private.sync_check(jsonb, numeric),
  private.sync_field_over_limit(jsonb), private.sync_merge(jsonb, jsonb), private.sync_can_write(), private.sync_now_ms(),
  private.sync_refuse(text, text, jsonb), private.sync_take(text, integer), private.sync_next_seq(), private.sync_database_bytes(),
  private.sync_to_wire(text, jsonb), private.sync_key_where(text)
to authenticated;
