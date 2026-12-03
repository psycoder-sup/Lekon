-- Lekon sync, phase 3 (docs/design/sync.md §2, §3, §7, §9): the wire rules in SQL.
--
-- Everything here is the Postgres twin of Sources/LekonSync (SyncSchema, SyncValidation, SyncMerge) and is pinned by the same
-- JSON vectors (Tests/Fixtures/sync-vectors/, whose README is the exact spec). A row on the wire is
--   {"table": "...", "id": "...", "fields": {...}, "clocks": {"<group>": "<hlc>"}, "deleted": bool}
-- and these functions work on that shape only; table and column names always come from sync_schema(), never from a row.

create schema if not exists private;
revoke all on schema private from public, anon;
grant usage on schema private to authenticated, service_role;

-- The synced tables as the wire sees them, parents first: key columns, and each field group with its columns and kinds.
-- Tag links have no tombstone; every other table also has the `deleted` group, which has no columns.
create or replace function private.sync_schema() returns jsonb
language sql immutable parallel safe set search_path = '' as $$
  select '{
    "projects": {"keys": ["id"], "groups": {"title": [["title", "text"]], "archived": [["archived", "flag"]]}},
    "contexts": {"keys": ["id"], "groups": {"label": [["label", "text"]], "archived": [["archived", "flag"]]}},
    "tasks": {"keys": ["id"], "groups": {
      "title": [["title", "text"]],
      "notes": [["notes", "text"]],
      "state": [["status", "text"], ["completed_at", "real"], ["dropped_at", "real"], ["merged_into", "text"], ["waiting_on", "text"],
                ["waiting_since", "real"], ["due_day", "text"], ["due_at", "real"], ["due_timezone", "text"]],
      "project": [["project_id", "text"]],
      "estimate": [["estimate_minutes", "integer"]],
      "meta": [["updated_at", "real"], ["created_at", "real"], ["source", "text"]]}},
    "task_contexts": {"keys": ["task_id", "context_id"], "groups": {"present": [["present", "flag"]]}},
    "commitments": {"keys": ["task_id", "local_day"], "groups": {
      "committed": [["committed_at", "real"], ["time_zone", "text"]],
      "withdrawn": [["withdrawn_at", "real"]],
      "completed": [["completed_at", "real"]]}}
  }'::jsonb
$$;

-- Every group name of a table, `deleted` included where the table has tombstones.
create or replace function private.sync_group_names(tbl text) returns text[]
language sql immutable parallel safe set search_path = '' as $$
  select array(select jsonb_object_keys(private.sync_schema() -> tbl -> 'groups'))
         || case when tbl = 'task_contexts' then array[]::text[] else array['deleted'] end
$$;

-- Server-side field limits (§7), in Unicode code points. Over a limit, a change is refused, never truncated.
create or replace function private.sync_field_limits() returns jsonb
language sql immutable parallel safe set search_path = '' as $$
  select '{"title": 1000, "notes": 20000, "waiting_on": 500, "label": 100,
           "source": 100, "due_timezone": 100, "time_zone": 100, "due_day": 100}'::jsonb
$$;

