-- Helpers for the pgTAP tests in supabase/tests/database/, installed by supabase/tests/run.sh into a `tests` schema of the
-- LOCAL stack only (never a hosted project). Each test file runs in its own transaction and rolls back.

create schema if not exists tests;
grant usage on schema tests to anon, authenticated;

-- The shared JSON vectors (Tests/Fixtures/sync-vectors/*.json), loaded by run.sh.
-- Kept as json: invalid.json has a U+0000, which jsonb cannot hold.
create table if not exists tests.sync_vectors (name text primary key, body json not null);
grant select on tests.sync_vectors to anon, authenticated;

create or replace function tests.vector(file text) returns jsonb language sql stable as $$
  select body::jsonb from tests.sync_vectors where name = file
$$;

create or replace function tests.vector_json(file text) returns json language sql stable as $$
  select body from tests.sync_vectors where name = file
$$;

-- The rows of invalid.json, each as the json text it has in the file. Any json operator that reads a string fails on a U+0000
-- escape, so the escape is swapped out while the file is taken apart and put back in each row.
create or replace function tests.invalid_rows() returns table (name text, r json) language sql stable as $$
  select e ->> 'name', replace((e -> 'row')::text, '\uffff', '\u0000')::json
  from json_array_elements(replace((select body::text from tests.sync_vectors where name = 'invalid'), '\u0000', '\uffff')::json -> 'invalid') e
$$;

-- sync_push takes one json value; the tests build changes as jsonb.
create or replace function tests.push(changes jsonb) returns jsonb language sql as $$
  select public.sync_push(changes::json)
$$;

-- A new account (the auth trigger gives it a beta entitlement, a sync head and counters).
create or replace function tests.create_user(email text) returns uuid language plpgsql security definer set search_path = '' as $$
declare uid uuid := gen_random_uuid();
begin
  insert into auth.users (instance_id, id, aud, role, email, encrypted_password, created_at, updated_at, raw_app_meta_data, raw_user_meta_data)
  values ('00000000-0000-0000-0000-000000000000', uid, 'authenticated', 'authenticated', email, '', now(), now(), '{}', '{}');
  return uid;
end
$$;

-- Acts as a signed-in user for the rest of the transaction, as PostgREST would (role and JWT claims).
create or replace function tests.act_as(uid uuid) returns void language sql as $$
  select set_config('role', 'authenticated', true),
         set_config('request.jwt.claims', jsonb_build_object('sub', uid, 'role', 'authenticated')::text, true),
         set_config('request.jwt.claim.sub', uid::text, true);
$$;

create or replace function tests.act_as_anon() returns void language sql as $$
  select set_config('role', 'anon', true),
         set_config('request.jwt.claims', '{"role": "anon"}', true),
         set_config('request.jwt.claim.sub', '', true);
$$;

-- Back to the test owner (postgres).
create or replace function tests.act_as_owner() returns void language sql as $$
  select set_config('role', 'postgres', true), set_config('request.jwt.claims', '', true), set_config('request.jwt.claim.sub', '', true);
$$;

-- A clock `offset_ms` from the server's wall clock, for device `device`.
create or replace function tests.clock(offset_ms bigint default 0, counter integer default 0,
                                       device text default 'aaaaaaaa-0000-4000-8000-00000000000a') returns text
language sql volatile as $$
  select lpad((floor(extract(epoch from clock_timestamp()) * 1000)::bigint + offset_ms)::text, 13, '0')
         || '-' || lpad(to_hex(counter), 4, '0') || '-' || device
$$;

-- Whole wire rows, every group stamped with `clock`.
create or replace function tests.project(id uuid, title text, clock text, archived boolean default false) returns jsonb language sql immutable as $$
  select jsonb_build_object('table', 'projects', 'id', id, 'fields', jsonb_build_object('title', title, 'archived', archived),
                            'clocks', jsonb_build_object('title', clock, 'archived', clock))
$$;

create or replace function tests.context(id uuid, label text, clock text, archived boolean default false) returns jsonb language sql immutable as $$
  select jsonb_build_object('table', 'contexts', 'id', id, 'fields', jsonb_build_object('label', label, 'archived', archived),
                            'clocks', jsonb_build_object('label', clock, 'archived', clock))
$$;

create or replace function tests.task(id uuid, title text, clock text, extra jsonb default '{}') returns jsonb language sql immutable as $$
  select jsonb_build_object('table', 'tasks', 'id', id,
    'fields', jsonb_build_object('title', title, 'notes', null, 'status', 'next_action', 'completed_at', null, 'dropped_at', null,
                                 'merged_into', null, 'waiting_on', null, 'waiting_since', null, 'due_day', null, 'due_at', null,
                                 'due_timezone', null, 'project_id', null, 'estimate_minutes', null,
                                 'updated_at', 1793329210.25, 'created_at', 1793329200.125, 'source', 'mac_app') || extra,
    'clocks', jsonb_build_object('title', clock, 'notes', clock, 'state', clock, 'project', clock, 'estimate', clock, 'meta', clock))
$$;

create or replace function tests.tag(task_id uuid, context_id uuid, present boolean, clock text) returns jsonb language sql immutable as $$
  select jsonb_build_object('table', 'task_contexts', 'id', task_id || '|' || context_id,
                            'fields', jsonb_build_object('present', present), 'clocks', jsonb_build_object('present', clock))
$$;

create or replace function tests.commitment(task_id uuid, day text, clock text) returns jsonb language sql immutable as $$
  select jsonb_build_object('table', 'commitments', 'id', task_id || '|' || day,
    'fields', jsonb_build_object('committed_at', 1793329300.5, 'time_zone', 'Asia/Seoul', 'withdrawn_at', null, 'completed_at', null),
    'clocks', jsonb_build_object('committed', clock, 'withdrawn', clock, 'completed', clock))
$$;

create or replace function tests.tombstone(tbl text, id text, clock text) returns jsonb language sql immutable as $$
  select jsonb_build_object('table', tbl, 'id', id, 'clocks', jsonb_build_object('deleted', clock))
$$;

-- The `lekon:<code>` a call refuses with (returned {"error": {"code": ...}} or raised), or 'ok'.
create or replace function tests.refusal(call text) returns text language plpgsql as $$
declare result jsonb;
begin
  if call ~* '^\s*select\M' then
    execute format('select (select value from jsonb_each(to_jsonb(q.*)) limit 1) from (%s) q limit 1', call) into result;
    if jsonb_typeof(result) = 'object' and result ? 'error' then return 'lekon:' || (result -> 'error' ->> 'code'); end if;
  else
    execute call;
  end if;
  return 'ok';
exception when others then
  return sqlerrm;
end
$$;

-- The error object of the refusal a call returns, without its code, or null.
create or replace function tests.refusal_detail(call text) returns jsonb language plpgsql as $$
declare result jsonb;
begin
  execute call into result;
  return (result -> 'error') - 'code';
end
$$;

grant execute on all functions in schema tests to anon, authenticated;
