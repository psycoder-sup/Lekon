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
-- day, and 120 refused calls (busy or too large) a minute. Returns a refusal (HTTP 429 with `retry_after` in seconds) once
-- over a limit, else null. Runs as owner: the API roles cannot touch counters. The count commits with the call, refused or not.
--
-- A call never waits for another call of the same account: the push and pull rows are taken with NOWAIT (a push already holds
-- the account's push lock, so its row is free), and a row another call holds answers `busy` (429, retry_after 1), counted on
-- the `refused` row, which is only ever held for an instant.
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

-- Another call of the account is running: refuse at once (429, retry_after 1), counted as a refused call.
create or replace function private.sync_busy() returns jsonb
language plpgsql volatile set search_path = '' as $$
declare refusal jsonb;
begin
  refusal := private.sync_take('refused', 0);
  return coalesce(refusal, private.sync_refusal('busy', 429, '{"retry_after": 1}'::jsonb));
end
$$;

-- Reserves `n` sequences for the caller and returns the first. Runs as owner, so sync_heads stays read-only to the API roles.
create or replace function private.sync_reserve_seq(n integer) returns bigint
language plpgsql volatile security definer set search_path = '' as $$
declare last bigint;
begin
  insert into public.sync_heads (user_id) values (auth.uid()) on conflict (user_id) do nothing;
  update public.sync_heads set last_seq = last_seq + n, updated_at = now() where user_id = auth.uid() returning last_seq into last;
  return last - n + 1;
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

-- The join of a table's rows (`t`) to key parts `k(a, b)`.
create or replace function private.sync_key_join(tbl text) returns text
language sql immutable parallel safe set search_path = '' as $$
  select case tbl when 'task_contexts' then 't.task_id = k.a::uuid and t.context_id = k.b::uuid'
                  when 'commitments' then 't.task_id = k.a::uuid and t.local_day = k.b'
                  else 't.id = k.a::uuid' end
$$;

-- Limits of one call (§7, docs/design/sync.md §3 "Details settled when phase 3 was built"): at most 4 MB of JSON as sent,
-- 500 changes besides active contexts, and 1,000 active contexts (an account holds at most 1,000 active contexts, and its
-- dirty active contexts travel in one call), so the largest call allowed stays far inside the statement timeout. Archived
-- and deleted contexts take no part in label uniqueness, so they count with the other changes and may split across calls.
create or replace function private.sync_call_limits() returns jsonb
language sql immutable parallel safe set search_path = '' as $$
  select '{"bytes": 4194304, "changes": 500, "contexts": 1000, "account_contexts": 1000}'::jsonb
$$;

-- Sends a client's changes (wire rows, parents first). The request body is the JSON array of rows; PostgREST passes it as-is
-- to a function with one unnamed json parameter, so a U+0000 in a text field (which jsonb cannot hold) reaches this function
-- and is refused with its row instead of failing the request before it starts. PostgREST refuses an array whose rows do not
-- all have the same keys (PGRST102), so every row carries table, id, fields and clocks (and deleted, or none of them does),
-- as the Swift client encodes them. {"changes": [...]} is accepted too. A body that is not an array or that object, which
-- PostgREST passes as an empty array, and an empty array are refused.
--
-- Everything that can refuse the call runs before anything is written, cheapest first: the size and count limits, the input
-- rules, field limits and clock skew of each change, then the merges in memory, the push block, the context cap and the label
-- check on their result. Only a call that passes writes: each row that changed gets the account's next sequence, in the order
-- of its last change in the call. All of it is linear in the size of the call. Returns {accepted, last_seq, server_time_ms}.
create or replace function public.sync_push(json) returns jsonb
language plpgsql volatile security invoker set search_path = '' as $$
declare
  uid uuid := auth.uid();
  now_ms bigint := private.sync_now_ms();
  limits jsonb := private.sync_call_limits();
  body json := $1;
  raw json;
  item json;
  changes jsonb;
  change jsonb;
  refusal jsonb;
  idx integer := 0;
  n integer;
  reason text;
  field text;
  tbl text;
  rid text;
  g record;
  cur jsonb;
  merged jsonb;
  current_rows jsonb := '{}'::jsonb;
  over_block boolean;
  keys text[] := '{}';
  tbls text[] := '{}';
  origs jsonb[] := '{}';
  mergeds jsonb[] := '{}';
  firsts integer[] := '{}';
  lasts integer[] := '{}';
  pos integer;
  spec jsonb;
  parts text[];
  rec jsonb;
  recs jsonb := '{}'::jsonb;
  data_cols text[];
  key_cols text[];
  cols text[];
  accepted integer := 0;
  seq bigint;
  dupes jsonb;
  context_count bigint;
begin
  if uid is null then return private.sync_refusal('not_signed_in', 401); end if;
  if octet_length(body::text) > (limits ->> 'bytes')::integer then
    -- Counted on the refused row; the hosted gateway's own body limit stops far larger bodies before they get here.
    return coalesce(private.sync_take('refused', 0),
                    private.sync_refusal('too_large', 413, jsonb_build_object('limit_bytes', limits -> 'bytes')));
  end if;
  -- Pushes are serialized per account, so each account's sequence is gap-free and commit-ordered. A push never waits for
  -- another: while one runs, the next is refused at once as busy.
  if not pg_try_advisory_xact_lock(hashtextextended(uid::text, 0)) then return private.sync_busy(); end if;
  if not private.sync_can_write() then return private.sync_refusal('not_entitled', 403); end if;
  begin
    raw := case json_typeof(body) when 'array' then body when 'object' then body -> 'changes' end;
  exception when others then
    -- Reading a field of the object form de-escapes its strings; the array form gets such a row named.
    return private.sync_refusal('invalid_input', 400, jsonb_build_object('reason', 'a text value contains U+0000'));
  end;
  if json_typeof(raw) is distinct from 'array' or json_array_length(raw) = 0 then
    return private.sync_refusal('invalid_input', 400, jsonb_build_object('reason', 'changes is not a non-empty array'));
  end if;
  n := json_array_length(raw);
  refusal := private.sync_take('push', n);
  if refusal is not null then return refusal; end if;
  if n > (limits ->> 'changes')::integer + (limits ->> 'contexts')::integer then
    return private.sync_refusal('too_many_changes', 413, jsonb_build_object('limit', limits -> 'changes', 'contexts_limit', limits -> 'contexts'));
  end if;

  -- The changes as jsonb. jsonb cannot hold U+0000, so a call with one is taken apart to name the row.
  begin
    changes := raw::jsonb;
  exception when others then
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
      idx := idx + 1;
    end loop;
  end;

  -- At most 500 changes a call besides active contexts, which always travel together (§3, phase 2 item 1), and 1,000 active
  -- contexts. A change is an active context when it is a whole context row, not archived and not tombstoned by its own clocks.
  if (select count(*) filter (where not active) > (limits ->> 'changes')::integer
          or count(*) filter (where active) > (limits ->> 'contexts')::integer
      from (select c ->> 'table' = 'contexts' and jsonb_typeof(c -> 'clocks') = 'object'
                   and c -> 'fields' -> 'archived' = 'false'::jsonb and not private.sync_is_tombstoned(c -> 'clocks') as active
            from jsonb_array_elements(changes) c) x) then
    return private.sync_refusal('too_many_changes', 413, jsonb_build_object('limit', limits -> 'changes', 'contexts_limit', limits -> 'contexts'));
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

  -- The stored rows the call touches, one query per table, as {"<table>": {"<id>": wire row}}.
  for tbl in select distinct c ->> 'table' from jsonb_array_elements(changes) c loop
    execute format('select coalesce(jsonb_object_agg(k.id, private.sync_to_wire(%L, to_jsonb(t))), ''{}'') from public.%I t
                    join (select distinct c ->> ''id'' as id, split_part(c ->> ''id'', ''|'', 1) as a, split_part(c ->> ''id'', ''|'', 2) as b
                          from jsonb_array_elements($2) c where c ->> ''table'' = %L) k on %s
                    where t.user_id = $1', tbl, tbl, tbl, private.sync_key_join(tbl))
      into cur using uid, changes;
    current_rows := current_rows || jsonb_build_object(tbl, cur);
  end loop;

  -- Merge in memory, one row at a time: every change to it, in call order, into the stored row.
  for g in
    select c ->> 'table' as tbl, c ->> 'id' as id, min(o)::integer - 1 as first, max(o)::integer - 1 as last,
           jsonb_agg(c order by o) as rows
    from jsonb_array_elements(changes) with ordinality e(c, o)
    group by 1, 2 order by 3
  loop
    cur := current_rows -> g.tbl -> g.id;
    merged := cur;
    for change in select value from jsonb_array_elements(g.rows) loop
      merged := private.sync_merge(merged, jsonb_build_object('table', g.tbl, 'id', g.id,
        'fields', coalesce(nullif(change -> 'fields', 'null'::jsonb), '{}'::jsonb),
        'clocks', coalesce(nullif(change -> 'clocks', 'null'::jsonb), '{}'::jsonb)));
    end loop;
    -- Unchanged rows (an older or repeated change) are dropped here: they take no sequence and are not written.
    continue when cur is not null and merged - 'deleted' = cur - 'deleted';
    continue when cur is null and merged -> 'clocks' = '{}'::jsonb;
    keys := array_append(keys, g.id); tbls := array_append(tbls, g.tbl);
    origs := array_append(origs, cur); mergeds := array_append(mergeds, merged);
    firsts := array_append(firsts, g.first); lasts := array_append(lasts, g.last);
  end loop;

  -- Near the 500 MB limit, only changes that add no data pass (§7): no new row, and no row whose columns grow, tombstoned or not.
  -- A tombstone that keeps its row's columns passes.
  over_block := private.sync_database_bytes() >= (select push_block_bytes from public.app_config where id = 1);
  if over_block then
    for pos in 1 .. coalesce(array_length(keys, 1), 0) loop
      if origs[pos] is null
         or octet_length(coalesce(mergeds[pos] -> 'fields', '{}'::jsonb)::text) > octet_length(coalesce(origs[pos] -> 'fields', '{}'::jsonb)::text) then
        return private.sync_refusal('database_full', 507, jsonb_build_object('index', firsts[pos], 'table', tbls[pos], 'id', keys[pos]));
      end if;
    end loop;
  end if;

  -- Contexts: at most 1,000 active (not archived, not deleted) per account, and active labels unique, folding ASCII case only,
  -- both checked on the call's result, so a label swap within one call passes. Archived contexts do not count.
  if 'contexts' = any (tbls) then
    with incoming as (
      select m ->> 'id' as id, m from unnest(mergeds) m where m ->> 'table' = 'contexts'
    ), stored as (
      select c.id::text as id, c.label, c.archived from public.contexts c
      left join incoming i on i.id = c.id::text
      where c.user_id = uid and i.id is null and not c.deleted and c.label is not null
    ), live as (
      select id, label, archived from stored
      union all
      select i.id, i.m -> 'fields' ->> 'label', (i.m -> 'fields' ->> 'archived')::boolean from incoming i
      where i.m -> 'fields' ->> 'label' is not null and not private.sync_is_tombstoned(i.m -> 'clocks')
    )
    select count(*) filter (where not live.archived), (select jsonb_agg(jsonb_build_object('table', 'contexts', 'id', d.id) order by d.id)
                      from (select l.id, count(*) over (partition by private.sync_fold_label(l.label)) cnt from live l where not l.archived) d
                      where d.cnt > 1)
    into context_count, dupes from live;
    if context_count > (limits ->> 'account_contexts')::integer then
      return private.sync_refusal('too_many_contexts', 409, jsonb_build_object('limit', limits -> 'account_contexts'));
    end if;
    if dupes is not null then return private.sync_refusal('duplicate_label', 409, jsonb_build_object('rows', dupes)); end if;
  end if;

  accepted := coalesce(array_length(keys, 1), 0);
  if accepted = 0 then
    return jsonb_build_object('accepted', 0, 'last_seq', (select h.last_seq from public.sync_heads h where h.user_id = uid),
      'server_time_ms', private.sync_now_ms());
  end if;

  -- Write: sequences in the order of each row's last change, then one statement per table.
  seq := private.sync_reserve_seq(accepted);
  for pos in select p from generate_subscripts(keys, 1) p order by lasts[p] loop
    merged := mergeds[pos];
    spec := private.sync_schema() -> tbls[pos];
    parts := string_to_array(keys[pos], '|');
    key_cols := array(select jsonb_array_elements_text(spec -> 'keys'));
    data_cols := array(select c ->> 0 from jsonb_each(spec -> 'groups') gg, jsonb_array_elements(gg.value) c);
    rec := jsonb_build_object('user_id', uid, 'clocks', merged -> 'clocks', 'server_seq', seq, 'server_at', now());
    for i in 1 .. array_length(key_cols, 1) loop rec := rec || jsonb_build_object(key_cols[i], parts[i]); end loop;
    for i in 1 .. array_length(data_cols, 1) loop
      rec := rec || jsonb_build_object(data_cols[i],
        case when data_cols[i] = 'estimate_minutes' and jsonb_typeof(merged -> 'fields' -> data_cols[i]) = 'number'
             then to_jsonb(private.sync_number(merged -> 'fields' -> data_cols[i])::bigint)
             else coalesce(merged -> 'fields' -> data_cols[i], 'null'::jsonb) end);
    end loop;
    mergeds[pos] := rec;
    seq := seq + 1;
  end loop;
  perform set_config('lekon.sync_push', 'on', true);
  for tbl in select distinct t from unnest(tbls) t loop
    spec := private.sync_schema() -> tbl;
    key_cols := array(select jsonb_array_elements_text(spec -> 'keys'));
    data_cols := array(select c ->> 0 from jsonb_each(spec -> 'groups') gg, jsonb_array_elements(gg.value) c);
    cols := array['user_id'] || key_cols || data_cols || array['clocks', 'server_seq', 'server_at'];
    execute format('insert into public.%I as t (%s) select %s from jsonb_populate_recordset(null::public.%I, $1) on conflict (%s) do update set %s',
      tbl,
      (select string_agg(format('%I', c), ', ') from unnest(cols) c),
      (select string_agg(format('%I', c), ', ') from unnest(cols) c),
      tbl,
      (select string_agg(format('%I', c), ', ') from unnest(array['user_id'] || key_cols) c),
      (select string_agg(format('%1$I = excluded.%1$I', c), ', ') from unnest(data_cols || array['clocks', 'server_seq', 'server_at']) c))
      using (select jsonb_agg(r) from unnest(tbls, mergeds) u(t, r) where u.t = tbl);
  end loop;
  perform set_config('lekon.sync_push', '', true);

  return jsonb_build_object('accepted', accepted,
    'last_seq', (select h.last_seq from public.sync_heads h where h.user_id = uid),
    'server_time_ms', private.sync_now_ms());
end
$$;
-- PostgREST applies a function's statement_timeout to the request, so a heavy call is cut off early. The largest call the
-- limits allow takes a fraction of it (supabase/README.md).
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
  private.sync_refusal(text, integer, jsonb), private.sync_take(text, integer), private.sync_busy(), private.sync_reserve_seq(integer), private.sync_database_bytes(),
  private.sync_to_wire(text, jsonb), private.sync_key_join(text), private.sync_call_limits()
to authenticated;