-- A lowercase UUID: 8-4-4-4-12 hex digits, nothing else.
create or replace function private.sync_is_uuid(value text) returns boolean
language sql immutable parallel safe set search_path = '' as $$
  select coalesce(value ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$', false)
$$;

-- A day as YYYY-MM-DD digits (the format only, as SyncValidation checks it).
create or replace function private.sync_is_day(value text) returns boolean
language sql immutable parallel safe set search_path = '' as $$
  select coalesce(value ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$', false)
$$;

-- A hybrid logical clock: 13 ASCII digits, a dash, 4 lowercase hex digits, a dash and a lowercase UUID device id.
create or replace function private.sync_is_clock(value text) returns boolean
language sql immutable parallel safe set search_path = '' as $$
  select coalesce(value ~ '^[0-9]{13}-[0-9a-f]{4}-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$', false)
$$;

-- The next clock a device stamps after `previous` at wall time `now_ms` (hlc.json `next`). Raises on an unreadable `previous`
-- rather than fall back to the wall clock and go backwards. The server never stamps clocks; this exists so the vectors pin it here too.
create or replace function private.sync_clock_next(previous text, device text, now_ms bigint) returns text
language plpgsql immutable set search_path = '' as $$
declare
  millis bigint := greatest(0, now_ms);
  counter integer := 0;
  last_millis bigint;
  last_counter integer;
begin
  if previous is not null then
    if previous !~ '^[0-9]{13}-[0-9a-f]{4}-.' then
      raise exception 'unreadable clock %', previous using errcode = '22023';
    end if;
    last_millis := substr(previous, 1, 13)::bigint;
    last_counter := ('x' || lpad(substr(previous, 15, 4), 8, '0'))::bit(32)::integer;
    if last_millis >= millis then
      millis := last_millis;
      counter := last_counter + 1;
      if counter > 65535 then millis := millis + 1; counter := 0; end if;
    end if;
  end if;
  if millis > 9999999999999 then raise exception 'clock out of range' using errcode = '22003'; end if;
  return lpad(millis::text, 13, '0') || '-' || lpad(to_hex(counter), 4, '0') || '-' || device;
end
$$;

-- Labels fold ASCII case only (A-Z to a-z, nothing else), like SQLite NOCASE and the client's unique index. Never Unicode lower().
create or replace function private.sync_fold_label(label text) returns text
language sql immutable parallel safe set search_path = '' as $$
  select translate(label, 'ABCDEFGHIJKLMNOPQRSTUVWXYZ', 'abcdefghijklmnopqrstuvwxyz')
$$;

-- Blank = empty after removing white space and line breaks (Foundation's whitespacesAndNewlines: Unicode Z*, U+0009-U+000D, U+0085).
create or replace function private.sync_is_blank(value text) returns boolean
language sql immutable parallel safe set search_path = '' as $$
  select value is null or value ~ '^[\u0009-\u000D \u0085   -     　]*$'
$$;

-- A JSON number as the client reads it (a Double), or null when it is not a number or does not fit one.
create or replace function private.sync_number(value jsonb) returns double precision
language plpgsql immutable set search_path = '' as $$
begin
  if jsonb_typeof(value) is distinct from 'number' then return null; end if;
  return (value #>> '{}')::double precision;
exception when others then
  return null;
end
$$;

-- A clock's wall time in milliseconds.
create or replace function private.sync_clock_ms(clock text) returns bigint
language sql immutable parallel safe set search_path = '' as $$
  select substr(clock, 1, 13)::bigint
$$;

-- A row is deleted when its `deleted` clock is greater than every other clock it has (README, "Rows").
create or replace function private.sync_is_tombstoned(clocks jsonb) returns boolean
language sql immutable parallel safe set search_path = '' as $$
  select clocks ? 'deleted'
     and not exists (select 1 from jsonb_each_text(clocks) c
                     where c.key <> 'deleted' and not (c.value collate "C" < (clocks ->> 'deleted') collate "C"))
$$;

-- Why a wire row breaks the input rules (README, "Input rules"; SyncValidation.check), or null when it is valid.
-- With `now_ms`, a clock more than five minutes ahead of it is refused too ('clock_skew:<group>').
-- The JSON shape checks stand in for the client's decoding: table and id are strings, fields an object of null, booleans, numbers
-- and strings, clocks an object of strings.
create or replace function private.sync_check(r jsonb, now_ms numeric default null) returns text
language plpgsql stable set search_path = '' as $$
declare
  spec jsonb;
  tbl text;
  id text;
  parts text[];
  fields jsonb;
  clocks jsonb;
  g record;
  col jsonb;
  v jsonb;
  n double precision;
  kind text;
  status text;
  i integer;
begin
  if jsonb_typeof(r) is distinct from 'object' then return 'a row is an object'; end if;
  if jsonb_typeof(r -> 'table') is distinct from 'string' or jsonb_typeof(r -> 'id') is distinct from 'string' then
    return 'a row needs a table and an id';
  end if;
  if r ? 'fields' and jsonb_typeof(r -> 'fields') not in ('object', 'null') then return 'fields is not an object'; end if;
  if r ? 'clocks' and jsonb_typeof(r -> 'clocks') not in ('object', 'null') then return 'clocks is not an object'; end if;
  tbl := r ->> 'table';
  id := r ->> 'id';
  fields := coalesce(nullif(r -> 'fields', 'null'::jsonb), '{}'::jsonb);
  clocks := coalesce(nullif(r -> 'clocks', 'null'::jsonb), '{}'::jsonb);
  if exists (select 1 from jsonb_each(fields) f where jsonb_typeof(f.value) in ('object', 'array')) then
    return 'a field value is not null, a boolean, a number or a string';
  end if;
  if exists (select 1 from jsonb_each(clocks) c where jsonb_typeof(c.value) <> 'string') then return 'a clock is not a string'; end if;

  spec := private.sync_schema() -> tbl;
  if spec is null then return 'unknown table'; end if;
  parts := string_to_array(id, '|');
  if coalesce(array_length(parts, 1), 0) <> jsonb_array_length(spec -> 'keys') then
    return format('the id needs %s part(s)', jsonb_array_length(spec -> 'keys'));
  end if;
  for i in 1 .. array_length(parts, 1) loop
    if (spec -> 'keys' ->> (i - 1)) = 'local_day' then
      if not private.sync_is_day(parts[i]) then return 'local_day is not valid'; end if;
    elsif not private.sync_is_uuid(parts[i]) then
      return format('%s is not valid', spec -> 'keys' ->> (i - 1));
    end if;
  end loop;

  for g in select key, value from jsonb_each_text(clocks) loop
    if not (g.key = any (private.sync_group_names(tbl))) then return format('unknown group %s', g.key); end if;
    if not private.sync_is_clock(g.value) then return format('the %s clock is not valid', g.key); end if;
    if now_ms is not null and private.sync_clock_ms(g.value) > now_ms + 300000 then return format('clock_skew:%s', g.key); end if;
  end loop;

  if fields = '{}'::jsonb then
    if tbl = 'task_contexts' or exists (select 1 from jsonb_object_keys(clocks) k where k <> 'deleted') then
      return 'a row without fields carries only its deleted clock';
    end if;
    return null;
  end if;

  -- A row with fields is whole: every group with its clock and every column.
  for g in select key, value from jsonb_each(spec -> 'groups') loop
    if not clocks ? g.key then return format('group %s has no clock', g.key); end if;
    for col in select value from jsonb_array_elements(g.value) loop
      if not fields ? (col ->> 0) then return format('group %s is missing %s', g.key, col ->> 0); end if;
      v := fields -> (col ->> 0);
      kind := col ->> 1;
      if kind = 'flag' then
        if jsonb_typeof(v) <> 'boolean' then return format('%s has a value of the wrong kind', col ->> 0); end if;
      elsif jsonb_typeof(v) = 'null' then
        null;
      elsif kind = 'text' then
        if jsonb_typeof(v) <> 'string'
           or ((col ->> 0) in ('project_id', 'merged_into') and not private.sync_is_uuid(v #>> '{}')) then
          return format('%s has a value of the wrong kind', col ->> 0);
        end if;
      elsif kind = 'real' then
        n := private.sync_number(v);
        if n is null or n in ('Infinity'::double precision, '-Infinity'::double precision) or n = 'NaN'::double precision then
          return format('%s has a value of the wrong kind', col ->> 0);
        end if;
      elsif kind = 'integer' then
        n := private.sync_number(v);
        -- Int64(exactly:) of the Double the client decodes: whole, at least -2^63 and below 2^63.
        if n is null or n <> trunc(n) or n < -9223372036854775808::double precision or n >= 9223372036854775808::double precision then
          return format('%s has a value of the wrong kind', col ->> 0);
        end if;
      end if;
    end loop;
  end loop;
  if exists (select 1 from jsonb_object_keys(fields) k
             where not exists (select 1 from jsonb_each(spec -> 'groups') gg, jsonb_array_elements(gg.value) c where c ->> 0 = k)) then
    return format('unknown field %s', (select k from jsonb_object_keys(fields) k
             where not exists (select 1 from jsonb_each(spec -> 'groups') gg, jsonb_array_elements(gg.value) c where c ->> 0 = k) limit 1));
  end if;

  -- The store's own rules, so writing the row can never fail.
  if tbl = 'tasks' then
    if private.sync_is_blank(fields ->> 'title') then return 'a task needs a title'; end if;
    status := fields ->> 'status';
    if status is null or status not in ('inbox', 'next_action', 'waiting_for', 'scheduled', 'someday', 'done', 'dropped') then
      return 'unknown status';
    end if;
    if status = 'waiting_for' and private.sync_is_blank(fields ->> 'waiting_on') then return 'waiting_for needs waiting_on'; end if;
    if status = 'scheduled' and fields -> 'due_day' = 'null'::jsonb and fields -> 'due_at' = 'null'::jsonb then
      return 'scheduled needs a due date';
    end if;
    if fields -> 'due_day' <> 'null'::jsonb and fields -> 'due_at' <> 'null'::jsonb then return 'a task has either due_day or due_at'; end if;
    if private.sync_number(fields -> 'estimate_minutes') <= 0 then return 'estimate_minutes must be positive'; end if;
    if fields -> 'source' = 'null'::jsonb or fields -> 'created_at' = 'null'::jsonb or fields -> 'updated_at' = 'null'::jsonb then
      return 'a task needs source, created_at and updated_at';
    end if;
  elsif tbl = 'projects' then
    if private.sync_is_blank(fields ->> 'title') then return 'a project needs a title'; end if;
  elsif tbl = 'contexts' then
    if private.sync_is_blank(fields ->> 'label') then return 'a context needs a label'; end if;
  elsif tbl = 'commitments' then
    if fields -> 'committed_at' = 'null'::jsonb or private.sync_is_blank(fields ->> 'time_zone') then
      return 'a commitment needs committed_at and time_zone';
    end if;
  end if;
  return null;
end
$$;

-- The first field of a valid row over its server limit (§7), or null.
create or replace function private.sync_field_over_limit(r jsonb) returns text
language sql immutable parallel safe set search_path = '' as $$
  select f.key from jsonb_each(coalesce(r -> 'fields', '{}'::jsonb)) f
  join jsonb_each_text(private.sync_field_limits()) l on l.key = f.key
  where jsonb_typeof(f.value) = 'string' and char_length(f.value #>> '{}') > l.value::integer
  order by f.key limit 1
$$;

-- merge(current, incoming): last writer wins per field group, `meta` a join (README, merge.json; SyncMerge.merge).
-- For each group the greater clock wins (byte order); a missing clock loses to any clock; equal clocks are the same write, so
-- `current` keeps its own. A column the winning side lacks is removed, as in the client.
create or replace function private.sync_merge(cur jsonb, inc jsonb) returns jsonb
language plpgsql immutable set search_path = '' as $$
declare
  tbl text := inc ->> 'table';
  groups jsonb := private.sync_schema() -> (inc ->> 'table') -> 'groups';
  result jsonb := cur;
  name text;
  mine text;
  theirs text;
  col jsonb;
  inc_fields jsonb := coalesce(inc -> 'fields', '{}'::jsonb);
  res_fields jsonb;
  a_updated double precision;
  b_updated double precision;
  inc_first boolean;
  x double precision;
  y double precision;
  p text;
  q text;
begin
  if cur is null then return inc; end if;
  if groups is null then return cur; end if;
  result := jsonb_set(jsonb_set(result, '{fields}', coalesce(result -> 'fields', '{}'::jsonb)), '{clocks}', coalesce(result -> 'clocks', '{}'::jsonb));
  foreach name in array private.sync_group_names(tbl) loop
    mine := result -> 'clocks' ->> name;
    theirs := inc -> 'clocks' ->> name;
    if tbl = 'tasks' and name = 'meta' then
      if theirs is null then continue; end if;
      if mine is null then
        result := jsonb_set(result, array['clocks', name], to_jsonb(theirs));
        for col in select value from jsonb_array_elements(groups -> name) loop
          result := case when inc_fields ? (col ->> 0)
                         then jsonb_set(result, array['fields', col ->> 0], inc_fields -> (col ->> 0))
                         else result #- array['fields', col ->> 0] end;
        end loop;
        continue;
      end if;
      result := jsonb_set(result, array['clocks', name], to_jsonb(greatest(mine collate "C", theirs collate "C")));
      res_fields := result -> 'fields';
      a_updated := private.sync_number(res_fields -> 'updated_at');
      b_updated := private.sync_number(inc_fields -> 'updated_at');
      result := jsonb_set(result, '{fields,updated_at}',
        case when a_updated is null and b_updated is null then 'null'::jsonb
             when b_updated is null or (a_updated is not null and a_updated >= b_updated) then res_fields -> 'updated_at'
             else inc_fields -> 'updated_at' end);
      -- created_at first (a missing one after every number), then source (null before any text, then UTF-8 byte order).
      x := coalesce(private.sync_number(inc_fields -> 'created_at'), 'Infinity'::double precision);
      y := coalesce(private.sync_number(res_fields -> 'created_at'), 'Infinity'::double precision);
      if x <> y then
        inc_first := x < y;
      else
        p := case when jsonb_typeof(inc_fields -> 'source') = 'string' then inc_fields ->> 'source' end;
        q := case when jsonb_typeof(res_fields -> 'source') = 'string' then res_fields ->> 'source' end;
        inc_first := case when p is null then q is not null
                          when q is null then false
                          else convert_to(p, 'UTF8') < convert_to(q, 'UTF8') end;
      end if;
      if inc_first then
        result := jsonb_set(result, '{fields,created_at}', coalesce(inc_fields -> 'created_at', 'null'::jsonb));
        result := jsonb_set(result, '{fields,source}', coalesce(inc_fields -> 'source', 'null'::jsonb));
      end if;
      continue;
    end if;
    if theirs is null or (mine is not null and not (theirs collate "C" > mine collate "C")) then continue; end if;
    result := jsonb_set(result, array['clocks', name], to_jsonb(theirs));
    for col in select value from jsonb_array_elements(coalesce(groups -> name, '[]'::jsonb)) loop
      result := case when inc_fields ? (col ->> 0)
                     then jsonb_set(result, array['fields', col ->> 0], inc_fields -> (col ->> 0))
                     else result #- array['fields', col ->> 0] end;
    end loop;
  end loop;
  return result;
end
$$;

revoke all on all functions in schema private from public, anon;
