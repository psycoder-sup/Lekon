-- Lekon sync, phase 3: sync_push and sync_pull (docs/design/sync.md §1, §2, §3, §7, §9).
--
-- Both run as the caller (security invoker), so RLS and the entitlement policies apply to them too, and they read the user
-- only from auth.uid(). A refusal refuses the whole call and writes no synced row. It is returned, not raised: the body is
-- {"error": {"code": "<code>", "server_time_ms": ..., ...}} and PostgREST answers with the HTTP status the function sets
-- (`response.status`). Because a refusal commits, the call still counts against the rate limits. For a refusal caused by one
-- change the error carries its `index` in the call, `table`, `id` and the `field` or `group` at fault, so a client can hold back
-- that row and send the rest.

-- The server's wall clock in milliseconds.
create or replace function private.sync_now_ms() returns bigint
language sql volatile set search_path = '' as $$
  select floor(extract(epoch from clock_timestamp()) * 1000)::bigint
$$;

-- A refusal: sets the HTTP status PostgREST answers with and returns the error body.
create or replace function private.sync_refusal(code text, status integer, detail jsonb default '{}'::jsonb) returns jsonb
language plpgsql volatile set search_path = '' as $$
begin
  perform set_config('response.status', status::text, true);
  return jsonb_build_object('error', detail || jsonb_build_object('code', code, 'server_time_ms', private.sync_now_ms()));
end
$$;

-- Counts a call against the caller's rate limits (§7): 60 push calls and 120 pull calls a minute, 20,000 pushed changes a UTC
-- day. Returns a refusal (HTTP 429 with `retry_after` in seconds) once over a limit, else null. Runs as owner: the API roles
-- cannot touch counters. The count commits with the call, refused or not.
create or replace function private.sync_take(kind text, changes integer) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  uid uuid := auth.uid();
  c private.sync_counters;
  now_ts timestamptz := clock_timestamp();
  today date := (clock_timestamp() at time zone 'utc')::date;
  refusal jsonb;
begin
  insert into private.sync_counters (user_id) values (uid) on conflict (user_id) do nothing;
  select * into c from private.sync_counters where user_id = uid for update;
  if now_ts >= c.minute_start + interval '1 minute' then
    c.minute_start := date_trunc('minute', now_ts); c.push_calls := 0; c.pull_calls := 0;
  end if;
  if c.day_start <> today then c.day_start := today; c.day_changes := 0; end if;
  if kind = 'push' then
    if c.push_calls >= 60 then
      refusal := private.sync_refusal('rate_limited', 429, jsonb_build_object('limit', 'push_calls_per_minute',
        'retry_after', ceil(extract(epoch from c.minute_start + interval '1 minute' - now_ts))));
    elsif c.day_changes + changes > 20000 then
      refusal := private.sync_refusal('rate_limited', 429, jsonb_build_object('limit', 'changes_per_day',
        'retry_after', ceil(extract(epoch from ((today + 1)::timestamp at time zone 'utc') - now_ts))));
    else
      c.push_calls := c.push_calls + 1;
      c.day_changes := c.day_changes + changes;
    end if;
  else
    if c.pull_calls >= 120 then
      refusal := private.sync_refusal('rate_limited', 429, jsonb_build_object('limit', 'pull_calls_per_minute',
        'retry_after', ceil(extract(epoch from c.minute_start + interval '1 minute' - now_ts))));
    else
      c.pull_calls := c.pull_calls + 1;
    end if;
  end if;
  update private.sync_counters set minute_start = c.minute_start, push_calls = c.push_calls, pull_calls = c.pull_calls,
    day_start = c.day_start, day_changes = c.day_changes where user_id = uid;
  return refusal;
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

-- Sends a client's changes (wire rows, parents first), as one JSON value: the array itself (the protocol's form) or
-- {"changes": [...]}. PostgREST
-- passes the request body as-is to a function with one unnamed json parameter, so a U+0000 in a text field (which jsonb cannot
-- hold) reaches this function and is refused with its row, instead of failing the request before it starts.
--
-- Everything that can refuse the call runs before anything is written: the input rules, field limits and clock skew for each
-- change, then the merges in memory, the push block and the label check on their result. Only a call that passes writes: each
-- row that changed gets the account's next sequence. Returns {accepted: rows changed, last_seq, server_time_ms}.
create or replace function public.sync_push(json) returns jsonb
language plpgsql volatile security invoker set search_path = '' as $$
declare
  uid uuid := auth.uid();
  now_ms bigint := private.sync_now_ms();
  body json := $1;
  raw json;
  item json;
  changes jsonb := '[]'::jsonb;
  change jsonb;
  refusal jsonb;
  idx integer := 0;
  n integer;
  reason text;
  field text;
  tbl text;
  rid text;
  key text;
  parts text[];
  cur jsonb;
  merged jsonb;
  over_block boolean;
  keys text[] := '{}';
  origs jsonb[] := '{}';
  mergeds jsonb[] := '{}';
  firsts integer[] := '{}';
  lasts integer[] := '{}';
  pos integer;
  spec jsonb;
  rec jsonb;
  cols text[];
  data_cols text[];
  key_cols text[];
  accepted integer := 0;
  seq bigint;
  dupes jsonb;
begin
  if uid is null then return private.sync_refusal('not_signed_in', 401); end if;
  -- Pushes are serialized per account, so each account's sequence is gap-free and commit-ordered.
  perform pg_advisory_xact_lock(hashtextextended(uid::text, 0));
  if not private.sync_can_write() then return private.sync_refusal('not_entitled', 403); end if;
  begin
    raw := case json_typeof(body) when 'array' then body when 'object' then body -> 'changes' end;
  exception when others then
    -- Reading a field of the object form de-escapes its strings; send the array form to have such a row named.
    return private.sync_refusal('invalid_input', 400, jsonb_build_object('reason', 'a text value contains U+0000'));
  end;
  if json_typeof(raw) is distinct from 'array' then
    return private.sync_refusal('invalid_input', 400, jsonb_build_object('reason', 'changes is not an array'));
  end if;
  n := json_array_length(raw);
  refusal := private.sync_take('push', n);
  if refusal is not null then return refusal; end if;

  -- Each change as jsonb. jsonb cannot hold U+0000, so a change with one in a text field is refused here, by its index.
  for item in select value from json_array_elements(raw) loop
    begin
      change := item::jsonb;
    exception when others then
      -- Reading any field de-escapes the whole object, so the row is named from a copy without its U+0000 escapes.
      begin
        change := replace(item::text, '\u0000', '')::jsonb;
        tbl := case when jsonb_typeof(change) = 'object' then change ->> 'table' end;
        rid := case when jsonb_typeof(change) = 'object' then change ->> 'id' end;
      exception when others then
        tbl := null; rid := null;
      end;
      return private.sync_refusal('invalid_input', 400, jsonb_build_object('index', idx, 'table', tbl, 'id', rid,
        'reason', 'a text value contains U+0000'));
    end;
    changes := changes || jsonb_build_array(change);
    idx := idx + 1;
  end loop;

  -- At most 500 changes a call, but a client's dirty contexts always travel together, so contexts do not count (§3, phase 2 item 1).
  if (select count(*) from jsonb_array_elements(changes) c where c ->> 'table' is distinct from 'contexts') > 500 then
    return private.sync_refusal('too_many_changes', 413, jsonb_build_object('limit', 500));
  end if;

  idx := 0;
  for change in select value from jsonb_array_elements(changes) loop
    reason := private.sync_check(change, now_ms);
    if reason like 'clock_skew:%' then
      return private.sync_refusal('clock_skew', 409, jsonb_build_object('index', idx, 'table', change ->> 'table',
        'id', change ->> 'id', 'group', substr(reason, 12), 'max_skew_ms', 300000));
    elsif reason is not null then
      return private.sync_refusal('invalid_input', 400, jsonb_build_object('index', idx,
        'table', case when jsonb_typeof(change) = 'object' then change ->> 'table' end,
        'id', case when jsonb_typeof(change) = 'object' then change ->> 'id' end, 'reason', reason));
    end if;
    field := private.sync_field_over_limit(change);
    if field is not null then
      return private.sync_refusal('field_too_long', 400, jsonb_build_object('index', idx, 'table', change ->> 'table',
        'id', change ->> 'id', 'field', field, 'limit', private.sync_field_limits() -> field));
    end if;
    idx := idx + 1;
  end loop;

  -- Merge in memory: every change into the stored row, or into the result of an earlier change to the same row in this call.
  idx := 0;
  for change in select value from jsonb_array_elements(changes) loop
    tbl := change ->> 'table';
    key := tbl || '/' || (change ->> 'id');
    pos := array_position(keys, key);
    if pos is null then
      parts := string_to_array(change ->> 'id', '|');
      execute format('select private.sync_to_wire(%L, to_jsonb(t)) from public.%I t where t.user_id = $1 and %s for update',
                     tbl, tbl, private.sync_key_where(tbl))
        into cur using uid, parts[1], parts[2];
      keys := array_append(keys, key); origs := array_append(origs, cur); mergeds := array_append(mergeds, cur);
      firsts := array_append(firsts, idx); lasts := array_append(lasts, idx);
      pos := array_length(keys, 1);
    end if;
    mergeds[pos] := private.sync_merge(mergeds[pos], jsonb_build_object('table', tbl, 'id', change ->> 'id',
      'fields', coalesce(nullif(change -> 'fields', 'null'::jsonb), '{}'::jsonb),
      'clocks', coalesce(nullif(change -> 'clocks', 'null'::jsonb), '{}'::jsonb)));
    lasts[pos] := idx;
    idx := idx + 1;
  end loop;

  -- Near the 500 MB limit, only changes that add no data pass (§7): no new row, and no row whose columns grow, tombstoned or not.
  -- A tombstone that keeps its row's columns passes.
  over_block := private.sync_database_bytes() >= (select push_block_bytes from public.app_config where id = 1);
  if over_block then
    for pos in 1 .. coalesce(array_length(keys, 1), 0) loop
      continue when origs[pos] is not null and mergeds[pos] - 'deleted' = origs[pos] - 'deleted';
      continue when origs[pos] is null and mergeds[pos] -> 'clocks' = '{}'::jsonb;
      if origs[pos] is null
         or octet_length(coalesce(mergeds[pos] -> 'fields', '{}'::jsonb)::text) > octet_length(coalesce(origs[pos] -> 'fields', '{}'::jsonb)::text) then
        return private.sync_refusal('database_full', 507, jsonb_build_object('index', firsts[pos],
          'table', split_part(keys[pos], '/', 1), 'id', substr(keys[pos], position('/' in keys[pos]) + 1)));
      end if;
    end loop;
  end if;

  -- Active labels stay unique, folding ASCII case only, checked on the call's result so a label swap within one call passes.
  if exists (select 1 from unnest(keys) k where k like 'contexts/%') then
    with incoming as (
      select m ->> 'id' as id, m from unnest(mergeds) m where m ->> 'table' = 'contexts'
    ), active as (
      select c.id::text as id, c.label from public.contexts c
      where c.user_id = uid and not c.deleted and c.label is not null and c.archived = false
        and not exists (select 1 from incoming i where i.id = c.id::text)
      union all
      select i.id, i.m -> 'fields' ->> 'label' from incoming i
      where i.m -> 'fields' ->> 'label' is not null and not private.sync_is_tombstoned(i.m -> 'clocks')
        and i.m -> 'fields' -> 'archived' = 'false'::jsonb
    )
    select jsonb_agg(jsonb_build_object('table', 'contexts', 'id', d.id) order by d.id) into dupes
    from (select a.id, count(*) over (partition by private.sync_fold_label(a.label)) cnt from active a) d where d.cnt > 1;
    if dupes is not null then return private.sync_refusal('duplicate_label', 409, jsonb_build_object('rows', dupes)); end if;
  end if;

  -- Write, in the order of each row's last change, so a row's sequence follows the call.
  perform set_config('lekon.sync_push', 'on', true);
  for pos in select p from generate_subscripts(keys, 1) p order by lasts[p] loop
    continue when origs[pos] is not null and mergeds[pos] - 'deleted' = origs[pos] - 'deleted';
    continue when origs[pos] is null and mergeds[pos] -> 'clocks' = '{}'::jsonb;
    merged := mergeds[pos];
    tbl := merged ->> 'table';
    spec := private.sync_schema() -> tbl;
    parts := string_to_array(merged ->> 'id', '|');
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
  end loop;
  perform set_config('lekon.sync_push', '', true);

  return jsonb_build_object('accepted', accepted,
    'last_seq', (select h.last_seq from public.sync_heads h where h.user_id = uid),
    'server_time_ms', private.sync_now_ms());
end
$$;
-- PostgREST applies a function's statement_timeout to the request, so a heavy call is cut off early.
alter function public.sync_push(json) set statement_timeout = '5s';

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
  refusal jsonb;
begin
  if uid is null then return private.sync_refusal('not_signed_in', 401); end if;
  if after_seq is null or after_seq < 0 or max_rows is null or max_rows < 1 or max_rows > 1000 then
    return private.sync_refusal('invalid_input', 400, jsonb_build_object('reason', 'after_seq must be 0 or more and max_rows 1 to 1000'));
  end if;
  refusal := private.sync_take('pull', 0);
  if refusal is not null then return refusal; end if;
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

revoke all on function public.sync_push(json) from public, anon;
revoke all on function public.sync_pull(bigint, integer) from public, anon;
grant execute on function public.sync_push(json) to authenticated;
grant execute on function public.sync_pull(bigint, integer) to authenticated;

-- What the two RPCs call as the caller. The rule functions are pure; the counters and sequence run as owner on the caller's rows.
revoke all on all functions in schema private from public, anon, authenticated;
grant execute on function
  private.sync_schema(), private.sync_group_names(text), private.sync_field_limits(), private.sync_is_uuid(text),
  private.sync_is_day(text), private.sync_is_clock(text), private.sync_fold_label(text), private.sync_is_blank(text),
  private.sync_number(jsonb), private.sync_clock_ms(text), private.sync_is_tombstoned(jsonb), private.sync_check(jsonb, numeric),
  private.sync_field_over_limit(jsonb), private.sync_merge(jsonb, jsonb), private.sync_can_write(), private.sync_now_ms(),
  private.sync_refusal(text, integer, jsonb), private.sync_take(text, integer), private.sync_next_seq(), private.sync_database_bytes(),
  private.sync_to_wire(text, jsonb), private.sync_key_where(text)
to authenticated;
